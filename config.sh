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
  [OPENVPN_USER]="NordVPN service username (NordVPN dashboard → Manual setup → Service credentials), not your e-mail."
  [OPENVPN_PASSWORD]="NordVPN service password."
  [GLUETUN_API_KEY]="Shared secret between gluetun and jbot. Letters and digits only. Changing it recreates the whole stack."
  [DOWNLOADS_PATH]="Folder where JDownloader saves downloads. In the LXC: /data/downloads (bind-mount a host folder there with pct set -mpX)."
  [MOVIE_DESTINATION]="Folder where organized movies are placed. In the LXC: /data/movies."
  [SERIES_DESTINATION]="Folder where organized series are placed. In the LXC: /data/series."
  [PREMIUM_ACCOUNT_HOSTER]="Hoster domain of your premium account, e.g. rapidgator.net."
  [PREMIUM_ACCOUNT_USERNAME]="Premium account username."
  [PREMIUM_ACCOUNT_PASSWORD]="Premium account password."
  [EXTRACTION_PASSWORDS]="Archive passwords JDownloader tries when extracting, separated by commas."
  [PLEX_API_ROOT]="Plex server address including the port, e.g. http://192.168.1.10:32400."
  [PLEX_TOKEN]="Your X-Plex-Token."
  [PLEX_MOVIE_LIB_NAME]="Plex movie library name, exactly as shown in Plex."
  [PLEX_SHOW_LIB_NAME]="Plex TV show library name, exactly as shown in Plex."
  [FF_OPEN_URL]="URL(s) Firefox opens on start, separated by |."
  [DEBUG]="Verbose debug logging of all containers."
)
SECRETS=" OPENVPN_PASSWORD GLUETUN_API_KEY PREMIUM_ACCOUNT_PASSWORD PLEX_TOKEN "
REQUIRED=" OPENVPN_USER OPENVPN_PASSWORD GLUETUN_API_KEY DOWNLOADS_PATH MOVIE_DESTINATION SERIES_DESTINATION "
# Changes to these need the whole stack recreated (gluetun shares its network)
STACK_KEYS=" OPENVPN_USER OPENVPN_PASSWORD GLUETUN_API_KEY "

is_secret()   { [[ "$SECRETS" == *" $1 "* ]]; }
is_required() { [[ "$REQUIRED" == *" $1 "* ]]; }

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
      elif [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)= ]]; then
        key="${BASH_REMATCH[1]}"
        KEYS+=("$key"); SECTION_OF[$key]="$section"; VALUE[$key]=""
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
  for key in "${KEYS[@]}"; do ORIGINAL[$key]="${VALUE[$key]}"; done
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
  chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"
}

# ── Dialog helpers ──────────────────────────────────────────────────────────
preview() {   # value shown in the menu
  local key="$1" v="${VALUE[$1]}"
  if [[ -z "$v" ]]; then
    is_required "$key" && echo "(not set, required)" || echo "(not set)"
  elif is_secret "$key"; then
    echo "•••••••• (set)"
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
  esac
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
    *) if is_secret "$1"; then edit_secret "$1"; else edit_text "$1"; fi ;;
  esac
}

# ── Main menu ───────────────────────────────────────────────────────────────
main_menu() {
  local items=() key section="" n_changed choice
  for key in "${KEYS[@]}"; do
    if [[ "${SECTION_OF[$key]}" != "$section" ]]; then
      section="${SECTION_OF[$key]}"
      items+=("── ${section}" "")
    fi
    local mark=" "
    [[ "${VALUE[$key]}" != "${ORIGINAL[$key]}" ]] && mark="*"
    items+=("$key" "$mark $(preview "$key")")
  done
  n_changed="$(changed_keys | wc -l)"
  items+=("──" "" "SAVE" "Save and apply ($n_changed changed)" "EXIT" "Exit")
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

ensure_dirs() {
  local key dir
  for key in DOWNLOADS_PATH MOVIE_DESTINATION SERIES_DESTINATION; do
    dir="${VALUE[$key]:-}"
    [[ -z "$dir" || -d "$dir" ]] && continue
    if whiptail --backtitle "$BACKTITLE" --title "FOLDER MISSING" \
      --yesno "\n$dir ($key) does not exist.\n\nCreate it (owned by uid 1000, used by the containers)?" 12 66; then
      mkdir -p "$dir" && chown 1000:1000 "$dir" 2>/dev/null || true
    fi
  done
}

apply_changes() {
  local changed recreate_all=0 key
  changed="$(changed_keys)"
  for key in $changed; do [[ "$STACK_KEYS" == *" $key "* ]] && recreate_all=1; done

  clear
  save_env
  msg_ok "Saved ${ENV_FILE} (backup: ${ENV_FILE}.bak)"
  echo -e "${TAB}${TAB}${BL}Changed:${CL} $(echo $changed)"

  if ! command -v docker >/dev/null 2>&1; then
    msg_warn "docker not found, start the stack yourself to apply the changes"
    return
  fi
  if ! whiptail --backtitle "$BACKTITLE" --title "APPLY CHANGES" \
    --yesno "\nRecreate the containers now so the changes take effect?\n\n$( ((recreate_all)) && echo 'The VPN settings changed: the whole stack is restarted, running downloads are interrupted.' || echo 'Only containers whose settings changed are recreated.')" 13 66; then
    msg_info "Not applied. Apply later with: cd ${APP_DIR} && docker compose up -d"
    return
  fi
  cd "$APP_DIR"
  if ((recreate_all)); then
    msg_info "Recreating the whole stack"
    docker compose down && docker compose up -d
  else
    msg_info "Recreating changed containers"
    docker compose up -d
  fi
  msg_ok "Changes applied"
}

main() {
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
      "──"* | "") ;;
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
