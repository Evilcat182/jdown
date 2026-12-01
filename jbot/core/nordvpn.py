"""NordVPN's public server API: which servers NordVPN recommends right now.

NordVPN ranks them by distance and load; jbot shows them sorted by load,
lower load means more bandwidth left on that server ("fastest"). No login is
needed. jbot itself is not behind the VPN, so these requests come from your
own IP, which NordVPN already knows as your provider.
"""
import threading
import time
import requests
import config
from .logger import log

PREFIX = "[NordVPN]"
API = "https://api.nordvpn.com/v1"
TECHNOLOGY = {"wireguard": "wireguard_udp", "openvpn": "openvpn_udp"}
FASTEST_MARKED = 3   # servers marked as fastest in the list
FASTEST_POOL = 5     # servers the "Fastest" choice lets gluetun pick from
COUNTRIES_TTL = 24 * 3600

_countries: dict = {"at": 0.0, "data": None}
_lock = threading.Lock()


def _get(path: str, params: dict | None = None):
    res = requests.get(f"{API}{path}", params=params, timeout=config.get_config("request_timeout_seconds"))
    res.raise_for_status()
    return res.json()


def _country_id(name: str) -> int | None:
    with _lock:
        if _countries["data"] is None or time.monotonic() - _countries["at"] > COUNTRIES_TTL:
            data = _get("/servers/countries")
            _countries.update(at=time.monotonic(), data={c["name"].casefold(): c["id"] for c in data})
        return _countries["data"].get(name.casefold())


def recommended_servers(country: str, city: str, vpn_type: str, known: set[str] | None = None) -> list[dict]:
    """Recommended servers in a country (and city), lowest load first:
    [{"hostname", "city", "load", "fastest"}]. Only hostnames gluetun knows
    (`known`) are returned, gluetun can't connect to others.
    Raises requests.RequestException / ValueError when the API fails."""
    country_id = _country_id(country)
    if country_id is None:
        raise ValueError(f"NordVPN doesn't know the country '{country}'")
    params = {"filters[country_id]": country_id, "limit": 50}
    if vpn_type in TECHNOLOGY:
        params["filters[servers_technologies][identifier]"] = TECHNOLOGY[vpn_type]
    servers = []
    for s in _get("/servers/recommendations", params):
        loc = (s.get("locations") or [{}])[0].get("country", {})
        server_city = (loc.get("city") or {}).get("name", "")
        hostname = s.get("hostname", "")
        if city and server_city.casefold() != city.casefold():
            continue
        if known is not None and hostname not in known:
            continue
        servers.append({"hostname": hostname, "city": server_city, "load": s.get("load", 100)})
    servers.sort(key=lambda s: s["load"])  # stable: NordVPN's order breaks ties
    for i, s in enumerate(servers):
        s["fastest"] = i < FASTEST_MARKED
    return servers


def fastest_hostnames(country: str, city: str, vpn_type: str, known: set[str] | None) -> list[str]:
    """The FASTEST_POOL lowest-load servers, [] if the API can't tell."""
    try:
        servers = recommended_servers(country, city, vpn_type, known)
    except (requests.RequestException, ValueError) as exc:
        log(f"Could not get the fastest servers: {exc}", PREFIX, "warning")
        return []
    return [s["hostname"] for s in servers[:FASTEST_POOL]]
