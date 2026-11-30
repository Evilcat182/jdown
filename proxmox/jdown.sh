#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  jdown — Proxmox VE LXC installer
#
#  Run on the Proxmox VE host (as root):
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/Evilcat182/jdown/proxmox_lxc/proxmox/jdown.sh)"
#
#  Creates an unprivileged Debian LXC with Docker, /dev/net/tun passed through,
#  clones this repository to /opt/jdown and starts the stack.
#
#  Every prompt can be skipped by exporting the matching variable first, e.g.
#    var_ctid=210 var_ram=6144 var_vpn_user=xxx var_vpn_pass=yyy bash jdown.sh
#  See the README (section "Proxmox LXC") for the full list.
# ─────────────────────────────────────────────────────────────────────────────
set -Eeuo pipefail

APP="jdown"
JDOWN_REPO="${JDOWN_REPO:-https://github.com/Evilcat182/jdown.git}"
JDOWN_BRANCH="${JDOWN_BRANCH:-proxmox_lxc}"
JDOWN_RAW="${JDOWN_RAW:-https://raw.githubusercontent.com/Evilcat182/jdown/${JDOWN_BRANCH}/proxmox}"

# ── Defaults (override with var_* environment variables) ────────────────────
CT_ID="${var_ctid:-}"
CT_HOSTNAME="${var_hostname:-jdown}"
CT_CORES="${var_cpu:-4}"
CT_RAM="${var_ram:-4096}"
CT_SWAP="${var_swap:-512}"
CT_DISK="${var_disk:-20}"
CT_OS_VERSION="${var_version:-}"          # 13 or 12, empty = newest available
CT_BRIDGE="${var_bridge:-vmbr0}"
CT_IP="${var_ip:-dhcp}"                   # dhcp or CIDR, e.g. 192.168.1.50/24
CT_GW="${var_gateway:-}"
CT_VLAN="${var_vlan:-}"
CT_DNS="${var_dns:-}"
CT_ONBOOT="${var_onboot:-1}"
CT_STORAGE="${var_storage:-}"             # rootfs storage
TMPL_STORAGE="${var_template_storage:-}"  # template storage
CT_PASSWORD="${var_password:-}"           # empty = console autologin only
HOST_DOWNLOADS="${var_downloads:-}"       # host path bind-mounted to /data/downloads
HOST_MOVIES="${var_movies:-}"             # host path bind-mounted to /data/movies
HOST_SERIES="${var_series:-}"             # host path bind-mounted to /data/series
VPN_USER="${var_vpn_user:-}"
VPN_PASS="${var_vpn_pass:-}"

# Unprivileged CTs map container uid 1000 (used by all containers in the stack)
# to this host uid.
HOST_UID_1000=101000

# ── Output helpers ──────────────────────────────────────────────────────────
YW=$'\033[33m'; GN=$'\033[1;92m'; RD=$'\033[01;31m'; BL=$'\033[36m'; CL=$'\033[m'; BLD=$'\033[1m'
msg_info()  { echo -e " ${YW}…${CL} $*"; }
msg_ok()    { echo -e " ${GN}✓${CL} $*"; }
msg_warn()  { echo -e " ${YW}!${CL} $*"; }
msg_error() { echo -e " ${RD}✗ $*${CL}" >&2; }
die()       { msg_error "$*"; exit 1; }

TMP_ENV=""
TMP_INSTALL=""
cleanup() { rm -f -- ${TMP_ENV:+"$TMP_ENV"} ${TMP_INSTALL:+"$TMP_INSTALL"}; return 0; }
trap cleanup EXIT
trap 'msg_error "Failed in line $LINENO: $BASH_COMMAND"' ERR

header() {
  clear 2>/dev/null || true
  cat <<'EOF'
       _     _
      (_) __| | _____      ___ __
      | |/ _` |/ _ \ \ /\ / / '_ \
      | | (_| | (_) \ V  V /| | | |
     _/ |\__,_|\___/ \_/\_/ |_| |_|
    |__/   JDownloader + VPN + jbot — Proxmox LXC

EOF
}

# ── whiptail wrappers ───────────────────────────────────────────────────────
WT_TITLE="jdown LXC"
wt_input() {   # $1 prompt, $2 default → stdout
  whiptail --backtitle "Proxmox VE — $APP" --title "$WT_TITLE" \
    --inputbox "$1" 10 70 "$2" 3>&1 1>&2 2>&3 || die "Aborted by user"
}
wt_pass() {
  whiptail --backtitle "Proxmox VE — $APP" --title "$WT_TITLE" \
    --passwordbox "$1" 10 70 3>&1 1>&2 2>&3 || die "Aborted by user"
}
wt_yesno() {
  whiptail --backtitle "Proxmox VE — $APP" --title "$WT_TITLE" --yesno "$1" 12 70
}

# ── Checks ──────────────────────────────────────────────────────────────────
preflight() {
  [[ $EUID -eq 0 ]] || die "Run this script as root on the Proxmox VE host."
  command -v pveversion >/dev/null 2>&1 || die "pveversion not found — this is not a Proxmox VE host."
  command -v pct >/dev/null 2>&1 || die "pct not found — this is not a Proxmox VE host."
  command -v whiptail >/dev/null 2>&1 || die "whiptail is missing (apt install whiptail)."
  [[ "$(dpkg --print-architecture)" == "amd64" ]] || die "Only amd64 is supported (the container images are amd64)."
  local ver
  ver="$(pveversion | grep -oP 'pve-manager/\K[0-9]+' || echo 0)"
  (( ver >= 8 )) || die "Proxmox VE 8 or newer is required (found: $(pveversion))."
  msg_ok "Proxmox VE $(pveversion | grep -oP 'pve-manager/\K[0-9.]+') detected"
}

# ── Storage selection ───────────────────────────────────────────────────────
pick_storage() {   # $1 content type (rootdir|vztmpl), $2 label → stdout
  local content="$1" label="$2" list=() line name type free
  while read -r line; do
    name="$(awk '{print $1}' <<<"$line")"
    type="$(awk '{print $2}' <<<"$line")"
    free="$(awk '{printf "%.1fG", $6/1024/1024}' <<<"$line")"
    list+=("$name" "$type, ${free} free")
  done < <(pvesm status -content "$content" 2>/dev/null | awk 'NR>1 && $3=="active"')
  (( ${#list[@]} > 0 )) || die "No active storage with content '$content' found."
  if (( ${#list[@]} == 2 )); then
    echo "${list[0]}"; return
  fi
  whiptail --backtitle "Proxmox VE — $APP" --title "$WT_TITLE" \
    --menu "Select the storage for the $label:" 16 70 6 "${list[@]}" 3>&1 1>&2 2>&3 \
    || die "Aborted by user"
}

# ── Settings dialogs ────────────────────────────────────────────────────────
advanced_settings() {
  CT_ID="$(wt_input "Container ID" "$CT_ID")"
  CT_HOSTNAME="$(wt_input "Hostname" "$CT_HOSTNAME")"
  CT_CORES="$(wt_input "CPU cores" "$CT_CORES")"
  CT_RAM="$(wt_input "RAM in MiB" "$CT_RAM")"
  CT_SWAP="$(wt_input "Swap in MiB" "$CT_SWAP")"
  CT_DISK="$(wt_input "Disk size in GB (Docker images need ~5 GB, plus downloads unless bind-mounted)" "$CT_DISK")"
  CT_BRIDGE="$(wt_input "Network bridge" "$CT_BRIDGE")"
  CT_IP="$(wt_input "IPv4 address in CIDR notation (e.g. 192.168.1.50/24), or dhcp" "$CT_IP")"
  if [[ "$CT_IP" != "dhcp" ]]; then
    CT_GW="$(wt_input "Gateway IP" "$CT_GW")"
  fi
  CT_VLAN="$(wt_input "VLAN tag (empty = none)" "$CT_VLAN")"
  CT_DNS="$(wt_input "DNS server (empty = use host settings)" "$CT_DNS")"
  CT_PASSWORD="$(wt_pass "Root password for the container (empty = console autologin, no SSH password)")"
  if wt_yesno "Start the container when the Proxmox host boots?"; then CT_ONBOOT=1; else CT_ONBOOT=0; fi
}

bind_mount_settings() {
  [[ -n "${var_downloads+x}${var_movies+x}${var_series+x}" ]] && return 0
  if wt_yesno "Bind-mount host directories into the container?

Useful to keep downloads and the organized media on host storage
(e.g. for Plex). Leave a path empty to keep it inside the container.

Unprivileged container: the host directories must be writable by
uid/gid ${HOST_UID_1000} (= uid 1000 inside the container)."; then
    HOST_DOWNLOADS="$(wt_input "Host path for downloads (→ /data/downloads), empty = none" "$HOST_DOWNLOADS")"
    HOST_MOVIES="$(wt_input "Host path for movies (→ /data/movies), empty = none" "$HOST_MOVIES")"
    HOST_SERIES="$(wt_input "Host path for series (→ /data/series), empty = none" "$HOST_SERIES")"
  fi
}

vpn_settings() {
  [[ -n "$VPN_USER" ]] || VPN_USER="$(wt_input "NordVPN OpenVPN/service username
(NordVPN dashboard → Manual setup → Service credentials)" "")"
  [[ -n "$VPN_PASS" ]] || VPN_PASS="$(wt_pass "NordVPN OpenVPN/service password")"
  [[ -n "$VPN_USER" && -n "$VPN_PASS" ]] || die "VPN username and password are required."
  [[ "$VPN_USER$VPN_PASS" != *"'"* ]] || die "VPN credentials must not contain a single quote (')."
}

validate() {
  [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "Invalid container ID: $CT_ID"
  (( CT_ID >= 100 )) || die "Container ID must be >= 100."
  if pct status "$CT_ID" >/dev/null 2>&1 || qm status "$CT_ID" >/dev/null 2>&1; then
    die "ID $CT_ID is already in use."
  fi
  [[ "$CT_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || die "Invalid hostname: $CT_HOSTNAME"
  for v in CT_CORES CT_RAM CT_SWAP CT_DISK; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || die "$v must be a number (got: ${!v})"
  done
  [[ "$CT_IP" == "dhcp" || "$CT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] \
    || die "Invalid IP: $CT_IP (use dhcp or CIDR like 192.168.1.50/24)"
  [[ -z "$CT_VLAN" || "$CT_VLAN" =~ ^[0-9]+$ ]] || die "Invalid VLAN tag: $CT_VLAN"
  ip link show "$CT_BRIDGE" >/dev/null 2>&1 || die "Bridge $CT_BRIDGE does not exist."
  for p in "$HOST_DOWNLOADS" "$HOST_MOVIES" "$HOST_SERIES"; do
    [[ -z "$p" || "$p" == /* ]] || die "Bind-mount paths must be absolute: $p"
  done
}

summary() {
  local mounts="none"
  [[ -n "$HOST_DOWNLOADS$HOST_MOVIES$HOST_SERIES" ]] && mounts="
    downloads: ${HOST_DOWNLOADS:-—}
    movies:    ${HOST_MOVIES:-—}
    series:    ${HOST_SERIES:-—}"
  whiptail --backtitle "Proxmox VE — $APP" --title "$WT_TITLE" --yesno "Create the container with these settings?

  ID / hostname:  $CT_ID / $CT_HOSTNAME
  CPU / RAM:      $CT_CORES cores / $CT_RAM MiB (+$CT_SWAP swap)
  Disk:           $CT_DISK GB on $CT_STORAGE
  Network:        $CT_BRIDGE, $CT_IP${CT_GW:+ via $CT_GW}${CT_VLAN:+, VLAN $CT_VLAN}
  Branch:         $JDOWN_BRANCH
  Bind mounts:    $mounts" 22 74 || die "Aborted by user"
}

# ── Template ────────────────────────────────────────────────────────────────
get_template() {
  msg_info "Updating the LXC template list"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update failed, using the cached list"
  local versions=(13 12) v
  [[ -n "$CT_OS_VERSION" ]] && versions=("$CT_OS_VERSION")
  TEMPLATE=""
  for v in "${versions[@]}"; do
    TEMPLATE="$(pveam available --section system 2>/dev/null \
      | awk '{print $2}' | grep -E "^debian-${v}-standard_.*_amd64\.tar\.(zst|gz|xz)$" | sort -V | tail -n1 || true)"
    [[ -n "$TEMPLATE" ]] && break
  done
  [[ -n "$TEMPLATE" ]] || die "No Debian ${versions[*]} template found via pveam."
  if pveam list "$TMPL_STORAGE" 2>/dev/null | grep -q "$TEMPLATE"; then
    msg_ok "Template $TEMPLATE already on $TMPL_STORAGE"
  else
    msg_info "Downloading $TEMPLATE to $TMPL_STORAGE"
    pveam download "$TMPL_STORAGE" "$TEMPLATE" >/dev/null || die "Template download failed."
    msg_ok "Downloaded $TEMPLATE"
  fi
}

# ── Bind-mount host directories ─────────────────────────────────────────────
prepare_host_dir() {   # $1 host path
  local p="$1"
  [[ -z "$p" ]] && return 0
  if [[ ! -d "$p" ]]; then
    mkdir -p "$p"
    chown "$HOST_UID_1000:$HOST_UID_1000" "$p"
    msg_ok "Created $p (owner $HOST_UID_1000)"
  else
    local owner
    owner="$(stat -c %u "$p")"
    if [[ "$owner" != "$HOST_UID_1000" ]]; then
      msg_warn "$p is owned by uid $owner. The stack writes as uid $HOST_UID_1000 on the host."
      msg_warn "  If downloads/organizing fail with 'permission denied', run on the host:"
      msg_warn "    chown -R $HOST_UID_1000:$HOST_UID_1000 '$p'"
    fi
  fi
}

# ── Create container ────────────────────────────────────────────────────────
create_ct() {
  local net="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
  [[ -n "$CT_GW" ]] && net+=",gw=${CT_GW}"
  [[ -n "$CT_VLAN" ]] && net+=",tag=${CT_VLAN}"

  local args=(
    "$CT_ID" "${TMPL_STORAGE}:vztmpl/${TEMPLATE}"
    --hostname "$CT_HOSTNAME"
    --cores "$CT_CORES" --memory "$CT_RAM" --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_DISK}"
    --net0 "$net"
    --ostype debian
    --unprivileged 1
    --features "nesting=1,keyctl=1"
    --onboot "$CT_ONBOOT"
    --tags "jdown;docker"
    --description "jdown — JDownloader + VPN + jbot (Docker in LXC). Repo: ${JDOWN_REPO} (${JDOWN_BRANCH})"
  )
  [[ -n "$CT_DNS" ]] && args+=(--nameserver "$CT_DNS")
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  local i=0 p target
  for pair in "$HOST_DOWNLOADS:/data/downloads" "$HOST_MOVIES:/data/movies" "$HOST_SERIES:/data/series"; do
    p="${pair%%:*}"; target="${pair#*:}"
    [[ -z "$p" ]] && continue
    args+=("--mp$i" "${p},mp=${target}")
    i=$((i + 1))
  done

  msg_info "Creating LXC $CT_ID"
  pct create "${args[@]}" >/dev/null || die "pct create failed."
  msg_ok "Created LXC $CT_ID ($CT_HOSTNAME)"

  # gluetun needs /dev/net/tun. The raw lxc keys work on every PVE 8/9 release.
  modprobe tun 2>/dev/null || true
  [[ -f /etc/modules-load.d/tun.conf ]] || echo tun > /etc/modules-load.d/tun.conf
  cat >> "/etc/pve/lxc/${CT_ID}.conf" <<EOF
lxc.cgroup2.devices.allow: c 10:200 rwm
lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file
EOF
  msg_ok "Passed /dev/net/tun into the container"

  # Autologin on the console when no root password was set (like the helper scripts).
  if [[ -z "$CT_PASSWORD" ]]; then
    NEED_AUTOLOGIN=1
  fi
}

start_ct() {
  msg_info "Starting LXC $CT_ID"
  pct start "$CT_ID"
  local i
  for i in $(seq 1 60); do
    if pct exec "$CT_ID" -- sh -c 'getent hosts deb.debian.org >/dev/null 2>&1'; then
      msg_ok "LXC $CT_ID is up and has network"
      return
    fi
    sleep 2
  done
  die "The container has no working network/DNS after 120 s. Check bridge/IP/gateway settings."
}

# Use install.sh next to this file when run from a checkout (bash proxmox/jdown.sh),
# otherwise download it — before anything is created, so a failure leaves no CT behind.
resolve_install_script() {
  local src="${BASH_SOURCE[0]:-}"
  if [[ -n "$src" && -f "$src" && -f "$(dirname "$src")/install.sh" ]]; then
    INSTALL_SRC="$(cd "$(dirname "$src")" && pwd)/install.sh"
    msg_ok "Using local $INSTALL_SRC"
  else
    TMP_INSTALL="$(mktemp)"
    curl -fsSL "$JDOWN_RAW/install.sh" -o "$TMP_INSTALL" \
      || die "Could not download $JDOWN_RAW/install.sh (is the repository public and the branch correct?)"
    INSTALL_SRC="$TMP_INSTALL"
    msg_ok "Fetched install.sh ($JDOWN_BRANCH)"
  fi
}

run_install() {
  TMP_ENV="$(mktemp)"
  chmod 600 "$TMP_ENV"
  {
    printf "JDOWN_REPO='%s'\n" "$JDOWN_REPO"
    printf "JDOWN_BRANCH='%s'\n" "$JDOWN_BRANCH"
    printf "OPENVPN_USER='%s'\n" "$VPN_USER"
    printf "OPENVPN_PASSWORD='%s'\n" "$VPN_PASS"
    printf "GLUETUN_API_KEY='%s'\n" "$(openssl rand -hex 16)"
    printf "NEED_AUTOLOGIN='%s'\n" "${NEED_AUTOLOGIN:-0}"
  } > "$TMP_ENV"
  pct push "$CT_ID" "$TMP_ENV" /root/jdown-install.env --perms 600

  pct push "$CT_ID" "$INSTALL_SRC" /root/jdown-install.sh --perms 700

  msg_info "Installing Docker and the jdown stack inside the container (takes a few minutes)"
  echo
  pct exec "$CT_ID" -- bash /root/jdown-install.sh || die "Installation inside the container failed. Inspect with: pct enter $CT_ID"
  pct exec "$CT_ID" -- rm -f /root/jdown-install.sh
  echo
}

finish() {
  local ip
  ip="$(pct exec "$CT_ID" -- sh -c "hostname -I | awk '{print \$1}'" 2>/dev/null || true)"
  [[ -n "$ip" ]] || ip="<container-ip>"
  echo
  msg_ok "${BLD}jdown is installed in LXC $CT_ID${CL}"
  echo
  echo -e "   ${BL}JDownloader${CL}  https://${ip}:5800"
  echo -e "   ${BL}Firefox${CL}      http://${ip}:5801"
  echo -e "   ${BL}jbot${CL}         http://${ip}:8080"
  echo -e "   ${BL}HTTP proxy${CL}   ${ip}:8888"
  echo
  echo "   Optional settings (Plex, premium account, ...): pct enter $CT_ID,"
  echo "   then edit /opt/jdown/.env and run: cd /opt/jdown && docker compose up -d"
  echo "   Update later from inside the container with: update"
  echo
}

# ── Main ────────────────────────────────────────────────────────────────────
main() {
  header
  preflight
  [[ -n "$CT_ID" ]] || CT_ID="$(pvesh get /cluster/nextid)"

  if [[ -z "${var_noninteractive:-}" ]]; then
    local mode
    mode="$(whiptail --backtitle "Proxmox VE — $APP" --title "$WT_TITLE" --menu \
      "Create a new jdown LXC container.\n\nDefault: ID $CT_ID, $CT_CORES cores, $CT_RAM MiB RAM, $CT_DISK GB, $CT_BRIDGE, $CT_IP" \
      16 70 3 "default" "Use default settings" "advanced" "Choose every setting" "exit" "Cancel" \
      3>&1 1>&2 2>&3)" || die "Aborted by user"
    case "$mode" in
      advanced) advanced_settings ;;
      exit) exit 0 ;;
    esac
    bind_mount_settings
  fi
  vpn_settings
  validate

  [[ -n "$CT_STORAGE" ]] || CT_STORAGE="$(pick_storage rootdir "container disk")"
  [[ -n "$TMPL_STORAGE" ]] || TMPL_STORAGE="$(pick_storage vztmpl "LXC template")"
  [[ -n "${var_noninteractive:-}" ]] || summary

  resolve_install_script
  get_template
  prepare_host_dir "$HOST_DOWNLOADS"
  prepare_host_dir "$HOST_MOVIES"
  prepare_host_dir "$HOST_SERIES"
  create_ct
  start_ct
  run_install
  finish
}

main "$@"
