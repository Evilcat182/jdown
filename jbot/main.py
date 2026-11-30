import subprocess
import sys
import threading
import time

import config
from core import log, jdown_apply_extraction_passwords, jdown_ensure_premium_account
from core.state import jdownloader_ready
from watchers import dialogs, downloads, linkgrabber, vpn
from web import app

STARTUP_RETRY_SECONDS = 30

# Settings that JDownloader keeps itself are applied right when they change in the UI
config.on_change({"extraction_passwords"},
                 lambda _: jdownloader_ready.is_set() and jdown_apply_extraction_passwords())
config.on_change({"premium_account_hoster", "premium_account_username", "premium_account_password"},
                 lambda _: jdownloader_ready.is_set() and jdown_ensure_premium_account())


def start_thread(target, name, *args):
    threading.Thread(target=target, args=args, daemon=True, name=name).start()


def setup_jdownloader():
    """Configure JDownloader once it is ready, then start the watchers.

    JDownloader may only become ready after the VPN is up: on a fresh install it
    downloads its own files on first start, and gluetun lets nothing out without
    a tunnel. So this retries forever in the background while the web UI (where
    the VPN login is entered) is already running."""
    attempt = 0
    while True:
        attempt += 1
        log("Running startup.py...", type="debug")
        code = subprocess.run([sys.executable, "-u", "/app/startup.py"]).returncode
        if code == 0:
            break
        if code != 2:
            log(f"startup.py failed (exit code {code}), retrying in {STARTUP_RETRY_SECONDS}s", type="error")
        elif attempt == 1 or attempt % 10 == 0:  # first time, then about every 5 minutes
            log("Waiting for JDownloader. If the VPN is not connected yet, enter the VPN login "
                "in the settings: JDownloader needs the VPN to finish its first start.", type="warning")
        time.sleep(STARTUP_RETRY_SECONDS)

    log("JDownloader is ready")
    jdownloader_ready.set()
    login_loop_stop.set()  # the full VPN watcher takes over the login from here
    log("Starting watchers...")
    start_thread(linkgrabber.run, "watcher-linkgrabber", config.get_event("linkgrabber"))
    start_thread(downloads.run, "watcher-downloads", config.get_event("downloads"))
    start_thread(dialogs.run, "watcher-dialogs", config.get_event("dialogs"))
    start_thread(vpn.run, "watcher-vpn")


# The VPN login must reach gluetun before JDownloader can finish starting
login_loop_stop = threading.Event()
start_thread(vpn.login_loop, "vpn-login", login_loop_stop)
start_thread(setup_jdownloader, "setup-jdownloader")

# Always use waitress: Flask's debug server exposes the Werkzeug debugger,
# which allows remote code execution. DEBUG only raises log verbosity.
log("Starting web UI on port 8080...")
from waitress import serve
serve(app, host="0.0.0.0", port=8080)
