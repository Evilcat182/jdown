#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  jdown — install script, runs INSIDE the LXC container.
#  Pushed and started by proxmox/jdown.sh on the Proxmox host. Reads its
#  settings from /root/jdown-install.env and deletes that file when done.
# ─────────────────────────────────────────────────────────────────────────────
set -Eeuo pipefail

ENV_FILE=/root/jdown-install.env
APP_DIR=/opt/jdown
DATA_DIR=/data

GN=$'\033[1;92m'; YW=$'\033[33m'; RD=$'\033[01;31m'; CL=$'\033[m'
msg_info()  { echo -e "   ${YW}…${CL} $*"; }
msg_ok()    { echo -e "   ${GN}✓${CL} $*"; }
die()       { echo -e "   ${RD}✗ $*${CL}" >&2; exit 1; }

[[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found."
# shellcheck disable=SC1090
source "$ENV_FILE"
# The file holds the VPN credentials — never leave it behind, even on failure.
trap 'rm -f "$ENV_FILE"' EXIT
: "${JDOWN_REPO:?}" "${JDOWN_BRANCH:?}" "${OPENVPN_USER:?}" "${OPENVPN_PASSWORD:?}" "${GLUETUN_API_KEY:?}"

export DEBIAN_FRONTEND=noninteractive

# ── Base system ─────────────────────────────────────────────────────────────
msg_info "Updating the OS"
apt-get update -qq
apt-get -y -qq -o Dpkg::Options::="--force-confold" dist-upgrade >/dev/null
apt-get -y -qq install curl ca-certificates git gnupg openssl >/dev/null
msg_ok "OS updated"

[[ -c /dev/net/tun ]] || die "/dev/net/tun is missing in the container — gluetun cannot start."

# ── Docker ──────────────────────────────────────────────────────────────────
if ! command -v docker >/dev/null 2>&1; then
  msg_info "Installing Docker (get.docker.com)"
  curl -fsSL https://get.docker.com | sh >/dev/null 2>&1 || die "Docker installation failed."
  msg_ok "Docker installed"
else
  msg_ok "Docker already installed"
fi
mkdir -p /etc/docker
if [[ ! -f /etc/docker/daemon.json ]]; then
  # Keep container logs from filling the LXC disk.
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
fi
systemctl enable -q --now docker
systemctl restart docker
docker compose version >/dev/null 2>&1 || die "docker compose plugin not available."

# ── Repository ──────────────────────────────────────────────────────────────
if [[ -d "$APP_DIR/.git" ]]; then
  msg_info "Updating $APP_DIR"
  git -C "$APP_DIR" fetch -q origin "$JDOWN_BRANCH"
  git -C "$APP_DIR" checkout -q "$JDOWN_BRANCH"
  git -C "$APP_DIR" pull -q --ff-only
else
  msg_info "Cloning $JDOWN_REPO ($JDOWN_BRANCH)"
  git clone -q --branch "$JDOWN_BRANCH" "$JDOWN_REPO" "$APP_DIR" \
    || die "git clone failed. Is the repository public / reachable?"
fi
msg_ok "Repository ready in $APP_DIR"

# ── Data directories (bind mounts from the host land here too) ──────────────
for d in downloads movies series; do
  mkdir -p "$DATA_DIR/$d"
  # uid 1000 is used by jdownloader, firefox and jbot. Ignore failures on
  # bind mounts the container can't chown (host ownership is shown by jdown.sh).
  chown 1000:1000 "$DATA_DIR/$d" 2>/dev/null || true
done

# ── .env ────────────────────────────────────────────────────────────────────
set_env() {   # $1 key, $2 value — replaces KEY=... in .env (or appends it)
  KEY="$1" VAL="$2" awk '
    BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VAL"]; done = 0 }
    $0 ~ "^" k "=" { print k "='\''" v "'\''"; done = 1; next }
    { print }
    END { if (!done) print k "='\''" v "'\''" }
  ' "$APP_DIR/.env" > "$APP_DIR/.env.tmp" && mv "$APP_DIR/.env.tmp" "$APP_DIR/.env"
}

if [[ -f "$APP_DIR/.env" ]]; then
  msg_ok "Keeping the existing $APP_DIR/.env"
else
  cp "$APP_DIR/.env.example" "$APP_DIR/.env"
  chmod 600 "$APP_DIR/.env"
  set_env OPENVPN_USER "$OPENVPN_USER"
  set_env OPENVPN_PASSWORD "$OPENVPN_PASSWORD"
  set_env GLUETUN_API_KEY "$GLUETUN_API_KEY"
  set_env DOWNLOADS_PATH "$DATA_DIR/downloads"
  set_env MOVIE_DESTINATION "$DATA_DIR/movies"
  set_env SERIES_DESTINATION "$DATA_DIR/series"
  msg_ok "Wrote $APP_DIR/.env"
fi

# ── Update command (same convention as the Proxmox helper scripts) ──────────
cat > /usr/local/bin/jdown-update <<EOF
#!/usr/bin/env bash
# Pull the latest jdown code and container images, then recreate the stack.
set -euo pipefail
cd "$APP_DIR"
echo "Updating jdown in $APP_DIR ..."
git pull --ff-only
docker compose pull --ignore-buildable
docker compose up -d --build --remove-orphans
docker image prune -f >/dev/null
echo "Done."
EOF
chmod 755 /usr/local/bin/jdown-update
ln -sf /usr/local/bin/jdown-update /usr/bin/update

# ── Console autologin when no root password was set ─────────────────────────
if [[ "${NEED_AUTOLOGIN:-0}" == "1" ]]; then
  mkdir -p /etc/systemd/system/container-getty@1.service.d
  cat > /etc/systemd/system/container-getty@1.service.d/override.conf <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear --keep-baud tty%I 115200,38400,9600 $TERM
EOF
  systemctl daemon-reload
fi

# ── MOTD ────────────────────────────────────────────────────────────────────
cat > /etc/profile.d/00-jdown-motd.sh <<'EOF'
IP="$(hostname -I | awk '{print $1}')"
echo
echo "  jdown — JDownloader + VPN + jbot"
echo "    JDownloader  https://${IP}:5800"
echo "    Firefox      http://${IP}:5801"
echo "    jbot         http://${IP}:8080"
echo "    Stack:       cd /opt/jdown && docker compose ps"
echo "    Update:      update"
echo
EOF

# ── Start the stack ─────────────────────────────────────────────────────────
msg_info "Pulling images and building jbot (this takes a while)"
cd "$APP_DIR"
docker compose pull --ignore-buildable -q
docker compose build -q
docker compose up -d
msg_ok "Stack started"

msg_info "Waiting for the VPN tunnel (gluetun healthy)"
for _ in $(seq 1 60); do
  state="$(docker inspect -f '{{.State.Health.Status}}' gluetun 2>/dev/null || echo unknown)"
  [[ "$state" == "healthy" ]] && break
  sleep 3
done
if [[ "${state:-}" == "healthy" ]]; then
  msg_ok "VPN connected"
else
  echo -e "   ${YW}!${CL} gluetun is not healthy yet (state: ${state:-unknown})."
  echo "     Check the VPN credentials with: docker logs gluetun"
  echo "     If switching fails with TLS errors, see the README (server list update)."
fi

# ── Cleanup ──────────────────────────────────────────────────────────────────
apt-get -y -qq autoremove >/dev/null
apt-get -y -qq clean
msg_ok "Installation finished"
