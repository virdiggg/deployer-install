#!/usr/bin/env bash
#
# Deployer installer
#
# Pemakaian (sebagai user biasa yang punya akses sudo, atau sebagai root):
#   curl -fsSL <url>/installer.sh | bash
#
# Variabel opsional:
#   DEPLOYER_REPO   default: virdiggg/deployer
#   DEPLOYER_BRANCH default: master
#   DEPLOYER_DIR    default: $HOME/deployer
#   DEPLOYER_PORT   default: 3000
#   GITHUB_TOKEN    hanya kalau repo deployer private
#   DEPLOYER_MODE   podman (default): Deployer jalan di container Podman (rootful, privileged)
#                   host: Deployer jalan langsung di host via bun + systemd
#   CONTAINER_ENGINE podman (default) | docker: engine untuk container aplikasi (FrankenPHP)
#
# Seluruh script dibungkus fungsi main() supaya aman dijalankan via "curl | bash"
# (bash tidak mengeksekusi apa pun sebelum seluruh file terunduh).

main() {
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${BLUE}$*${NC}"; }
ok()    { echo -e "${GREEN}$*${NC}"; }
warn()  { echo -e "${YELLOW}$*${NC}"; }
die()   { echo -e "${RED}$*${NC}" >&2; exit 1; }

# ===============================
# USER & SUDO
# ===============================
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
else
    command -v sudo >/dev/null 2>&1 || die "Butuh sudo (atau jalankan sebagai root)."
    SUDO="sudo"
    info "Meminta akses sudo..."
    sudo -v || die "Gagal mendapatkan akses sudo."
fi

# Jalankan perintah sebagai user postgres (root tanpa sudo pun bisa lewat runuser).
as_postgres() {
    if [ -z "$SUDO" ]; then runuser -u postgres -- "$@"; else sudo -u postgres "$@"; fi
}

RUN_USER="$(id -un)"
RUN_GROUP="$(id -gn)"
RUN_HOME="$HOME"

DB_USER="supersuper"
DB_PASS="defaultuser"

REPO="${DEPLOYER_REPO:-virdiggg/deployer}"
BRANCH="${DEPLOYER_BRANCH:-master}"
TARGET_DIR="${DEPLOYER_DIR:-$RUN_HOME/deployer}"
APP_PORT="${DEPLOYER_PORT:-3000}"
MODE="${DEPLOYER_MODE:-podman}"
ENGINE="${CONTAINER_ENGINE:-podman}"
case "$MODE" in podman|host) ;; *) die "DEPLOYER_MODE harus 'podman' atau 'host'." ;; esac
case "$ENGINE" in podman|docker) ;; *) die "CONTAINER_ENGINE harus 'podman' atau 'docker'." ;; esac

# ===============================
# DETEKSI OS
# ===============================
info "Mendeteksi Sistem Operasi..."
[ -f /etc/os-release ] || die "Tidak bisa mendeteksi OS."
. /etc/os-release
OS="$ID"
ok "OS terdeteksi: $OS"

case "$OS" in
    ubuntu|debian)                         FAMILY=debian ;;
    centos|rhel|rocky|almalinux|ol)        FAMILY=rhel ;;
    fedora)                                FAMILY=fedora ;;
    arch|manjaro|endeavouros)              FAMILY=arch ;;
    *) die "OS '$OS' tidak didukung oleh script ini." ;;
esac

pkg_install() {
    case "$FAMILY" in
        debian)      $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" ;;
        rhel|fedora) $SUDO dnf install -y "$@" ;;
        arch)        $SUDO pacman -S --noconfirm --needed "$@" ;;
    esac
}

# ===============================
# DEPENDENSI DASAR
# ===============================
info "Menginstall dependensi dasar..."
case "$FAMILY" in
    debian)
        $SUDO apt-get update
        pkg_install git unzip curl openssl build-essential ca-certificates gnupg
        ;;
    rhel|fedora)
        pkg_install git unzip curl openssl gcc gcc-c++ make ca-certificates gnupg2 dnf-plugins-core
        ;;
    arch)
        $SUDO pacman -Sy --noconfirm
        pkg_install git unzip curl openssl base-devel ca-certificates gnupg
        ;;
esac

# ===============================
# PODMAN / DOCKER
# ===============================
# Podman selalu dipasang kalau Deployer-nya sendiri jalan di container.
if [ "$MODE" = "podman" ] || [ "$ENGINE" = "podman" ]; then
    info "Mengecek Podman..."
    if command -v podman >/dev/null 2>&1; then
        warn "Podman sudah terpasang: $(podman --version)"
    else
        ok "Podman belum ditemukan. Memulai instalasi..."
        pkg_install podman
    fi
    # Menyalakan ulang container aplikasi (--restart=always) setelah reboot.
    $SUDO systemctl enable podman-restart.service 2>/dev/null || true
fi

if [ "$ENGINE" = "docker" ]; then
    info "Mengecek Docker..."
    if command -v docker >/dev/null 2>&1; then
        warn "Docker sudah terpasang."
    else
        ok "Docker belum ditemukan. Memulai instalasi..."
        case "$FAMILY" in
            debian) pkg_install docker.io ;;
            fedora) pkg_install moby-engine ;;
            rhel)
                # Paket "docker" di RHEL family hanyalah shim podman → pakai repo resmi docker-ce.
                $SUDO dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo \
                    || $SUDO dnf config-manager addrepo --from-repofile=https://download.docker.com/linux/centos/docker-ce.repo
                pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin
                ;;
            arch) pkg_install docker docker-buildx ;;
        esac
    fi
    $SUDO systemctl enable --now docker
    if [ -n "$SUDO" ] && ! id -nG "$RUN_USER" | grep -qw docker; then
        $SUDO usermod -aG docker "$RUN_USER"
    fi
fi

# ===============================
# BUN
# ===============================
info "Mengecek Bun Runtime..."
export BUN_INSTALL="$RUN_HOME/.bun"
export PATH="$BUN_INSTALL/bin:$PATH"

if [ "$MODE" = "podman" ]; then
    warn "Mode podman: Bun dijalankan di dalam image, tidak perlu di host."
elif command -v bun >/dev/null 2>&1; then
    warn "Bun sudah terpasang. Melakukan upgrade..."
    bun upgrade || warn "bun upgrade gagal, lanjut dengan versi yang ada."
else
    ok "Bun belum ditemukan. Memulai instalasi..."
    curl -fsSL https://bun.sh/install | bash
fi
if [ "$MODE" = "host" ]; then
    BUN_BIN="$(command -v bun)" || die "Bun gagal terinstall."
fi

# ===============================
# POSTGRESQL
# ===============================
info "Mengecek PostgreSQL..."
if systemctl list-unit-files 'postgresql*' 2>/dev/null | grep -q '^postgresql'; then
    warn "PostgreSQL sudah terpasang."
else
    ok "PostgreSQL belum ditemukan. Memulai instalasi..."
    case "$FAMILY" in
        debian)
            pkg_install postgresql postgresql-contrib
            ;;
        rhel|fedora)
            pkg_install postgresql-server postgresql-contrib
            $SUDO postgresql-setup --initdb || true
            ;;
        arch)
            pkg_install postgresql
            if [ ! -f /var/lib/postgres/data/PG_VERSION ]; then
                as_postgres initdb -D /var/lib/postgres/data
            fi
            ;;
    esac
fi
$SUDO systemctl enable --now postgresql

info "Menunggu PostgreSQL siap..."
for i in $(seq 1 60); do
    if as_postgres psql -c "select 1" >/dev/null 2>&1; then break; fi
    [ "$i" -eq 60 ] && die "PostgreSQL tidak bisa diakses setelah 60 detik."
    echo -n "."
    sleep 1
done
echo
ok "PostgreSQL siap."

# RHEL/Fedora: default pg_hba memakai "ident" untuk koneksi TCP → login password gagal.
HBA_FILE="$(as_postgres psql -tAc 'SHOW hba_file' | tr -d '[:space:]')"
if [ -n "$HBA_FILE" ] && $SUDO grep -Eq '^host\s+.*\s(ident|peer)\s*$' "$HBA_FILE"; then
    info "Mengubah autentikasi TCP PostgreSQL ke scram-sha-256 ($HBA_FILE)..."
    $SUDO cp "$HBA_FILE" "$HBA_FILE.bak.$(date +%s)"
    $SUDO sed -Ei 's/^(host\s+.*\s)(ident|peer)\s*$/\1scram-sha-256/' "$HBA_FILE"
    $SUDO systemctl reload postgresql
fi

info "Mengonfigurasi user database '$DB_USER'..."
USER_EXISTS="$(as_postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'")"
if [ "$USER_EXISTS" != "1" ]; then
    as_postgres psql -c "SET password_encryption='scram-sha-256'; CREATE USER $DB_USER WITH PASSWORD '$DB_PASS' SUPERUSER;"
else
    as_postgres psql -c "SET password_encryption='scram-sha-256'; ALTER USER $DB_USER WITH PASSWORD '$DB_PASS' SUPERUSER;"
fi

if ! PGPASSWORD="$DB_PASS" psql -h 127.0.0.1 -U "$DB_USER" -d postgres -c "select 1" >/dev/null 2>&1; then
    warn "Login TCP sebagai $DB_USER ke 127.0.0.1 gagal. Periksa pg_hba.conf ($HBA_FILE)."
fi

# ===============================
# GO
# ===============================
info "Mengecek Go..."
if command -v go >/dev/null 2>&1; then
    warn "Go sudah terpasang."
else
    case "$FAMILY" in
        debian)      pkg_install golang ;;
        rhel|fedora) pkg_install golang ;;
        arch)        pkg_install go ;;
    esac
fi

# ===============================
# PGROLL (binary rilis resmi → /usr/local/bin)
# ===============================
info "Mengecek pgroll..."
if command -v pgroll >/dev/null 2>&1; then
    warn "pgroll sudah terpasang: $(pgroll --version 2>/dev/null || true)"
else
    case "$(uname -m)" in
        x86_64|amd64)  PGROLL_ARCH=amd64 ;;
        aarch64|arm64) PGROLL_ARCH=arm64 ;;
        *) die "Arsitektur $(uname -m) tidak didukung pgroll." ;;
    esac
    PGROLL_TMP="$(mktemp)"
    curl -fsSL "https://github.com/xataio/pgroll/releases/latest/download/pgroll.linux.$PGROLL_ARCH" -o "$PGROLL_TMP"
    $SUDO install -m 755 "$PGROLL_TMP" /usr/local/bin/pgroll
    rm -f "$PGROLL_TMP"
    ok "pgroll terinstall: $(/usr/local/bin/pgroll --version 2>/dev/null || true)"
fi

# ===============================
# SUDO TANPA PASSWORD UNTUK SERVICE
# ===============================
# Deployer menginstall paket (apt/dnf), menulis config nginx, menjalankan docker, dll.
# dari service systemd yang tidak punya terminal, jadi sudo tidak boleh minta password.
if [ -n "$SUDO" ]; then
    SUDOERS_FILE="/etc/sudoers.d/deployer-$RUN_USER"
    info "Mengizinkan sudo tanpa password untuk '$RUN_USER' ($SUDOERS_FILE)..."
    echo "$RUN_USER ALL=(ALL) NOPASSWD:ALL" | $SUDO tee "$SUDOERS_FILE.tmp" >/dev/null
    $SUDO chmod 440 "$SUDOERS_FILE.tmp"
    if $SUDO visudo -cf "$SUDOERS_FILE.tmp" >/dev/null; then
        $SUDO mv "$SUDOERS_FILE.tmp" "$SUDOERS_FILE"
    else
        $SUDO rm -f "$SUDOERS_FILE.tmp"
        die "File sudoers tidak valid."
    fi
fi

# ===============================
# DOWNLOAD DEPLOYER (ZIP)
# ===============================
info "Mengunduh Deployer ($REPO@$BRANCH)..."
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
ZIP_FILE="$WORK_DIR/deployer.zip"

if [ -n "${GITHUB_TOKEN:-}" ]; then
    curl -fL -H "Authorization: Bearer $GITHUB_TOKEN" \
        "https://api.github.com/repos/$REPO/zipball/$BRANCH" -o "$ZIP_FILE" \
        || die "Gagal mengunduh repo (cek GITHUB_TOKEN / nama branch)."
else
    curl -fL "https://github.com/$REPO/archive/refs/heads/$BRANCH.zip" -o "$ZIP_FILE" \
        || die "Gagal mengunduh repo. Kalau repo private, set GITHUB_TOKEN."
fi

mkdir -p "$WORK_DIR/extract"
unzip -q "$ZIP_FILE" -d "$WORK_DIR/extract"
SRC_DIR="$(find "$WORK_DIR/extract" -mindepth 1 -maxdepth 1 -type d | head -n1)"
# Dukung juga repo yang menaruh project di subfolder "deployer/".
if [ ! -f "$SRC_DIR/package.json" ] && [ -f "$SRC_DIR/deployer/package.json" ]; then
    SRC_DIR="$SRC_DIR/deployer"
fi
[ -f "$SRC_DIR/package.json" ] || die "package.json tidak ditemukan di arsip."

if [ -d "$TARGET_DIR" ]; then
    # Update: simpan hasil deploy & konfigurasi, ganti hanya source code.
    warn "Instalasi lama ditemukan di $TARGET_DIR. Memperbarui (deployments/ dan .env dipertahankan)..."
    [ -d "$TARGET_DIR/deployments" ] && mv "$TARGET_DIR/deployments" "$WORK_DIR/deployments.keep"
    [ -f "$TARGET_DIR/.env" ] && mv "$TARGET_DIR/.env" "$WORK_DIR/env.keep"
    rm -rf "$TARGET_DIR"
fi

mkdir -p "$(dirname "$TARGET_DIR")"
mv "$SRC_DIR" "$TARGET_DIR"

if [ -d "$WORK_DIR/deployments.keep" ]; then
    rm -rf "$TARGET_DIR/deployments"
    mv "$WORK_DIR/deployments.keep" "$TARGET_DIR/deployments"
fi
[ -f "$WORK_DIR/env.keep" ] && mv "$WORK_DIR/env.keep" "$TARGET_DIR/.env"
mkdir -p "$TARGET_DIR/deployments"

ok "Repository siap di: $TARGET_DIR"

# ===============================
# KONFIGURASI (.env)
# ===============================
ENV_FILE="$TARGET_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
    info "Membuat $ENV_FILE..."
    cat > "$ENV_FILE" <<EOF
# Token untuk login ke UI Deployer (wajib dikirim di setiap request).
DEPLOYER_TOKEN=$(openssl rand -hex 24)
HOST=0.0.0.0
PORT=$APP_PORT

DB_USER=$DB_USER
DB_PASS=$DB_PASS
DB_HOST=127.0.0.1
DB_PORT=5432
EOF
fi
if ! grep -q '^CONTAINER_ENGINE=' "$ENV_FILE"; then
    printf '\n# Engine untuk container aplikasi (FrankenPHP): podman | docker\nCONTAINER_ENGINE=%s\n' "$ENGINE" >> "$ENV_FILE"
fi
chmod 600 "$ENV_FILE"

SERVICE_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$RUN_HOME/go/bin:$RUN_HOME/.config/composer/vendor/bin"

if [ "$MODE" = "podman" ]; then
    # ===============================
    # IMAGE & SERVICE (PODMAN)
    # ===============================
    # Rootful + privileged + --pid=host: Deployer menjalankan semua command di host lewat
    # nsenter (sebagai $RUN_USER) dan membaca/menulis file host lewat /proc/1/root.
    PODMAN_BIN="$(command -v podman)"
    info "Build image Deployer (localhost/deployer:latest)..."
    $SUDO "$PODMAN_BIN" build -t localhost/deployer:latest -f "$TARGET_DIR/Containerfile" "$TARGET_DIR"
    $SUDO "$PODMAN_BIN" image prune -f >/dev/null 2>&1 || true

    info "Memasang service systemd 'deployer' (container Podman)..."
    $SUDO tee /etc/systemd/system/deployer.service >/dev/null <<EOF
[Unit]
Description=Deployer Engine (Podman)
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=-$PODMAN_BIN rm -f --ignore deployer
ExecStart=$PODMAN_BIN run --rm --init --name deployer \\
    --privileged --pid=host --network=host --security-opt label=disable \\
    --env-file $ENV_FILE \\
    -e HOST_USER=$RUN_USER -e HOST_UID=$(id -u) -e HOST_GID=$(id -g) \\
    -e HOST_HOME=$RUN_HOME -e HOST_PATH=$SERVICE_PATH \\
    -e DEPLOY_ROOT=$TARGET_DIR/deployments \\
    localhost/deployer:latest
ExecStop=$PODMAN_BIN stop --ignore -t 10 deployer
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
else
    # ===============================
    # INSTALL DEPENDENCIES & SERVICE (HOST)
    # ===============================
    info "Menginstall dependencies project via Bun..."
    (cd "$TARGET_DIR" && bun install --production)

    info "Memasang service systemd 'deployer'..."
    $SUDO tee /etc/systemd/system/deployer.service >/dev/null <<EOF
[Unit]
Description=Deployer Engine
After=network-online.target postgresql.service docker.service
Wants=network-online.target

[Service]
Type=simple
User=$RUN_USER
Group=$RUN_GROUP
WorkingDirectory=$TARGET_DIR
EnvironmentFile=$ENV_FILE
Environment=HOME=$RUN_HOME
Environment=PATH=$BUN_INSTALL/bin:$SERVICE_PATH
ExecStart=$BUN_BIN run src/index.ts
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
fi

$SUDO systemctl daemon-reload
$SUDO systemctl enable deployer
$SUDO systemctl restart deployer

sleep 3
if ! $SUDO systemctl is-active --quiet deployer; then
    $SUDO journalctl -u deployer -n 30 --no-pager || true
    die "Service deployer gagal jalan. Lihat log di atas."
fi

DEPLOYER_TOKEN_VALUE="$(grep '^DEPLOYER_TOKEN=' "$ENV_FILE" | cut -d= -f2-)"
PORT_VALUE="$(grep '^PORT=' "$ENV_FILE" | cut -d= -f2-)"
SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"

echo
ok "========================================"
ok " Setup Selesai! Deployer sudah berjalan."
ok "========================================"
echo -e "URL     : ${YELLOW}http://${SERVER_IP:-<ip-server>}:${PORT_VALUE}${NC}"
echo -e "Token   : ${YELLOW}${DEPLOYER_TOKEN_VALUE}${NC}  (tersimpan di $ENV_FILE)"
echo -e "Log     : ${YELLOW}sudo journalctl -u deployer -f${NC}"
echo -e "Restart : ${YELLOW}sudo systemctl restart deployer${NC}"
echo
warn "Pastikan port ${PORT_VALUE} dibuka di firewall, atau lebih aman: akses lewat SSH tunnel"
warn "  ssh -L ${PORT_VALUE}:127.0.0.1:${PORT_VALUE} ${RUN_USER}@${SERVER_IP:-<ip-server>}"
}

main "$@"
