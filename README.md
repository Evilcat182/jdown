# JDownloader + VPN + Bot Docker Setup

This stack provides a fully automated, VPN-routed download pipeline:

- **gluetun** — routes all traffic through a VPN (NordVPN, WireGuard or OpenVPN), acts as the shared network namespace for all services
- **firefox** — containerized browser with uBlock Origin and the JDownloader extension pre-installed, so Click & Load works out of the box
- **jdownloader** — download manager, accessible via web UI, all traffic goes through the VPN
- **jdown-bot** — Python automation layer that auto-starts downloads, organizes finished files into movie/series destinations, renames them, and triggers a Plex media scan on success

## Proxmox LXC (one-liner)

On a Proxmox VE 8/9 host you can create a ready-to-use LXC with the same installer engine as the [Proxmox VE helper scripts](https://community-scripts.org) (same menus, defaults/advanced settings and `update` command). Run it in the host shell as root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Evilcat182/jdown/proxmox_lxc/proxmox/ct/jdown.sh)"
```

It creates an unprivileged Debian 13 LXC (4 cores, 4096 MiB RAM, 20 GB disk, TUN/TAP enabled for gluetun), installs Docker, clones this repo to `/opt/jdown`, asks for the VPN type and your NordVPN WireGuard key (or an access token, from which it fetches the key) or, for OpenVPN, your service credentials, writes `.env` (with a generated `GLUETUN_API_KEY`) and starts the stack. The web UIs are then at `CT-IP:5800` / `5801` / `8080`, as described below.

The scripts live in [`proxmox/ct/jdown.sh`](proxmox/ct/jdown.sh) (runs on the host) and [`proxmox/install/jdown-install.sh`](proxmox/install/jdown-install.sh) (runs inside the container), laid out like the helper-scripts repo.

**After the install**

- Settings (VPN, paths, API key, Firefox start URL, debug): run `config` in the container. It lists the `.env` variables, lets you edit them, saves `.env` (with a `.env.bak` backup) and recreates the containers so the changes apply. Outside the LXC the same tool is `./config.sh`. Plex is not listed there, set the `PLEX_*` variables in `.env` by hand.
- Premium account and archive passwords: jbot's web UI → *Settings* → *JDownloader*. They are stored in `.env` too, jbot writes them there.
- Update: run `update` in the container (OS packages, git pull, pull images, rebuild jbot, recreate the stack).

**SMB shares.** Each of the three folders can be a local folder (default) or an SMB share. The installer asks for each (`//server/share` or `//server/share/folder`, empty = local) and for the SMB login; later you change them with `config` (`DOWNLOADS_SHARE`, `MOVIES_SHARE`, `SERIES_SHARE`, `SMB_USER`, `SMB_PASSWORD`, `SMB_DOMAIN`). The shares are mounted **inside the LXC**, nothing is mounted on the Proxmox host:

- The kernel doesn't allow NFS or SMB/CIFS mounts in an unprivileged container (the *Mount filesystems: nfs, cifs* option of the installer can't change that), so `shares.sh` mounts them in userspace with rclone over FUSE. The installer enables FUSE for the container by default. For an existing container, enable it on the host: `pct set <CTID> -features nesting=1,keyctl=1,fuse=1` and restart it. NFS is not supported.
- One systemd unit per share (`jdown-share@movies` etc.) mounts it before Docker starts. `shares.sh status` shows what is mounted; `config` remounts and restarts the stack when you change a share.
- If a share isn't mounted, its folder is read-only for the stack, so downloads/organizing fail visibly instead of filling the container's disk.
- **Movies and series shares** have no local cache: jbot copies a file front to back, and rclone streams it straight to the NAS (`--vfs-cache-mode minimal`). jbot's copy progress is the real upload progress, 100% means the file is on the NAS, and nothing takes space in the container.
- **The downloads share** needs a local cache in the container (`/var/cache/jdown-rclone/downloads`, `--vfs-cache-mode full`): JDownloader writes files in pieces, and organizing reads a finished file while rclone may still be uploading it. A file is uploaded about 5 s after it's closed, and its cached copy is removed once it has been uploaded and not touched for 1 hour, or earlier when the cache grows beyond `SMB_CACHE_MAX_SIZE` (default `10G`, set with `config`). Files that are open or not uploaded yet are never removed, so the container's disk needs room for the running downloads (with extraction: the archive plus the extracted file).
- Keep downloads local if you can: then nothing is cached at all, downloads use the container's disk directly and finished movies/series are streamed to the NAS.

**Host directories (bind mounts).** Downloads and organized media go to `/data/downloads`, `/data/movies` and `/data/series` in the container. To keep them on host storage (e.g. for Plex), add bind mounts on the host and restart the container:

```bash
pct set <CTID> -mp0 /tank/media/movies,mp=/data/movies -mp1 /tank/media/series,mp=/data/series
pct reboot <CTID>
```

All containers in the stack write as uid 1000, which is uid **101000** on the host in an unprivileged LXC, so the host directories must be writable by it:

```bash
chown -R 101000:101000 /tank/media/movies /tank/media/series
```

**Without prompts.** The engine's usual variables work (`var_ctid`, `var_cpu`, `var_ram`, `var_disk`, `var_net`, `var_brg`, ...). On top of that, `var_vpn_type` (`wireguard`/`openvpn`), `var_wg_key` or `var_vpn_user` / `var_vpn_pass` skip the VPN prompts, `var_downloads_share` / `var_movies_share` / `var_series_share` (empty = local) and `var_smb_user` / `var_smb_pass` / `var_smb_domain` skip the storage prompts, and `JDOWN_BRANCH` picks the branch to install (default `proxmox_lxc`).

**WireGuard kernel module.** On the host, the script loads the `wireguard` module (and adds it to `/etc/modules-load.d/`), so gluetun can use the fast kernel implementation. Without it gluetun falls back to its slower userspace WireGuard.

**Troubleshooting.** If Docker containers fail to start inside the LXC with a `permission denied` error from runc/sysctl, update the Proxmox host (`apt update && apt full-upgrade`). That's an AppArmor/LXC incompatibility fixed in newer `pve-container`/`lxc-pve` packages.

## 1. Create .env

Copy the example file next to `docker-compose.yml` and fill in the values:

```bash
cp .env.example .env
```

`.env` is gitignored, so your credentials stay out of the repository.

### Required variables

| Variable | Description |
|---|---|
| `VPN_TYPE` | `wireguard` (recommended) or `openvpn`. If it's missing, `openvpn` is used, so older `.env` files keep working |
| `WIREGUARD_PRIVATE_KEY` | For `wireguard`: your NordVPN WireGuard (NordLynx) private key, see [The WireGuard private key](#the-wireguard-private-key) |
| `OPENVPN_USER` | For `openvpn`: NordVPN service username (not your e-mail) |
| `OPENVPN_PASSWORD` | For `openvpn`: NordVPN service password |
| `GLUETUN_API_KEY` | API key for gluetun's control server, see [The gluetun API key](#the-gluetun-api-key) |
| `DOWNLOADS_PATH` | Host path where JDownloader saves files |
| `MOVIE_DESTINATION` | Host path where organized movies are placed |
| `SERIES_DESTINATION` | Host path where organized series are placed |
| `DOWNLOADS_SHARE` / `MOVIES_SHARE` / `SERIES_SHARE` | Optional: mount the path from an SMB share (`//server/share[/folder]`) instead of a local folder, with `SMB_USER`, `SMB_PASSWORD`, `SMB_DOMAIN`. Only in the Proxmox LXC (mounted by `shares.sh`), see [SMB shares](#proxmox-lxc-one-liner) |

### The WireGuard private key

WireGuard is the recommended VPN type. It has no login, so NordVPN can't throttle it (with OpenVPN, many reconnects or server switches in a short time end in `AUTH_FAILED` for a while), and it connects in about a second.

NordVPN doesn't show the key in its dashboard, you fetch it once with an access token:

1. Create a token at [my.nordaccount.com](https://my.nordaccount.com/) → NordVPN → *Access tokens* → *Generate new token*.
2. Either run `config` (or `./config.sh`), select `WIREGUARD_PRIVATE_KEY` → *Get it from a NordVPN access token*, or fetch it yourself:

```bash
curl -s -u "token:YOUR_TOKEN" https://api.nordvpn.com/v1/users/services/credentials | grep -o '"nordlynx_private_key":"[^"]*"'
```

The key is 44 characters long and ends in `=`. Put it in `.env` as `WIREGUARD_PRIVATE_KEY` and set `VPN_TYPE=wireguard`. You can revoke the token afterwards, the key keeps working. Treat the key like a password: anyone who has it can use your NordVPN account.

### The gluetun API key

`GLUETUN_API_KEY` is a shared secret between gluetun and jbot, and you can choose any value:

- **gluetun** gets it via `HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE` and only answers control-server requests (port 8000) that send this key.
- **jbot** sends it in the `X-API-Key` header to show the VPN status and switch the VPN server.

Both are filled from the same `.env` entry, so they always match. `docker compose up` stops with an error if it is missing.

Use letters and digits only (no `"`, `\` or `$`, which would break the JSON value or Compose's variable syntax), ideally 20+ characters. To generate one:

```bash
openssl rand -hex 16
```

Port 8000 is not published to the host, so only containers in the stack's network can reach the control server. After changing the key, recreate the whole stack, because restarting gluetun also cuts the network of Firefox and JDownloader:

```bash
docker compose down && docker compose up -d
```

### Optional variables

| Variable | Description |
|---|---|
| `WEB_AUTHENTICATION_USERNAME` | JDownloader web UI username (default: `admin`) |
| `WEB_AUTHENTICATION_PASSWORD` | JDownloader web UI password |
| `PREMIUM_ACCOUNT_HOSTER` | Hoster domain, e.g. `rapidgator.net` (also editable in jbot's web UI) |
| `PREMIUM_ACCOUNT_USERNAME` | Premium account username (web UI too) |
| `PREMIUM_ACCOUNT_PASSWORD` | Premium account password (web UI too) |
| `EXTRACTION_PASSWORDS` | Comma-separated list of archive passwords (web UI too) |
| `PLEX_API_ROOT` | Plex server URL, e.g. `http://plex:32400` |
| `PLEX_TOKEN` | Plex authentication token |
| `PLEX_MOVIE_LIB_NAME` | Plex movie library name to scan |
| `PLEX_SHOW_LIB_NAME` | Plex TV show library name to scan |
| `FF_OPEN_URL` | URL(s) Firefox opens on start; separate multiple with `\|` |
| `DEBUG` | Set to `1` to enable verbose debug logging (default: `0`) |
| `PROXY_USER` | Username for the HTTP proxy (port 8888) |
| `PROXY_PASSWORD` | Password for the HTTP proxy (port 8888) |

## 2. Start the stack

Start all services:

```bash
docker compose up -d
```

Stop everything:

```bash
docker compose down
```

## 3. Access JDownloader

Open:

```
https://HOST-IP:5800
```

Login with the credentials set in `WEB_AUTHENTICATION_USERNAME` / `WEB_AUTHENTICATION_PASSWORD`.

## 4. Access Firefox

Open:

```
http://HOST-IP:5801
```

The browser has uBlock Origin (with a built-in exception for Click & Load) and the JDownloader extension pre-installed. Use it to browse download sites — Click & Load will send links directly to JDownloader.

## 5. Access jdown-bot

Open:

```
http://HOST-IP:8080
```

The web UI has three sections:

### Downloads

Shows all active JDownloader packages with progress, speed, and ETA. Controls:

- **Start All / Stop All** — start or stop the download controller
- Per-package **Start**, **Stop**, and **Remove** buttons

### Scanner

Scans the output folder for finished (or unlinked) media folders. Folders still actively downloading are automatically excluded. For each detected folder:

- Media metadata (title, year, type, resolution, codec, etc.) is detected via guessit and can be edited before organizing
- **Organize** — copies the folder to the correct movie or series destination using the configured naming templates; errors are shown inline on the card
- **Remove** — deletes the folder and all its contents

### Settings / Automation toggles

| Toggle | Description |
|---|---|
| **Autostart Downloads** | Automatically start downloading grabbed links |
| **Auto organize when finished** | Rename and move completed downloads to their destination |
| **Invoke Plex Media Scan** | Trigger a Plex library scan after a successful organize |
| **Delete downloaded source** | Remove the source folder after a successful copy |
| **Auto-answer Dialogs** | Automatically confirm JDownloader dialogs (e.g. external link requests) |

### Settings / VPN

Shows the VPN status and public IP, and lets you switch the VPN country (and optionally city and server) at runtime. Gluetun reconnects in place, so JDownloader and Firefox keep running; active downloads resume automatically.

The choice is saved in jbot's config and re-applied whenever gluetun runs with something else, e.g. after a container restart with the `SERVER_COUNTRIES` default from `docker-compose.yml`. The country/city list comes from gluetun's server list, kept in the `jdown_config_gluetun` volume. jbot has gluetun refresh it once the VPN is connected after every start, and again whenever it is older than 12 hours (gluetun's own `UPDATER_PERIOD` timer restarts with the container, so on its own it may never run). An outdated list with servers that no longer exist is the most common reason a switch fails.

**Server.** Below country and city you pick which server to use:

- *Any server*: gluetun picks one at random in that country/city.
- *⚡ Fastest*: gluetun picks from the 5 servers with the lowest load right now. They are looked up again every time the choice is applied (switch, gluetun restart), so they stay current.
- A specific server. The list shows the servers NordVPN currently recommends there (nearby and not overloaded), with their load, lowest first. The 3 least loaded are marked ⚡.

The loads come from NordVPN's public server API, which jbot asks directly (not through the VPN). Lower load means more free bandwidth, so it's the best indicator for speed that's available before connecting.

Before switching, jbot stops running (or paused) downloads, because they would lose their connections when the tunnel drops. Once the new tunnel is up, jbot restores the previous state. If downloads were stopped, they stay stopped. If no tunnel comes up at all, the state is saved, and jbot restarts the downloads as soon as the VPN is connected again. A manual "Stop" in the web UI cancels that restart. Reconnects that jbot triggers itself (re-applying the saved server, a stuck tunnel) behave the same way.

When jbot starts, it first stops the downloads, re-applies the saved server if needed, and then **always** starts the downloads once the VPN is connected. JDownloader's own autostart is therefore set to `NEVER` on startup, so it can't start downloads before the VPN is up.

A switch only counts once the new tunnel is up. If a server doesn't connect within 20 s, jbot has gluetun try another server in that country. After 3 failed servers it switches back to the previous one and doesn't save the new choice. With a specific server chosen there is nothing else to try, so pick *Fastest* if switches fail. If the VPN drops at runtime and stays down for 2 minutes, jbot reconnects, and gluetun then picks a different server in the same country.

#### Switching often fails / `TLS key negotiation failed` / `ENETUNREACH`

The server list built into the gluetun image can be years old, so many of its IPs no longer exist. jbot refreshes it automatically once the VPN is up (see above), but that needs a working tunnel. If no server connects at all, update the list manually. This runs outside the VPN, so it also works while the tunnel is down. Then restart the stack so gluetun loads the new list:

```bash
sudo podman run --rm --volumes-from gluetun qmcgaw/gluetun:v3.41.3 update -enduser -providers nordvpn
sudo podman restart gluetun && sudo podman restart jdownloader firefox jbot
```

`AUTH_FAILED` in the gluetun log (OpenVPN only) right after many switches or restarts in a row means NordVPN is temporarily throttling logins for your account. Wait about 15 minutes without switching, and it works again. To avoid it for good, switch to WireGuard, which has no login: see [The WireGuard private key](#the-wireguard-private-key).

### Settings / JDownloader

Archive passwords (comma-separated) and a premium account (hoster domain, username, password). They are handed to JDownloader when you save and again on every jbot start. A premium account is only added if JDownloader has no account for that user yet, and removing an archive password here does not remove it from JDownloader.

The values live in `.env` (`EXTRACTION_PASSWORDS`, `PREMIUM_ACCOUNT_*`): the page shows what is there, and saving writes it back, so `.env` and the web UI always agree. For that, `.env` is mounted into jbot (`/stack/.env`), and because jbot runs as uid 1000 the file must be writable by it. The Proxmox installer, `update` and `config` take care of that; elsewhere run `chown 1000:1000 .env`. If jbot can't write `.env`, saving shows an error with that hint.

## 6. Browsing through VPN

Some mobile first suckers like my friend lexar prefere the mobile browsing expirience, because they are unwilling to lift their lazy asses of the coach.
<br>Well fear no more lazy bastards ...<br>
The stack exposes an HTTP proxy on port **8888** (via gluetun, so all traffic goes through the VPN).

### 6.1 System-wide proxy

Configure your device's Wi-Fi proxy settings to route all traffic through the VPN:

| Field | Value |
|---|---|
| Host | `HOST-IP` |
| Port | `8888` |

**iOS:** Settings → Wi-Fi → tap your network → Configure Proxy → Manual  
**Android:** Settings → Wi-Fi → long-press your network → Modify → Advanced → Proxy → Manual

### 6.2 Browser proxy (Firefox)

To use the proxy only in Firefox without changing system settings, configure it via `about:config`:

| Preference | Value |
|---|---|
| `network.proxy.type` | `1` |
| `network.proxy.http` | `HOST-IP` |
| `network.proxy.http_port` | `8888` |
| `network.proxy.ssl` | `HOST-IP` |
| `network.proxy.ssl_port` | `8888` |
| `network.proxy.allow_hijacking_localhost` | `true` |

> **Note:** `network.proxy.allow_hijacking_localhost` must be `true` to allow Click & Load to work —  
> Firefox blocks proxy forwarding of `127.0.0.1` requests by default, regardless of other proxy settings.

## 7. Development

By default jbot runs the code baked into its image, so after changing anything under `jbot/` you need to rebuild:

```bash
docker compose up -d --build jbot
```

For faster iteration, mount the source into the container instead:

```bash
cp docker-compose.override.yml.example docker-compose.override.yml
```

Compose automatically merges `docker-compose.override.yml` on top of `docker-compose.yml`, so code changes then only need `docker compose restart jbot`. The override file is gitignored. To run without it (e.g. to test the production setup), name the file explicitly: `docker compose -f docker-compose.yml up -d`.
