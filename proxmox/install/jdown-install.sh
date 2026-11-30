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

  msg_info "Configuring jdown"
  for d in downloads movies series; do
    mkdir -p "$DATA_DIR/$d"
    # uid 1000 is used by jdownloader, firefox and jbot.
    chown 1000:1000 "$DATA_DIR/$d" 2>/dev/null || true
  done
  cp "$APP_DIR/.env.example" "$APP_DIR/.env"
  chmod 600 "$APP_DIR/.env"
  set_env GLUETUN_API_KEY "$(openssl rand -hex 16)"
  set_env DOWNLOADS_PATH "$DATA_DIR/downloads"
  set_env MOVIE_DESTINATION "$DATA_DIR/movies"
  set_env SERIES_DESTINATION "$DATA_DIR/series"
  msg_ok "Configured jdown"

  msg_info "Pulling images and building jbot (Patience)"
  cd "$APP_DIR" || exit 1
  $STD docker compose pull --ignore-buildable
  $STD docker compose build
  msg_ok "Images ready"

  msg_info "Starting jdown"
  $STD docker compose up -d
  msg_ok "Started jdown"
}

run_os_setup
motd_ssh
customize
cleanup_lxc
