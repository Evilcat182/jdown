#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  jdown — configuration TUI for .env
#
#  In the Proxmox LXC just run:  config
#  Elsewhere:                    ./config.sh   (next to docker-compose.yml)
#
#  Lists every variable from .env.example (plus any extra ones in .env), lets
#  you edit them, writes .env and recreates the stack so the changes apply.
# ─────────────────────────────────────────────────────────────────────────────
set -Eeuo pipefail

APP_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ENV_FILE="${JDOWN_ENV_FILE:-$APP_DIR/.env}"
EXAMPLE_FILE="$APP_DIR/.env.example"
BACKTITLE="jdown Configuration"

# ── Console output (same look as the installer) ─────────────────────────────
YW=$'\033[33m'; GN=$'\033[1;92m'; RD=$'\033[01;31m'; BL=$'\033[36m'; CL=$'\033[m'; BOLD=$'\033[1m'
TAB="  "
msg_info()  { echo -e "${TAB}💡${TAB}${YW}$*${CL}"; }
msg_ok()    { echo -e "${TAB}✔️${TAB}${GN}$*${CL}"; }
msg_warn()  { echo -e "${TAB}⚠️${TAB}${YW}$*${CL}"; }
msg_error() { echo -e "${TAB}✖️${TAB}${RD}$*${CL}" >&2; }
die()       { msg_error "$*"; exit 1; }

# ── Variable descriptions ───────────────────────────────────────────────────
declare -A DESC=(
  [VPN_TYPE]="wireguard (recommended: NordVPN can't throttle it, it has no login) or openvpn (service credentials)."
  [WIREGUARD_PRIVATE_KEY]="Your NordVPN WireGuard (NordLynx) private key, 44 characters ending in =. Needed for VPN_TYPE=wireguard."
  [OPENVPN_USER]="Only for VPN_TYPE=openvpn. NordVPN service username (NordVPN dashboard → Manual setup → Service credentials), not your e-mail."
  [OPENVPN_PASSWORD]="Only for VPN_TYPE=openvpn. NordVPN service password."
  [GLUETUN_API_KEY]="Shared secret between gluetun and jbot. Letters and digits only. Changing it recreates the whole stack."
  [DOWNLOADS_PATH]="Folder where JDownloader saves downloads. In the LXC: /data/downloads. Local, or an SMB share mounted there (DOWNLOADS_SHARE)."
  [MOVIE_DESTINATION]="Folder where organized movies are placed. In the LXC: /data/movies. Local, or an SMB share mounted there (MOVIES_SHARE)."
  [SERIES_DESTINATION]="Folder where organized series are placed. In the LXC: /data/series. Local, or an SMB share mounted there (SERIES_SHARE)."
  [DOWNLOADS_SHARE]="SMB share mounted at DOWNLOADS_PATH: //server/share or //server/share/folder. Empty = local folder (recommended: JDownloader writes in pieces, over SMB everything goes through a local cache first)."
  [MOVIES_SHARE]="SMB share mounted at MOVIE_DESTINATION: //server/share or //server/share/folder. Empty = local folder."
  [SERIES_SHARE]="SMB share mounted at SERIES_DESTINATION: //server/share or //server/share/folder. Empty = local folder."
  [SMB_USER]="Username for the SMB shares. Empty = guest."
  [SMB_PASSWORD]="Password for the SMB shares."
  [SMB_DOMAIN]="Windows domain / workgroup of the SMB user. Usually empty."
  [SMB_CACHE_MAX_SIZE]="Local cache limit of the downloads share (DOWNLOADS_SHARE), e.g. 10G or 500M (default 10G). Downloads are written and read through this cache in the container; above the limit the oldest already uploaded files are removed. Files still being written or uploaded always stay, so the disk needs room for the running downloads. Movies/series shares have no cache, copies go straight to the NAS."
  [FF_OPEN_URL]="URL(s) Firefox opens on start, separated by |."
  [DEBUG]="Verbose debug logging of all containers."
)
SECRETS=" WIREGUARD_PRIVATE_KEY OPENVPN_PASSWORD GLUETUN_API_KEY SMB_PASSWORD "
REQUIRED=" GLUETUN_API_KEY DOWNLOADS_PATH MOVIE_DESTINATION SERIES_DESTINATION "
# Changes to these need the whole stack recreated (gluetun shares its network)
STACK_KEYS=" VPN_TYPE WIREGUARD_PRIVATE_KEY OPENVPN_USER OPENVPN_PASSWORD GLUETUN_API_KEY "
# Changes to these remount the shares (shares.sh), which needs the stack stopped
SHARE_KEYS=" DOWNLOADS_PATH MOVIE_DESTINATION SERIES_DESTINATION DOWNLOADS_SHARE MOVIES_SHARE SERIES_SHARE SMB_USER SMB_PASSWORD SMB_DOMAIN SMB_CACHE_MAX_SIZE "
SHARE_RE='^//[^/[:space:]]+/[^/[:space:]]+(/.*)?$'
WG_KEY_RE='^[A-Za-z0-9+/]{43}=$'
NORDVPN_CREDENTIALS_URL="${NORDVPN_CREDENTIALS_URL:-https://api.nordvpn.com/v1/users/services/credentials}"

# Not listed in the menu (still kept in .env when saving):
#   Plex: edit .env by hand. Premium account and archive passwords: jbot's web UI.
HIDDEN=" PLEX_API_ROOT PLEX_TOKEN PLEX_MOVIE_LIB_NAME PLEX_SHOW_LIB_NAME PREMIUM_ACCOUNT_HOSTER PREMIUM_ACCOUNT_USERNAME PREMIUM_ACCOUNT_PASSWORD EXTRACTION_PASSWORDS "

is_hidden()   { [[ "$HIDDEN" == *" $1 "* ]]; }
is_secret()   { [[ "$SECRETS" == *" $1 "* ]]; }
vpn_type()    { local t="${VALUE[VPN_TYPE]:-openvpn}"; echo "${t,,}"; }  # compose default: openvpn
is_required() {
  [[ "$REQUIRED" == *" $1 "* ]] && return 0
  case "$1" in
    WIREGUARD_PRIVATE_KEY) [[ "$(vpn_type)" == "wireguard" ]] ;;
    OPENVPN_USER | OPENVPN_PASSWORD) [[ "$(vpn_type)" == "openvpn" ]] ;;
    *) return 1 ;;
  esac
}

# NordVPN access token on stdin → WireGuard private key on stdout, or the
# reason on stderr. NordVPN wants basic auth with the user "token" (the old
# "Authorization: token:..." header is rejected now). The token reaches curl
# through a config file descriptor, so it never shows up in ps.
nordvpn_key_from_token() {
  local token response code body key message
  IFS= read -r token || [[ -n "$token" ]] || true
  token="${token//[[:space:]]/}"
  if [[ -z "$token" ]]; then
    echo "No token given." >&2; return 1
  fi
  if [[ ! "$token" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "That doesn't look like a NordVPN access token (letters and digits only)." >&2; return 1
  fi
  if ! response="$(curl -sS --max-time 20 -K <(printf 'user = "token:%s"\n' "$token") \
      -w '\n%{http_code}' "$NORDVPN_CREDENTIALS_URL" 2>&1)"; then
    response="${response%$'\n'*}"   # drop the "000" status line, keep curl's error
    echo "Could not reach NordVPN: ${response#curl: }" >&2; return 1
  fi
  code="${response##*$'\n'}"
  body="${response%$'\n'*}"
  key="$(grep -o '"nordlynx_private_key"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"$body" | sed 's/.*"\([^"]*\)"$/\1/' || true)"
  if [[ "$code" == "200" && "$key" =~ $WG_KEY_RE ]]; then
    printf '%s\n' "$key"
    return 0
  fi
  message="$(grep -o '"message"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"$body" | sed 's/.*"\([^"]*\)"$/\1/' || true)"
  if [[ "$code" == "401" ]]; then
    echo "NordVPN rejected the token (${message:-Unauthorized}). It may be expired or revoked, create a new one." >&2
  elif [[ "$code" == "200" ]]; then
    echo "NordVPN answered, but without a WireGuard key." >&2
  else
    echo "NordVPN answered HTTP ${code}${message:+: $message}." >&2
  fi
  return 1
}

# ── Reading .env ────────────────────────────────────────────────────────────
declare -A VALUE=() ORIGINAL=()
KEYS=()          # all keys in display order
declare -A SECTION_OF=()

strip_quotes() {
  local v="$1"
  if [[ ${#v} -ge 2 && ( ( "${v:0:1}" == "'" && "${v: -1}" == "'" ) || ( "${v:0:1}" == '"' && "${v: -1}" == '"' ) ) ]]; then
    v="${v:1:${#v}-2}"
  fi
  printf '%s' "$v"
}

load_keys() {
  local line section="" key
  # Order and sections from .env.example ("# ── Section ───" lines)
  if [[ -f "$EXAMPLE_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "# ── "* ]]; then
        # Plain string ops, regexes with "─" break in a non-UTF-8 locale
        section="${line#"# ── "}"
        section="${section%% ─*}"
        section="${section%% (*}"
      elif [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
        key="${BASH_REMATCH[1]}"
        KEYS+=("$key"); SECTION_OF[$key]="$section"
        # Example defaults (e.g. VPN_TYPE=wireguard) only for a new .env: in an
        # existing one a missing key means compose's default applies
        if [[ -f "$ENV_FILE" ]]; then VALUE[$key]=""; else VALUE[$key]="$(strip_quotes "${BASH_REMATCH[2]}")"; fi
      fi
    done < "$EXAMPLE_FILE"
  fi
  # Values from .env, keys not in the example go to "Other"
  if [[ -f "$ENV_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
      key="${BASH_REMATCH[1]}"
      if [[ -z "${SECTION_OF[$key]+x}" ]]; then
        KEYS+=("$key"); SECTION_OF[$key]="Other"
      fi
      VALUE[$key]="$(strip_quotes "${BASH_REMATCH[2]}")"
    done < "$ENV_FILE"
  fi
  # Without a .env everything with a value counts as a change to save
  for key in "${KEYS[@]}"; do
    if [[ -f "$ENV_FILE" ]]; then ORIGINAL[$key]="${VALUE[$key]}"; else ORIGINAL[$key]=""; fi
  done
}

changed_keys() {
  local key
  for key in "${KEYS[@]}"; do
    [[ "${VALUE[$key]}" != "${ORIGINAL[$key]}" ]] && echo "$key"
  done
  return 0
}

# ── Writing .env ────────────────────────────────────────────────────────────
save_env() {
  local tmp key
  tmp="$(mktemp "$ENV_FILE.XXXXXX")"
  [[ -f "$ENV_FILE" ]] && cp -p "$ENV_FILE" "$ENV_FILE.bak"
  [[ -f "$ENV_FILE" ]] || cp "$EXAMPLE_FILE" "$ENV_FILE"
  # Replace KEY=... lines in place (keeps comments and order), append new keys
  local args=()
  for key in "${KEYS[@]}"; do args+=("$key" "${VALUE[$key]}"); done
  awk '
    BEGIN {
      for (i = 2; i <= ARGC - 1; i += 2) { val[ARGV[i]] = ARGV[i + 1]; order[++cnt] = ARGV[i] }
      ARGC = 2
    }
    match($0, /^[[:space:]]*[A-Z_][A-Z0-9_]*=/) {
      k = $0; sub(/^[[:space:]]*/, "", k); sub(/=.*/, "", k)
      if (k in val) { print k "='\''" val[k] "'\''"; seen[k] = 1; next }
    }
    { print }
    END { for (i = 1; i <= cnt; i++) if (!(order[i] in seen)) print order[i] "='\''" val[order[i]] "'\''" }
  ' "$ENV_FILE" "${args[@]}" > "$tmp"
  # Write in place (same inode): jbot has .env bind-mounted as a single file
  # and would keep seeing the old one if it were replaced.
  cat "$tmp" > "$ENV_FILE"
  rm -f "$tmp"
  chmod 600 "$ENV_FILE"
  # jbot (uid 1000) edits the premium account / archive passwords in .env
  if [[ $EUID -eq 0 && "$(stat -c %u "$ENV_FILE")" == "0" ]]; then
    chown 1000:1000 "$ENV_FILE"
  fi
}

# ── Dialog helpers ──────────────────────────────────────────────────────────
preview() {   # value shown in the menu
  local key="$1" v="${VALUE[$1]}"
  if [[ -z "$v" && "$key" == "VPN_TYPE" ]]; then
    echo "(not set, openvpn is used)"
  elif [[ -z "$v" ]]; then
    is_required "$key" && echo "(not set, required)" || echo "(not set)"
  elif is_secret "$key"; then
    echo "•••••••• (set)"
  elif [[ "$key" == OPENVPN_USER && "$(vpn_type)" == "wireguard" ]]; then
    echo "$v (unused with wireguard)"
  elif (( ${#v} > 38 )); then
    echo "${v:0:35}..."
  else
    echo "$v"
  fi
}

validate() {   # $1 key, $2 value → error text on stdout, empty if fine
  local key="$1" v="$2"
  [[ "$v" == *"'"* ]] && { echo "Values cannot contain a single quote (')."; return; }
  [[ "$v" == *$'\n'* ]] && { echo "Values cannot contain line breaks."; return; }
  case "$key" in
    GLUETUN_API_KEY)
      [[ -z "$v" || "$v" =~ ^[A-Za-z0-9]+$ ]] || echo "Use letters and digits only." ;;
    WIREGUARD_PRIVATE_KEY)
      if [[ -n "$v" && ! "$v" =~ $WG_KEY_RE ]]; then
        if [[ "$v" =~ ^[A-Za-z0-9]{40,}$ ]]; then
          echo "This looks like an access token, not the key. Use \"Get it from a NordVPN access token\"."
        else
          echo "A WireGuard key has 44 characters and ends in =."
        fi
      fi ;;
    VPN_TYPE)
      [[ "$v" == "wireguard" || "$v" == "openvpn" ]] || echo "Use wireguard or openvpn." ;;
    SMB_CACHE_MAX_SIZE)
      [[ -z "$v" || "$v" =~ ^[0-9]+(\.[0-9]+)?[KMGT]?$ ]] || echo "Use a size like 10G or 500M (K, M, G, T)." ;;
    DOWNLOADS_SHARE | MOVIES_SHARE | SERIES_SHARE)
      [[ -z "$v" || "$v" =~ $SHARE_RE ]] || echo "Use //server/share or //server/share/folder (forward slashes)." ;;
    DOWNLOADS_PATH | MOVIE_DESTINATION | SERIES_DESTINATION)
      [[ -z "$v" || "$v" == /* ]] || echo "Use an absolute path, starting with /." ;;
    PLEX_API_ROOT)
      [[ -z "$v" || "$v" =~ ^https?:// ]] || echo "Start with http:// or https://." ;;
  esac
  return 0
}

set_value() {   # validates, shows the error and returns 1 if invalid
  local err
  err="$(validate "$1" "$2")"
  if [[ -n "$err" ]]; then
    whiptail --backtitle "$BACKTITLE" --title "INVALID VALUE" --msgbox "\n$err" 10 60
    return 1
  fi
  VALUE[$1]="$2"
}

edit_text() {
  local key="$1" result
  while true; do
    result="$(whiptail --backtitle "$BACKTITLE" --title "${key}" \
      --ok-button "Ok" --cancel-button "Back" \
      --inputbox "\n${DESC[$key]:-${SECTION_OF[$key]}}\n\nLeave empty to unset." 14 72 "${VALUE[$key]}" \
      3>&1 1>&2 2>&3)" || return 0
    set_value "$key" "$result" && return 0
  done
}

edit_secret() {
  local key="$1" choice result items=()
  items+=("set" "Enter a new value")
  [[ -n "${VALUE[$key]}" ]] && items+=("show" "Show the current value" "clear" "Remove the value")
  [[ "$key" == "GLUETUN_API_KEY" ]] && items+=("generate" "Generate a random key")
  [[ "$key" == "WIREGUARD_PRIVATE_KEY" ]] && items=("token" "Get it from a NordVPN access token" "${items[@]}")
  choice="$(whiptail --backtitle "$BACKTITLE" --title "${key}" \
    --ok-button "Select" --cancel-button "Back" \
    --menu "\n${DESC[$key]:-}\n\nCurrently: $(preview "$key")" 18 72 4 "${items[@]}" \
    3>&1 1>&2 2>&3)" || return 0
  case "$choice" in
    set)
      while true; do
        result="$(whiptail --backtitle "$BACKTITLE" --title "${key}" \
          --ok-button "Ok" --cancel-button "Back" \
          --passwordbox "\nEnter the new value for ${key}" 10 72 3>&1 1>&2 2>&3)" || return 0
        [[ -n "$result" ]] || { whiptail --backtitle "$BACKTITLE" --title "EMPTY VALUE" --msgbox "\nUse \"Remove the value\" to unset it." 9 60; continue; }
        set_value "$key" "$result" && return 0
      done ;;
    show)
      whiptail --backtitle "$BACKTITLE" --title "${key}" --msgbox "\n${VALUE[$key]}" 10 72 ;;
    clear)
      VALUE[$key]="" ;;
    generate)
      VALUE[$key]="$(openssl rand -hex 16 2>/dev/null || head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')" ;;
    token)
      fetch_wireguard_key ;;
  esac
}

fetch_wireguard_key() {
  local token key
  token="$(whiptail --backtitle "$BACKTITLE" --title "NORDVPN ACCESS TOKEN" \
    --ok-button "Get key" --cancel-button "Back" \
    --passwordbox "\nCreate an access token at my.nordaccount.com → NordVPN →\nAccess tokens (\"Generate new token\"), then paste it here.\n\nThe token is only used once to fetch your WireGuard key from\nNordVPN and is not saved." 15 72 \
    3>&1 1>&2 2>&3)" || return 0
  [[ -n "$token" ]] || return 0
  local errfile reason
  errfile="$(mktemp)"
  if key="$(printf '%s\n' "$token" | nordvpn_key_from_token 2>"$errfile")"; then
    VALUE[WIREGUARD_PRIVATE_KEY]="$key"
    whiptail --backtitle "$BACKTITLE" --title "WIREGUARD KEY" --msgbox "\nGot your WireGuard key from NordVPN.\n\nYou can revoke the access token in your NordVPN account now." 11 66
  else
    reason="$(cat "$errfile")"
    whiptail --backtitle "$BACKTITLE" --title "NO KEY RECEIVED" --msgbox "\nNordVPN did not return a WireGuard key:\n\n${reason:-unknown error}" 13 72
  fi
  rm -f "$errfile"
}

edit_vpn_type() {
  local cur result wg=OFF ov=OFF
  cur="$(vpn_type)"
  [[ "$cur" == "wireguard" ]] && wg=ON || ov=ON
  result="$(whiptail --backtitle "$BACKTITLE" --title "VPN_TYPE" \
    --ok-button "Ok" --cancel-button "Back" \
    --radiolist "\n${DESC[VPN_TYPE]}" 13 72 2 \
    "wireguard" "WireGuard (NordLynx), needs WIREGUARD_PRIVATE_KEY" "$wg" \
    "openvpn" "OpenVPN, needs OPENVPN_USER/OPENVPN_PASSWORD" "$ov" \
    3>&1 1>&2 2>&3)" || return 0
  VALUE[VPN_TYPE]="$result"
  if [[ "$result" == "wireguard" && -z "${VALUE[WIREGUARD_PRIVATE_KEY]:-}" ]]; then
    LAST_ITEM="WIREGUARD_PRIVATE_KEY"
    edit_secret WIREGUARD_PRIVATE_KEY
  fi
}

edit_debug() {
  local cur="${VALUE[DEBUG]:-0}" on=OFF off=ON result
  [[ "$cur" == "1" || "$cur" == "true" ]] && { on=ON; off=OFF; }
  result="$(whiptail --backtitle "$BACKTITLE" --title "DEBUG" \
    --ok-button "Ok" --cancel-button "Back" \
    --radiolist "\n${DESC[DEBUG]}" 12 60 2 "0" "Off" "$off" "1" "On" "$on" \
    3>&1 1>&2 2>&3)" || return 0
  VALUE[DEBUG]="$result"
}

edit_key() {
  case "$1" in
    DEBUG) edit_debug ;;
    VPN_TYPE) edit_vpn_type ;;
    *) if is_secret "$1"; then edit_secret "$1"; else edit_text "$1"; fi ;;
  esac
}

# ── Main menu ───────────────────────────────────────────────────────────────
main_menu() {
  local items=() key n_changed choice
  for key in "${KEYS[@]}"; do
    is_hidden "$key" && continue
    local mark=" "
    [[ "${VALUE[$key]}" != "${ORIGINAL[$key]}" ]] && mark="*"
    items+=("$key" "$mark $(preview "$key")")
  done
  n_changed="$(changed_keys | wc -l)"
  items+=("SAVE" "Save and apply ($n_changed changed)" "EXIT" "Exit")
  local default=()
  [[ -n "${LAST_ITEM:-}" ]] && default=(--default-item "$LAST_ITEM")
  whiptail --backtitle "$BACKTITLE" --title "JDOWN SETTINGS" \
    --ok-button "Edit" --cancel-button "Exit" "${default[@]}" \
    --menu "\nSelect a variable to edit. * = changed, not saved yet." 30 78 20 "${items[@]}" \
    3>&1 1>&2 2>&3
}

confirm_exit() {
  [[ -z "$(changed_keys)" ]] && return 0
  whiptail --backtitle "$BACKTITLE" --title "UNSAVED CHANGES" --defaultno \
    --yes-button "Discard" --no-button "Back" \
    --yesno "\nYou have unsaved changes:\n\n$(changed_keys | sed 's/^/  /')\n\nDiscard them?" 18 60
}

# ── Save & apply ────────────────────────────────────────────────────────────
check_required() {
  local key missing=()
  for key in "${KEYS[@]}"; do
    is_required "$key" && [[ -z "${VALUE[$key]}" ]] && missing+=("$key")
  done
  (( ${#missing[@]} == 0 )) && return 0
  whiptail --backtitle "$BACKTITLE" --title "REQUIRED VALUES MISSING" \
    --yes-button "Save anyway" --no-button "Back" --defaultno \
    --yesno "\nThe stack won't work without:\n\n$(printf '  %s\n' "${missing[@]}")\nSave anyway?" 18 60
}

share_key_of() {
  case "$1" in
    DOWNLOADS_PATH) echo DOWNLOADS_SHARE ;; MOVIE_DESTINATION) echo MOVIES_SHARE ;; SERIES_DESTINATION) echo SERIES_SHARE ;;
  esac
}

ensure_dirs() {
  local key dir
  for key in DOWNLOADS_PATH MOVIE_DESTINATION SERIES_DESTINATION; do
    dir="${VALUE[$key]:-}"
    [[ -n "${VALUE[$(share_key_of "$key")]:-}" ]] && continue  # a share, shares.sh creates the mountpoint
    [[ -z "$dir" || -d "$dir" ]] && continue
    if whiptail --backtitle "$BACKTITLE" --title "FOLDER MISSING" \
      --yesno "\n$dir ($key) does not exist.\n\nCreate it (owned by uid 1000, used by the containers)?" 12 66; then
      mkdir -p "$dir" && chown 1000:1000 "$dir" 2>/dev/null || true
    fi
  done
}

apply_changes() {
  local changed recreate_all=0 remount=0 key
  changed="$(changed_keys)"
  for key in $changed; do
    [[ "$STACK_KEYS" == *" $key "* ]] && recreate_all=1
    [[ "$SHARE_KEYS" == *" $key "* ]] && { remount=1; recreate_all=1; }
  done

  clear
  save_env
  msg_ok "Saved ${ENV_FILE} (backup: ${ENV_FILE}.bak)"
  echo -e "${TAB}${TAB}${BL}Changed:${CL} $(echo $changed)"

  if ! command -v docker >/dev/null 2>&1; then
    msg_warn "docker not found, start the stack yourself to apply the changes"
    return
  fi
  if ! whiptail --backtitle "$BACKTITLE" --title "APPLY CHANGES" \
    --yesno "\nRecreate the containers now so the changes take effect?\n\n$( ((recreate_all)) && echo 'VPN, path or share settings changed: the whole stack is restarted, running downloads are interrupted.' || echo 'Only containers whose settings changed are recreated.')" 13 66; then
    msg_info "Not applied. Apply later with: cd ${APP_DIR} && docker compose up -d"
    return
  fi
  cd "$APP_DIR"
  if ((recreate_all)); then
    msg_info "Recreating the whole stack"
    docker compose down
    if ((remount)); then
      msg_info "Mounting the shares"
      "$APP_DIR/shares.sh" apply || msg_warn "Not all shares are mounted, see above. Writes to an unmounted share fail until it is fixed."
    fi
    docker compose up -d
  else
    msg_info "Recreating changed containers"
    docker compose up -d
  fi
  msg_ok "Changes applied"
}

main() {
  # Helper for the installer: `config.sh --nordvpn-key` reads a token on stdin
  if [[ "${1:-}" == "--nordvpn-key" ]]; then
    nordvpn_key_from_token
    exit
  fi
  [[ -f "$EXAMPLE_FILE" ]] || die "$EXAMPLE_FILE not found, run this from the jdown folder."
  command -v whiptail >/dev/null 2>&1 || die "whiptail is missing (apt install whiptail)."
  if [[ -e "$ENV_FILE" && ! -w "$ENV_FILE" ]] || [[ ! -e "$ENV_FILE" && ! -w "$APP_DIR" ]]; then
    die "Cannot write $ENV_FILE, run as root."
  fi
  load_keys

  local choice
  while true; do
    if ! choice="$(main_menu)"; then
      confirm_exit && break || continue
    fi
    case "$choice" in
      "") ;;
      EXIT) confirm_exit && break ;;
      SAVE)
        if [[ -z "$(changed_keys)" ]]; then
          whiptail --backtitle "$BACKTITLE" --title "NOTHING TO SAVE" --msgbox "\nNo changes." 9 40
          continue
        fi
        check_required || continue
        ensure_dirs
        apply_changes
        exit 0 ;;
      *) LAST_ITEM="$choice"; edit_key "$choice" ;;
    esac
  done
  clear
  msg_info "No changes saved"
}

main "$@"
