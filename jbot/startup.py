import sys
import config
from core import log, jdown_wait_ready, jdown_apply_extraction_passwords, jdown_ensure_premium_account, jdown_config_set

log(f"startup.py started with API_BASE_URL='{config.get_config("api_base_url")}'", type="debug")
log(f"startup.py DEBUG mode is {'ON' if config.get_config("debug") else 'OFF'}", type="debug")
# Exit code 2 = JDownloader not ready yet, main.py retries quietly
log("Waiting for JDownloader to get ready ...", type="debug")
if not jdown_wait_ready(quiet=True):
    sys.exit(2)

log("JDownloader is ready", type="debug")
jdown_apply_extraction_passwords()

if not jdown_ensure_premium_account():
    log("Premium account setup failed, continuing anyway", type="error")

# SET DeleteArchiveFilesAfterExtractionAction to "Delete files from disk"
log("Setting config DeleteArchiveFilesAfterExtractionAction to 'Delete files from disk'")
if not jdown_config_set(
    "org.jdownloader.extensions.extraction.ExtractionConfig",
    "cfg/org.jdownloader.extensions.extraction.ExtractionExtension",
    "DeleteArchiveFilesAfterExtractionAction",
    "NULL"
):
    log("Failed to set DeleteArchiveFilesAfterExtractionAction", type="error")
    sys.exit(1)

# SET IfFileExistsAction to "Auto-Rename the new File"
log("Setting config IfFileExistsAction to 'Auto-Rename the new File'")
if not jdown_config_set(
    "org.jdownloader.extensions.extraction.ExtractionConfig",
    "cfg/org.jdownloader.extensions.extraction.ExtractionExtension",
    "IfFileExistsAction",
    "AUTO_RENAME"
):
    log("Failed to set IfFileExistsAction", type="error")
    sys.exit(1)

# jbot starts the downloads itself once the VPN is connected (watchers/vpn.py),
# JDownloader's own autostart would start them before that
log("Setting config AutoStartDownloadOption to 'NEVER'")
if not jdown_config_set(
    "org.jdownloader.settings.GeneralSettings",
    "null",  # core settings have no extension storage
    "AutoStartDownloadOption",
    "NEVER"
):
    log("Failed to set AutoStartDownloadOption", type="warning")

log("startup.py finished successfully", type="debug")
