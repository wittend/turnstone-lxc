#!/usr/bin/env bash
#
# make-container.sh  (host-side, community-scripts.org style)
#
# Creates the LXC container that will run Turnstone, on a Proxmox VE host.
# Run as ROOT on the PVE host (it needs pct + pvesm):
#
#   # One-liner (from a terminal on the PVE host; needs sudo):
#   curl -fsSL https://raw.githubusercontent.com/wittend/turnstone-lxc/main/make-container.sh | sudo bash
#
#   ...or the classic way:
#   scp make-container.sh turnstone-lxc.sh pve:~/
#   ssh pve
#   sudo bash ~/make-container.sh
#
# It picks a template, creates the container, boots it, waits for the IP,
# optionally injects your SSH public key, and copies turnstone-lxc.sh in.
# Then it prints the ssh command — log in and run `bash turnstone-lxc.sh`
# for the in-container installer menu.
#
# Requires: Proxmox VE (pct, pvesm), an SSH client, and turnstone-lxc.sh
# in the same directory as this script (for the copy-in step; fetched
# automatically from GitHub when run via the curl one-liner).
#
set -o pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; BLUE='\033[0;34m'; NC='\033[0m'
err()  { echo -e "${RED}Error: $*${NC}" >&2; }
info() { echo -e "${BLUE}[*] $*${NC}"; }
ok()   { echo -e "${GREEN}[+] $*${NC}"; }
warn() { echo -e "${YELLOW}[!] $*${NC}"; }
die()  { err "$*"; exit 1; }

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

prompt() { # prompt VAR "Question" [default]
    local __var="$1" __question="$2" __default="${3:-}" __input
    if [ -n "$__default" ]; then
        tread -r -p "$(echo -e "${YELLOW}?> ${__question} [${__default}]: ${NC}")" __input
        printf -v "$__var" '%s' "${__input:-$__default}"
    else
        tread -r -p "$(echo -e "${YELLOW}?> ${__question}: ${NC}")" __input
        printf -v "$__var" '%s' "$__input"
    fi
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER="${SCRIPT_DIR}/turnstone-lxc.sh"

check_root() {
    [ "$(id -u)" -eq 0 ] || die "Run this as root on the Proxmox VE host (sudo bash $0)."
    command -v pct >/dev/null 2>&1 || die "pct not found — is this a Proxmox VE host?"
    command -v pvesm >/dev/null 2>&1 || die "pvesm not found."
}

list_templates() {
    # Prints "store<TAB>template-name" lines for every template on the host.
    # PVE 9: no `pvesm template` subcommand — enumerate via `pvesm list <store>`.
    local store vol
    while read -r store; do
        [ -n "$store" ] || continue
        while read -r vol; do
            printf '%s\t%s\n' "$store" "${vol##*/}"
        done < <(pvesm list "$store" 2>/dev/null | awk '$3=="vztmpl" {print $1}')
    done < <(pvesm status 2>/dev/null | awk 'NR>1 {print $1}')
}


pick_template() {
    local list
    list="$(list_templates)"
    [ -n "$list" ] || die "No vztemplates found on any storage. Download one first (Datacenter → Template VMs, or: pveam update && pveam download ...)."
    echo
    info "Available templates:"
    local i=1
    local -a stores=() names=()
    while IFS=$'\t' read -r s n; do
        stores[i]="$s"; names[i]="$n"
        echo -e "    ${GREEN}${i}${NC}) ${s}:vztmpl/${n}"
        i=$((i+1))
    done <<< "$list"
    # Default: newest debian-13 standard, else first
    local choice=1 d
    for d in "${!names[@]}"; do
        [[ "${names[d]}" == *debian-13-standard* ]] && choice=$d && break
    done
    prompt choice "Template" "$choice"
    TEMPLATE_STORE="${stores[choice]}"
    TEMPLATE_NAME="${names[choice]}"
    [ -n "$TEMPLATE_NAME" ] || die "Invalid template choice."
    ok "Template: ${TEMPLATE_STORE}:vztmpl/${TEMPLATE_NAME}"
}

next_vmid() {
    pct list 2>/dev/null | awk 'NR>1 {print $1+0}' | sort -n | tail -1 | awk '{print $1+10}'
    # keep a gap so it does not collide with the running fleet's decade
}

create_container() {
    echo
    info "Container options (press Enter to accept [brackets])"
    prompt VMID     "VMID" "$(next_vmid)"
    prompt HOSTNAME "Hostname" "turnstone"
    if [ -z "$STORE" ]; then echo; pvesm status; fi
    prompt STORE "Root disk storage (Name column, must list 'rootfs' in Content)" ""
    [ -n "$STORE" ] || die "No storage chosen."
    prompt SIZE     "Root disk size (GiB)" "10"
    prompt MEMORY   "Memory (MiB)" "2048"
    prompt CORES    "CPU cores" "2"
    prompt UNPRIV   "Unprivileged container? [y/N]" "y"
    prompt BRIDGE   "Network bridge" "vmbr0"
    prompt IP       "Static IP with prefix (e.g. 10.0.0.244/23), or 'dhcp'" ""
    prompt NAMESERVER "Nameservers (space separated)" "1.1.1.1 8.8.8.8"
    prompt SEARCHDOM  "Search domain (optional)" ""

    local args=(create "$VMID" "${TEMPLATE_STORE}:vztmpl/${TEMPLATE_NAME}") confirm=""
    args+=(--hostname "$HOSTNAME")
    args+=(--memory "$MEMORY" --cores "$CORES")
    case "$IP" in
        dhcp) args+=(--net0 "name=eth0,bridge=${BRIDGE},type=veth,firewall=1") ;;
        *)    local gw="${IP%%/*}"
             gw="${gw%.*}.1"
             args+=(--net0 "name=eth0,bridge=${BRIDGE},type=veth,firewall=1,gw=${gw},ip=${IP}")
             [ -n "$NAMESERVER" ] && args+=(--nameserver "$NAMESERVER") ;;
    esac
    [ -n "$SEARCHDOM" ] && args+=(--searchdomain "$SEARCHDOM")
    args+=(--rootfs "${STORE}:${SIZE}")
    if [ "${UNPRIV,,}" = "y" ]; then
        args+=(--unprivileged 1 --features nesting=1)
    fi
    args+=(--ostype debian --onboot 1 --tags turnstone)

    echo
    info "pct ${args[*]}"
    tread -r -p "$(echo -e "${YELLOW}?> Create it? [Y/n]: ${NC}")" confirm
    [ "${confirm,,}" = "n" ] && die "Aborted."
    pct "${args[@]}" || die "pct create failed."
    ok "Container ${VMID} (${HOSTNAME}) created."
}

wait_for_ip() {
    [ "$IP" = "dhcp" ] && { warn "DHCP container — find its IP in the bridge's DHCP lease list."; return 0; }
    local ip="${IP%/*}" n
    info "Waiting for ${ip} to come up..."
    for ((n=0; n<45; n++)); do
        ping -c1 -W1 "$ip" >/dev/null 2>&1 && { ok "Container is up at ${ip}."; return 0; }
        sleep 2
    done
    die "Timed out waiting for ${ip} (check: journal via pct enter ${VMID})."
}

inject_key() {
    local choice keyfile
    tread -r -p "$(echo -e "${YELLOW}?> Inject an SSH public key into the container root? [Y/n]: ${NC}")" choice
    [ "${choice,,}" = "n" ] && return 0
    prompt keyfile "Path to public key (on THIS host)" "${HOME}/.ssh/id_ed25519.pub"
    [ -r "$keyfile" ] || die "Cannot read ${keyfile}."
    pct exec "$VMID" -- sh -c "mkdir -p /root/.ssh && chmod 700 /root/.ssh"
    pct exec "$VMID" -- sh -c "touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys"
    if ! pct exec "$VMID" -- grep -qF "$(cat "$keyfile")" /root/.ssh/authorized_keys; then
        pct exec "$VMID" -- sh -c 'cat >> /root/.ssh/authorized_keys' < "$keyfile"
    fi
    ok "SSH key injected."
}

copy_installer() {
    # When piped in via curl there is no sibling file — fetch it from GitHub.
    if [ ! -r "$INSTALLER" ]; then
        local url="https://raw.githubusercontent.com/wittend/turnstone-lxc/main/turnstone-lxc.sh"
        info "Fetching turnstone-lxc.sh from GitHub..."
        INSTALLER="$(mktemp /tmp/turnstone-lxc.sh.XXXXXX)"
        curl -fsSL "$url" -o "$INSTALLER" \
            || { warn "Could not fetch the installer — copy it in manually later."; return 0; }
    fi
    info "Copying turnstone-lxc.sh into the container..."
    pct exec "$VMID" -- sh -c 'cat > /root/turnstone-lxc.sh && chmod +x /root/turnstone-lxc.sh' < "$INSTALLER" \
        || die "Could not copy the installer in."
    ok "Installed to /root/turnstone-lxc.sh in the container."
}

main_menu() {
    clear
    local again=""
    echo -e "${BLUE}"
    cat <<'ART'
   ___ _  _ _  _ _ _   ___ _  _ ___  ___   ___  _  _
  / __| \| | \| | | | / __| |/ | __|/ _ \ / _ \| \| |
  \__ \ .` | .` | | | \__ \ .` | _| (_) | (_) | .` |
  |___|_|\_|_|\_|____| |___|_|\_|___|\___/ \___/|_|\_|
ART
    echo -e "${NC}"
    echo -e "  ${GREEN}Turnstone LXC container creator${NC} (Proxmox VE host)"
    echo
    echo -e "   ${GREEN}1${NC}) Create a container for Turnstone"
    echo -e "   ${GREEN}2${NC}) List available templates"
    echo -e "   ${GREEN}0${NC}) Exit"
    echo
    local choice
    tread -r -p "$(echo -e "${BLUE}Enter choice [0-2]: ${NC}")" choice || { echo; exit 0; }  # EOF: not interactive
    case "$choice" in
        1) check_root
           pick_template
           create_container
           pct start "$VMID" || die "pct start ${VMID} failed."
           wait_for_ip
           inject_key
           copy_installer
           echo
           echo -e "${GREEN}============================================================${NC}"
           ok "Done. Now:"
           echo
           echo -e "  ${BLUE}ssh root@${IP}${NC}        ${GREEN}# or root@<container-ip>${NC}"
           echo -e "  ${BLUE}bash turnstone-lxc.sh${NC} ${GREEN}# in-container installer menu${NC}"
           echo -e "============================================================"
           echo
           tread -r -p "$(echo -e "${BLUE}Press Enter to return to menu (or 'q' to quit): ${NC}")" again
           [ "$again" = "q" ] && exit 0
           main_menu
           ;;
        2) check_root; list_templates | sed 's/\t/  /' | sed 's/^/   /'
           tread -r -p "$(echo -e "${BLUE}Press Enter to return to menu: ${NC}")" _
           main_menu
           ;;
        0) echo -e "\n${GREEN}Goodbye!${NC}\n"; exit 0 ;;
        *) warn "Invalid choice."; sleep 2; main_menu ;;
    esac
}

case "${1:-menu}" in
    menu|"") main_menu ;;
    list-templates) check_root; list_templates | sed 's/\t/  /' ;;
    *) err "Unknown action: $1"; echo "Actions: menu | list-templates"; exit 1 ;;
esac
