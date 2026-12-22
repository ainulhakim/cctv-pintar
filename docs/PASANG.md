# Memasang CCTV Pintar dari GitHub ke Server

Panduan langkah demi langkah untuk admin server pemula–menengah yang ingin memasang
[CCTV Pintar](https://github.com/ainulhakim/cctv-pintar) di server Linux milik sendiri.
Semua perintah bisa di-copy-paste; hanya placeholder `<...>` yang wajib Anda ganti.

> **Jalur cepat — wizard deploy:** tidak mau mengikuti langkah manual satu-satu?
> `sudo bash scripts/wizard_deploy.sh` akan **bertanya hal-hal penting** (lokasi instalasi,
> password admin, kredensial kamera, dll.) lalu memasang semuanya otomatis — lihat
> [Bagian 0](#0-jalur-cepat-wizard-deploy). Mau deploy hanya via wizard tanpa membaca
> panduan? **Hubungi admin.**

**Isi:** 0 Jalur cepat (wizard) · 1 Pendahuluan · 2 Prasyarat · 3 Dependensi · 4 Ambil kode
· 5 Konfigurasi `.env` · 6 Konfigurasi MediaMTX · 7 Service aplikasi · 8 Inisialisasi data
· 9 Verifikasi · 10 Publikasi & perekaman opsional

---

## 0. Jalur cepat: wizard deploy

Wizard menjalankan seluruh alur panduan ini secara otomatis: dependensi sistem, binary
MediaMTX, clone repo, virtualenv, `.env`, konfigurasi kamera, service systemd, seed admin,
pendaftaran kamera, sampai verifikasi kesehatan.

```bash
sudo bash scripts/wizard_deploy.sh              # jawab pertanyaannya, sisanya otomatis
DRY_RUN=1 sudo bash scripts/wizard_deploy.sh    # uji coba: tampilkan rencana + preview
                                                # .env & mediamtx.yml tanpa mengubah apa pun
```

Yang ditanyakan wizard:

- **Direktori instalasi, user sistem, bind address** (default: `/opt/cctv-pintar`, user saat ini, `127.0.0.1`).
- **Username & password admin** — password diketik tersembunyi; kosongkan untuk digenerate acak.
- **APP_ENV, zona waktu, HTTPS?** — menentukan `COOKIE_SECURE` otomatis.
- **Jumlah & data kamera** — slug (= nama path MediaMTX = stream key), nama tampil, lokasi,
  host/port, **user & password RTSP** (password otomatis di-URL-encode), path stream, dan
  pilihan transcode on-demand H.265→H.264 atau tarik langsung.
- Opsi jalankan **pytest + smoke** setelah pasang.

Hasil jawaban langsung ditulis ke `.env` (perm 600) dan `/etc/mediamtx/mediamtx.yml`
(perm 640, owner `root:mediamtx`), kamera didaftarkan ke panel admin dengan policy
publik 24 jam (sama seperti lewat `/admin/cameras`). Script idempotent: `.env` lama dan
`mediamtx.yml` lama dibackup otomatis saat dijalankan ulang.

Butuh bantuan deploy, atau hanya ingin jalur wizard tanpa menyentuh terminal? **Hubungi admin.**

---

## 1. Pendahuluan

CCTV Pintar adalah aplikasi web untuk memantau kamera IP RTSP dari browser, dengan
**autentikasi sendiri** dan **kontrol akses berbasis jadwal per kamera**. Tidak ada
layanan pihak ketiga: semuanya berjalan di satu server.

Fitur utama:

- **Login sendiri** — tabel `users` di dalam aplikasi, hash password **bcrypt**
  (dipakai langsung tanpa `passlib`), sesi berupa session cookie.
- **Jadwal akses per kamera** — mode publik atau terjadwal; jendela waktu mendukung
  **lintas tengah malam** (mis. `22:00–05:00`).
- **Override admin sementara** — admin membuka kamera yang sedang tertutup untuk
  sementara waktu dengan password sendiri; tercatat di log dan dibatasi rate limit.
- **Panel admin** — CRUD kamera, atur jadwal, kelola pengguna, lihat log akses,
  status MediaMTX, dan pemakaian disk.
- **Snapshot JPEG** — satu frame dari kamera, ikut aturan guard yang sama dengan stream.

Arsitektur (satu server):

```
Kamera IP (RTSP sub-stream, mis. HEVC/H.265)
      │ RTSP
      ▼
MediaMTX  (RTSP 127.0.0.1:8554 · HLS 127.0.0.1:8888 · API 127.0.0.1:9997)
      │  transcode on-demand H.265 -> H.264 (ffmpeg, runOnDemand)
      ▼
Aplikasi FastAPI (uvicorn, 127.0.0.1:8090)  ← auth + cek jadwal + proxy HLS
      ▼
Browser  ——— atau ——— cloudflared tunnel (opsional, akses dari internet)
```

**Prinsip keamanan yang dipegang aplikasi ini** (jangan diubah saat memasang):

1. Kredensial kamera **hanya** ada di konfigurasi MediaMTX di server. Aplikasi dan
   browser **tidak pernah** menerimanya.
2. Semua port MediaMTX hanya listen di `127.0.0.1` — tidak bisa dijangkau dari internet.
3. HLS hanya keluar lewat endpoint aplikasi ber-autentikasi yang memvalidasi
   **sesi + jadwal akses**.
4. Transcode dilakukan **on-demand**: ffmpeg baru jalan saat ada penonton dan berhenti
   sendiri setelah penonton terakhir pergi — tanpa ini CPU server bekerja terus-menerus.
   Inilah juga yang membuat H.265/HEVC dari kamera (yang tidak bisa diputar browser)
   tersaji sebagai H.264.

---

## 2. Prasyarat

| Kebutuhan | Keterangan |
|---|---|
| OS | Debian 11/12 atau Ubuntu 22.04+ (x86_64 atau arm64) |
| Python | 3.9 atau lebih baru + modul `venv` |
| ffmpeg | **wajib** — dipakai untuk transcode stream |
| MediaMTX | binary resmi dari GitHub releases |
| Kamera | kamera IP dengan RTSP, idealnya punya **sub-stream** resolusi rendah |
| Akses | `sudo` di server + akses menu kamera untuk membuat user RTSP |
| Opsional | domain + Cloudflare tunnel (akses dari internet) |

Tidak dibutuhkan: PostgreSQL, Redis, Node.js, atau Docker — database default SQLite.

Tips kamera: buat **user RTSP khusus read-only** di kamera (jangan akun admin kamera)
dan aktifkan sub-stream (biasanya 704x576 atau 640x480). Transcode dari sub-stream jauh
lebih ringan daripada dari main-stream 4 MP.

---

## 3. Instalasi dependensi

```bash
sudo apt update
sudo apt install -y git curl ca-certificates ffmpeg python3 python3-venv python3-pip
ffmpeg -version | head -n 1        # pastikan ffmpeg benar-benar ada
```

### 3.1 Unduh binary MediaMTX (rilis resmi)

Ambil versi terbaru dari `https://github.com/bluenviron/mediamtx/releases`:

```bash
cd /tmp
VERSION="<versi-terbaru>"          # contoh format: 1.9.3 (tanpa huruf v)
ARCH="amd64"                       # ganti "arm64" bila server Anda ARM

curl -fLO "https://github.com/bluenviron/mediamtx/releases/download/v${VERSION}/mediamtx_v${VERSION}_linux_${ARCH}.tar.gz"
tar -xzf "mediamtx_v${VERSION}_linux_${ARCH}.tar.gz"
sudo install -m 0755 mediamtx /usr/local/bin/mediamtx
mediamtx --version

sudo mkdir -p /etc/mediamtx
sudo cp mediamtx.yml /etc/mediamtx/mediamtx.yml   # contoh dari arsip tadi
```

### 3.2 Unit systemd MediaMTX (generik)

Repo **tidak** menyertakan unit MediaMTX (yang ada hanya `deploy/mediamtx.yml.example`);
unit berikut adalah contoh generik — sesuaikan nama user dan path.

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin mediamtx 2>/dev/null || true
sudo tee /etc/systemd/system/mediamtx.service >/dev/null <<'EOF'
[Unit]
Description=MediaMTX - media server RTSP/HLS
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=mediamtx
Group=mediamtx
ExecStart=/usr/local/bin/mediamtx /etc/mediamtx/mediamtx.yml
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
```

Unit ini **belum** diaktifkan sekarang — konfigurasinya diisi dulu di bagian 6.

---

## 4. Ambil kode

Kita pakai `/opt/cctv-pintar`. Bila memilih path lain, ganti **konsisten** di unit
systemd dan di `.env`.

```bash
sudo mkdir -p /opt
cd /opt
sudo git clone https://github.com/ainulhakim/cctv-pintar.git
sudo chown -R "$USER":"$USER" /opt/cctv-pintar
cd /opt/cctv-pintar
git checkout main

python3 -m venv .venv
. .venv/bin/activate
pip install -U pip
pip install -r requirements.txt
mkdir -p data
```

---

## 5. Konfigurasi aplikasi (`.env`)

```bash
cd /opt/cctv-pintar
cp .env.example .env
chmod 600 .env
python3 -c "import secrets; print(secrets.token_urlsafe(48))"   # untuk SECRET_KEY
```

Repo juga punya `scripts/provision_rumah.sh` yang membuat `.env` berpermission `600`
(sekali saja) — boleh dipakai sebagai alternatif.

**Arti setiap variabel:**

- **`APP_ENV`** — `development` atau `production`. Saat `production`, dokumentasi
  `/api/docs` **dimatikan**. Untuk server yang dijangkau publik, pakai `production`.
- **`SECRET_KEY`** — kunci penandatanganan session cookie; wajib acak panjang
  (48+ karakter dari `secrets.token_urlsafe`). Jangan pernah di-commit.
- **`ADMIN_USER`** / **`ADMIN_PASSWORD`** — kredensial admin yang dibuat skrip seed
  (bagian 8). Ganti password default sebelum server dibuka ke jaringan.
- **`DATABASE_URL`** — lokasi database SQLite, mis.
  `sqlite:////opt/cctv-pintar/data/cctv.db` (perhatikan **empat** garis miring untuk
  path absolut). Folder `data/` harus bisa ditulis user service.
- **`MEDIAMTX_HLS_BASE`** — base URL HLS MediaMTX, default `http://127.0.0.1:8888`;
  aplikasi mem-proxy dari sini, jadi **harus** localhost.
- **`MEDIAMTX_API`** — base URL API MediaMTX, default `http://127.0.0.1:9997`, untuk
  membaca status path/kamera.
- **`MEDIAMTX_RTSP_BASE`** — base URL RTSP lokal, default `rtsp://127.0.0.1:8554`,
  dipakai snapshot: frame diambil lewat MediaMTX, **bukan** langsung ke kamera,
  sehingga kredensial kamera tidak pernah masuk aplikasi.
- **`SNAPSHOT_CACHE_SECONDS`** — lama cache snapshot (default 5 detik) agar kamera
  tidak dibanjiri permintaan.
- **`TZ_NAME`** — zona waktu untuk evaluasi jadwal dan log, mis. `Asia/Jakarta`.
- **`SESSION_MAX_AGE`** — umur session cookie (detik). `43200` = 12 jam.
- **`OVERRIDE_TTL`** — lama berlaku override admin (detik). `1800` = 30 menit.
- **`COOKIE_SECURE`** — set **`1`** bila diakses lewat HTTPS (mis. di balik Cloudflare).
  Biarkan `0` untuk HTTP lokal: cookie `Secure` tidak dikirim lewat HTTP sehingga
  Anda akan mengalami login berulang.

File `.env.example` sudah memuat semua kunci di atas dengan nilai contoh. Cukup isi
`SECRET_KEY`, `ADMIN_PASSWORD`, dan `DATABASE_URL` — sisanya boleh dibiarkan default.

---

## 6. Konfigurasi MediaMTX

```bash
cd /opt/cctv-pintar
cp deploy/mediamtx.yml.example deploy/mediamtx.yml
sudo cp deploy/mediamtx.yml /etc/mediamtx/mediamtx.yml
sudo chown root:mediamtx /etc/mediamtx/mediamtx.yml
sudo chmod 640 /etc/mediamtx/mediamtx.yml     # berisi password kamera
```

File itu berisi kredensial asli — pastikan **tidak** ikut di-commit (cek `.gitignore`)
dan permission-nya ketat.

### 6.1 Konsep inti: nama path = stream key

Di `paths:` setiap kunci adalah **stream key**. Aplikasi meminta HLS ke
`/{nama-path}/index.m3u8` di MediaMTX, dan nama yang sama dipakai sebagai identitas
kamera saat Anda mendaftarkannya di panel admin. Jadi: `nama path` = `stream key` =
`slug` kamera. Buat singkat, huruf kecil, tanpa spasi (mis. `utara`, `selatan`, `gudang`).

### 6.2 Contoh konfigurasi satu kamera

```yaml
logLevel: info
logDestinations: [stdout]
api: yes
apiAddress: 127.0.0.1:9997
rtsp: yes
rtspAddress: 127.0.0.1:8554
hls: yes
hlsAddress: 127.0.0.1:8888
hlsVariant: lowLatency
hlsSegmentCount: 7
hlsSegmentDuration: 1s
hlsAlwaysRemux: no
rtmp: no
webrtc: no
srt: no
playback: no
moq: no

paths:
  utara:
    runOnDemand: >
      ffmpeg -hide_banner -loglevel warning -rtsp_transport tcp
      -i "rtsp://KAMERA_USER:KAMERA_PASS_ENCODED@192.168.1.10:554/1/2"
      -c:v libx264 -preset veryfast -tune zerolatency -profile:v main
      -b:v 600k -maxrate 700k -bufsize 1200k -g 40 -an
      -f rtsp rtsp://127.0.0.1:8554/utara
    runOnDemandRestart: yes
    runOnDemandStartTimeout: 25s
    runOnDemandCloseAfter: 15s
    rtspTransport: tcp
```

Penjelasan baris penting:

- **`rtspAddress` / `hlsAddress` / `apiAddress` = `127.0.0.1`** — jangan diganti; ini
  yang membuat MediaMTX tidak bisa diakses langsung dari luar server.
- **`hlsAlwaysRemux: no`** — jangan remux terus-menerus; biarkan on-demand.
- **`runOnDemand`** — perintah yang jalan **hanya saat ada penonton**: ffmpeg menarik
  stream kamera lalu mendorong hasil H.264 ke `rtsp://127.0.0.1:8554/utara` (nama
  tujuan harus sama dengan nama path).
- **`-rtsp_transport tcp`** — lebih stabil daripada UDP untuk kamera di LAN.
- **`-an`** — buang audio kamera (hemat CPU dan bandwidth).
- **`-b:v 600k -maxrate 700k -bufsize 1200k`** — target bitrate; sesuaikan jaringan.
- **`-g 40`** — interval keyframe; kecilkan bila ingin latensi lebih rendah.
- **`runOnDemandCloseAfter: 15s`** — ffmpeg berhenti 15 detik setelah penonton terakhir.
- **`runOnDemandRestart: yes`** — nyalakan ulang ffmpeg bila koneksi kamera putus.
- **`runOnDemandStartTimeout: 25s`** — beri waktu handshake kamera.

Path di URL kamera (`/1/2`) berbeda tiap merek: umumnya `/1/1` main-stream dan `/1/2`
sub-stream, sebagian merek memakai form lain (mis. URI ONVIF yang membawa `user=`,
`password=`, `channel=`, `stream=`). Cek manual kamera atau dokumentasi mereknya.

### 6.3 URL-encode password kamera

Karakter khusus merusak parsing URL RTSP dan gejalanya menyesatkan (ffmpeg gagal
`DESCRIBE`, atau kamera membalas 401):

```bash
python3 -c "import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=''))" 'P@ss/w0rd#1'
# contoh hasil: P%40ss%2Fw0rd%231
```

Karakter yang **wajib** di-encode: `@ : / ? # % &` dan spasi. Tempel hasilnya ke
`KAMERA_PASS_ENCODED`. Password yang hanya huruf/angka biasanya aman tanpa encode.

### 6.4 Nyalakan MediaMTX

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now mediamtx
sudo systemctl status mediamtx --no-pager
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9997/v3/paths/list
```

Kode `200` berarti API MediaMTX hidup (dan hanya bisa dijangkau dari localhost).
Bila gagal: `journalctl -u mediamtx -n 50 --no-pager`.

---

## 7. Pasang service aplikasi

```bash
cd /opt/cctv-pintar
sudo cp deploy/cctv-pintar.service /etc/systemd/system/cctv-pintar.service
sudo -e /etc/systemd/system/cctv-pintar.service
```

Yang **wajib** diubah dari file contoh: `User`, `Group`, `WorkingDirectory`,
`EnvironmentFile`, path `ExecStart`, dan `--host`.

```ini
[Unit]
Description=CCTV Pintar - aplikasi web pemantauan CCTV (FastAPI/uvicorn)
Documentation=file:///opt/cctv-pintar/README.md
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=<USER-SISTEM>
Group=<USER-SISTEM>
WorkingDirectory=/opt/cctv-pintar
EnvironmentFile=/opt/cctv-pintar/.env
Environment=PYTHONUNBUFFERED=1
ExecStart=/opt/cctv-pintar/.venv/bin/python -m uvicorn app.main:app --host <IP-SERVER> --port 8090 --workers 1 --no-server-header
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
```

**Memilih `<IP-SERVER>`:**

| Nilai | Efek |
|---|---|
| `127.0.0.1` | Hanya dari server itu sendiri; paling aman, wajib bila cloudflared di host yang sama |
| IP LAN (mis. `192.168.1.50`) | Bisa diakses semua perangkat di LAN; jangan bila server punya IP publik |
| IP Tailscale/VPN | Bisa diakses dari perangkat di tailnet saja — pola yang dipakai repo ini |

Aktifkan dan cek:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now cctv-pintar
sudo systemctl status cctv-pintar --no-pager
journalctl -u cctv-pintar -n 40 --no-pager
```

---

## 8. Inisialisasi data

Setelah service hidup, buat user admin dan dua kamera contoh:

```bash
cd /opt/cctv-pintar
.venv/bin/python scripts/seed.py --with-cameras
```

Skrip ini membuat **admin** (sesuai `ADMIN_USER`/`ADMIN_PASSWORD`) dan **dua kamera
contoh** — cukup untuk mencoba tampilan, ganti/hapus setelah kamera asli ditambahkan.

Lupa atau ingin reset password admin:

```bash
cd /opt/cctv-pintar
.venv/bin/python scripts/set_password.py --help
.venv/bin/python scripts/set_password.py
```

> Mengubah `ADMIN_PASSWORD` di `.env` **tidak** mengubah user yang sudah ada di
> database. Reset harus lewat `scripts/set_password.py`.

Langkah pertama setelah login:

1. Ganti password admin.
2. Hapus atau ubah dua kamera contoh.
3. Tambah kamera asli di `/admin/cameras` — stream key harus **persis sama** dengan
   nama path di `mediamtx.yml` (mis. `utara`).
4. Atur jadwal di `/admin/policies` (publik 24 jam, atau terjadwal per hari).

---

## 9. Verifikasi

### 9.1 Uji otomatis

```bash
cd /opt/cctv-pintar
.venv/bin/python -m pytest -q          # harapan: 75 test lulus
.venv/bin/python scripts/smoke.py      # harapan: 12 pemeriksaan lolos
```

`smoke.py` menguji end-to-end lewat HTTP (login, guard jadwal, proxy HLS, snapshot).
Kalau dua perintah ini hijau, bagian tersulit sudah lewat.

### 9.2 Cek HTTP manual

```bash
curl -s http://127.0.0.1:8090/healthz; echo
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8090/login   # 200
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8090/        # 303/401 tanpa sesi
```

### 9.3 Uji dari browser

1. Buka `http://<IP-SERVER>:8090/login`, login sebagai admin.
2. Halaman `/` menampilkan grid kamera; klik kamera → stream HLS berjalan (beberapa
   detik pertama agak lambat karena ffmpeg baru dinyalakan).
3. Di luar jadwal, halaman menampilkan **"Tertutup + jadwal buka berikutnya"** dan
   endpoint stream membalas **403** (tercatat di `access_logs`).
4. Tanpa login endpoint stream membalas **401**; kamera yang mati membalas **404**.
5. Snapshot: `curl -s -o /tmp/snap.jpg -b <cookie> http://127.0.0.1:8090/api/snapshot/utara`
6. Buka `/admin/logs` — log akses ditolak, status MediaMTX, dan pemakaian disk.
7. Uji override admin di kamera tertutup: terbuka sementara sesuai `OVERRIDE_TTL`.

### 9.4 Kalau ada masalah

| Gejala | Penyebab umum | Perbaikan |
|---|---|---|
| `ffmpeg: not found` di log mediamtx | ffmpeg belum terpasang / tak ada di PATH user | `sudo apt install ffmpeg`, restart mediamtx |
| Kamera selalu offline | password tidak di-encode, IP/path RTSP salah | uji: `ffprobe -rtsp_transport tcp "rtsp://user:pass@ip:554/1/2"` |
| Login sukses lalu balik ke halaman login | `COOKIE_SECURE=1` padahal diakses via HTTP | set `0`, restart service |
| HLS muter-muter tanpa gambar | CPU kurang (resolusi/bitrate terlalu tinggi) | pakai sub-stream, turunkan `-b:v`, cek `top` |
| Snapshot kosong | `MEDIAMTX_RTSP_BASE` salah | harus `rtsp://127.0.0.1:8554` |
| Aplikasi gagal start | `.env` tak terbaca / `data/` tak bisa ditulis | `journalctl -u cctv-pintar`, cek permission |

---

## 10. Publikasi opsional + perekaman opsional

### 10.1 Akses dari internet lewat Cloudflare tunnel

Repo menyertakan contoh konfigurasi tunnel di `deploy/cloudflared-cctv.yml.example`.
Alur umumnya:

```bash
cloudflared --version                 # pasang cloudflared sesuai dokumentasi Cloudflare
cloudflared tunnel login
cloudflared tunnel create cctv-pintar
cloudflared tunnel route dns cctv-pintar cctv.<domain-anda>.com
```

Buat config tunnel (acu `deploy/cloudflared-cctv.yml.example`) yang mengarahkan
hostname ke `http://127.0.0.1:8090`, lalu pasang sebagai service:

```bash
sudo cloudflared --config /etc/cloudflared/config.yml service install
sudo systemctl enable --now cloudflared
```

Setelah HTTPS aktif, ubah `.env` menjadi `APP_ENV=production` dan `COOKIE_SECURE=1`,
lalu `sudo systemctl restart cctv-pintar`.

Aturan yang **jangan** dilanggar: jangan buka port `8090` langsung ke internet, dan
jangan ubah `rtspAddress`/`hlsAddress`/`apiAddress` MediaMTX menjadi `0.0.0.0` — itu
membuka kredensial dan stream ke publik.

### 10.2 Perekaman opsional

Repo menyediakan tiga komponen perekaman:

- `scripts/recorder.sh` — skrip perekam yang menarik stream lewat MediaMTX.
- `deploy/cctv-record@.service` — unit templat systemd, satu instance per kamera
  (nama instance mengikuti stream key kamera).
- `cctv-recycle.timer` — timer pembersih/daur ulang rekaman lama.

Contoh mengaktifkan untuk kamera `utara`:

```bash
sudo cp /opt/cctv-pintar/deploy/cctv-record@.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now cctv-record@utara.service    # sesuaikan nama instance
systemctl list-timers | grep -i recycle
df -h /opt/cctv-pintar
```

Periksa parameter (lokasi simpan, durasi segmen, retensi) di dalam `scripts/recorder.sh`
sebelum diaktifkan, dan **pastikan kapasitas disk cukup** — rekaman adalah komponen
yang paling cepat menghabiskan disk. Aktifkan hanya setelah verifikasi bagian 9 selesai.

---

**Ringkasan:** MediaMTX dan aplikasi aktif (MediaMTX hanya di `127.0.0.1`, aplikasi di
`<IP-SERVER>:8090`), `pytest` 75 lulus, `smoke` 12/12, `/healthz` 200, kamera asli
terdaftar dengan stream key = nama path MediaMTX, akses di luar jadwal ditolak 403.

Aplikasi kini berjalan penuh di server Anda sendiri, tanpa layanan pihak ketiga, dan
kredensial kamera tidak pernah meninggalkan server.
