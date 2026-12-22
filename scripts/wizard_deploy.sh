#!/usr/bin/env bash
# wizard_deploy.sh — pemasangan CCTV Pintar otomatis lewat tanya-jawab.
#
# Menjalankan seluruh alur docs/PASANG.md secara interaktif:
#   dependensi -> MediaMTX -> clone repo -> venv -> .env -> mediamtx.yml
#   -> systemd -> seed admin -> daftar kamera -> verifikasi.
#
# Pemakaian:
#   sudo bash scripts/wizard_deploy.sh
#   DRY_RUN=1 bash scripts/wizard_deploy.sh    # hanya tampilkan rencana +
#                                              # preview .env & mediamtx.yml di
#                                              # /tmp/cctv-wizard-preview/
#
# Semua jawaban bisa di-Enter (pakai default). Password admin diketik tersembunyi;
# kosongkan untuk digenerate acak.

set -euo pipefail

DRY_RUN="${DRY_RUN:-0}"
PREVIEW="/tmp/cctv-wizard-preview"
TS="$(date +%Y%m%d-%H%M%S)"

# ---------------------------------------------------------------- tampilan ---
if [[ -t 1 ]]; then
  B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else
  B=""; G=""; Y=""; R=""; N=""
fi
say()  { printf '%s\n' "${B}==>${N} $*"; }
ok()   { printf '%s\n' "${G} ✓${N} $*"; }
warn() { printf '%s\n' "${Y} !${N} $*"; }
die()  { printf '%s\n' "${R} !!${N} $*" >&2; exit 1; }

run() {
  if [[ "$DRY_RUN" == "1" ]]; then printf '  %s[ dry-run ]%s %s\n' "$Y" "$N" "$*"
  else "$@"; fi
}

# tulis_file <tujuan> <perm> <owner> <isi-stdin>
tulis_file() {
  local tujuan="$1" perm="$2" owner="$3"
  if [[ "$DRY_RUN" == "1" ]]; then
    mkdir -p "$PREVIEW"
    local nama
    nama="$(echo "$tujuan" | tr '/' '_')"
    cat > "$PREVIEW/$nama"
    chmod "$perm" "$PREVIEW/$nama" 2>/dev/null || true
    printf '  %s[ dry-run ]%s %s -> preview: %s/%s\n' "$Y" "$N" "$tujuan" "$PREVIEW" "$nama"
  else
    cat > "$tujuan"
    chmod "$perm" "$tujuan"
    [[ "$owner" == "-" ]] || chown "$owner" "$tujuan"
  fi
}

ask() { # ask <pertanyaan> <default> ->jawaban di $JAWAB
  local tanya="$1" default="${2:-}" input
  read -r -p "$(printf '%s%s%s [%s]: ' "$B" "$tanya" "$N" "$default")" input || exit 1
  JAWAB="${input:-$default}"
}

ask_secret() { # password di $JAWAB, tidak tampil di layar
  local tanya="$1" input
  read -r -s -p "$(printf '%s%s%s: ' "$B" "$tanya" "$N")" input || exit 1
  printf '\n'
  JAWAB="$input"
}

confirm() { # confirm <pertanyaan> -> 0 kalau y
  local tanya="$1" input
  read -r -p "$(printf '%s%s%s [y/n]: ' "$B" "$tanya" "$N")" input || exit 1
  [[ "${input:-n}" == "y" || "${input:-n}" == "Y" ]]
}

urlenc() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$1"; }
genpass() { python3 -c 'import secrets;print(secrets.token_urlsafe(12))'; }

# ---------------------------------------------------------------- preflight ---
[[ $EUID -eq 0 ]] || command -v sudo >/dev/null \
  || die "Jalankan sebagai root atau pasang sudo dulu."
SUDO=""
[[ $EUID -eq 0 ]] || SUDO="sudo"

if [[ "$DRY_RUN" == "1" ]]; then
  say "Wizard pemasangan CCTV Pintar ${Y}(DRY_RUN=1, tidak ada perubahan)${N}"
else
  say "Wizard pemasangan CCTV Pintar"
fi

for cmd in python3 curl git; do
  command -v "$cmd" >/dev/null || die "$cmd tidak ada. Pasang dulu: sudo apt install git curl ffmpeg python3-venv"
done

# ------------------------------------------------------------- pertanyaan -----
ask "Direktori instalasi" "/opt/cctv-pintar"
DIR="$JAWAB"
ask "User sistem pemilik proses" "${SUDO_USER:-$USER}"
SVC_USER="$JAWAB"
ask "Address bind aplikasi (127.0.0.1 = hanya lokal, paling aman)" "127.0.0.1"
BIND="$JAWAB"

ask "Username admin aplikasi" "admin"
ADMIN_USER="$JAWAB"
ask_secret "Password admin (kosongkan = generate acak)"
ADMIN_PASSWORD="$JAWAB"
if [[ -z "$ADMIN_PASSWORD" ]]; then
  ADMIN_PASSWORD="$(genpass)"; ok "Password admin digenerate acak (lihat ringkasan akhir)"
fi
[[ "$ADMIN_PASSWORD" =~ ^[A-Za-z0-9_.@%^+=-]{8,64}$ ]] \
  || die "Password admin 8-64 karakter, huruf/angka/simbol aman (_.@%^+=-). Spasi, #, kutip tidak boleh."

ask "APP_ENV (production menutup /api/docs)" "production"
APP_ENV="$JAWAB"
ask "Zona waktu (jadwal akses)" "Asia/Jakarta"
TZ_NAME="$JAWAB"
if confirm "Aplikasi diakses lewat HTTPS (domain/tunnel)?"; then COOKIE_SECURE=1; else COOKIE_SECURE=0; fi

if confirm "Jalankan pytest + smoke setelah pasang (disarankan)?"; then RUN_TESTS=1; else RUN_TESTS=0; fi

say "Data kamera. Nama path = stream key = slug kamera di panel admin."
read -r -p "$(printf '%sJumlah kamera%s [1]: ' "$B" "$N")" N_CAM_IN || exit 1
N_CAM="${N_CAM_IN:-1}"
[[ "$N_CAM" =~ ^[1-9][0-9]*$ ]] || die "Jumlah kamera harus angka >= 1"

CAM_SLUGS=(); CAM_NAMES=(); CAM_LOCS=(); CAM_URLS=(); CAM_TRANSCODES=()
for ((i=1; i<=N_CAM; i++)); do
  say "Kamera $i dari $N_CAM"
  ask "  slug/path MediaMTX (huruf kecil, tanpa spasi)" "kamera$i"
  slug="$JAWAB"
  [[ "$slug" =~ ^[a-z0-9][a-z0-9_-]{1,31}$ ]] || die "  slug tidak valid: $slug"
  ask "  nama tampil" "$slug"
  nama="$JAWAB"
  ask "  lokasi" "-"
  lokasi="$JAWAB"
  ask "  host/IP kamera" "192.168.1.10"
  host="$JAWAB"
  [[ "$host" =~ ^[A-Za-z0-9._-]+$ ]] || die "  host tidak valid: $host"
  ask "  port RTSP" "554"
  port="$JAWAB"
  ask "  user RTSP" ""
  ruser="$(urlenc "$JAWAB")"
  ask_secret "  password RTSP"
  rpass="$(urlenc "$JAWAB")"
  ask "  path stream kamera" "/1/2"
  spath="$JAWAB"
  [[ "$spath" == /* ]] || die "  path harus diawali /"
  if confirm "  transcode on-demand H.265->H.264? (ya = hemat CPU; tidak = tarik stream terus, hanya untuk kamera H.264)"; then
    tc="y"; else tc="n"; fi
  CAM_SLUGS+=("$slug"); CAM_NAMES+=("$nama"); CAM_LOCS+=("$lokasi")
  CAM_URLS+=("rtsp://${ruser}:${rpass}@${host}:${port}${spath}")
  CAM_TRANSCODES+=("$tc")
done

echo
say "Ringkasan"
printf '  direktori : %s\n  user svc  : %s\n  bind      : %s\n  admin     : %s\n  APP_ENV   : %s (COOKIE_SECURE=%s, TZ=%s)\n' \
  "$DIR" "$SVC_USER" "$BIND" "$ADMIN_USER" "$APP_ENV" "$COOKIE_SECURE" "$TZ_NAME"
for ((i=0; i<N_CAM; i++)); do
  printf '  kamera %d  : %s (%s) transcode=%s\n' "$((i+1))" "${CAM_SLUGS[$i]}" "${CAM_NAMES[$i]}" "${CAM_TRANSCODES[$i]}"
done
confirm "Lanjut memasang?" || die "Dibatalkan."

# ------------------------------------------------------------------- pasang ---
say "1/9 Dependensi sistem"
MISSING=()
command -v ffmpeg >/dev/null || MISSING+=(ffmpeg)
dpkg -s python3-venv >/dev/null 2>&1 || MISSING+=(python3-venv)
if ((${#MISSING[@]})); then
  warn "Kurang: ${MISSING[*]} — memasang via apt"
  run $SUDO apt-get update -y
  run $SUDO apt-get install -y "${MISSING[@]}"
fi
ok "Dependensi siap"

say "2/9 Binary MediaMTX"
if command -v mediamtx >/dev/null || [[ -x /usr/local/bin/mediamtx ]]; then
  ok "MediaMTX sudah ada"
else
  ARCH="$(uname -m)"; case "$ARCH" in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '  %s[ dry-run ]%s unduh mediamtx terbaru linux_%s dari GitHub releases -> /usr/local/bin/mediamtx\n' "$Y" "$N" "$ARCH"
  else
    VER="$(curl -fsSL --max-time 15 https://api.github.com/repos/bluenviron/mediamtx/releases/latest | grep -o '"tag_name": *"v[^"]*"' | head -1 | tr -d '"v ')" \
      || die "Gagal membaca versi MediaMTX terbaru; periksa internet."
    [[ -n "$VER" ]] || die "Gagal membaca versi MediaMTX terbaru; periksa internet."
    say "  mengunduh mediamtx v$VER ($ARCH)"
    bash -c "cd /tmp && curl -fsSL --max-time 120 -o mediamtx.tgz https://github.com/bluenviron/mediamtx/releases/download/v${VER}/mediamtx_v${VER}_linux_${ARCH}.tar.gz && tar -xzf mediamtx.tgz && $SUDO install -m 0755 mediamtx /usr/local/bin/mediamtx && rm -f mediamtx mediamtx.tgz"
    ok "MediaMTX v$VER terpasang"
  fi
fi
run $SUDO getent group mediamtx >/dev/null || $SUDO useradd --system --no-create-home --shell /usr/sbin/nologin mediamtx

say "3/9 Kode aplikasi ($DIR)"
if [[ -d "$DIR/.git" ]]; then
  run git -C "$DIR" pull --ff-only
elif [[ -d "$DIR" ]]; then
  die "$DIR sudah ada tapi bukan clone git. Pindahkan/kosongkan dulu."
else
  run $SUDO mkdir -p "$(dirname "$DIR")"
  run $SUDO git clone https://github.com/ainulhakim/cctv-pintar.git "$DIR"
  run $SUDO chown -R "$SVC_USER:$SVC_USER" "$DIR"
fi

say "4/9 Virtualenv + dependensi Python"
run bash -c "cd '$DIR' && python3 -m venv .venv && .venv/bin/pip install -q -U pip && .venv/bin/pip install -q -r requirements.txt"
run $SUDO -u "$SVC_USER" mkdir -p "$DIR/data"
ok "Dependensi Python terpasang"

say "5/9 Berkas .env"
SECRET_KEY="$(python3 -c 'import secrets;print(secrets.token_urlsafe(48))')"
if [[ -f "$DIR/.env" && "$DRY_RUN" != "1" ]]; then
  cp "$DIR/.env" "$DIR/.env.bak-$TS"; warn ".env lama dibackup ke .env.bak-$TS"
fi
tulis_file "$DIR/.env" 600 "$SVC_USER:$SVC_USER" <<EOF
# Dibuat wizard_deploy.sh pada $TS — JANGAN di-commit
APP_ENV=$APP_ENV
SECRET_KEY=$SECRET_KEY
ADMIN_USER=$ADMIN_USER
ADMIN_PASSWORD=$ADMIN_PASSWORD

DATABASE_URL=sqlite:///$DIR/data/cctv.db
MEDIAMTX_HLS_BASE=http://127.0.0.1:8888
MEDIAMTX_API=http://127.0.0.1:9997
MEDIAMTX_RTSP_BASE=rtsp://127.0.0.1:8554
SNAPSHOT_CACHE_SECONDS=5
TZ_NAME=$TZ_NAME
SESSION_MAX_AGE=43200
OVERRIDE_TTL=1800
COOKIE_SECURE=$COOKIE_SECURE
EOF
ok ".env ditulis (perm 600)"

gen_mediamtx_yml() {
  cat <<'HDR'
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
HDR
  for ((i=0; i<N_CAM; i++)); do
    slug="${CAM_SLUGS[$i]}"
    if [[ "${CAM_TRANSCODES[$i]}" == "y" ]]; then
      cat <<CAM
  $slug:
    runOnDemand: >
      ffmpeg -hide_banner -loglevel warning -rtsp_transport tcp
      -i "${CAM_URLS[$i]}"
      -c:v libx264 -preset veryfast -tune zerolatency -profile:v main
      -b:v 600k -maxrate 700k -bufsize 1200k -g 40 -an
      -f rtsp rtsp://127.0.0.1:8554/$slug
    runOnDemandRestart: yes
    runOnDemandStartTimeout: 25s
    runOnDemandCloseAfter: 15s
    rtspTransport: tcp

CAM
    else
      cat <<CAM
  $slug:
    source: ${CAM_URLS[$i]}
    rtspTransport: tcp

CAM
    fi
  done
}

say "6/9 Konfigurasi MediaMTX"
if [[ -f /etc/mediamtx/mediamtx.yml && "$DRY_RUN" != "1" ]]; then
  $SUDO cp /etc/mediamtx/mediamtx.yml "/etc/mediamtx/mediamtx.yml.bak-$TS"
  warn "mediamtx.yml lama dibackup (bak-$TS)"
fi
run $SUDO mkdir -p /etc/mediamtx
if [[ "$DRY_RUN" == "1" ]]; then
  mkdir -p "$PREVIEW"
  gen_mediamtx_yml > "$PREVIEW/_etc_mediamtx_mediamtx.yml"
  printf '  %s[ dry-run ]%s /etc/mediamtx/mediamtx.yml -> preview: %s/_etc_mediamtx_mediamtx.yml\n' "$Y" "$N" "$PREVIEW"
else
  gen_mediamtx_yml | $SUDO tee /etc/mediamtx/mediamtx.yml >/dev/null
  $SUDO chown root:mediamtx /etc/mediamtx/mediamtx.yml
  $SUDO chmod 640 /etc/mediamtx/mediamtx.yml
fi
ok "mediamtx.yml ditulis (berisi kredensial kamera, perm 640)"

say "7/9 Service systemd"
tulis_file /etc/systemd/system/mediamtx.service 644 - <<'EOF'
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
tulis_file /etc/systemd/system/cctv-pintar.service 644 - <<EOF
[Unit]
Description=CCTV Pintar - aplikasi web pemantauan CCTV (FastAPI/uvicorn)
Documentation=file://$DIR/README.md
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_USER
WorkingDirectory=$DIR
EnvironmentFile=$DIR/.env
Environment=PYTHONUNBUFFERED=1
ExecStart=$DIR/.venv/bin/python -m uvicorn app.main:app --host $BIND --port 8090 --workers 1 --no-server-header
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
run $SUDO systemctl daemon-reload
run $SUDO systemctl enable --now mediamtx
run $SUDO systemctl enable --now cctv-pintar
ok "Service mediamtx + cctv-pintar aktif"

say "8/9 Data awal: admin + kamera"
run bash -c "cd '$DIR' && ADMIN_USER='$ADMIN_USER' ADMIN_PASSWORD='$ADMIN_PASSWORD' .venv/bin/python scripts/seed.py"
if [[ "$DRY_RUN" == "1" ]]; then
  printf '  %s[ dry-run ]%s daftar %d kamera ke DB (slug, policy publik 24 jam)\n' "$Y" "$N" "$N_CAM"
else
  ( cd "$DIR" && .venv/bin/python - <<PYEOF
import sys
sys.path.insert(0, ".")
from app.db import Base, SessionLocal, engine
from app.models import MODE_PUBLIC, AccessPolicy, Camera
from app.config import settings

Base.metadata.create_all(bind=engine)
db = SessionLocal()
sort0 = db.query(Camera).count()
daftar = [
$(for ((i=0; i<N_CAM; i++)); do printf '    ("%s", %s, %s),\n' "${CAM_SLUGS[$i]}" "$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "${CAM_NAMES[$i]}")" "$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "${CAM_LOCS[$i]}")"; done)
]
for i, (slug, nama, lokasi) in enumerate(daftar):
    if db.query(Camera).filter(Camera.slug == slug).one_or_none():
        print("SKIP", slug, "(sudah ada)")
        continue
    k = Camera(slug=slug, name=nama, location=lokasi, stream_key=slug, sort=sort0 + i)
    db.add(k)
    db.flush()
    db.add(AccessPolicy(camera_id=k.id, mode=MODE_PUBLIC, days="0,1,2,3,4,5,6",
                        timezone=settings.tz_name, active=True))
    print("OK", slug)
db.commit()
PYEOF
  )
fi
ok "Admin + kamera siap"

say "9/9 Verifikasi"
if [[ "$DRY_RUN" != "1" ]]; then
  sleep 2
  curl -fsS --max-time 10 "http://127.0.0.1:8090/healthz" >/dev/null && ok "Aplikasi /healthz OK" \
    || warn "Aplikasi belum merespons — cek: journalctl -u cctv-pintar -n 50"
  curl -fsS --max-time 10 "http://127.0.0.1:9997/v3/paths/list" >/dev/null && ok "API MediaMTX OK" \
    || warn "API MediaMTX belum merespons — cek: journalctl -u mediamtx -n 50"
  if [[ "$RUN_TESTS" == "1" ]]; then
    ( cd "$DIR" && .venv/bin/python -m pytest -q ) && ( cd "$DIR" && .venv/bin/python scripts/smoke.py )
  fi
fi

echo
say "SELESAI. Ringkasan"
[[ "$DRY_RUN" == "1" ]] || {
  printf '  URL login : http://%s:8090/login\n' "$BIND"
  printf '  admin     : %s / %s\n' "$ADMIN_USER" "$ADMIN_PASSWORD"
}
printf '  .env      : %s/.env (simpan password ini juga di catatan aman)\n' "$DIR"
printf '  mediamtx  : /etc/mediamtx/mediamtx.yml\n'
printf '  log       : journalctl -u cctv-pintar -f  |  journalctl -u mediamtx -f\n'
printf '  langkah lanjut: login -> /admin/cameras cek kamera -> /admin/policies atur jadwal\n'
[[ "$BIND" == "127.0.0.1" ]] && printf '  akses publik: pasang Cloudflare tunnel (docs/PASANG.md bagian 10.1)\n'
[[ "$DRY_RUN" == "1" ]] && warn "DRY_RUN — tidak ada yang benar-benar dipasang. Preview: $PREVIEW"
