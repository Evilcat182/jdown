import time
import config
from core import (
    log, gluetun_is_configured, gluetun_get_server_selection,
    gluetun_get_status, gluetun_get_connection, gluetun_restart_vpn, gluetun_wait_connected,
    gluetun_get_credentials, gluetun_set_credentials, gluetun_set_status,
    jdown_downloads_start, jdown_downloads_suspend, jdown_downloads_resume,
)
from core.gluetun import switch_lock, CONNECT_TIMEOUT, CONNECT_ATTEMPTS, PLACEHOLDER_LOGIN
from core.vpn_switch import switch_server, remember_downloads, credentials_configured

PREFIX = "[VPN]"
POLL_INTERVAL = 30   # seconds between checks
STUCK_AFTER = 120    # reconnect if gluetun has no tunnel for this long
GLUETUN_STARTUP_TIMEOUT = 120  # seconds to wait for gluetun's API when jbot starts


def _matches(current: list[str], wanted: list[str]) -> bool:
    return sorted(v.casefold() for v in current) == sorted(v.casefold() for v in wanted)


def _is_saved_selection(current: dict, country: str, city: str) -> bool:
    return _matches(current["countries"], [country]) and _matches(current["cities"], [city] if city else [])


_login_missing_logged = False
_stopped_for_login = False  # jbot stopped the VPN because no login was saved


def enforce_credentials(startup: bool = False) -> bool:
    """Make gluetun use the VPN login saved in jbot's settings. gluetun starts
    with a placeholder login (docker-compose.yml), so this also runs after every
    gluetun restart. Returns True if a login is saved."""
    global _login_missing_logged, _stopped_for_login
    current = gluetun_get_credentials()
    if current is None:
        return credentials_configured()  # gluetun not reachable (yet)
    cur_user, cur_password = current

    if not credentials_configured():
        # Migration: a login still set in .env (OPENVPN_USER) is taken over once
        if cur_user and cur_password and PLACEHOLDER_LOGIN not in (cur_user, cur_password):
            config.patch_config({"vpn_user": cur_user, "vpn_password": cur_password})
            log("Took over the VPN login from .env, it is now managed in jbot's settings", PREFIX)
            _login_missing_logged = False
            return True
        if not _login_missing_logged:
            log("No VPN login set, enter it in jbot's settings (VPN section)", PREFIX, "warning")
            _login_missing_logged = True
        # Don't let OpenVPN hammer the servers with the placeholder login
        if gluetun_get_status() == "running":
            _stopped_for_login = gluetun_set_status("stopped")
        return False

    _login_missing_logged = False
    user, password = config.get_config("vpn_user"), config.get_config("vpn_password")
    # The password only at startup: a user mismatch catches every gluetun
    # restart, and comparing passwords each round would loop on any mismatch
    if cur_user != user or (startup and cur_password != password):
        log("Applying the saved VPN login to gluetun", PREFIX)
        gluetun_set_credentials(user, password)  # gluetun (re)starts the VPN with it
        _stopped_for_login = False
    elif _stopped_for_login:
        if gluetun_get_status() == "stopped":
            gluetun_set_status("running")
        _stopped_for_login = False
    return True


def enforce_selection(last_error: str | None = None) -> str | None:
    """Re-apply the saved VPN server choice if gluetun runs with something else
    (e.g. its compose default after a container restart).
    Returns the current error message, so repeated failures are logged once."""
    country = config.get_config("vpn_country")
    city = config.get_config("vpn_city")
    if not country:
        return None

    current = gluetun_get_server_selection()
    if current is None:
        return last_error  # gluetun not reachable (yet), try again next round

    if _is_saved_selection(current, country, city):
        return None

    target = f"{country}/{city}" if city else country
    log(f"Re-applying saved VPN server '{target}'", PREFIX)
    result = switch_server(country, city)
    if result["ok"]:
        return None
    message = result["error"]
    error = f"Could not apply saved VPN server '{target}': {message}"
    if error != last_error:
        log(error, PREFIX, "error")
    return error


def check_tunnel(down_since: float | None) -> float | None:
    """Reconnect when gluetun has been without a tunnel for STUCK_AFTER seconds.
    OpenVPN keeps retrying a dead or rejecting server (TLS timeout, AUTH_FAILED)
    forever, a reconnect makes gluetun pick another server from the filter.
    Returns the time the tunnel went down, or None while it is up."""
    if gluetun_get_status() != "running":
        return None  # stopped on purpose or not reachable, nothing to repair
    if gluetun_get_connection():
        if down_since is not None:
            log("VPN connection is back", PREFIX)
        pending = config.get_config("vpn_resume_downloads")
        if pending:
            config.patch_config({"vpn_resume_downloads": ""})
            jdown_downloads_resume(pending)
        return None

    now = time.monotonic()
    if down_since is None:
        return now
    if now - down_since < STUCK_AFTER:
        return down_since
    log(f"No VPN connection for {int(now - down_since)}s, reconnecting to another server", PREFIX, "warning")
    remember_downloads(jdown_downloads_suspend())
    gluetun_restart_vpn()
    return now


def startup():
    """On jbot start: stop downloads, put gluetun on the saved server, and once
    a tunnel is up always start the downloads."""
    config.patch_config({"vpn_resume_downloads": ""})
    jdown_downloads_suspend()

    current = None
    deadline = time.monotonic() + GLUETUN_STARTUP_TIMEOUT
    while time.monotonic() < deadline:
        current = gluetun_get_server_selection()
        if current is not None:
            break
        time.sleep(2)
    if current is None:
        log(f"Gluetun not reachable after {GLUETUN_STARTUP_TIMEOUT}s", PREFIX, "error")
        remember_downloads("RUNNING")
        return

    if not enforce_credentials(startup=True):
        remember_downloads("RUNNING")  # started once a login is saved and connects
        return
    current = gluetun_get_server_selection() or current

    country = config.get_config("vpn_country")
    city = config.get_config("vpn_city")
    if country and not _is_saved_selection(current, country, city):
        log(f"Re-applying saved VPN server '{f'{country}/{city}' if city else country}'", PREFIX)
        switch_server(country, city, resume="RUNNING")  # remembers RUNNING if it fails
        return

    if gluetun_wait_connected(CONNECT_TIMEOUT * CONNECT_ATTEMPTS):
        log("VPN connected, starting downloads", PREFIX)
        jdown_downloads_resume("RUNNING")
    else:
        remember_downloads("RUNNING")


LOGIN_POLL_INTERVAL = 10


def login_loop(stop):
    """Until JDownloader is ready and run() takes over: only keep gluetun on
    the saved VPN login (or stopped without one). JDownloader may need the VPN
    to finish its first start, so this must not wait for it."""
    if not gluetun_is_configured():
        return
    startup_done = False
    while not stop.is_set():
        if switch_lock.acquire(blocking=False):  # a login/server change from the UI runs
            try:
                if gluetun_get_credentials() is not None:
                    enforce_credentials(startup=not startup_done)
                    startup_done = True
            except Exception as exc:
                log(f"Unexpected error: {exc}", PREFIX, "error")
            finally:
                switch_lock.release()
        stop.wait(LOGIN_POLL_INTERVAL)


def run():
    if not gluetun_is_configured():
        log("GLUETUN_API_KEY not set, VPN server selection disabled", PREFIX, "warning")
        jdown_downloads_start()
        return
    log("Starting VPN watcher", PREFIX)
    with switch_lock:
        try:
            startup()
        except Exception as exc:
            log(f"Unexpected error during startup: {exc}", PREFIX, "error")
    last_error = None
    down_since = None
    while True:
        try:
            # A switch from the web UI is waiting for its tunnel, leave it alone
            if switch_lock.acquire(blocking=False):
                try:
                    if enforce_credentials():
                        last_error = enforce_selection(last_error)
                        down_since = check_tunnel(down_since)
                    else:
                        down_since = None
                finally:
                    switch_lock.release()
            else:
                down_since = None
        except Exception as exc:
            log(f"Unexpected error: {exc}", PREFIX, "error")
        time.sleep(POLL_INTERVAL)
