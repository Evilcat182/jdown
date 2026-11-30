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

# Only exported variables reach the install through lxc-attach.
export JDOWN_REPO="${JDOWN_REPO:-https://github.com/Evilcat182/jdown.git}"
export JDOWN_BRANCH="${JDOWN_BRANCH:-proxmox_lxc}"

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
echo -e "${INFO}${YW} Next: enter your VPN login (NordVPN service credentials) in jbot's settings:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080/settings#vpn${CL}"
echo -e "${INFO}${YW} Access it using the following URLs:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:5800${CL} ${YW}(JDownloader)${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5801${CL} ${YW}(Firefox)${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL} ${YW}(jbot)${CL}"
echo -e "${INFO}${YW} Plex, premium account and archive passwords are set there too.${CL}"
