import subprocess
import sys
import threading

from core import log

# Run startup.py first (blocks until done)
log("Running startup.py...")
result = subprocess.run([sys.executable, "-u", "/app/startup.py"])
if result.returncode != 0:
    sys.exit(result.returncode)

# Import after startup so JDownloader is ready
import config
from core import jdown_apply_extraction_passwords, jdown_ensure_premium_account
from watchers import dialogs, downloads, linkgrabber, vpn
from web import app

# Settings that JDownloader keeps itself are applied right when they change in the UI
config.on_change({"extraction_passwords"}, lambda _: jdown_apply_extraction_passwords())
config.on_change({"premium_account_hoster", "premium_account_username", "premium_account_password"},
                 lambda _: jdown_ensure_premium_account())

log("Starting watchers...")
threading.Thread(
    target=linkgrabber.run,
    args=(config.get_event("linkgrabber"),),
    daemon=True,
    name="watcher-linkgrabber",
).start()

threading.Thread(
    target=downloads.run,
    args=(config.get_event("downloads"),),
    daemon=True,
    name="watcher-downloads",
).start()

threading.Thread(
    target=dialogs.run,
    args=(config.get_event("dialogs"),),
    daemon=True,
    name="watcher-dialogs",
).start()

threading.Thread(
    target=vpn.run,
    daemon=True,
    name="watcher-vpn",
).start()

# Always use waitress: Flask's debug server exposes the Werkzeug debugger,
# which allows remote code execution. DEBUG only raises log verbosity.
log("Starting web UI on port 8080...")
from waitress import serve
serve(app, host="0.0.0.0", port=8080)
