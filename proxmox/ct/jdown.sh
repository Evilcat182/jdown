#!/usr/bin/env bash
# jdown — JDownloader + VPN (gluetun) + jbot as Docker stack in a Proxmox LXC.
# Uses the community-scripts engine (https://github.com/community-scripts/core),
# so it looks and behaves like the Proxmox VE helper scripts.
#
# Run on the Proxmox VE host:
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/Evilcat182/jdown/proxmox_lxc/proxmox/ct/jdown.sh)"

# Where the engine fetches install/jdown-install.sh from (and what `update` pulls).
export COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Evilcat182/jdown/proxmox_lxc/proxmox}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Evilcat182
# License: MIT
# Source: https://github.com/Evilcat182/jdown

APP="jdown"
REPO_SLUG="Evilcat182/jdown"
var_tags="${var_tags:-docker;downloads;vpn}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_unprivileged="${var_unprivileged:-1}"
var_tun="${var_tun:-yes}" # gluetun needs /dev/net/tun
# SMB shares are mounted in userspace (rclone/FUSE): NFS/CIFS kernel mounts are
# impossible in an unprivileged LXC, whatever var_mount_fs allows
var_fuse="${var_fuse:-yes}"

# Only exported variables reach the install through lxc-attach.
export JDOWN_REPO="${JDOWN_REPO:-https://github.com/Evilcat182/jdown.git}"
export JDOWN_BRANCH="${JDOWN_BRANCH:-proxmox_lxc}"
# Storage: unset = ask, "" = local folder, //server/share[/folder] = SMB share
for _v in var_downloads_share var_movies_share var_series_share var_smb_user var_smb_pass var_smb_domain; do
  [[ -n "${!_v+x}" ]] && export "${_v?}"
done
unset _v
export var_vpn_type="${var_vpn_type:-}"   # wireguard (default when asked) or openvpn
export var_wg_key="${var_wg_key:-}"
export var_vpn_user="${var_vpn_user:-}"
export var_vpn_pass="${var_vpn_pass:-}"

# WireGuard runs fastest with the host's kernel module (gluetun falls back to
# its slower userspace implementation without it). Only on the Proxmox host.
if command -v pveversion >/dev/null 2>&1 && modprobe wireguard 2>/dev/null; then
  [[ -f /etc/modules-load.d/wireguard.conf ]] || echo wireguard >/etc/modules-load.d/wireguard.conf
fi

# The engine draws banners from its own repo, which has none for jdown.
get_header() {
  cat <<'EOF'
       _     __
      (_)___/ /___ _      ______
     / / __  / __ \ | /| / / __ \
    / / /_/ / /_/ / |/ |/ / / / /
 __/ /\__,_/\____/|__/|__/_/ /_/
/___/
EOF
}

header_info "$APP"
variables
color
catch_errors

update_deb_based() {
  if [[ ! -d /opt/jdown ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating base system"
  apt_update_safe
  $STD apt upgrade -y
  msg_ok "Base system updated"

  msg_info "Updating ${APP}"
  cd /opt/jdown || exit 1
  $STD git pull --ff-only
  ln -sf /opt/jdown/config.sh /usr/local/bin/config
  # SMB share support (shares.sh): rclone, fuse3 and the systemd unit
  command -v rclone >/dev/null 2>&1 && command -v fusermount3 >/dev/null 2>&1 || $STD apt install -y rclone fuse3
  install -m 644 /opt/jdown/proxmox/jdown-share@.service /etc/systemd/system/
  systemctl daemon-reload
  # jbot (uid 1000) writes the premium account / archive passwords to .env
  [[ -f /opt/jdown/.env ]] && chown 1000:1000 /opt/jdown/.env
  msg_ok "Updated ${APP} to $(git rev-parse --short HEAD)"

  msg_info "Pulling images and rebuilding jbot"
  $STD docker compose pull --ignore-buildable
  $STD docker compose up -d --build --remove-orphans
  $STD docker image prune -f
  msg_ok "Stack recreated"

  msg_ok "Updated successfully!"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  run_os_update
  exit
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URLs:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:5800${CL} ${YW}(JDownloader)${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5801${CL} ${YW}(Firefox)${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL} ${YW}(jbot)${CL}"
echo -e "${INFO}${YW} VPN and stack settings: run ${BGN}config${CL}${YW} in the container. Premium account and archive passwords: jbot web UI → Settings${CL}"
