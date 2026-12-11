-- Uji inti perhitungan boundless-kuota 0.4.0 (sumber API Sunset:
-- akumulasi sadar-reset + riwayat transaksi + snapshot biaya).
-- Dijalankan lewat lupa (Lua di Python) dari tests/run_tests.py.
local HERE = arg and arg[1] or "."
local core = dofile(HERE .. "/usr/lib/lua/luci/model/boundlesskuota_core.lua")

local pass, fail = 0, 0
local function ok(cond, name)
	if cond then
		pass = pass + 1
	else
		fail = fail + 1
		print("GAGAL: " .. name)
	end
end
local function eq(a, b, name)
	ok(a == b, string.format("%s (dapat %s, mau %s)", name, tostring(a), tostring(b)))
end
local function near(a, b, tol, name)
	ok(math.abs(a - b) <= tol, string.format("%s (dapat %.4f, mau %.4f ±%s)",
		name, a, b, tostring(tol)))
end

local GB = 1073741824
local function benefit(name, total_gb, rem_gb, exp)
	return { key = core.benefit_key(name, exp or 111), total = total_gb * GB, remaining = rem_gb * GB }
end

-- ===== Tanggal =====
eq(core.add_days("2026-11-21", 28), "2026-12-19", "tanggal: +28 hari")
eq(core.day_diff("2026-11-21", "2026-12-19"), 28, "tanggal: selisih 28")

-- ===== Akumulasi dasar (model baseline penerus 0.3.x) =====
local st = core.api_seed({ benefit("Dasar", 500, 400) }, 298.49 * GB)
near(core.api_used(st) / GB, 298.49, 0.001, "api: seed = offset saja (paket = titik awal)")
core.api_update(st, { benefit("Dasar", 500, 395) })
near(core.api_used(st) / GB, 303.49, 0.001, "api: +5 GB dari paket awal")
core.api_update(st, { benefit("Dasar", 500, 395), benefit("Blok", 10, 8, 222) })
near(core.api_used(st) / GB, 305.49, 0.001, "api: paket baru di tengah periode +2 GB penuh")
core.api_update(st, { benefit("Dasar", 500, 390) })
near(core.api_used(st) / GB, 310.49, 0.001, "api: paket hilang dibekukan (+5 GB dasar)")
core.api_reseed(st, { benefit("Baru", 100, 100, 333) })
near(core.api_used(st) / GB, 310.49, 0.001, "api: reseed mempertahankan total")

-- ===== Akumulasi sadar-reset (bucket add-on tidak menumpuk) =====
-- Bucket IG 10 GB: terpakai naik 0 -> 4 -> 10 (habis), beli lagi
-- (reset ke penuh, terpakai 0), lalu terpakai 3. Total riil = 13.
local ig = core.api_seed({ benefit("IG", 10, 10, 999) }, 0)
eq(core.api_used(ig), 0, "reset: awal 0")
core.api_update(ig, { benefit("IG", 10, 6, 999) })
near(core.api_used(ig) / GB, 4, 0.001, "reset: terpakai 4")
core.api_update(ig, { benefit("IG", 10, 0, 999) })
near(core.api_used(ig) / GB, 10, 0.001, "reset: bucket habis = 10")
core.api_update(ig, { benefit("IG", 10, 10, 999) })
near(core.api_used(ig) / GB, 10, 0.001, "reset: sesudah beli lagi tetap 10 (bucket lama habis penuh)")
core.api_update(ig, { benefit("IG", 10, 7, 999) })
near(core.api_used(ig) / GB, 13, 0.001, "reset: bucket baru terpakai 3 -> total 13")
-- Reset tertangkap di tengah pendakian: snapshot terakhir 7,
-- berikutnya bucket baru sudah terpakai 1 (turun 6 >= separuh
-- bucket) -> bucket lama dikreditkan penuh: 10 + 1 = 11.
local ig2 = core.api_seed({ benefit("IG", 10, 10, 999) }, 0)
core.api_update(ig2, { benefit("IG", 10, 3, 999) })
near(core.api_used(ig2) / GB, 7, 0.001, "reset2: terpakai 7")
core.api_update(ig2, { benefit("IG", 10, 9, 999) })
near(core.api_used(ig2) / GB, 11, 0.001, "reset2: reset di tengah -> 10 penuh + 1 = 11")
-- Penurunan kecil = penyesuaian operator, bukan reset:
-- 7 -> 6,5 tidak menambah apa pun; naik lagi ke 8 dihitung dari 6,5.
local ig3 = core.api_seed({ benefit("IG", 10, 10, 999) }, 0)
core.api_update(ig3, { benefit("IG", 10, 3, 999) })
core.api_update(ig3, { benefit("IG", 10, 3.5, 999) })
near(core.api_used(ig3) / GB, 7, 0.001, "sesuaian: turun kecil tidak mengubah akumulasi")
core.api_update(ig3, { benefit("IG", 10, 2, 999) })
near(core.api_used(ig3) / GB, 8.5, 0.001, "sesuaian: kenaikan berikutnya dari posisi baru")

-- Isi ulang sebelum habis (kasus live 5 Des): teramati terpakai
-- 2,813 lalu bucket kembali penuh (terpakai 0) — penurunan di bawah
-- separuh bucket, tapi sisa melonjak ke penuh = siklus baru: sisa
-- hangus 7,187 dikreditkan sebagai terpakai, total = 10.
local ig4 = core.api_seed({ benefit("IG", 10, 10, 999) }, 0)
core.api_update(ig4, { benefit("IG", 10, 7.187, 999) })
near(core.api_used(ig4) / GB, 2.813, 0.001, "isi-ulang: terpakai 2,813")
core.api_update(ig4, { benefit("IG", 10, 10, 999) })
near(core.api_used(ig4) / GB, 10, 0.001, "isi-ulang: sisa melonjak ke penuh -> siklus baru, total 10")
core.api_update(ig4, { benefit("IG", 10, 9, 999) })
near(core.api_used(ig4) / GB, 11, 0.001, "isi-ulang: bucket baru terpakai 1 -> total 11")
-- Pengaman: bucket yang memang selalu nyaris penuh (sisa 99,7%)
-- terpakainya turun ke nol BUKAN isi ulang — akumulasi tetap.
local xcp = core.api_seed({ benefit("XCP", 3, 2.991, 999) }, 0)
core.api_update(xcp, { benefit("XCP", 3, 2.991, 999) })
core.api_update(xcp, { benefit("XCP", 3, 3, 999) })
near(core.api_used(xcp) / GB, 0, 0.001, "isi-ulang: bucket nyaris penuh turun ke nol bukan reset (tetap 0, bukan 2,991)")

-- ===== Penerus isi ulang berkunci baru (kasus live 6 Des) =====
-- Pembelian add-on baru datang sebagai entri BARU (kedaluwarsa
-- beda), bukan reset pada kunci yang sama. Bucket lama terakhir
-- terlihat sisa 5,6 lalu tergantikan bucket baru sisa 9,965:
-- akumulasi lama + sisa terakhirnya harus pindah ke penerus,
-- kalau tidak penanda belum tercatat buta (selisih tertelan).
local ig5 = core.api_seed({ benefit("Bonus Kuota Instagram", 10, 9.121, 111) }, 0)
core.api_update(ig5, { benefit("Bonus Kuota Instagram", 10, 5.6, 111) })
near(core.api_used(ig5) / GB, 3.521, 0.001, "penerus: terpakai teramati 3,521")
core.api_update(ig5, { benefit("Bonus Kuota Instagram", 10, 9.965, 222) })
near(core.api_used(ig5) / GB, 9.156, 0.001, "penerus: akumulasi + sisa bucket lama pindah -> 9,156")
local purch1 = { { title = "Bonus Kuota Instagram 10GB", price = 3000 } }
near(core.unrecorded_gap(ig5, purch1) / GB, 9.121, 0.001, "penerus: selisih belum tercatat 9,121")
local est5 = core.unrecorded_estimate(ig5, purch1)
ok(est5 and est5.buckets == 1 and est5.cost == 3000, "penerus: perkiraan 1 bucket Rp3.000")
-- Varian: bucket lama hilang dulu (beku), penerus datang kemudian.
local ig6 = core.api_seed({ benefit("Bonus Kuota Instagram", 10, 10, 111) }, 0)
core.api_update(ig6, { benefit("Bonus Kuota Instagram", 10, 4, 111) })
core.api_update(ig6, {})
core.api_update(ig6, { benefit("Bonus Kuota Instagram", 10, 9, 222) })
near(core.api_used(ig6) / GB, 11, 0.001, "penerus: bucket beku dipindah belakangan -> 11")
-- Pengaman: bucket yang belum pernah terpakai digantikan entri
-- baru -> sisa terakhirnya TIDAK dikreditkan.
local ig7 = core.api_seed({ benefit("Bonus Kuota Instagram", 10, 10, 111) }, 0)
core.api_update(ig7, { benefit("Bonus Kuota Instagram", 10, 9, 222) })
near(core.api_used(ig7) / GB, 1, 0.001, "penerus: bucket belum terpakai -> tanpa kredit sisa")

-- ===== Migrasi state warisan 0.3.x (baseline -> acc) =====
local legacy = {
	offset = 0, cum = {}, txs = {},
	bmap = { ["Lama|1"] = { total = 500 * GB, last_used = 95 * GB, baseline = 90 * GB, frozen = false } },
}
near(core.api_used(legacy) / GB, 5, 0.001, "warisan: acc = last_used - baseline = 5")
core.api_update(legacy, { benefit("Lama", 500, 400, 1) })
near(core.api_used(legacy) / GB, 10, 0.001, "warisan: pertumbuhan sesudah migrasi +5")

-- ===== Kumulatif harian + used_until =====
local st2 = core.api_seed({ benefit("Dasar", 500, 400) }, 0)
core.api_update(st2, { benefit("Dasar", 500, 390) })
st2.cum = { ["2026-10-31"] = 2 * GB, ["2026-11-01"] = 4 * GB, ["2026-11-02"] = 7 * GB }
local adays = core.api_days(st2, "2026-11-01", "2026-11-03")
eq(#adays, 3, "api_days: 3 hari terbangun")
near(adays[1].bytes / GB, 2, 0.001, "api_days: hari pertama dikurangi garis dasar")
near(adays[2].bytes / GB, 3, 0.001, "api_days: delta hari kedua 3 GB")
near(adays[3].bytes / GB, 3, 0.001, "api_days: hari ini = posisi terakhir")
near(core.used_until(st2, "2026-11-02") / GB, 4, 0.001, "used_until: kumulatif sebelum 2 Nov")
near(core.used_until(st2, "2026-11-04") / GB, 10, 0.001, "used_until: sesudah semua catatan = total")

-- ===== Riwayat: dedupe, filter SUCCESS, saring reload, override =====
local function noon(y, m, d) return os.time({ year = y, month = m, day = d, hour = 12 }) end
local txs1 = {
	{ timestamp = noon(2026, 10, 22), title = "Dasar", price = 30000, status = "SUCCESS", trx_code = "A1" },
	{ timestamp = noon(2026, 10, 22), title = "Blok", price = 3000, status = "SUCCESS", trx_code = "A2" },
	{ timestamp = noon(2026, 10, 22), title = "Blok", price = 3000, status = "FAILED", trx_code = "A3" },
	{ timestamp = noon(2026, 10, 22), title = "Blok", price = 3000, status = "REFUND", trx_code = "" },
	{ timestamp = noon(2026, 10, 25), title = "Blok", price = 3000, status = "SUCCESS", trx_code = "A5" },
	{ timestamp = noon(2026, 10, 22), title = "Reload", price = 25000, status = "SUCCESS", trx_code = "A6" },
}
eq(core.api_merge_tx(st, txs1), 6, "tx: 6 transaksi pertama masuk")
eq(core.api_merge_tx(st, txs1), 0, "tx: ambil ulang = 0 baru (dedupe)")
local purch = core.api_purchases(st, "2026-10-21", "2026-10-23")
eq(purch.count, 2, "tx: purchases hanya SUCCESS paket di jendela (Reload tersaring)")
eq(purch.total, 33000, "tx: total purchases Rp33.000 (Reload Rp25.000 tidak ikut)")
local byd = core.purchases_by_day(st, "2026-10-21", "2026-10-23")
eq(byd["2026-10-22"], 33000, "tx: biaya per hari 22 Okt Rp33.000")
-- Koreksi harga riil: katalog 30.000 dibayar 25.000.
st.price_overrides = { ["c:A1"] = 25000 }
local purch2 = core.api_purchases(st, "2026-10-21", "2026-10-23")
eq(purch2.total, 28000, "tx: override harga -> total pengeluaran riil Rp28.000")
local found_ov = false
for _, it in ipairs(purch2.list) do
	if it.key == "c:A1" and it.overridden and it.price == 25000 and it.price_orig == 30000 then found_ov = true end
end
eq(found_ov, true, "tx: baris override bertanda, harga riil + harga katalog tersimpan")
eq(core.purchases_by_day(st, "2026-10-21", "2026-10-23")["2026-10-22"], 28000,
	"tx: biaya per hari ikut harga riil")

-- ===== Migrasi epoch transaksi (0.4.40): WIB-epoch -> UTC sebenarnya =====
local stm = { txs = {}, price_overrides = {} }
local wib = 25200
core.api_merge_tx(stm, {
	{ timestamp = noon(2026, 10, 22) + wib, title = "Dasar", price = 30000, status = "SUCCESS", trx_code = "" },
	{ timestamp = noon(2026, 10, 22) + wib, title = "Blok", price = 3000, status = "SUCCESS", trx_code = "C9" },
})
local oldkey = nil
for k, tx in pairs(stm.txs) do if tx.title == "Dasar" then oldkey = k end end
stm.price_overrides = { [oldkey] = 25000, ["c:GHOST"] = 1111 }
eq(core.migrate_tx_epoch(stm), 2, "migrasi epoch: 2 transaksi digeser -7 jam")
local pm = core.api_purchases(stm, "2026-10-21", "2026-10-23")
eq(pm.count, 2, "migrasi epoch: purchases tetap 2 sesudah migrasi")
eq(pm.total, 28000, "migrasi epoch: override harga ikut kunci baru (total Rp28.000)")
local c9ts = nil
for _, it in ipairs(pm.list) do if it.key == "c:C9" then c9ts = it.timestamp end end
eq(c9ts, noon(2026, 10, 22), "migrasi epoch: kunci c: tetap, timestamp ikut digeser")
eq(core.migrate_tx_epoch(stm), 0, "migrasi epoch: panggilan kedua = 0 (sekali jalan)")
eq(stm.price_overrides["c:GHOST"], 1111,
	"migrasi epoch: override tanpa transaksi tersimpan tetap utuh")
eq(core.api_merge_tx(stm, {
	{ timestamp = noon(2026, 10, 22), title = "Dasar", price = 30000, status = "SUCCESS", trx_code = "" },
	{ timestamp = noon(2026, 10, 22), title = "Blok", price = 3000, status = "SUCCESS", trx_code = "C9" },
}), 0, "migrasi epoch: ambil ulang versi UTC = 0 baru (tidak ganda)")

-- ===== Identitas transaksi tanpa judul (0.4.51) =====
-- XL mengganti judul riwayat menjadi 'Package Purchase' secara
-- retroaktif; kunci lama berjudul membuat tiap pembelian
-- tersimpan dua kali. Kunci baru = timestamp|harga; migrasi
-- meruntuhkan duplikat tersimpan dan memulihkan judul generik
-- dari pola harga.
eq(core.tx_key({ timestamp = 100, title = "Bonus Kuota Instagram 10GB", price = 3000 }),
	core.tx_key({ timestamp = 100, title = "Package Purchase", price = 3000 }),
	"identitas: kunci sama walau judul beda")
local sti = { txs = {}, price_overrides = {} }
local t0, t1, t2, t3 = noon(2026, 11, 21), noon(2026, 12, 5),
	noon(2026, 12, 6), noon(2026, 12, 7)
sti.txs["t:" .. t1 .. "|Bonus Kuota Instagram 10GB|3000"] =
	{ timestamp = t1, title = "Bonus Kuota Instagram 10GB", price = 3000, status = "SUCCESS" }
sti.txs["t:" .. t1 .. "|Package Purchase|3000"] =
	{ timestamp = t1, title = "Package Purchase", price = 3000, status = "SUCCESS" }
sti.txs["t:" .. t2 .. "|Bonus Kuota Instagram 10GB|3000"] =
	{ timestamp = t2, title = "Bonus Kuota Instagram 10GB", price = 3000, status = "SUCCESS" }
sti.txs["t:" .. t2 .. "|Package Purchase|3000"] =
	{ timestamp = t2, title = "Package Purchase", price = 3000, status = "SUCCESS" }
-- Pembelian sesudah ganti judul: hanya salinan generik.
sti.txs["t:" .. t3 .. "|Package Purchase|3000"] =
	{ timestamp = t3, title = "Package Purchase", price = 3000, status = "SUCCESS" }
sti.txs["t:" .. t0 .. "|Xtra Combo Plus|35000"] =
	{ timestamp = t0, title = "Xtra Combo Plus", price = 35000, status = "SUCCESS" }
sti.price_overrides["t:" .. t0 .. "|Xtra Combo Plus|35000"] = 30000
eq(core.migrate_tx_identity(sti), 2, "identitas: 2 duplikat diruntuhkan")
local pi = core.api_purchases(sti, "2026-11-21", "2026-12-19")
eq(pi.count, 4, "identitas: purchases kembali 4 (3 IG + 1 dasar)")
eq(pi.total, 39000, "identitas: total riil Rp39.000 (override dasar utuh)")
local judul_ok = true
for _, it in ipairs(pi.list) do
	if it.price == 3000 and it.title ~= "Bonus Kuota Instagram 10GB" then
		judul_ok = false
	end
end
ok(judul_ok, "identitas: judul generik pulih dari pola harga")
eq(core.migrate_tx_identity(sti), 0, "identitas: panggilan kedua = 0 (sekali jalan)")
eq(core.api_merge_tx(sti, {
	{ timestamp = t1, title = "Package Purchase", price = 3000, status = "SUCCESS" },
	{ timestamp = t2, title = "Package Purchase", price = 3000, status = "SUCCESS" },
}), 0, "identitas: ambil ulang judul generik = 0 baru")
eq(core.api_merge_tx(sti, {
	{ timestamp = noon(2026, 12, 8), title = "Package Purchase", price = 3000, status = "SUCCESS" },
}), 1, "identitas: pembelian generik baru masuk 1")
local pi2 = core.api_purchases(sti, "2026-11-21", "2026-12-19")
eq(pi2.count, 5, "identitas: purchases jadi 5")
eq(pi2.list[#pi2.list].title, "Bonus Kuota Instagram 10GB",
	"identitas: judul pembelian baru dipulihkan")
-- Periode baru: hanya pola judul yang terbawa, transaksi kosong.
local stn = { txs = {}, title_patterns = sti.title_patterns }
eq(core.api_merge_tx(stn, {
	{ timestamp = noon(2026, 12, 20), title = "Package Purchase", price = 3000, status = "SUCCESS" },
}), 1, "identitas: periode baru pembelian generik masuk")
local pn = core.api_purchases(stn, "2026-12-19", "2027-01-16")
eq(pn.list[1].title, "Bonus Kuota Instagram 10GB",
	"identitas: pola judul terbawa lintas periode")

-- Buku cicilan periode: pembayaran mengurangi sisa tagihan.
st.cicilan = { { date = "2026-10-22", amount = 50000 } }
local ct = core.cicilan_totals(st, 69000)
eq(ct.paid, 50000, "cicilan: terbayar Rp50.000")
eq(ct.sisa, 19000, "cicilan: sisa Rp19.000 dari tagihan Rp69.000")
eq(ct.count, 1, "cicilan: 1 pembayaran tercatat")
st.cicilan = { { date = "2026-10-22", amount = 50000 }, { date = "2026-10-23", amount = 30000 } }
eq(core.cicilan_totals(st, 69000).sisa, -11000, "cicilan: bayar melebihi tagihan -> sisa -11.000 (lebih bayar)")
-- Snapshot membekukan buku cicilan + basis tagihannya.
st.cicilan = { { date = "2026-10-22", amount = 20000 } }
local snapc = core.period_snapshot(st, "2026-10-21", "2026-10-23", 0)
eq(snapc.cicilan_paid, 20000, "snapshot cicilan: terbayar Rp20.000 ikut dibekukan")
eq(snapc.cicilan_base, 28000, "snapshot cicilan: basis = total tercatat Rp28.000")
eq(snapc.cicilan_sisa, 8000, "snapshot cicilan: sisa Rp8.000")
eq(snapc.paid, 28000, "snapshot cicilan: paid tetap total harga Rp28.000")
st.cicilan = nil

-- ===== Snapshot periode (biaya tercatat + daftar permanen) =====
local st3 = core.api_seed({ benefit("Dasar", 500, 500) }, 0)
core.api_update(st3, { benefit("Dasar", 500, 491) })
st3.cum = { ["2026-10-22"] = 5 * GB, ["2026-10-23"] = 9 * GB }
core.api_merge_tx(st3, {
	{ timestamp = os.time({ year = 2026, month = 10, day = 22, hour = 9 }), title = "Dasar", price = 30000, status = "SUCCESS", trx_code = "S1" },
	{ timestamp = noon(2026, 10, 22), title = "Blok", price = 3000, status = "SUCCESS", trx_code = "S2" },
	{ timestamp = noon(2026, 10, 26), title = "Blok", price = 3000, status = "SUCCESS", trx_code = "S3" },
})
local snap = core.period_snapshot(st3, "2026-10-21", "2026-10-24", core.used_until(st3, "2026-10-24"))
eq(snap.duration_days, 3, "snapshot: durasi 3 hari")
near(snap.used_bytes / GB, 9, 0.001, "snapshot: terpakai s/d akhir jendela 9 GB")
eq(snap.paid, 33000, "snapshot: biaya = pembelian tercatat di jendela")
eq(snap.purchases_count, 2, "snapshot: 2 pembelian (26 Okt di luar jendela)")
eq(#snap.purchases, 2, "snapshot: daftar pembelian ikut tersimpan")
eq(snap.purchases[1].date, "2026-10-22", "snapshot: tanggal pembelian pertama")
eq(snap.purchases[1].price, 30000, "snapshot: harga pembelian pertama")

-- ===== Sisa terpakai + rincian bucket (0.4.1) =====
local stb = core.api_seed({ benefit("IG", 10, 10, 999), benefit("Bonus5G", 100, 100, 888) }, 0)
near(core.usable_remaining(stb) / GB, 110, 0.001, "sisa: belum ada aktivitas -> semua sisa live")
core.api_update(stb, { benefit("IG", 10, 6, 999), benefit("Bonus5G", 100, 100, 888) })
near(core.usable_remaining(stb) / GB, 6, 0.001, "sisa: hanya bucket aktif terpakai (IG 6 GB; 5G 100 GB dikecualikan)")
local bl = core.bucket_list(stb)
eq(#bl, 2, "bucket: 2 entri")
eq(bl[1].name, "IG", "bucket: aktif terurut pertama, nama terurai dari kunci")
eq(bl[1].active, true, "bucket: IG aktif")
eq(bl[2].active, false, "bucket: 5G tidak aktif")
near(bl[2].remaining_bytes / GB, 100, 0.001, "bucket: sisa 5G tetap terlihat di rincian")
-- Bucket aktif yang membeku dikeluarkan dari sisa terpakai.
local stf = core.api_seed({ benefit("A", 10, 10, 1), benefit("B", 10, 10, 2) }, 0)
core.api_update(stf, { benefit("A", 10, 5, 1), benefit("B", 10, 5, 2) })
core.api_update(stf, { benefit("A", 10, 4, 1) })
near(core.usable_remaining(stf) / GB, 4, 0.001, "sisa: bucket beku (B) dikeluarkan, tinggal A 4 GB")

-- ===== Target hitungan pembelian (mesin penanda isi ulang) =====
local stk = { offset = 0, bmap = {}, cum = {}, txs = {} }
stk.bmap["Bonus Kuota Instagram 10GB|999"] = { total = 10 * GB, last_used = 8 * GB, acc = 65 * GB, frozen = false }
stk.bmap["Quota Bonus 5G|888"] = { total = 100 * GB, last_used = 0, acc = 0, frozen = false }
stk.cum["2026-11-27"] = 60 * GB
local purch9 = {}
for i = 1, 9 do purch9[i] = { title = "Bonus Kuota Instagram 10GB" } end
local corr = core.correction_target(stk, purch9)
eq(corr ~= nil, true, "target: terhitung")
near(corr.current_bytes / GB, 65, 0.001, "target: tercatat sekarang 65 GB")
near(corr.target_bytes / GB, 88, 0.001, "target: = 9x10 - sisa 2 = 88 GB")
near(corr.delta_bytes / GB, 23, 0.001, "target: selisih +23 GB")
eq(corr.rows[1].buys, 9, "target: 9 pembelian IG terklaim untuk bucket IG")
local corr3 = core.correction_target(
	{ offset = 0, cum = {}, bmap = { ["Bonus Kuota Instagram 10GB|1"] = { total = 10 * GB, last_used = 10 * GB, acc = 0, frozen = false } } },
	{ { title = "  bonus kuota instagram 10gb " } })
eq(corr3.rows[1].buys, 1, "target: judul ternormalisasi (huruf/spasi) tetap cocok")
eq(core.correction_target(stk, { { title = "Paket Lain Sekali" } }), nil,
	"target: tidak ada pembelian cocok -> nil")

-- ===== Selisih isi ulang belum tercatat (0.4.7) =====
-- Replika kasus live: akumulasi 91 GB dari 10 isi (sisa 9 GB),
-- tapi riwayat baru mencatat 9 pembelian -> selisih tepat 10 GB.
local stg = { offset = 0, bmap = {}, cum = {}, txs = {} }
stg.bmap["Bonus Kuota Instagram 10GB|999"] = { total = 10 * GB, last_used = 1 * GB, acc = 91 * GB, frozen = false }
near(core.unrecorded_gap(stg, purch9) / GB, 10, 0.001, "gap: 10 isi vs 9 tercatat -> 10 GB")
local purch10 = {}
for i = 1, 10 do purch10[i] = { title = "Bonus Kuota Instagram 10GB" } end
eq(core.unrecorded_gap(stg, purch10), 0, "gap: 10 isi vs 10 tercatat -> 0")
-- Selisih 0,5 GB di bawah ambang 1 GiB -> 0 (derau, bukan isi ulang).
local stg2 = { offset = 0, bmap = {}, cum = {}, txs = {} }
stg2.bmap["Bonus Kuota Instagram 10GB|999"] = { total = 10 * GB, last_used = 1 * GB, acc = 81 * GB + GB / 2, frozen = false }
eq(core.unrecorded_gap(stg2, purch9), 0, "gap: selisih 0,5 GB di bawah ambang -> 0")
eq(core.unrecorded_gap(stg, { { title = "Paket Lain Sekali" } }), 0,
	"gap: tanpa pembelian cocok -> 0")

-- ===== Perkiraan biaya isi ulang belum tercatat (0.4.11) =====
local purch9p, purch8p = {}, {}
for i = 1, 9 do purch9p[i] = { title = "Bonus Kuota Instagram 10GB", price = 3000 } end
for i = 1, 8 do purch8p[i] = { title = "Bonus Kuota Instagram 10GB", price = 3000 } end
local est1 = core.unrecorded_estimate(stg, purch9p)
eq(est1 and est1.cost, 3000, "perkiraan: selisih 10 GB = 1 bucket IG x Rp3.000")
eq(est1 and est1.buckets, 1, "perkiraan: 1 bucket tertunda")
eq(est1 and est1.unit, 3000, "perkiraan: harga satuan Rp3.000")
local est2 = core.unrecorded_estimate(stg, purch8p)
eq(est2 and est2.cost, 6000, "perkiraan: selisih 20 GB (8 tercatat) = 2 bucket x Rp3.000")
eq(est2 and est2.buckets, 2, "perkiraan: 2 bucket tertunda")
eq(core.unrecorded_estimate(stg, purch10), nil,
	"perkiraan: tanpa selisih -> nil")
eq(core.unrecorded_estimate(stg, purch9), nil,
	"perkiraan: riwayat tanpa harga -> nil (tidak bisa dinilai)")

print(string.format("HASIL: %d lulus, %d gagal", pass, fail))
TEST_FAIL = fail
