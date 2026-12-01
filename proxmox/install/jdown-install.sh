#!/usr/bin/env bash

# Author: Evilcat182
# License: MIT
# Source: https://github.com/Evilcat182/jdown

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

JDOWN_REPO="${JDOWN_REPO:-https://github.com/Evilcat182/jdown.git}"
JDOWN_BRANCH="${JDOWN_BRANCH:-proxmox_lxc}"
APP_DIR=/opt/jdown
DATA_DIR=/data

# Replaces KEY=... in .env (or appends it). Single quotes keep $, \ and the
# like literal for docker compose.
set_env() {
  KEY="$1" VAL="$2" awk '
    BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VAL"]; done = 0 }
    $0 ~ "^" k "=" { print k "='\''" v "'\''"; done = 1; next }
    { print }
    END { if (!done) print k "='\''" v "'\''" }
  ' "$APP_DIR/.env" >"$APP_DIR/.env.tmp" && mv "$APP_DIR/.env.tmp" "$APP_DIR/.env"
}

setup_deb_based() {
  if [[ ! -c /dev/net/tun ]]; then
    msg_error "/dev/net/tun is missing — enable TUN/TAP for this container (gluetun needs it)"
    exit 1
  fi

  msg_info "Installing Dependencies"
  $STD apt install -y git openssl
  msg_ok "Installed Dependencies"

  setup_docker

  msg_info "Cloning jdown (${JDOWN_BRANCH})"
  $STD git clone --branch "$JDOWN_BRANCH" "$JDOWN_REPO" "$APP_DIR"
  msg_ok "Cloned jdown to ${APP_DIR}"

  # `config` opens the settings TUI (edits .env and applies it)
  ln -sf "$APP_DIR/config.sh" /usr/local/bin/config

  # ── VPN: WireGuard (default, no login throttling) or OpenVPN ─────────────
  vpn_type="${var_vpn_type:-}"
  while [[ "$vpn_type" != "wireguard" && "$vpn_type" != "openvpn" ]]; do
    read -r -p "${TAB3}VPN type: [w]ireguard (recommended) or [o]penvpn? <W/o>: " vpn_type || { msg_error "No VPN type given"; exit 1; }
    case "${vpn_type,,}" in
      "" | w | wireguard) vpn_type="wireguard" ;;
      o | openvpn) vpn_type="openvpn" ;;
    esac
  done

  wg_key="${var_wg_key:-}"
  vpn_user="${var_vpn_user:-}"
  vpn_pass="${var_vpn_pass:-}"
  if [[ "$vpn_type" == "wireguard" ]]; then
    while [[ ! "$wg_key" =~ ^[A-Za-z0-9+/]{43}=$ ]]; do
      echo -e "${TAB3}Paste your NordVPN WireGuard private key, or an access token to fetch it"
      echo -e "${TAB3}(my.nordaccount.com → NordVPN → Access tokens → Generate new token)."
      read -r -s -p "${TAB3}Key or token: " wg_input || { msg_error "No WireGuard key given"; exit 1; }
      echo
      wg_input="${wg_input//[[:space:]]/}"
      if [[ "$wg_input" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
        wg_key="$wg_input"
      elif [[ -n "$wg_input" ]]; then
        if wg_key="$(printf '%s\n' "$wg_input" | "$APP_DIR/config.sh" --nordvpn-key)"; then
          msg_ok "Got the WireGuard key from NordVPN (you can revoke the token now)"
        else
          wg_key=""
          msg_error "No WireGuard key received (reason above), try again"
        fi
      fi
    done
    unset wg_input
  else
    while [[ -z "$vpn_user" ]]; do
      read -r -p "${TAB3}NordVPN service username (Dashboard → Manual setup → Service credentials): " vpn_user || { msg_error "No VPN username given"; exit 1; }
    done
    while [[ -z "$vpn_pass" ]]; do
      read -r -s -p "${TAB3}NordVPN service password: " vpn_pass || { msg_error "No VPN password given"; exit 1; }
      echo
    done
    if [[ "$vpn_user$vpn_pass" == *"'"* ]]; then
      msg_error "VPN credentials must not contain a single quote (')"
      exit 1
    fi
  fi

  msg_info "Configuring jdown"
  for d in downloads movies series; do
    mkdir -p "$DATA_DIR/$d"
    # uid 1000 is used by jdownloader, firefox and jbot.
    chown 1000:1000 "$DATA_DIR/$d" 2>/dev/null || true
  done
  cp "$APP_DIR/.env.example" "$APP_DIR/.env"
  chmod 600 "$APP_DIR/.env"
  set_env VPN_TYPE "$vpn_type"
  set_env WIREGUARD_PRIVATE_KEY "$wg_key"
  set_env OPENVPN_USER "$vpn_user"
  set_env OPENVPN_PASSWORD "$vpn_pass"
  set_env GLUETUN_API_KEY "$(openssl rand -hex 16)"
  set_env DOWNLOADS_PATH "$DATA_DIR/downloads"
  set_env MOVIE_DESTINATION "$DATA_DIR/movies"
  set_env SERIES_DESTINATION "$DATA_DIR/series"
  unset vpn_pass wg_key
  # jbot (uid 1000) writes the premium account / archive passwords to .env
  chown 1000:1000 "$APP_DIR/.env"
  msg_ok "Configured jdown"

  msg_info "Pulling images and building jbot (Patience)"
  cd "$APP_DIR" || exit 1
  $STD docker compose pull --ignore-buildable
  $STD docker compose build
  msg_ok "Images ready"

  msg_info "Starting jdown"
  $STD docker compose up -d
  state=""
  for _ in $(seq 1 60); do
    state="$(docker inspect -f '{{.State.Health.Status}}' gluetun 2>/dev/null || echo unknown)"
    [[ "$state" == "healthy" ]] && break
    sleep 3
  done
  if [[ "$state" == "healthy" ]]; then
    msg_ok "Started jdown, VPN connected"
  else
    msg_warn "Started jdown, but the VPN is not up yet (gluetun: ${state:-unknown}). Check: docker logs gluetun"
  fi
}

run_os_setup
motd_ssh
customize
cleanup_lxc
