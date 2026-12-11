-- luci-app-boundless-kuota: inti perhitungan (Lua murni, tanpa
-- dependensi LuCI/OpenWrt supaya bisa diuji di luar STB).
--
-- Sejak 0.4.0 app ini adalah BUKU CATATAN BIAYA per periode, bukan
-- penghitung kuota: satu-satunya sumber adalah API Sunset (backend
-- yang sama dengan luci-app-sunset):
--   * GET /api/luci/welcome -> terpakai + sisa per paket (operator)
--   * GET /api/luci/history -> riwayat transaksi resmi XL
-- vnStat tidak lagi dibaca sama sekali. Satuan GB mengikuti
-- operator: BINER, 1 GB = 2^30 byte (seperti MyXL/Sunset) —
-- terbukti 2026-11-28: bucket "100 GB" berisi 100 x 2^30 byte.
-- Konstanta GB di bawah hanya dipakai harga/GB dan ambang
-- tampilan; akumulasi selalu byte mentah.
--
-- Keadaan API per periode ("api state", disimpan controller sebagai
-- JSON di /etc/boundlesskuota-api.json):
--   state = {
--     period_start = "YYYY-MM-DD",
--     number       = nomor aktif saat ambil terakhir,
--     offset       = byte terpakai yang dipertahankan saat ganti
--                    nomor (reseed); 0 pada periode normal,
--     bmap  = { [kunci paket] = { total, last_used, acc, frozen } },
--     cum   = { ["YYYY-MM-DD"] = terpakai kumulatif periode pada
--               ambil terakhir hari itu },
--     txs   = { [kunci transaksi] = transaksi terakumulasi },
--     price_overrides = { [kunci transaksi] = harga riil (Rp) },
--     cicilan = { { date = "YYYY-MM-DD", amount = Rp }, ... }
--       (buku pembayaran cicilan periode berjalan; total tagihan
--       periode dikurangi pembayaran-pembayaran ini)
--     last_fetch     = epoch ambil sukses terakhir,
--     last_remaining = sisa operator total (byte) saat ambil itu,
--   }
-- Kunci paket = nama .. "|" .. epoch kedaluwarsa.
--
-- AKUMULASI SADAR-RESET: terpakai paket (benefit) = total - sisa.
-- Paket add-on (mis. Bonus Kuota Instagram 10GB) TIDAK menumpuk:
-- membeli lagi me-reset bucket ke penuh dan sisa lama hangus;
-- pengguna selalu membeli saat bucket habis. Jadi penurunan
-- terpakai yang besar pada kunci yang sama dibaca sebagai reset:
-- bucket lama dikreditkan HABIS PENUH (total), bucket baru dihitung
-- dari nol. Penurunan kecil dibaca sebagai penyesuaian angka
-- operator (acc tidak berubah, last_used mengikuti). Paket yang
-- hilang dari daftar live DIBEKUKAN: akumulasinya dipertahankan.
-- Paket yang pertama terlihat di awal periode tidak dihitung
-- pemakaian lamanya; yang muncul di tengah periode dihitung penuh.
--
-- State warisan 0.3.x (entri bmap ber-baseline, tanpa acc) dimigrasi
-- sebaris: acc = max(0, last_used - baseline).

local M = {}

local GB = 1073741824
M.GB = GB

-- ---------- tanggal ----------

function M.parse_date(s)
	if type(s) ~= "string" then return nil end
	local y, m, d = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
	if not y then return nil end
	y, m, d = tonumber(y), tonumber(m), tonumber(d)
	if m < 1 or m > 12 or d < 1 or d > 31 then return nil end
	return y, m, d
end

function M.valid_date(s)
	return M.parse_date(s) ~= nil
end

-- Epoch lokal pukul 00:00 pada tanggal "YYYY-MM-DD".
function M.date_epoch(s)
	local y, m, d = M.parse_date(s)
	if not y then return nil end
	return os.time({ year = y, month = m, day = d, hour = 0, min = 0, sec = 0 })
end

function M.epoch_date(epoch)
	local t = os.date("*t", epoch)
	return string.format("%04d-%02d-%02d", t.year, t.month, t.day)
end

-- Selisih hari kalender dari a ke b (b - a), dibulatkan.
function M.day_diff(a, b)
	local ea, eb = M.date_epoch(a), M.date_epoch(b)
	if not ea or not eb then return nil end
	return math.floor((eb - ea) / 86400 + 0.5)
end

function M.add_days(s, n)
	local e = M.date_epoch(s)
	if not e then return nil end
	return M.epoch_date(e + n * 86400)
end

-- ---------- peta paket (welcome) ----------

function M.benefit_key(name, expired)
	return tostring(name or "") .. "|" .. tostring(expired or "")
end

local function benefit_used(b)
	local used = (tonumber(b.total) or 0) - (tonumber(b.remaining) or 0)
	if used < 0 then used = 0 end
	return used
end

-- Migrasi sebaris entri warisan 0.3.x: acc dari baseline.
local function entry_acc(e)
	if e.acc == nil then
		local d = (tonumber(e.last_used) or 0) - (tonumber(e.baseline) or 0)
		e.acc = d > 0 and d or 0
		e.baseline = nil
	end
	return e.acc
end

local function norm_name(s)
	s = tostring(s or ""):lower():gsub("%s+", " ")
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function key_name(key)
	return key:match("^(.*)|[^|]*$") or key
end

-- Keadaan awal periode: semua paket live jadi titik awal
-- (pemakaian mereka sebelum periode tidak dihitung).
function M.api_seed(live, offset)
	local st = { offset = tonumber(offset) or 0, bmap = {}, cum = {}, txs = {} }
	for _, b in ipairs(live or {}) do
		st.bmap[b.key] = {
			total = tonumber(b.total) or 0,
			last_used = benefit_used(b),
			acc = 0, frozen = false,
		}
	end
	return st
end

-- Terapkan daftar paket live terbaru ke keadaan (akumulasi
-- sadar-reset; lihat kepala berkas).
function M.api_update(st, live)
	st.bmap = st.bmap or {}
	local seen = {}
	local was_empty = next(st.bmap) == nil
	for _, b in ipairs(live or {}) do
		seen[b.key] = true
		local used = benefit_used(b)
		local e = st.bmap[b.key]
		if e then
			local acc = entry_acc(e)
			local last = tonumber(e.last_used) or 0
			local total_old = tonumber(e.total) or 0
			-- Tanda isi ulang: sisa melonjak kembali ke (nyaris)
			-- penuh dari posisi yang belum penuh — sahih walau
			-- penurunan terpakai yang teramati kecil (beli sebelum
			-- habis, sisa lama hangus dan bucket mulai dari nol).
			local total_new = tonumber(b.total) or 0
			local refilled = total_old > 0 and total_new > 0
				and (total_new - used) >= total_new * 0.95
				and (total_old - last) < total_old * 0.95
			if used >= last then
				e.acc = acc + (used - last)
			elseif total_old > 0 and ((last - used) >= total_old * 0.5 or refilled) then
				-- Reset: bucket lama habis penuh (kebiasaan beli
				-- saat kosong) atau terisi ulang sebelum habis,
				-- bucket baru mulai dari nol.
				e.acc = acc + (total_old - last) + used
			else
				-- Penyesuaian kecil operator: acc tetap, posisi
				-- mengikuti angka terbaru.
				e.acc = acc
			end
			e.total = tonumber(b.total) or 0
			e.last_used = used
			e.frozen = false
		else
			st.bmap[b.key] = {
				total = tonumber(b.total) or 0,
				last_used = used,
				acc = was_empty and 0 or used,
				frozen = false,
			}
		end
	end
	for k, e in pairs(st.bmap) do
		if not seen[k] then e.frozen = true end
	end
	-- Sapuan penerus isi ulang: pembelian add-on baru datang
	-- sebagai entri BARU (kedaluwarsanya beda), jadi bucket
	-- sebelumnya membeku dengan sisa terakhirnya — bukan reset
	-- pada kunci yang sama. Entri beku yang penerus bernama
	-- samanya sedang live berarti sudah tergantikan: pindahkan
	-- akumulasinya ke penerus dan kreditkan sisa terakhirnya
	-- sebagai terpakai (bucket lama selalu dihabiskan atau
	-- hangus sebelum pembelian berikutnya), lalu hapus entri
	-- lama. Tanpa ini penanda isi ulang belum tercatat buta:
	-- target pembelian diklaim entri live sementara akumulasi
	-- entri lama menetralkan selisihnya di kedua sisi. Sapuan
	-- berjalan tiap ambil, jadi keadaan yang terbentuk sebelum
	-- perbaikan ini ikut pulih sendiri.
	local drop = {}
	for k, e in pairs(st.bmap) do
		if e.frozen then
			local acc_e = entry_acc(e)
			local used_e = tonumber(e.last_used) or 0
			if acc_e > 0 or used_e > 0 then
				local bn = norm_name(key_name(k))
				if #bn >= 8 then
					for k2, e2 in pairs(st.bmap) do
						if seen[k2] and norm_name(key_name(k2)) == bn then
							local add = acc_e
							local rem = (tonumber(e.total) or 0) - used_e
							if rem > 0 then add = add + rem end
							e2.acc = entry_acc(e2) + add
							drop[#drop + 1] = k
							break
						end
					end
				end
			end
		end
	end
	for _, k in ipairs(drop) do st.bmap[k] = nil end
	return st
end

-- Total terpakai periode (byte) menurut keadaan API.
function M.api_used(st)
	local total = tonumber(st.offset) or 0
	for _, e in pairs(st.bmap or {}) do
		total = total + entry_acc(e)
	end
	return total
end

-- Sisa satu entri peta paket pada ambil terakhir (byte, >= 0).
local function entry_remaining(e)
	local r = (tonumber(e.total) or 0) - (tonumber(e.last_used) or 0)
	if r < 0 then r = 0 end
	return r
end

-- Bucket "aktif terpakai": terbukti melayani pemakaian — akumulasi
-- periode ini bergerak, atau terpakai siklus berjalannya > 0.
-- Bucket kuota khusus (bonus aplikasi lain, 5G, bundling) yang
-- tidak pernah terpakai TIDAK ikut: sisa mereka tidak bisa dipakai
-- trafik pengguna, jadi mengikutkannya ke sisa menyesatkan.
local function entry_active(e)
	return entry_acc(e) > 0 or (tonumber(e.last_used) or 0) > 0
end

-- Sisa yang bisa dipakai (byte): jumlah sisa bucket aktif terpakai
-- yang masih live (tidak beku). Bila belum ada bucket yang terbukti
-- aktif (awal periode), semua sisa live adalah jawabannya.
function M.usable_remaining(st)
	local active_sum, all_sum = 0, 0
	local any_active = false
	for _, e in pairs(st.bmap or {}) do
		if not e.frozen then
			local r = entry_remaining(e)
			all_sum = all_sum + r
			if entry_active(e) then
				active_sum = active_sum + r
				any_active = true
			end
		end
	end
	if not any_active then return all_sum end
	return active_sum
end

-- Rincian per bucket untuk dashboard: nama diurai dari kunci
-- (nama|epoch kedaluwarsa); used = terpakai siklus berjalan
-- (angka yang sama dengan yang ditampilkan app Sunset).
-- Terurut: aktif dulu, lalu sisa terbesar.
function M.bucket_list(st)
	local list = {}
	for key, e in pairs(st.bmap or {}) do
		list[#list + 1] = {
			name = key:match("^(.*)|[^|]*$") or key,
			total_bytes = tonumber(e.total) or 0,
			remaining_bytes = entry_remaining(e),
			used_bytes = tonumber(e.last_used) or 0,
			acc_bytes = entry_acc(e),
			frozen = e.frozen or false,
			active = entry_active(e),
		}
	end
	table.sort(list, function(a, b)
		if a.active ~= b.active then return a.active end
		return a.remaining_bytes > b.remaining_bytes
	end)
	return list
end

-- ---------- target hitungan pembelian ----------

-- Target terpakai menurut hitungan pembelian: untuk bucket yang
-- punya pembelian tercatat di periode ini, total terpakainya =
-- (jumlah pembelian x total bucket) - sisa sekarang. Itu eksak
-- untuk paket yang selalu dibeli saat habis. Bucket tanpa
-- pembelian mempertahankan akumulasinya apa adanya.
-- Judul transaksi dicocokkan ke nama bucket (sama persis atau
-- saling mengandung setelah normalisasi); tiap transaksi hanya
-- diklaim satu bucket (nama terpanjang didahulukan).
-- Target dihitung dari bucket SAJA (offset tidak ikut), lalu
-- dibandingkan dengan total terpakai aktual (yang mencakup
-- offset) oleh penanda isi ulang belum tercatat. Konsekuensinya
-- pemakaian dari paket yang sudah tidak ada di peta paket sama
-- sekali tidak ikut dalam target.
-- Mengembalikan { target_bytes, current_bytes, delta_bytes,
-- rows } atau nil bila tak ada pembelian yang cocok.
function M.correction_target(st, purchases)
	local buckets = {}
	for key, e in pairs(st.bmap or {}) do
		buckets[#buckets + 1] = {
			name = key:match("^(.*)|[^|]*$") or key,
			total = tonumber(e.total) or 0,
			remaining = entry_remaining(e),
			acc = entry_acc(e),
			buys = 0,
		}
	end
	table.sort(buckets, function(a, b) return #a.name > #b.name end)
	local claimed, matched_any = {}, false
	for _, b in ipairs(buckets) do
		local bn = norm_name(b.name)
		if #bn >= 8 then
			for i, p in ipairs(purchases or {}) do
				if not claimed[i] then
					local pn = norm_name(p.title)
					if pn ~= "" and (pn == bn
						or bn:find(pn, 1, true) or pn:find(bn, 1, true)) then
						claimed[i] = true
						b.buys = b.buys + 1
					end
				end
			end
		end
		if b.buys > 0 then matched_any = true end
	end
	if not matched_any then return nil end
	local target = 0
	local rows = {}
	for _, b in ipairs(buckets) do
		local tacc = b.acc
		if b.buys > 0 then
			tacc = b.buys * b.total - b.remaining
			if tacc < 0 then tacc = 0 end
			rows[#rows + 1] = {
				name = b.name, buys = b.buys, total_bytes = b.total,
				remaining_bytes = b.remaining, acc_bytes = b.acc,
				target_bytes = tacc,
			}
		end
		target = target + tacc
	end
	local current = M.api_used(st)
	return {
		target_bytes = target, current_bytes = current,
		delta_bytes = target - current, rows = rows,
	}
end

-- Selisih isi ulang yang belum tercatat (byte): pemakaian yang
-- berasal dari isi ulang bucket yang pembeliannya BELUM muncul di
-- riwayat. Memakai hitungan target pembelian yang sama — target adalah
-- pemakaian bila hanya pembelian tercatat yang mengisi bucket;
-- kelebihan terpakai aktual di atas target adalah isi ulang yang
-- belum tercatat. Ambang 1 GiB menyaring derau (penyesuaian kecil
-- operator, bucket harian kecil yang reset sendiri). Mengembalikan
-- 0 bila selisihnya di bawah ambang atau tidak bisa dinilai (tak
-- ada pembelian yang cocok dengan bucket mana pun).
function M.unrecorded_gap(st, purchases)
	local t = M.correction_target(st, purchases)
	if not t then return 0 end
	local gap = t.current_bytes - t.target_bytes
	if gap < M.GB then return 0 end
	return gap
end

-- Perkiraan biaya isi ulang yang belum tercatat: pola add-on yang
-- paling sering dibeli (kelompok judul pembelian terbanyak yang
-- cocok dengan bucket live) dianggap pola isi ulangnya — bucket yang
-- hilang = selisih dibulatkan ke kelipatan ukuran bucket itu, dikali
-- harga rata-rata pembeliannya (harga efektif, termasuk override).
-- Mengembalikan { cost, buckets, unit } atau nil bila selisihnya nol
-- atau polanya tidak bisa dinilai.
function M.unrecorded_estimate(st, purchases)
	local gap = M.unrecorded_gap(st, purchases)
	if gap <= 0 then return nil end
	local t = M.correction_target(st, purchases)
	if not t then return nil end
	local groups, order = {}, {}
	for _, p in ipairs(purchases or {}) do
		local pn = norm_name(p.title)
		if pn ~= "" then
			local g = groups[pn]
			if not g then
				g = { count = 0, sum = 0 }
				groups[pn] = g
				order[#order + 1] = pn
			end
			g.count = g.count + 1
			g.sum = g.sum + (tonumber(p.price) or 0)
		end
	end
	local best = nil
	for _, pn in ipairs(order) do
		local g = groups[pn]
		for _, row in ipairs(t.rows) do
			local bn = norm_name(row.name)
			if #bn >= 8 and (pn == bn
				or bn:find(pn, 1, true) or pn:find(bn, 1, true)) then
				if not best or g.count > best.count then
					best = { count = g.count, sum = g.sum, total = row.total_bytes, title = pn }
				end
				break
			end
		end
	end
	if not best or not best.total or best.total <= 0 then return nil end
	local buckets = math.floor(gap / best.total + 0.5)
	if buckets < 1 then buckets = 1 end
	local avg = math.floor(best.sum / best.count + 0.5)
	if avg <= 0 then return nil end
	return { cost = buckets * avg, buckets = buckets, unit = avg, title = best.title }
end

-- Ganti nomor aktif: total terpakai dipertahankan sebagai offset
-- baru, peta paket disemai ulang dari daftar live nomor baru.
function M.api_reseed(st, live)
	local total = M.api_used(st)
	local fresh = M.api_seed(live, total)
	st.offset = fresh.offset
	st.bmap = fresh.bmap
	return st
end

-- Terpakai kumulatif periode sampai sebelum tanggal end_excl,
-- dari peta kumulatif harian. Bila tidak ada catatan pada/sesudah
-- end_excl, total berjalan adalah jawabannya.
function M.used_until(st, end_excl)
	local best, has_after = nil, false
	for date, cum in pairs(st.cum or {}) do
		if date < end_excl then
			local v = tonumber(cum) or 0
			if not best or v > best then best = v end
		else
			has_after = true
		end
	end
	if has_after then return best or 0 end
	return M.api_used(st)
end

-- Bangun daftar hari { date, bytes } dari kumulatif tercatat
-- (state.cum) + posisi hari ini. Hari tanpa ambil data menyatu ke
-- hari ambil berikutnya (tidak ada snapshot latar sejak 0.4.0:
-- keadaan hanya diperbarui saat dashboard dibuka).
function M.api_days(st, period_start, today)
	local cur = M.api_used(st)
	local pts = {}
	local before = 0
	for date, cum in pairs(st.cum or {}) do
		if date < period_start then
			if (tonumber(cum) or 0) > before then before = tonumber(cum) or 0 end
		elseif date <= today then
			pts[#pts + 1] = { date = date, cum = tonumber(cum) or 0 }
		end
	end
	table.sort(pts, function(a, b) return a.date < b.date end)
	if #pts == 0 or pts[#pts].date ~= today then
		pts[#pts + 1] = { date = today, cum = cur }
	end
	local days = {}
	local prev = before
	for _, p in ipairs(pts) do
		local delta = p.cum - prev
		if delta < 0 then delta = 0 end
		days[#days + 1] = { date = p.date, bytes = delta }
		prev = p.cum
	end
	if #days > 0 and days[1].date > period_start then
		table.insert(days, 1, { date = period_start, bytes = 0 })
	end
	return days
end

-- ---------- riwayat transaksi provider ----------

-- Kunci dedupe transaksi: trx_code bila ada, kalau tidak gabungan
-- timestamp|harga (trx_code XL sering kosong). Judul SENGAJA tidak
-- ikut: XL mengganti judul riwayat menjadi 'Package Purchase'
-- secara retroaktif (kasus 11 Des) dan kunci berjudul membuat
-- tiap pembelian tersimpan dua kali.
function M.tx_key(tx)
	if type(tx) ~= "table" then return nil end
	if tx.trx_code and tx.trx_code ~= "" then return "c:" .. tx.trx_code end
	if tx.timestamp and tx.price ~= nil then
		return "p:" .. tostring(tx.timestamp) .. "|" .. tostring(tx.price)
	end
	return nil
end

function M.tx_is_success(tx)
	return type(tx) == "table" and tx.status == "SUCCESS"
end

-- Judul generik placeholder operator: bukan nama paket.
local function tx_title_generic(title)
	return norm_name(title) == "package purchase"
end

-- Judul deskriptif dominan di antara transaksi SUCCESS berharga
-- sama yang sudah tersimpan — pola pembelian pengguna (mis.
-- add-on IG Rp3.000). Dipakai memulihkan judul generik dari
-- operator supaya pencocokan bucket dan tampilan tetap bermakna.
local function dominant_title(st, price)
	local counts, best, best_n = {}, nil, 0
	for _, tx in pairs(st.txs or {}) do
		if M.tx_is_success(tx) and tonumber(tx.price) == tonumber(price)
			and not tx_title_generic(tx.title) and (tx.title or "") ~= "" then
			counts[tx.title] = (counts[tx.title] or 0) + 1
			if counts[tx.title] > best_n then
				best, best_n = tx.title, counts[tx.title]
			end
		end
	end
	return best
end

-- Catat pola judul per harga ke keadaan. Pola ini dipertahankan
-- lintas periode (seperti override harga) karena transaksi
-- tersimpan sendiri dibuang saat periode baru dimulai, sedangkan
-- judul riwayat dari operator kini generik semua.
local function learn_title_patterns(st)
	st.title_patterns = type(st.title_patterns) == "table"
		and st.title_patterns or {}
	local by_price = {}
	for _, tx in pairs(st.txs or {}) do
		if M.tx_is_success(tx) and tx.price ~= nil
			and not tx_title_generic(tx.title) and (tx.title or "") ~= "" then
			local pk = tostring(tx.price)
			by_price[pk] = by_price[pk] or {}
			by_price[pk][tx.title] = (by_price[pk][tx.title] or 0) + 1
		end
	end
	for pk, counts in pairs(by_price) do
		local best, best_n = nil, 0
		for t, n in pairs(counts) do
			if n > best_n then best, best_n = t, n end
		end
		if best then st.title_patterns[pk] = best end
	end
end

-- Gabungkan transaksi hasil ambil terbaru ke akumulasi keadaan.
-- Mengembalikan jumlah transaksi baru.
function M.api_merge_tx(st, fetched)
	st.txs = st.txs or {}
	local added = 0
	for _, tx in ipairs(fetched or {}) do
		local k = M.tx_key(tx)
		if k and not st.txs[k] then
			local title = tx.title or ""
			if tx_title_generic(title) then
				title = dominant_title(st, tx.price)
					or (type(st.title_patterns) == "table"
						and st.title_patterns[tostring(tx.price)])
					or title
			end
			st.txs[k] = {
				timestamp = tonumber(tx.timestamp),
				title = title,
				price = tonumber(tx.price),
				status = tx.status or "",
				payment_status = tx.payment_status or "",
				payment_method = tx.payment_method or "",
			}
			added = added + 1
		end
	end
	learn_title_patterns(st)
	return added
end

-- Migrasi sekali jalan (0.4.51): kunci dedupe tidak lagi memakai
-- judul. Susun ulang semua kunci dari timestamp|harga, runtuhkan
-- duplikat yang sudah terlanjur tersimpan akibat ganti judul
-- operator (utamakan status SUCCESS, lalu judul deskriptif),
-- petakan ulang override harga, catat pola judul, dan pulihkan
-- judul generik yang tidak punya kembaran deskriptif.
-- Mengembalikan jumlah duplikat yang dibuang. Harus berjalan
-- SESUDAH migrate_tx_epoch (kunci memuat timestamp).
function M.migrate_tx_identity(st)
	if type(st) ~= "table" or st.tx_identity_v2 then return 0 end
	st.tx_identity_v2 = true
	if type(st.txs) ~= "table" then return 0 end
	local overrides = type(st.price_overrides) == "table"
		and st.price_overrides or nil
	local new_overrides = nil
	if overrides then
		new_overrides = {}
		for k, v in pairs(overrides) do new_overrides[k] = v end
	end
	local function better(a, b)
		local sa, sb = M.tx_is_success(a), M.tx_is_success(b)
		if sa ~= sb then return sa end
		local ga, gb = tx_title_generic(a.title), tx_title_generic(b.title)
		if ga ~= gb then return not ga end
		return false
	end
	local out, removed = {}, 0
	for oldk, tx in pairs(st.txs) do
		if type(tx) == "table" then
			local newk = M.tx_key(tx) or oldk
			local cur = out[newk]
			if not cur then
				out[newk] = tx
			else
				removed = removed + 1
				if better(tx, cur) then out[newk] = tx end
			end
			if overrides and overrides[oldk] ~= nil then
				new_overrides[newk] = overrides[oldk]
				if newk ~= oldk then new_overrides[oldk] = nil end
			end
		end
	end
	st.txs = out
	if overrides then st.price_overrides = new_overrides end
	learn_title_patterns(st)
	for _, tx in pairs(st.txs) do
		if tx_title_generic(tx.title) then
			local t = dominant_title(st, tx.price)
				or (st.title_patterns or {})[tostring(tx.price)]
			if t then tx.title = t end
		end
	end
	return removed
end

-- Migrasi sekali jalan (0.4.40): timestamp transaksi XL adalah epoch
-- berbasis WIB (jam dinding WIB dibaca sebagai UTC), sedangkan seluruh
-- app memakai epoch UTC sebenarnya. Geser semua transaksi tersimpan
-- -7 jam, susun ulang kunci dedupenya, dan petakan ulang override harga
-- (kuncinya menempel pada kunci transaksi). Mengembalikan jumlah
-- transaksi yang digeser; panggilan berikutnya mengembalikan 0.
function M.migrate_tx_epoch(st)
	if type(st) ~= "table" or st.tx_epoch_true then return 0 end
	st.tx_epoch_true = true
	if type(st.txs) ~= "table" then return 0 end
	local overrides = type(st.price_overrides) == "table"
		and st.price_overrides or nil
	local new_overrides = nil
	if overrides then
		new_overrides = {}
		for k, v in pairs(overrides) do new_overrides[k] = v end
	end
	local out, n = {}, 0
	for oldk, tx in pairs(st.txs) do
		if type(tx) == "table" then
			local newk = oldk
			if tonumber(tx.timestamp) then
				tx.timestamp = tonumber(tx.timestamp) - 25200
				n = n + 1
				-- Kunci selain "c:" (trx_code) memuat timestamp,
				-- jadi ikut disusun ulang sesudah digeser.
				if type(oldk) == "string" and oldk:sub(1, 2) ~= "c:" then
					newk = M.tx_key(tx) or oldk
				end
			end
			out[newk] = tx
			if overrides and overrides[oldk] ~= nil then
				new_overrides[newk] = overrides[oldk]
				if newk ~= oldk then new_overrides[oldk] = nil end
			end
		end
	end
	st.txs = out
	if overrides then st.price_overrides = new_overrides end
	return n
end

-- Transaksi paket (bukan isi pulsa): reload/pulsa adalah pendanaan
-- untuk membeli paket, bukan pembelian itu sendiri — menghitungnya
-- juga akan menggandakan biaya yang sama.
local function tx_is_package(tx)
	local t = (tx.title or ""):lower()
	if t:find("reload", 1, true) then return false end
	if t:find("pulsa", 1, true) then return false end
	return true
end

-- Pembelian paket SUCCESS di dalam jendela tanggal [start, end_excl).
-- Harga yang tampil = harga riil: koreksi manual pengguna
-- (st.price_overrides, per kunci transaksi) menimpa harga katalog
-- yang dicatat XL, supaya totalnya = pengeluaran sebenarnya.
function M.api_purchases(st, start_date, end_excl)
	local list, total = {}, 0
	local overrides = st.price_overrides or {}
	for k, tx in pairs(st.txs or {}) do
		if M.tx_is_success(tx) and tx_is_package(tx) and tx.timestamp then
			local d = M.epoch_date(tx.timestamp)
			if d >= start_date and d < end_excl then
				local item = {}
				for kk, vv in pairs(tx) do item[kk] = vv end
				item.key = k
				local ov = tonumber(overrides[k])
				if ov ~= nil then
					item.price_orig = tonumber(tx.price)
					item.price = ov
					item.overridden = true
				end
				list[#list + 1] = item
				total = total + (tonumber(item.price) or 0)
			end
		end
	end
	table.sort(list, function(a, b) return (a.timestamp or 0) < (b.timestamp or 0) end)
	return { list = list, total = total, count = #list }
end

-- Buku cicilan periode: daftar pembayaran yang dicatat pengguna
-- terhadap tagihan periode (total tercatat, atau perkiraan total
-- bila ada isi ulang belum tercatat). Sisa tidak pernah negatif.
function M.cicilan_totals(st, base)
	local paid = 0
	local list = (st and type(st.cicilan) == "table") and st.cicilan or {}
	for _, p in ipairs(list) do paid = paid + (tonumber(p.amount) or 0) end
	-- Sisa boleh negatif: kelebihan bayar ditampilkan sebagai +.
	local sisa = (tonumber(base) or 0) - paid
	return { paid = paid, sisa = sisa, count = #list, list = list }
end

-- Biaya tercatat (harga riil) per tanggal di jendela yang sama:
-- { ["YYYY-MM-DD"] = Rp } untuk kolom biaya tabel harian.
function M.purchases_by_day(st, start_date, end_excl)
	local map = {}
	for _, item in ipairs(M.api_purchases(st, start_date, end_excl).list) do
		local d = M.epoch_date(item.timestamp)
		map[d] = (map[d] or 0) + (tonumber(item.price) or 0)
	end
	return map
end

-- Snapshot final periode yang ditutup pada jendela [start, end):
-- biaya = pembelian tercatat di jendela (harga riil), lengkap
-- dengan daftarnya supaya catatan biaya periode ini permanen
-- walau riwayat XL sudah tidak menjangkaunya lagi. used_bytes
-- ditentukan pemanggil (aturan jendela penutupan di controller).
function M.period_snapshot(st, start, end_excl, used_bytes)
	local purch = M.api_purchases(st, start, end_excl)
	local list = {}
	for _, item in ipairs(purch.list) do
		list[#list + 1] = {
			date = M.epoch_date(item.timestamp),
			title = item.title,
			price = tonumber(item.price) or 0,
			price_orig = item.overridden and (tonumber(item.price_orig) or 0) or nil,
			overridden = item.overridden or nil,
		}
	end
	local est = M.unrecorded_estimate(st, purch.list)
	local cicilan_base = purch.total + (est and est.cost or 0)
	local cic = M.cicilan_totals(st, cicilan_base)
	return {
		start = start,
		end_date = end_excl,
		duration_days = M.day_diff(start, end_excl) or 0,
		used_bytes = tonumber(used_bytes) or 0,
		paid = purch.total,
		cicilan = cic.list,
		cicilan_base = cicilan_base,
		cicilan_paid = cic.paid,
		cicilan_sisa = cic.sisa,
		purchases_count = purch.count,
		purchases = list,
	}
end

return M
