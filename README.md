# CCTV Pintar

Aplikasi web pemantauan CCTV (prototype) dengan **autentikasi sendiri** dan **kontrol akses berbasis jadwal** per kamera.

## Arsitektur (1 server)

Semua berjalan di server **`rumah`** (`<IP-TAILNET>`) karena hanya mesin ini yang bisa menjangkau kamera di LAN `<LAN-RUMAH>`.

```
Kamera Tiandy (<IP-KAMERA-1> / .223)
      │ RTSP sub-stream 704x576 HEVC
      ▼
MediaMTX (127.0.0.1:8554 RTSP, 127.0.0.1:8888 HLS, 127.0.0.1:9997 API)
      │  transcode on-demand H.265 -> H.264 (ffmpeg runOnDemand)
      ▼
Aplikasi FastAPI cctv-pintar (127.0.0.1:8090)   ← auth + cek jadwal + proxy HLS
      ▼
cloudflared tunnel cctv-pintar → https://cctv.ainulhakim.com
```

## Prinsip keamanan

- Kredensial kamera **hanya** ada di konfigurasi MediaMTX di server. Aplikasi & browser **tidak pernah** menerimanya.
- MediaMTX (RTSP/HLS/API) hanya listen di `127.0.0.1` → tidak bisa diakses dari internet.
- HLS hanya keluar lewat endpoint aplikasi ber-autentikasi yang memvalidasi sesi **dan** jadwal akses.
- Aplikasi punya tabel `users` sendiri (bcrypt) + session cookie.

## Status pekerjaan

- [x] **Fase 0** — Recon kamera, identifikasi kredensial, cek sub-stream
- [x] **Fase 1** — Blokir sleep/suspend di server rumah, WiFi powersave off, linger
- [x] **Fase 2** — MediaMTX + transcode on-demand + systemd service
- [x] **Fase 3** — Aplikasi FastAPI: skeleton, model, auth, login (bcrypt langsung tanpa passlib)
- [x] **Fase 4** — Logika jadwal (`app/schedule.py`) + unit test, termasuk window lintas tengah malam
- [x] **Fase 5** — Halaman pantauan (hls.js) + proxy HLS ber-guard + snapshot JPEG
- [x] **Fase 6** — Panel admin: CRUD kamera, jadwal akses, pengguna, log & status
- [x] **Fase 7** — Deploy (systemd + tunnel Cloudflare + hardening + rate limit) & `docs/OPERASIONAL.md`

## Akses aplikasi (sudah jalan)

- Tailnet: `http://<IP-TAILNET>:8090` (kini **200 OK**)
- Publik: `https://cctv.ainulhakim.com` (tunnel `cctv-pintar`, **200 OK**)
- Login awal: user `admin`, password ada di `/home/ainul/cctv-pintar/.env`
- `/api/docs` **mati** saat `APP_ENV=production`
- Halaman pantauan langsung: grid kamera, hls.js, overlay "Tertutup + jadwal buka berikutnya",
  status auto-refresh 30 detik

## Endpoint

- `GET /healthz` — status aplikasi (tanpa auth)
- `GET /login`, `POST /login`, `POST|GET /logout` — autentikasi
- `GET /` — halaman pantauan (wajib login)
- `GET /api/cameras/status` — JSON status kamera + jadwal (wajib login)
- `GET /stream/{slug}/{path}` — proxy HLS ber-guard: 401 tanpa sesi, 404 kamera mati,
  **403 di luar jadwal** (tercatat di `access_logs`)
- `GET /api/snapshot/{slug}` — JPEG 1 frame dari MediaMTX (cache 5 detik), guard sama
- `POST /api/cameras/{slug}/override` — **admin** membuka kamera tertutup sementara dengan
  password sendiri (per kamera, `OVERRIDE_TTL` detik, tercatat di log, rate limit 5/5 menit)
- `GET /admin/` — ringkasan admin (kamera, akses ditolak 24 jam, status MediaMTX, disk)
- `GET|POST /admin/cameras` — CRUD kamera (kamera baru otomatis policy publik 24 jam)
- `GET|POST /admin/policies[/{id}]` — atur mode publik/terjadwal per kamera
- `GET|POST /admin/users[/{id}/...]` — tambah user, reset password, role, aktif/nonaktif, hapus
- `GET /admin/logs` — log akses (filter aksi/kamera) + status MediaMTX + disk

Panduan operasional lengkap: [`docs/OPERASIONAL.md`](docs/OPERASIONAL.md)

Memasang di server sendiri: [`docs/PASANG.md`](docs/PASANG.md) — atau langsung wizard
otomatis interaktif: `sudo bash scripts/wizard_deploy.sh` (uji coba tanpa perubahan: `DRY_RUN=1`).

## Catatan MediaMTX (penting untuk proxy)

- Playlist pertama dibalas **302 ke `<url>?cookieCheck=1`**. Kalau proxy meneruskan cookie
  `cookieCheck`, MediaMTX menandai playlist **tanpa `?session=`** dan variannya gagal
  (`session not found`). Karena itu `app/routers/stream.py` mengikuti redirect **manual**
  dan **tidak pernah** mengirim cookie ke MediaMTX.
- URI di manifest bersifat relatif dan sudah membawa `?session=` → otomatis tetap lewat proxy.
- Snapshot memakai RTSP lokal MediaMTX (`rtsp://127.0.0.1:8554/<stream_key>`), bukan kredensial kamera.

Detail rencana: [`docs/plans/2026-10-17-cctv-portal.md`](docs/plans/2026-10-17-cctv-portal.md)

## Infrastruktur

| Item | Nilai |
|---|---|
| Server | `ainul@<IP-TAILNET>` · Debian 11 · x86_64 · LAN `<IP-SERVER-LAN>` |
| Cloudflare tunnel | `cctv-pintar` · `<TUNNEL-ID>` |
| Domain | `cctv.ainulhakim.com` |
| Kamera 1 | `<IP-KAMERA-1>` — Area Utara — Tiandy TC-C34QN |
| Kamera 2 | `<IP-KAMERA-2>` — Area Selatan — Tiandy TC-C34QN |
| Path RTSP | main `/1/1` · sub `/1/2` (keduanya perlu kredensial) |

Kredensial kamera **tidak** disimpan di repo ini — ada di `deploy/mediamtx.yml` di server (lihat `deploy/mediamtx.yml.example` untuk template) dan catatan di server development.

## Service di server

```bash
systemctl status mediamtx          # relay RTSP -> HLS (aktif)
systemctl status cctv-pintar       # aplikasi web, bind <IP-TAILNET>:8090 (aktif)
systemctl status cloudflared-cctv  # konektor tunnel cctv.ainulhakim.com (aktif)
```

Pemasangan/repasang unit di server rumah:

```bash
ssh ainul@<IP-TAILNET>
cd ~/cctv-pintar && SUDO_PASS=xxxxx bash scripts/remote_setup_rumah.sh
```

## Development

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
python scripts/seed.py --with-cameras   # buat admin + 2 kamera contoh
uvicorn app.main:app --reload --port 8090
pytest -q
```

Catatan: bcrypt dipakai **langsung** (tanpa passlib) agar tidak ada warning
"trapped error reading bcrypt version" dari passlib vs bcrypt 4.x.
Password lebih dari 72 byte di-pre-hash (SHA-256+base64) sehingga tidak dipotong.

## Konvensi jadwal

- Hari: **Senin=0 … Minggu=6** (sama dengan `datetime.weekday()`), disimpan sebagai string `"0,1,2"`.
- Jam (`start_time`/`end_time`) adalah waktu lokal sesuai `policy.timezone` (default `Asia/Jakarta`).
- Window mendukung lintas tengah malam: `22:00–05:00` berarti dini hari ikut hari **sebelumnya**.
- `start_time == end_time` = terbuka 24 jam pada hari terpilih.
- `is_open()` / `next_open()` ada di `app/schedule.py` (murni, tanpa I/O) — lihat `tests/test_schedule.py`.

## Verifikasi setelah deploy

```bash
# di server rumah
cd /home/ainul/cctv-pintar
.venv/bin/python -m pytest -q         # 75 test
bash scripts/provision_rumah.sh       # sekali saja: buat .env (perm 600)
.venv/bin/python scripts/seed.py --with-cameras
.venv/bin/python scripts/smoke.py     # uji HTTP end-to-end (12 pemeriksaan)
```

Status verifikasi terakhir: **75 test hijau** + **smoke 12/12 lolos** di server rumah (Python 3.9.2).

## Deploy

```bash
./scripts/deploy.sh                    # rsync ke server rumah (ssh interaktif)
RSSH_PASS=xxxxx ./scripts/deploy.sh    # versi non-interaktif (sshpass)
```

Catatan server rumah: `rsync` dan `python3.9-venv` sudah dipasang, `.venv` proyek sudah terisi dependensi.
