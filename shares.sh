#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  jdown — SMB shares for DOWNLOADS_PATH, MOVIE_DESTINATION, SERIES_DESTINATION
#
#  The kernel doesn't allow NFS/SMB mounts in an unprivileged LXC, so shares
#  are mounted in userspace with rclone (FUSE, needs `fuse=1` on the LXC).
#  Nothing is mounted on the Proxmox host.
#
#  .env:  DOWNLOADS_SHARE / MOVIES_SHARE / SERIES_SHARE = //server/share[/folder]
#         (empty = local folder), SMB_USER, SMB_PASSWORD, SMB_DOMAIN,
#         SMB_CACHE_MAX_SIZE (local cache limit of the downloads share, default 10G)
#
#  Usage (as root):
#    shares.sh apply        mount/unmount everything according to .env
#    shares.sh status       show what is mounted
#    shares.sh run <name>   run one mount in the foreground (systemd unit)
#  <name> is downloads, movies or series. One systemd unit per share
#  (jdown-share@<name>) starts it before Docker.
# ─────────────────────────────────────────────────────────────────────────────
set -Eeuo pipefail

APP_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ENV_FILE="${JDOWN_ENV_FILE:-$APP_DIR/.env}"
UNIT="jdown-share"
RUN_DIR="/run/jdown"
CACHE_DIR="/var/cache/jdown-rclone"
STACK_UID=1000   # jdownloader, firefox and jbot run as uid/gid 1000
DEFAULT_CACHE_MAX_SIZE="10G"
SIZE_RE='^[0-9]+(\.[0-9]+)?[KMGT]?$'

# name → "<path variable> <share variable>"
declare -A TARGETS=(
  [downloads]="DOWNLOADS_PATH DOWNLOADS_SHARE"
  [movies]="MOVIE_DESTINATION MOVIES_SHARE"
  [series]="SERIES_DESTINATION SERIES_SHARE"
)
SHARE_RE='^//([^/[:space:]]+)/([^/[:space:]]+)(/.*)?$'

die() { echo "shares: $*" >&2; exit 1; }

declare -A ENV=()
load_env() {
  local line key val
  [[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    if [[ ${#val} -ge 2 && ( ( "${val:0:1}" == "'" && "${val: -1}" == "'" ) || ( "${val:0:1}" == '"' && "${val: -1}" == '"' ) ) ]]; then
      val="${val:1:${#val}-2}"
    fi
    ENV[$key]="$val"
  done < "$ENV_FILE"
}

path_of()  { local v; read -r v _ <<<"${TARGETS[$1]}"; echo "${ENV[$v]:-}"; }
share_of() { local v; read -r _ v <<<"${TARGETS[$1]}"; echo "${ENV[$v]:-}"; }

# rclone config for one share, generated from .env (password obscured)
write_rclone_config() {
  local name="$1" share host
  share="$(share_of "$name")"
  [[ "$share" =~ $SHARE_RE ]] || die "$name: '$share' is not //server/share[/folder]"
  host="${BASH_REMATCH[1]}"
  mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR"
  local conf="$RUN_DIR/rclone-$name.conf"
  ( umask 077
    {
      echo "[$name]"
      echo "type = smb"
      echo "host = $host"
      [[ -n "${ENV[SMB_USER]:-}" ]] && echo "user = ${ENV[SMB_USER]}"
      [[ -n "${ENV[SMB_PASSWORD]:-}" ]] && echo "pass = $(printf '%s' "${ENV[SMB_PASSWORD]}" | rclone obscure -)"
      [[ -n "${ENV[SMB_DOMAIN]:-}" ]] && echo "domain = ${ENV[SMB_DOMAIN]}"
    } > "$conf" )
  echo "$conf"
}

# Mountpoint for a share: root-owned and not writable for the stack, so a
# share that isn't mounted makes writes fail instead of filling the local disk.
prepare_mountpoint() {
  local path="$1"
  mkdir -p "$path"
  if ! mountpoint -q "$path"; then
    chown root:root "$path"
    chmod 755 "$path"
  fi
}

cmd_run() {
  local name="${1:-}" path share conf remote_path
  [[ -n "${TARGETS[$name]+x}" ]] || die "unknown share '$name' (downloads, movies, series)"
  load_env
  path="$(path_of "$name")"; share="$(share_of "$name")"
  [[ -n "$path" && "$path" == /* ]] || die "$name: the path variable is not an absolute path"
  [[ -n "$share" ]] || die "$name: no share configured"
  conf="$(write_rclone_config "$name")"
  [[ "$share" =~ $SHARE_RE ]]
  remote_path="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  remote_path="${remote_path%/}"
  local max_size="${ENV[SMB_CACHE_MAX_SIZE]:-$DEFAULT_CACHE_MAX_SIZE}"
  [[ "$max_size" =~ $SIZE_RE ]] || die "SMB_CACHE_MAX_SIZE '$max_size' is not a size like 10G or 500M"
  prepare_mountpoint "$path"
  mkdir -p "$CACHE_DIR"
  local cache_args
  if [[ "$name" == "downloads" ]]; then
    # full: writes AND reads go through a local cache. JDownloader writes
    #   downloads in pieces, which SMB via FUSE can only do through the cache,
    #   and jbot reads a finished file while rclone may still be uploading it
    #   (from the share that fails with an I/O error).
    # max-size: above it, the oldest already uploaded files are removed early
    #   (open or not yet uploaded files never are); max-age: uploaded files
    #   untouched for this long are removed.
    cache_args=(--vfs-cache-mode full --vfs-cache-max-size "$max_size" --vfs-cache-max-age 1h)
  else
    # minimal: jbot copies into movies/series front to back, which rclone
    #   streams straight to the NAS (closing the file waits for the upload).
    #   So jbot's copy progress is the real upload progress, and nothing is
    #   stored locally. Only files opened for read+write would be cached.
    cache_args=(--vfs-cache-mode minimal --vfs-cache-max-age 1h)
  fi
  exec rclone mount "$name:$remote_path" "$path" \
    --config "$conf" \
    --allow-other --uid "$STACK_UID" --gid "$STACK_UID" --umask 002 \
    --cache-dir "$CACHE_DIR/$name" "${cache_args[@]}" \
    --dir-cache-time 30s --poll-interval 0
}

cmd_stop() {
  local name="${1:-}" path
  load_env
  path="$(path_of "$name")"
  [[ -n "$path" ]] && mountpoint -q "$path" && fusermount3 -uz "$path" 2>/dev/null || true
}

cmd_apply() {
  [[ $EUID -eq 0 ]] || die "run as root"
  load_env
  local name path share failed=0
  for name in downloads movies series; do
    path="$(path_of "$name")"; share="$(share_of "$name")"
    if [[ -n "$share" ]]; then
      command -v rclone >/dev/null 2>&1 || die "rclone is not installed (apt install rclone fuse3)"
      [[ -c /dev/fuse ]] || die "/dev/fuse is missing: enable FUSE for this LXC on the Proxmox host (pct set <CTID> -features nesting=1,keyctl=1,fuse=1) and restart it"
      systemctl enable -q "$UNIT@$name"
      systemctl restart "$UNIT@$name" || true
      if systemctl is-active -q "$UNIT@$name" && mountpoint -q "$path"; then
        echo "  $name: $share mounted at $path"
      else
        echo "  $name: mounting $share at $path FAILED, see: journalctl -u $UNIT@$name" >&2
        failed=1
      fi
    else
      if systemctl is-enabled -q "$UNIT@$name" 2>/dev/null || systemctl is-active -q "$UNIT@$name" 2>/dev/null; then
        systemctl disable -q --now "$UNIT@$name" || true
      fi
      if [[ -n "$path" && "$path" == /* ]]; then
        mkdir -p "$path"
        mountpoint -q "$path" || chown "$STACK_UID:$STACK_UID" "$path"
        echo "  $name: local folder $path"
      fi
    fi
  done
  return "$failed"
}

cmd_status() {
  load_env
  local name path share
  for name in downloads movies series; do
    path="$(path_of "$name")"; share="$(share_of "$name")"
    if [[ -z "$share" ]]; then
      echo "$name: local $path"
    elif mountpoint -q "$path"; then
      echo "$name: $share mounted at $path"
    else
      echo "$name: $share NOT mounted at $path"
    fi
  done
}

case "${1:-}" in
  apply)  cmd_apply ;;
  status) cmd_status ;;
  run)    cmd_run "${2:-}" ;;
  stop)   cmd_stop "${2:-}" ;;
  *) sed -n '2,19p' "$0"; exit 2 ;;
esac
