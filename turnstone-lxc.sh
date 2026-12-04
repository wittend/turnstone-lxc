#!/usr/bin/env bash
#
# turnstone-lxc.sh
#
# A community-scripts.org style, menu-driven installer for
# https://github.com/turnstonelabs/turnstone
#
# Designed to run AS ROOT inside a Proxmox VE or Incus LXC container
# (Debian 12+/Ubuntu 22.04+, systemd enabled). It installs a complete
# single-node Turnstone cluster — console (dashboard) + server (node) —
# from PyPI into a uv-managed Python 3.13 venv, runs both as hardened
# systemd services (modeled on the upstream deploy/systemd units), and
# keeps everything updatable from the menu.
#
# Usage:
#   bash turnstone-lxc.sh              # interactive menu
#   bash turnstone-lxc.sh <action>     # run one action and exit
#
# Actions: install | update | configure | start | stop | restart
#          | status | logs | uninstall
#
# Layout created by this script:
#   /opt/turnstone-venv/                          Python 3.13 venv (uv)
#   /etc/turnstone/config.toml                    secrets (0640, root:turnstone)
#   /etc/turnstone/lxc-install.env                installer state (ports, ids)
#   /etc/systemd/system/turnstone.slice           shared resource budget
#   /etc/systemd/system/turnstone-console.service dashboard (default :8090)
#   /etc/systemd/system/turnstone-server.service  node      (default :8080)
#   /etc/systemd/system/turnstone-server.service.d/node.conf
#                                                 node identity + wiring
#   /var/lib/turnstone/                           state dir + SQLite DB
#   /var/log/turnstone/                           logs dir
#
set -o pipefail

# ============================================================================
# Globals
# ============================================================================
readonly APP_NAME="Turnstone"
readonly APP_USER="turnstone"
readonly APP_VENV="/opt/turnstone-venv"
readonly CONFIG_DIR="/etc/turnstone"
readonly CONFIG_FILE="${CONFIG_DIR}/config.toml"
readonly ENV_FILE="${CONFIG_DIR}/lxc-install.env"
readonly STATE_DIR="/var/lib/turnstone"
readonly LOGS_DIR="/var/log/turnstone"
readonly SLICE_FILE="/etc/systemd/system/turnstone.slice"
readonly CONSOLE_UNIT="/etc/systemd/system/turnstone-console.service"
readonly SERVER_UNIT="/etc/systemd/system/turnstone-server.service"
readonly DROPIN_DIR="/etc/systemd/system/turnstone-server.service.d"
readonly UV_BIN="/usr/local/bin/uv"
readonly UV_PYTHON="3.13"
readonly GITHUB_REPO="turnstonelabs/turnstone"
readonly PYPI_JSON="https://pypi.org/pypi/turnstone/json"
readonly DOC_URL="https://github.com/turnstonelabs/turnstone/blob/main/README.md"

# Defaults (used when no existing installer state is found)
CONSOLE_PORT="8090"
SERVER_PORT="8080"
NODE_ID="$(hostname 2>/dev/null || echo turnstone-1)"
DB_BACKEND="sqlite"
DB_PATH="${STATE_DIR}/turnstone.db"
ADVERTISE_URL=""

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# ============================================================================
# Helpers
# ============================================================================
err()  { echo -e "${RED}Error: $*${NC}" >&2; }
info() { echo -e "${BLUE}[*] $*${NC}"; }
ok()   { echo -e "${GREEN}[+] $*${NC}"; }
warn() { echo -e "${YELLOW}[!] $*${NC}"; }
die()  { err "$*"; exit 1; }

is_root() { [ "$(id -u)" -eq 0 ] || die "This script must be run as root."; }

have_systemd() { [ -d /run/systemd/system ]; }

installed() { [ -x "${APP_VENV}/bin/turnstone-server" ]; }

# Read one line of interactive input. When stdin is the terminal, read
# from it (and from piped answers when testing); otherwise — e.g.
# when this script itself was piped in via `curl | bash` — read
# from the controlling terminal so the menu can still talk to you.
tread() {
    # shellcheck disable=SC2162  # callers always pass -r
    if [ -t 0 ]; then
        read "$@"
    elif ( : </dev/tty ) 2>/dev/null; then
        read "$@" </dev/tty
    else
        read "$@"
    fi
}

prompt() {
    # prompt VAR "Question" [default]
    local __var="$1" __question="$2" __default="${3:-}" __input
    if [ -n "$__default" ]; then
        tread -r -p "$(echo -e "${YELLOW}?> ${__question} [${__default}]: ${NC}")" __input
        printf -v "$__var" '%s' "${__input:-$__default}"
    else
        tread -r -p "$(echo -e "${YELLOW}?> ${__question}: ${NC}")" __input
        printf -v "$__var" '%s' "$__input"
    fi
}

prompt_required() {
    local __var="$1" __question="$2" __val
    while true; do
        prompt "$__var" "$__question" ""
        [ -n "${!__var}" ] && return 0
        warn "A value is required."
    done
}

container_ip() {
    # Best-effort: first non-loopback IPv4 of this container
    hostname -I 2>/dev/null | awk '{print $1}' | grep -qE '^[0-9.]+$' && \
        hostname -I 2>/dev/null | awk '{print $1}' || echo "127.0.0.1"
}

check_environment() {
    is_root
    have_systemd || die "systemd is not running. This installer requires a systemd-enabled LXC container (PVE: 'Start mode' = systemd; Incus: default profiles are fine)."
    command -v apt-get >/dev/null 2>&1 || die "apt-get not found — supported distros: Debian 12+/Ubuntu 22.04+."
    command -v curl >/dev/null 2>&1 || { info "Installing curl..."; apt-get update -qq && apt-get install -y -qq curl; }
    case "$(uname -m)" in
        x86_64|aarch64) : ;;
        *) warn "Unusual architecture $(uname -m) — uv can still provide Python, but you're on your own." ;;
    esac
    # Friendly (non-fatal) environment note
    if [ -f /.pve ]; then
        info "Detected: Proxmox VE LXC container."
    elif [ -n "$LXC" ] || [ -d /dev/lxc ]; then
        info "Detected: LXC container."
    fi
}

# ============================================================================
# Dependencies
# ============================================================================
setup_deps() {
    info "Installing system dependencies (curl, ca-certificates, openssl, jq, iproute2)..."
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        curl ca-certificates openssl jq iproute2 >/dev/null \
        || die "Failed to install system packages."
    ok "System dependencies installed."

    if [ ! -x "$UV_BIN" ]; then
        info "Installing uv (Python package + interpreter manager)..."
        # XDG_BIN_HOME controls the install dir (no --bin-dir flag).
        local inst; inst="$(mktemp)"
        curl -LsSf https://astral.sh/uv/install.sh -o "$inst" >/dev/null \
            || die "Failed to download uv installer."
        XDG_BIN_HOME=/usr/local/bin sh "$inst" --no-modify-path >/dev/null \
            || die "Failed to install uv."
        rm -f "$inst"
        ok "uv installed: $("$UV_BIN" --version)"
    else
        ok "uv already installed: $("$UV_BIN" --version)"
    fi
}

# ============================================================================
# Configuration
# ============================================================================
load_env() {
    [ -f "$ENV_FILE" ] || return 0
    # shellcheck disable=SC1090
    . "$ENV_FILE"
}

save_env() {
    mkdir -p "$CONFIG_DIR"
    cat > "$ENV_FILE" <<EOF
# Installer state — written by turnstone-lxc.sh, safe to edit, re-applied on configure/update.
CONSOLE_PORT=${CONSOLE_PORT}
SERVER_PORT=${SERVER_PORT}
NODE_ID=${NODE_ID}
DB_BACKEND=${DB_BACKEND}
DB_PATH=${DB_PATH}
ADVERTISE_URL=${ADVERTISE_URL}
EOF
    chown root:root "$ENV_FILE"
    chmod 644 "$ENV_FILE"
}

generate_config() {
    # Interactive configuration. Existing state (if any) provides defaults.
    ensure_user
    install -d -m 750 -o root -g "$APP_USER" "$CONFIG_DIR"
    local existing_secret=""
    if [ -f "$CONFIG_FILE" ]; then
        existing_secret="$(grep -oP 'jwt_secret\s*=\s*"\K[^"]+' "$CONFIG_FILE" 2>/dev/null || true)"
    fi

    echo
    info "Turnstone configuration (press Enter to accept the value in [brackets])"
    echo
    prompt CONSOLE_PORT "Console (dashboard) port" "$CONSOLE_PORT"
    prompt SERVER_PORT  "Server (node) port" "$SERVER_PORT"
    prompt NODE_ID      "Node ID" "$NODE_ID"
    local ip
    ip="$(container_ip)"
    [ -z "$ADVERTISE_URL" ] && ADVERTISE_URL="http://${ip}:${SERVER_PORT}"
    prompt ADVERTISE_URL "Advertise URL (what the dashboard/peers use to reach this node)" "$ADVERTISE_URL"
    echo
    info "Database backend:"
    echo "    1) SQLite (default — single-file, simplest, best for one container)"
    echo "    2) PostgreSQL (local — install and manage a local PostgreSQL)"
    local db_choice
    local default_choice=1
    [ "$DB_BACKEND" = "postgresql" ] && default_choice=2
    prompt db_choice "Choose backend" "$default_choice"
    case "$db_choice" in
        2) DB_BACKEND="postgresql" ;;
        *) DB_BACKEND="sqlite"; DB_PATH="${STATE_DIR}/turnstone.db" ;;
    esac

    local jwt_secret="$existing_secret"
    if [ -z "$jwt_secret" ]; then
        jwt_secret="$(openssl rand -hex 32)"
        info "Generated a new JWT secret."
    else
        ok "Reusing existing JWT secret from ${CONFIG_FILE}."
    fi

    local db_url="" pg_password=""
    if [ "$DB_BACKEND" = "postgresql" ]; then
        setup_local_postgres
        pg_password="$(cat "${CONFIG_DIR}/.pg_password" 2>/dev/null || true)"
        db_url="postgresql+psycopg://turnstone:${pg_password}@127.0.0.1:5432/turnstone"
    fi

    # --- write config.toml --------------------------------------------------
    info "Writing ${CONFIG_FILE} ..."
    {
        echo "# Turnstone configuration — managed by turnstone-lxc.sh"
        echo "# Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo
        echo "[auth]"
        echo "jwt_secret = \"${jwt_secret}\""
        echo
        echo "[database]"
        if [ "$DB_BACKEND" = "postgresql" ]; then
            echo "backend = \"postgresql\""
            echo "url = \"${db_url}\""
        else
            echo "backend = \"sqlite\""
            echo "path = \"${DB_PATH}\""
        fi
        echo
        echo "# Model backends: add them from the console UI (Models tab),"
        echo "# or as [models.<alias>] sections here. See:"
        echo "# https://github.com/turnstonelabs/turnstone/blob/main/turnstone.example.toml"
    } > "$CONFIG_FILE"
    chown root:turnstone "$CONFIG_FILE"
    chmod 640 "$CONFIG_FILE"  # group (turnstone) must be able to read it
    ok "Configuration written to ${CONFIG_FILE}"
}

setup_local_postgres() {
    info "Installing PostgreSQL (local)..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq postgresql >/dev/null \
        || die "Failed to install PostgreSQL."
    systemctl enable --now postgresql >/dev/null || die "PostgreSQL failed to start."
    local pg_password
    if [ -f "${CONFIG_DIR}/.pg_password" ]; then
        pg_password="$(cat "${CONFIG_DIR}/.pg_password")"
        ok "Reusing existing PostgreSQL password."
    else
        pg_password="$(openssl rand -hex 16)"
        runuser -u postgres -- psql -qc "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='turnstone') THEN CREATE ROLE turnstone LOGIN PASSWORD '${pg_password}'; ELSE ALTER ROLE turnstone LOGIN PASSWORD '${pg_password}'; END IF; END \$\$;" \
            || die "Failed to create PostgreSQL role."
        runuser -u postgres -- psql -tc "SELECT 1 FROM pg_database WHERE datname='turnstone'" | grep -q 1 \
            || runuser -u postgres -- psql -qc "CREATE DATABASE turnstone OWNER turnstone" \
            || die "Failed to create PostgreSQL database."
        ok "PostgreSQL role + database ready."
    fi
    # Keep the password where the installer can find it; config.toml is 0640.
    mkdir -p "$CONFIG_DIR"
    echo "$pg_password" > "${CONFIG_DIR}/.pg_password"
    chown root:turnstone "${CONFIG_DIR}/.pg_password"
    chmod 600 "${CONFIG_DIR}/.pg_password"
}

# ============================================================================
# Install
# ============================================================================
ensure_user() {
    id "$APP_USER" >/dev/null 2>&1 && return 0
    useradd --system --no-create-home --shell /usr/sbin/nologin "$APP_USER" \
        || die "Failed to create system user ${APP_USER}."
}

create_user() {
    local existed=0
    id "$APP_USER" >/dev/null 2>&1 && existed=1
    ensure_user
    if [ "$existed" -eq 1 ]; then
        ok "System user ${APP_USER} already exists."
    else
        ok "Created system user ${APP_USER}."
    fi
    install -d -m 750 -o root -g "$APP_USER" "$CONFIG_DIR"
    install -d -m 750 -o "$APP_USER" -g "$APP_USER" "$STATE_DIR"
    install -d -m 750 -o "$APP_USER" -g "$APP_USER" "$LOGS_DIR"
    install -d -m 750 -o "$APP_USER" -g "$APP_USER" "${STATE_DIR}/workspace"
}

setup_venv() {
    local target_version="${1:-}"
    local req="turnstone"
    [ -n "$target_version" ] && req="turnstone==${target_version}"

    if [ ! -d "$APP_VENV" ]; then
        info "Creating Python ${UV_PYTHON} venv at ${APP_VENV} (uv downloads a managed interpreter if needed)..."
        "$UV_BIN" venv "$APP_VENV" --python "$UV_PYTHON" >/dev/null \
            || die "Failed to create venv."
    fi
    info "Installing ${req} ..."
    "$UV_BIN" pip install --python "${APP_VENV}/bin/python" --quiet "$req" \
        || die "Failed to install ${req}."
    chown -R "$APP_USER":"$APP_USER" "$APP_VENV"
    ok "Installed: $(current_version)"
}

current_version() {
    "$UV_BIN" pip show --python "${APP_VENV}/bin/python" turnstone 2>/dev/null \
        | awk '/^Version:/ {print $2}' || echo "unknown"
}

latest_version() {
    # .info.version is the latest stable (non-prerelease) release on PyPI
    curl -fsSL "$PYPI_JSON" | jq -r '.info.version' 2>/dev/null || echo ""
}

# ============================================================================
# systemd units (modeled on upstream deploy/systemd, parameterized)
# ============================================================================
write_units() {
    info "Writing systemd slice + units..."

    cat > "$SLICE_FILE" <<'EOF'
[Unit]
Description=Turnstone services slice (console + server)
Documentation=https://github.com/turnstonelabs/turnstone
Before=slices.target

[Slice]
MemoryHigh=70%
MemoryMax=85%
TasksMax=16384
EOF

    cat > "$CONSOLE_UNIT" <<EOF
[Unit]
Description=Turnstone console (cluster dashboard + ACME)
Documentation=${DOC_URL}
After=network.target postgresql.service
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=exec
User=${APP_USER}
Group=${APP_USER}

Environment=TURNSTONE_CONFIG=${CONFIG_FILE}
Environment=TURNSTONE_LOG_LEVEL=info
Slice=turnstone.slice

StateDirectory=turnstone
StateDirectoryMode=0750
LogsDirectory=turnstone
LogsDirectoryMode=0750
WorkingDirectory=${STATE_DIR}

ExecStart=${APP_VENV}/bin/turnstone-console --host 0.0.0.0 --port ${CONSOLE_PORT}

Restart=on-failure
RestartSec=5s
TimeoutStartSec=120
TimeoutStopSec=30
KillSignal=SIGTERM
KillMode=mixed

# --- Resource limits ---
LimitNOFILE=65535
LimitNPROC=8192
TasksMax=8192
LimitCORE=0

# --- Hardening ---
NoNewPrivileges=true
CapabilityBoundingSet=
AmbientCapabilities=
UMask=0027
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
LockPersonality=true
MemoryDenyWriteExecute=true
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @mount

StandardOutput=journal
StandardError=journal
SyslogIdentifier=turnstone-console

[Install]
WantedBy=multi-user.target
EOF

    cat > "$SERVER_UNIT" <<EOF
[Unit]
Description=Turnstone server (chat workstreams + LLM gateway)
Documentation=${DOC_URL}
After=network.target turnstone-console.service postgresql.service
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=exec
User=${APP_USER}
Group=${APP_USER}

# Secrets live in config.toml — kept out of os.environ so a
# prompt-injected tool can't dump them via \`env\`.
Environment=TURNSTONE_CONFIG=${CONFIG_FILE}
Environment=TURNSTONE_LOG_LEVEL=info
Slice=turnstone.slice

# Per-host node identity + cluster wiring live in node.conf.
EnvironmentFile=-${DROPIN_DIR}/node.conf

StateDirectory=turnstone
StateDirectoryMode=0750
LogsDirectory=turnstone
LogsDirectoryMode=0750
WorkingDirectory=${STATE_DIR}

ExecStart=${APP_VENV}/bin/turnstone-server --host 0.0.0.0 --port ${SERVER_PORT}

Restart=on-failure
RestartSec=5s
TimeoutStartSec=120
TimeoutStopSec=30
KillSignal=SIGTERM
KillMode=mixed

# --- Resource limits ---
LimitNOFILE=65535
LimitNPROC=8192
TasksMax=8192
LimitCORE=0

# --- Hardening ---
NoNewPrivileges=true
CapabilityBoundingSet=
AmbientCapabilities=
UMask=0027
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
LockPersonality=true
MemoryDenyWriteExecute=true
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @mount

StandardOutput=journal
StandardError=journal
SyslogIdentifier=turnstone-server

[Install]
WantedBy=multi-user.target
EOF

    install -d "$DROPIN_DIR"
    cat > "${DROPIN_DIR}/node.conf" <<EOF
# Node identity + cluster wiring — written by turnstone-lxc.sh.
# Not secrets: the JWT secret + DB credentials live in ${CONFIG_FILE}.
[Service]
Environment=TURNSTONE_NODE_ID=${NODE_ID}
Environment=TURNSTONE_ADVERTISE_URL=${ADVERTISE_URL}
Environment=TURNSTONE_CONSOLE_URL=http://127.0.0.1:${CONSOLE_PORT}
Environment=TURNSTONE_ACME_EXTERNAL_URL=http://127.0.0.1:${CONSOLE_PORT}/acme
EOF

    systemctl daemon-reload || die "systemctl daemon-reload failed."
    ok "Units written and reloaded."
}

create_services() {
    systemctl enable turnstone-console.service turnstone-server.service >/dev/null \
        || die "Failed to enable services."
    ok "Services enabled."
}

create_first_admin() {
    local choice username name password password2
    tread -r -p "$(echo -e "${YELLOW}?> Create the first admin user now? [Y/n]: ${NC}")" choice
    [ "${choice,,}" = "n" ] && { info "Skipped — you can create one later with: ${APP_VENV}/bin/turnstone-admin create-admin"; return 0; }
    prompt_required username "Admin username"
    prompt name "Display name" "$username"
    while true; do
        tread -r -s -p "$(echo -e "${YELLOW}?> Admin password: ${NC}")" password; echo
        tread -r -s -p "$(echo -e "${YELLOW}?> Confirm password: ${NC}")" password2; echo
        [ -n "$password" ] && [ "$password" = "$password2" ] && break
        warn "Passwords empty or do not match — try again."
    done
    TURNSTONE_CONFIG="$CONFIG_FILE" "${APP_VENV}/bin/turnstone-admin" \
        create-admin --username "$username" --name "$name" --password "$password" \
        || warn "Admin creation failed — you can retry from the console UI."
    ok "Admin user '${username}' created."
}

run_install() {
    echo
    info "Installing ${APP_NAME} (latest stable from PyPI) ..."
    check_environment
    load_env
    setup_deps
    [ -z "$ADVERTISE_URL" ] && ADVERTISE_URL="http://$(container_ip):${SERVER_PORT}"
    create_user
    generate_config
    save_env
    setup_venv ""
    write_units
    create_services
    start_services
    sleep 3
    health_check
    echo
    local ip
    ip="$(container_ip)"
    echo -e "${GREEN}============================================================${NC}"
    ok "${APP_NAME} is installed and running."
    echo
    echo -e "  Dashboard:    ${BLUE}http://${ip}:${CONSOLE_PORT}${NC}"
    echo -e "  Node API:     ${BLUE}http://${ip}:${SERVER_PORT}/v1${NC}"
    echo -e "  Config:       ${CONFIG_FILE}"
    echo -e "  Logs:         journalctl -u turnstone-console -u turnstone-server -f"
    echo
    echo -e "  Next: open the dashboard, sign in as admin, and add a model"
    echo -e "  backend (Models tab) — e.g. a local vLLM/llama.cpp endpoint."
    echo -e "============================================================"
}

# ============================================================================
# Service management
# ============================================================================
start_services() {
    info "Starting ${APP_NAME} services..."
    [ "$DB_BACKEND" = "postgresql" ] && systemctl start postgresql.service 2>/dev/null
    systemctl start turnstone-console.service || die "turnstone-console failed to start (journalctl -u turnstone-console)."
    systemctl start turnstone-server.service || die "turnstone-server failed to start (journalctl -u turnstone-server)."
    ok "Services started."
}

stop_services() {
    info "Stopping ${APP_NAME} services..."
    systemctl stop turnstone-server.service
    systemctl stop turnstone-console.service
    ok "Services stopped."
}

restart_services() {
    info "Restarting ${APP_NAME} services..."
    systemctl restart turnstone-console.service || die "turnstone-console restart failed."
    systemctl restart turnstone-server.service || die "turnstone-server restart failed."
    ok "Services restarted."
}

status() {
    echo
    if installed; then
        echo -e "${BLUE}Installed version:${NC} $(current_version)   $(yellow_stable)"
        echo
    else
        warn "${APP_NAME} is not installed (menu option 1)."
        echo
    fi
    systemctl status turnstone-console.service --no-pager -l | sed -n 1,6p
    echo
    systemctl status turnstone-server.service --no-pager -l | sed -n 1,6p
    echo
    health_check
}

yellow_stable() {
    local latest
    latest="$(latest_version)"
    [ -z "$latest" ] && return 0
    local cur
    cur="$(current_version)"
    if [ "$cur" != "$latest" ]; then
        echo "  ${YELLOW}(upstream stable: ${latest} — use menu option 2 to update)${NC}"
    fi
}

health_one() {
    local name="$1" port="$2" okc
    local url="http://127.0.0.1:${port}/health"
    if okc="$(curl -fsS -m 5 "$url" 2>/dev/null)"; then
        ok "health ${name} :${port} — ${okc:-ok}"
    else
        warn "health ${name} :${port} — not responding (still starting, or stopped)"
    fi
}

health_check() {
    health_one "console" "$CONSOLE_PORT"
    health_one "server"  "$SERVER_PORT"
}

logs() {
    echo
    info "Last 100 lines (Ctrl+C to return to menu):"
    echo
    journalctl -u turnstone-console.service -u turnstone-server.service -n 100 --no-pager -l
    echo
    tread -r -p "$(echo -e "${YELLOW}?> Follow logs live? [y/N]: ${NC}")" choice
    if [ "${choice,,}" = "y" ]; then
        journalctl -u turnstone-console.service -u turnstone-server.service -f
    fi
}

# ============================================================================
# Update / uninstall
# ============================================================================
update() {
    check_environment
    installed || die "Nothing installed — use menu option 1 first."
    load_env
    setup_deps
    local latest current
    latest="$(latest_version)"
    [ -z "$latest" ] && die "Could not reach PyPI to check the latest version."
    current="$(current_version)"
    echo
    info "Installed: ${current}   |   Latest stable: ${latest}"
    if [ "$current" = "$latest" ]; then
        ok "Already up to date."
        return 0
    fi
    local choice
    tread -r -p "$(echo -e "${YELLOW}?> Update ${APP_NAME} to ${latest}? [Y/n]: ${NC}")" choice
    [ "${choice,,}" = "n" ] && { info "Update cancelled."; return 0; }
    setup_venv "$latest"
    write_units
    restart_services
    sleep 3
    health_check
    echo
    ok "Updated ${APP_NAME}: ${current} -> $(current_version)"
}

uninstall() {
    echo
    warn "This will remove the ${APP_NAME} services, venv and config."
    local answer
    tread -r -p "$(echo -e "${YELLOW}?> Type 'yes' to continue: ${NC}")" answer
    [ "$answer" = "yes" ] || { info "Uninstall cancelled."; return 0; }

    local remove_data="n"
    if [ -d "$STATE_DIR" ]; then
        warn "Data in ${STATE_DIR} (SQLite database, workstream history) will be DELETED."
        tread -r -p "$(echo -e "${YELLOW}?> Remove data too? [y/N]: ${NC}")" remove_data
    fi

    info "Stopping and disabling services..."
    systemctl stop turnstone-server.service 2>/dev/null
    systemctl stop turnstone-console.service 2>/dev/null
    systemctl disable turnstone-server.service turnstone-console.service >/dev/null 2>&1
    rm -f "$CONSOLE_UNIT" "$SERVER_UNIT" "$SLICE_FILE"
    rm -rf "$DROPIN_DIR"
    systemctl daemon-reload

    info "Removing files..."
    rm -rf "$APP_VENV"
    [ -d "$CONFIG_DIR" ] && rm -rf "$CONFIG_DIR"
    [ -d "$LOGS_DIR" ] && rm -rf "$LOGS_DIR"
    if [ "$remove_data" = "y" ] || [ ! -d "$STATE_DIR" ]; then
        rm -rf "$STATE_DIR"
    else
        ok "Data kept in ${STATE_DIR} (remove it manually if you're sure)."
    fi
    userdel "$APP_USER" 2>/dev/null
    [ "$DB_BACKEND" = "postgresql" ] && warn "Local PostgreSQL was left in place (and its turnstone role/DB). Remove with: apt-get remove --purge postgresql if unwanted."
    ok "Uninstall complete."
}

# ============================================================================
# Menu
# ============================================================================
banner() {
    clear
    echo -e "${BLUE}"
    cat <<'ART'
   ___  __ _ _ _  ___    ___  _____   ___ _  _ _  _ _ _
  / __|/_/ | | |/ __|  / _ \|_   _|  / __| \| | \| | |
  \__ \  _| | | | (__  | (_) | |    | (__ | .` | .` | |__
  |___|/___|_|_|\___|  \___/ |_|     \___|_|\_|_|\_|____|
ART
    echo -e "${NC}"
    echo -e "  ${GREEN}${APP_NAME}${NC} — self-hosted AI agent orchestration — LXC installer"
    echo -e "  Repo: ${GITHUB_REPO}   |   Installed: $(installed && current_version || echo 'not installed')"
    echo
}

main_menu() {
    local choice
    banner
    echo -e "   ${GREEN}1${NC}) Install ${APP_NAME}          (or finish an interrupted install)"
    echo -e "   ${GREEN}2${NC}) Update ${APP_NAME}"
    echo -e "   ${GREEN}3${NC}) Configure ${APP_NAME}        (ports, node ID, database)"
    echo -e "   ${GREEN}4${NC}) Start ${APP_NAME}"
    echo -e "   ${GREEN}5${NC}) Stop ${APP_NAME}"
    echo -e "   ${GREEN}6${NC}) Restart ${APP_NAME}"
    echo -e "   ${GREEN}7${NC}) ${APP_NAME} Logs"
    echo -e "   ${GREEN}8${NC}) ${APP_NAME} Status"
    echo -e "   ${GREEN}9${NC}) Uninstall ${APP_NAME}"
    echo -e "   ${GREEN}0${NC}) Exit"
    echo
    tread -r -p "$(echo -e "${BLUE}Enter choice [0-9]: ${NC}")" choice || { echo; exit 0; }  # EOF: not interactive
    case "$choice" in
        1) run_install; back_to_menu "Install" ;;
        2) update;  back_to_menu "Update" ;;
        3) configure; back_to_menu "Configure" ;;
        4) check_environment; start_services; back_to_menu "Start" ;;
        5) check_environment; stop_services; back_to_menu "Stop" ;;
        6) check_environment; restart_services; back_to_menu "Restart" ;;
        7) check_environment; logs; back_to_menu "Logs" ;;
        8) check_environment; status; back_to_menu "Status" ;;
        9) check_environment; uninstall; back_to_menu "Uninstall" ;;
        0) echo -e "\n${GREEN}Goodbye!${NC}\n"; exit 0 ;;
        *) warn "Invalid choice."; sleep 2 ;;
    esac
}

back_to_menu() {
    echo
    local answer
    tread -r -p "$(echo -e "${BLUE}Press Enter to return to menu (or 'q' to quit): ${NC}")" answer || exit 0  # EOF
    if [ "$answer" = "q" ] || [ "$answer" = "Q" ]; then
        echo -e "\n${GREEN}Goodbye!${NC}\n"
        exit 0
    fi
    main_menu
}

configure() {
    check_environment
    installed || warn "Not installed yet — configuration will be applied on install."
    load_env
    generate_config
    save_env
    if installed; then
        write_units
        restart_services
        sleep 3
        health_check
        ok "Configuration applied."
    else
        ok "Configuration saved — run option 1 to install."
    fi
}

# ============================================================================
# Entry point
# ============================================================================
case "${1:-menu}" in
    install)   run_install ;;
    update)    update ;;
    configure) configure ;;
    start)     check_environment; start_services ;;
    stop)      check_environment; stop_services ;;
    restart)   check_environment; restart_services ;;
    status)    check_environment; status ;;
    logs)      check_environment; logs ;;
    uninstall) check_environment; uninstall ;;
    menu|"")   main_menu ;;
    *)
        err "Unknown action: $1"
        echo "Actions: install | update | configure | start | stop | restart | status | logs | uninstall | menu"
        exit 1
        ;;
esac
