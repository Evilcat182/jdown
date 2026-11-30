from pathlib import Path
import threading
from core.logger import log, set_debug
import json
import os

CONFIG_JSON_PATH = "/config/jbot.json"
_PREFIX = "[CONFIG]"

_path = Path(CONFIG_JSON_PATH)

# Two kinds of values, each with exactly one home:
#
#   deploy=True  Deployment values (paths, internal URLs, the gluetun API key).
#                Set in .env / docker-compose.yml, the environment always wins
#                and they are not shown in the web UI.
#   otherwise    App settings, edited in the web UI and stored in jbot.json.
#                An environment variable only seeds the value on first start
#                (when jbot.json does not have it yet), so existing .env setups
#                are migrated once and the UI wins afterwards.
#
#   secret=True  Never sent to the browser. The UI only learns whether it is set.
_SCHEMA = {
    # ── Automation toggles ──────────────────────────────────────────────────
    "linkgrabber":              {"default": True,  "env": "AUTOSTART_DOWNLOADS",    "type": bool, "ui": True, "event": True},
    "downloads":                {"default": True,  "env": "AUTOORGANIZE_DOWNLOADS", "type": bool, "ui": True, "event": True},
    "plex":                     {"default": True,  "env": "PLEX_SCAN_ENABLED",      "type": bool, "ui": True, "event": True},
    "delete_source":            {"default": False, "env": "DELETE_SOURCE",          "type": bool, "ui": True, "event": True},
    "dialogs":                  {"default": True,  "env": "AUTOANSWER_DIALOGS",     "type": bool, "ui": True, "event": True},

    # ── Paths (container side of the volumes in docker-compose.yml) ─────────
    "scan_path":                {"default": "/output",      "env": "SCAN_PATH",          "type": str, "deploy": True},
    "downloads_path":           {"default": "/output",      "env": None,                 "type": str, "deploy": True},
    "movie_destination":        {"default": "/data/movies", "env": None,                 "type": str, "deploy": True},
    "series_destination":       {"default": "/data/series", "env": None,                 "type": str, "deploy": True},

    # ── VPN account (pushed to gluetun through its control server) ──────────
    "vpn_user":                 {"default": "", "env": None, "type": str, "ui": True},
    "vpn_password":             {"default": "", "env": None, "type": str, "ui": True, "secret": True},

    # ── Plex ────────────────────────────────────────────────────────────────
    "plex_api_root":            {"default": "", "env": "PLEX_API_ROOT",       "type": str, "ui": True},
    "plex_token":               {"default": "", "env": "PLEX_TOKEN",          "type": str, "ui": True, "secret": True},
    "plex_movie_lib_name":      {"default": "", "env": "PLEX_MOVIE_LIB_NAME", "type": str, "ui": True},
    "plex_show_lib_name":       {"default": "", "env": "PLEX_SHOW_LIB_NAME",  "type": str, "ui": True},

    # ── JDownloader ─────────────────────────────────────────────────────────
    "extraction_passwords":     {"default": "", "env": "EXTRACTION_PASSWORDS",     "type": str, "ui": True},
    "premium_account_hoster":   {"default": "", "env": "PREMIUM_ACCOUNT_HOSTER",   "type": str, "ui": True},
    "premium_account_username": {"default": "", "env": "PREMIUM_ACCOUNT_USERNAME", "type": str, "ui": True},
    "premium_account_password": {"default": "", "env": "PREMIUM_ACCOUNT_PASSWORD", "type": str, "ui": True, "secret": True},

    # ── Diagnostics ─────────────────────────────────────────────────────────
    "debug":                    {"default": False, "env": "DEBUG", "type": bool, "ui": True},

    # ── Organizer templates ─────────────────────────────────────────────────
    "movie_settings": {
        "default": {
            "folder_template_name": "{title} {year_in_brackets}",
            "file_template_name":   "{dotted_title}.{year}.{video_codec}.{screen_size}",
            "mandatory": ["title", "dotted_title", "year", "video_codec", "screen_size"],
        },
        "env": None, "type": dict, "ui": True,
    },
    "series_settings": {
        "default": {
            "folder_template_name":         "{title} {year_in_brackets}",
            "file_template_name":           "{dotted_title}.{season_and_episode}.{dotted_episode_title}.{video_codec}.{screen_size}",
            "episode_folder_template_name": "{dotted_title}.{season_and_episode}.{dotted_episode_title}.{video_codec}.{screen_size}",
            "mandatory": ["title", "dotted_title", "season_and_episode", "video_codec", "screen_size"],
        },
        "env": None, "type": dict, "ui": True,
    },
    "organizer_excludes": {
        "default": [
            {"Pattern": "*.nfo",        "Dir": False, "CS": False},
            {"Pattern": "*.jpg",        "Dir": False, "CS": False},
            {"Pattern": "*.txt",        "Dir": False, "CS": False},
            {"Pattern": "*.url",        "Dir": False, "CS": False},
            {"Pattern": "*.iso",        "Dir": False, "CS": False},
            {"Pattern": "*-sample.*",   "Dir": False, "CS": False},
            {"Pattern": "sample.*",     "Dir": False, "CS": False},
            {"Pattern": "proof",        "Dir": True,  "CS": False},
            {"Pattern": "sample",       "Dir": True,  "CS": False},
        ],
        "env": None, "type": list, "ui": True
    },
    "video_extensions":         {"default": [".mkv", ".mp4", ".avi", ".m4v", ".mov", ".wmv"],        "env": "VIDEO_EXTENSIONS",         "type": list, "ui": True},
    "media_confidence_fields":  {"default": ["screen_size", "source", "video_codec", "audio_codec"], "env": "MEDIA_CONFIDENCE_FIELDS",  "type": list, "ui": True},

    # ── VPN server selection (set via the VPN section, re-applied to gluetun) ─
    "vpn_country":              {"default": "", "env": None, "type": str},
    "vpn_city":                 {"default": "", "env": None, "type": str},
    # Downloads state to restore once the VPN is connected again (set when a switch failed)
    "vpn_resume_downloads":     {"default": "", "env": None, "type": str},

    # ── Internal (deployment) ───────────────────────────────────────────────
    "gluetun_api_url":          {"default": "http://gluetun:8000",    "env": "GLUETUN_API_URL",          "type": str, "deploy": True},
    "gluetun_api_key":          {"default": "",                       "env": "GLUETUN_API_KEY",          "type": str, "deploy": True},
    "gluetun_proxy_url":        {"default": "http://gluetun:8888",    "env": "GLUETUN_PROXY_URL",        "type": str, "deploy": True},
    "gluetun_servers_file":     {"default": "/gluetun/servers.json",  "env": "GLUETUN_SERVERS_FILE",     "type": str, "deploy": True},
    "api_base_url":             {"default": "http://gluetun:3128",    "env": "API_BASE_URL",             "type": str, "deploy": True},
    "request_timeout_seconds":  {"default": 10,                       "env": "REQUEST_TIMEOUT_SECONDS",  "type": int, "deploy": True},
    "wait_timeout_seconds":     {"default": 120,                      "env": "WAIT_TIMEOUT_SECONDS",     "type": int, "deploy": True},
}

_EVENTS: dict[str, threading.Event] = {}
for key, val in _SCHEMA.items():
    if val.get("event"):
        _EVENTS[key] = threading.Event()

# The live config values
_store: dict = {}

def _save():
    json_data = json.dumps(_store,indent=2)
    _path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = _path.parent / f"_{_path.name}"
    tmp_path.write_text(json_data)
    os.replace(tmp_path,_path)
    log(f"Config saved to {_path}", _PREFIX, "debug")

def _load_file() -> dict:
    if not _path.exists():
        log(f"No config file at {_path}, using defaults", _PREFIX, "debug")
        return {}
    try:
        return json.loads(_path.read_text())
    except Exception as exc:
        log(f"Could not read {_path}: {exc}", _PREFIX, "error")
        return {}

def _apply_to_event(key: str, value: bool):
    ev = _EVENTS.get(key)
    if ev is None:
        return
    ev.set() if value else ev.clear()

def _convert_str_to_bool(string:str) -> bool:
    return string.lower().strip() in ["1","true","yes"]

def _convert_str_to_list(string: str) -> list:
    """Accept a JSON array or a comma-separated string."""
    string = string.strip()
    if string.startswith("["):
        return json.loads(string)
    return [item.strip() for item in string.split(",") if item.strip()]

def _convert_type(key: str, value) -> object:
    wanted_type = _SCHEMA.get(key).get("type")
    if wanted_type is bool:
        return _convert_str_to_bool(str(value))
    if wanted_type is int:
        return int(value)
    if wanted_type is list and isinstance(value, str):
        return _convert_str_to_list(value)
    if wanted_type is dict and isinstance(value, str):
        return json.loads(value)
    return value
        

def _env_value(key: str):
    """The converted value of the key's environment variable, or None if it is
    not set (or empty: compose passes unset .env entries as empty strings)."""
    name = _SCHEMA[key].get("env")
    if not name:
        return None
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return None
    try:
        return _convert_type(key, raw)
    except (ValueError, TypeError) as exc:
        log(f"Ignoring invalid env var {name}='{raw}': {exc}", _PREFIX, "error")
        return None


def _load() -> dict:
    file_data = _load_file()
    for key, spec in _SCHEMA.items():
        value = spec.get("default")
        env_value = _env_value(key)

        if spec.get("deploy"):
            # Deployment value: the environment is the only source
            if env_value is not None:
                value = env_value
        elif key in file_data:
            try:
                value = _convert_type(key, file_data[key])
            except (ValueError, TypeError) as exc:
                log(f"Ignoring invalid file value for '{key}': {exc}", _PREFIX, "error")
        elif env_value is not None:
            # First start with this key: take the old .env value over once
            log(f"Config '{key}' taken over from env var {spec['env']}", _PREFIX)
            value = env_value
        _store[key] = value
    return file_data


# startup.py runs as its own process (and is retried while JDownloader is not
# ready), so only write the file when loading actually changed something:
# otherwise it could overwrite a change just saved by the main process.
if _load() != _store:
    _save()
for key, ev in _EVENTS.items():
    ev.set() if _store.get(key) else ev.clear()
set_debug(bool(_store.get("debug")))


# ── Change listeners ──────────────────────────────────────────────────────────
# (keys, callback) pairs. A callback runs in its own thread with the set of
# changed keys whenever patch_config() changed one of its keys.
_listeners: list[tuple[set, callable]] = []


def on_change(keys, callback):
    _listeners.append((set(keys), callback))


def _notify(changed: set):
    for keys, callback in _listeners:
        hit = keys & changed
        if not hit:
            continue
        def run(cb=callback, hit=hit):
            try:
                cb(hit)
            except Exception as exc:
                log(f"Applying changed settings {sorted(hit)} failed: {exc}", _PREFIX, "error")
        threading.Thread(target=run, daemon=True, name="config-listener").start()


# ── Accessors ─────────────────────────────────────────────────────────────────
def get_config(key: str):
    return _store.get(key)


def get_event(key: str) -> threading.Event | None:
    return _EVENTS.get(key)


def get_state():
    return {key: ev.is_set() for key, ev in _EVENTS.items()}


def get_ui_values() -> dict:
    """App settings for the web UI. Secrets are left out, "secrets_set" tells
    which of them have a value."""
    result = {"secrets_set": {}}
    for key, spec in _SCHEMA.items():
        if not spec.get("ui"):
            continue
        if spec.get("secret"):
            result["secrets_set"][key] = bool(_store.get(key))
        else:
            result[key] = _store.get(key)
    return result


def is_ui_key(key: str) -> bool:
    return bool(_SCHEMA.get(key, {}).get("ui"))


def is_secret(key: str) -> bool:
    return bool(_SCHEMA.get(key, {}).get("secret"))


def set_config(key: str, value, save=True):
    """Update one value, sync its event, persist to file."""
    patch_config({key: value}, save=save)


def patch_config(updates: dict, save=True):
    """Update several values at once, save once, then notify listeners.
    Raises KeyError for unknown keys and ValueError/TypeError for invalid
    values, before anything is changed."""
    converted = {}
    for key, value in updates.items():
        if key not in _SCHEMA:
            raise KeyError(key)
        converted[key] = _convert_type(key, value)

    changed = set()
    for key, value in converted.items():
        if _store.get(key) != value:
            changed.add(key)
        _store[key] = value
        _apply_to_event(key, value)
        if key == "debug":
            set_debug(bool(value))
    if save:
        _save()
    if changed:
        _notify(changed)
