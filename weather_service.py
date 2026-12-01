# -*- coding: utf-8 -*-
"""Qt-free Hybrid BMKG + Open-Meteo multi-location Weather service (free, no API key).

Combines:
  1. Hierarchical Location Search: Open-Meteo Geocoding (`admin2`/`admin3`) +
     OpenStreetMap Nominatim (supports subdistrict/village queries such as
     "Gejayan, Sleman, DIY" or raw coordinates "-7.7542, 110.3971").
  2. Official BMKG Kelurahan/Desa (`adm4`) Forecasts for Indonesia (radar-calibrated
     local weather, rainfall mm, cloud cover, wind direction), dynamically resolved
     via Kemendagri `wilayah.id` and cached in memory.
  3. Open-Meteo 1-batched Forecast for ALL saved cities: per-1-hour outlook,
     rain probability %, feels-like temperature, and full 5-day global coverage.

Uses Python standard library only (`urllib.request`, `urllib.parse`, `json`, `re`).
"""
from __future__ import annotations

import json
import re
import threading
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Any

OPEN_METEO_FORECAST_URL = "https://api.open-meteo.com/v1/forecast"
OPEN_METEO_GEOCODE_URL = "https://geocoding-api.open-meteo.com/v1/search"
NOMINATIM_SEARCH_URL = "https://nominatim.openstreetmap.org/search"
NOMINATIM_REVERSE_URL = "https://nominatim.openstreetmap.org/reverse"
WILAYAH_API_BASE = "https://wilayah.id/api"
BMKG_FORECAST_URL = "https://api.bmkg.go.id/publik/prakiraan-cuaca"

WEATHER_USER_AGENT = "Morgana-Companion/1.7.1 (https://github.com/AtayaFiqriRisqullah/Morgana-Companion)"
MAX_WEATHER_LOCATIONS = 10

_ADM4_RE = re.compile(r"^\d{2}\.\d{2}\.\d{2}\.\d{4}$")
_COORDS_RE = re.compile(r"^\s*(-?\d{1,2}(?:\.\d+)?)\s*[,;\s]\s*(-?\d{1,3}(?:\.\d+)?)\s*$")
_WILAYAH_LOCK = threading.Lock()
_WILAYAH_CACHE: dict[str, list[dict[str, str]]] = {}
_WILAYAH_CACHE_MAX = 256

# Exact WMO weather code table matching bot-wa (`CUACA_WMO`) & BMKG WMO codes
WMO_WEATHER: dict[int, tuple[str, str]] = {
    0: ("Cerah", "☀️"),
    1: ("Cerah berawan", "🌤️"),
    2: ("Berawan sebagian", "⛅"),
    3: ("Berawan", "☁️"),
    4: ("Berawan tebal", "☁️"),
    5: ("Udara kabur", "🌫️"),
    10: ("Asap", "🌫️"),
    45: ("Berkabut", "🌫️"),
    48: ("Berkabut", "🌫️"),
    51: ("Gerimis ringan", "🌦️"),
    53: ("Gerimis", "🌦️"),
    55: ("Gerimis lebat", "🌦️"),
    56: ("Gerimis dingin", "🌦️"),
    57: ("Gerimis dingin", "🌦️"),
    60: ("Hujan ringan", "🌧️"),
    61: ("Hujan ringan", "🌧️"),
    63: ("Hujan sedang", "🌧️"),
    65: ("Hujan lebat", "🌧️"),
    66: ("Hujan dingin", "🌧️"),
    67: ("Hujan dingin", "🌧️"),
    71: ("Salju ringan", "🌨️"),
    73: ("Salju sedang", "🌨️"),
    75: ("Salju lebat", "❄️"),
    77: ("Butiran salju", "❄️"),
    80: ("Hujan lokal ringan", "🌦️"),
    81: ("Hujan lokal", "🌧️"),
    82: ("Hujan lokal deras", "🌧️"),
    85: ("Hujan salju ringan", "🌨️"),
    86: ("Hujan salju lebat", "❄️"),
    95: ("Badai petir", "⛈️"),
    96: ("Badai petir & hujan es", "⛈️"),
    97: ("Hujan petir", "⛈️"),
    99: ("Badai petir & hujan es", "⛈️"),
}

DAY_SHORT_ID: tuple[str, ...] = ("Sen", "Sel", "Rab", "Kam", "Jum", "Sab", "Min")

# Quick 1-click Indonesian city presets with pre-verified official BMKG adm4 codes
INDONESIA_CITY_PRESETS: tuple[dict[str, Any], ...] = (
    {"name": "Yogyakarta", "region": "Kota Yogyakarta, DI Yogyakarta, Indonesia", "lat": -7.7956, "lon": 110.3695, "adm4": "34.71.04.1001"},
    {"name": "Jakarta", "region": "DKI Jakarta, Indonesia", "lat": -6.2088, "lon": 106.8456, "adm4": "31.74.01.1001"},
    {"name": "Bandung", "region": "Kota Bandung, Jawa Barat, Indonesia", "lat": -6.9175, "lon": 107.6191, "adm4": "32.73.01.1001"},
    {"name": "Surabaya", "region": "Kota Surabaya, Jawa Timur, Indonesia", "lat": -7.2575, "lon": 112.7521, "adm4": "35.78.07.1004"},
    {"name": "Semarang", "region": "Kota Semarang, Jawa Tengah, Indonesia", "lat": -6.9667, "lon": 110.4167, "adm4": "33.74.01.1001"},
    {"name": "Solo", "region": "Kota Surakarta, Jawa Tengah, Indonesia", "lat": -7.5755, "lon": 110.8243, "adm4": "33.72.03.1009"},
    {"name": "Malang", "region": "Kota Malang, Jawa Timur, Indonesia", "lat": -7.9666, "lon": 112.6326, "adm4": "35.73.01.1001"},
    {"name": "Denpasar", "region": "Kota Denpasar, Bali, Indonesia", "lat": -8.6705, "lon": 115.2126, "adm4": "51.71.03.2004"},
    {"name": "Medan", "region": "Kota Medan, Sumatera Utara, Indonesia", "lat": 3.5952, "lon": 98.6722, "adm4": "12.71.05.1002"},
    {"name": "Makassar", "region": "Kota Makassar, Sulawesi Selatan, Indonesia", "lat": -5.1477, "lon": 119.4327, "adm4": "73.71.13.1001"},
)

_ID_ALIASES: dict[str, str] = {
    "yogyakarta": "daerah istimewa yogyakarta",
    "diy": "daerah istimewa yogyakarta",
    "jogja": "daerah istimewa yogyakarta",
    "special region of yogyakarta": "daerah istimewa yogyakarta",
    "daerah khusus ibukota jakarta": "dki jakarta",
    "jakarta": "dki jakarta",
    "special capital region of jakarta": "dki jakarta",
    "solo": "kota surakarta",
    "surakarta": "kota surakarta",
    "central jakarta": "kota jakarta pusat",
    "south jakarta": "kota jakarta selatan",
    "west jakarta": "kota jakarta barat",
    "east jakarta": "kota jakarta timur",
    "north jakarta": "kota jakarta utara",
    "jakarta pusat": "kota jakarta pusat",
    "jakarta selatan": "kota jakarta selatan",
    "jakarta barat": "kota jakarta barat",
    "jakarta timur": "kota jakarta timur",
    "jakarta utara": "kota jakarta utara",
    "west java": "jawa barat",
    "central java": "jawa tengah",
    "east java": "jawa timur",
    "north sumatra": "sumatera utara",
    "west sumatra": "sumatera barat",
    "south sumatra": "sumatera selatan",
    "south sulawesi": "sulawesi selatan",
    "north sulawesi": "sulawesi utara",
    "east kalimantan": "kalimantan timur",
    "west kalimantan": "kalimantan barat",
    "south kalimantan": "kalimantan selatan",
    "central kalimantan": "kalimantan tengah",
}


def valid_adm4(raw: Any) -> str:
    s = str(raw or "").strip()
    return s if _ADM4_RE.match(s) else ""


def is_indonesia_coord(lat: float, lon: float) -> bool:
    return -11.5 <= float(lat) <= 6.5 and 94.5 <= float(lon) <= 141.5


def wmo_info(code: int | None) -> tuple[str, str]:
    """Return `(Indonesian description, emoji icon)` for an Open-Meteo/BMKG WMO code."""
    if code is None:
        return ("Cuaca tidak diketahui", "🌡️")
    try:
        return WMO_WEATHER.get(int(code), ("Cuaca tidak diketahui", "🌡️"))
    except (TypeError, ValueError):
        return ("Cuaca tidak diketahui", "🌡️")


def is_rainy_wmo(code: int | None) -> bool:
    try:
        c = int(code) if code is not None else -1
    except (TypeError, ValueError):
        return False
    return c in (51, 53, 55, 56, 57, 60, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 97, 99)


def _wmo_severity(code: int | None) -> int:
    """Rank weather severity so daily summaries highlight rain/storms over clouds."""
    try:
        c = int(code) if code is not None else -1
    except (TypeError, ValueError):
        return 0
    if c in (95, 96, 97, 99):
        return 6
    if c in (65, 82):
        return 5
    if c in (63, 81):
        return 4
    if c in (60, 61, 80, 55):
        return 3
    if c in (51, 53, 56, 57):
        return 2
    if c in (3, 4, 45, 48):
        return 1
    return 0


def _safe_float(val: Any) -> float | None:
    if val is None or isinstance(val, bool):
        return None
    try:
        f = float(val)
        return None if (f != f) else f
    except (TypeError, ValueError):
        return None


def _safe_int(val: Any) -> int | None:
    f = _safe_float(val)
    return int(round(f)) if f is not None else None


@dataclass
class WeatherHourSlot:
    time_label: str  # "09:00"
    temp: int | None
    rain_prob: int | None
    code: int | None
    icon: str
    desc: str
    precip_mm: float | None = None


@dataclass
class WeatherDayForecast:
    date_iso: str     # "2026-12-01"
    day_label: str    # "Hari ini" / "Besok" / "Rab"
    temp_min: int | None
    temp_max: int | None
    rain_prob: int | None
    code: int | None
    icon: str
    desc: str
    precip_mm: float | None = None


@dataclass
class LocationWeather:
    location_id: str
    name: str
    region: str
    lat: float
    lon: float
    primary: bool = False
    adm4: str = ""
    source: str = "Open-Meteo"
    bmkg_area: str = ""
    current_temp: int | None = None
    feels_like: int | None = None
    humidity: int | None = None
    wind_kmh: int | None = None
    wind_dir: str = ""
    cloud_cover: int | None = None
    precip_mm: float | None = None
    current_code: int | None = None
    current_icon: str = "🌡️"
    current_desc: str = "Tidak diketahui"
    today_min: int | None = None
    today_max: int | None = None
    today_rain_prob: int | None = None
    today_code: int | None = None
    today_icon: str = "🌡️"
    today_desc: str = "Tidak diketahui"
    hourly: list[WeatherHourSlot] = field(default_factory=list)
    daily: list[WeatherDayForecast] = field(default_factory=list)
    fetched_at: str = ""

    @property
    def needs_umbrella(self) -> bool:
        return (
            (self.today_rain_prob is not None and self.today_rain_prob >= 50)
            or (self.precip_mm is not None and self.precip_mm >= 0.5)
            or is_rainy_wmo(self.current_code)
            or is_rainy_wmo(self.today_code)
        )

    def to_briefing_dict(self) -> dict[str, Any]:
        """Compact JSON-safe summary dict for Daily Briefing & cache storage."""
        return {
            "location_id": self.location_id,
            "name": self.name,
            "region": self.region,
            "lat": self.lat,
            "lon": self.lon,
            "primary": self.primary,
            "adm4": self.adm4,
            "source": self.source,
            "bmkg_area": self.bmkg_area,
            "current_temp": self.current_temp,
            "feels_like": self.feels_like,
            "humidity": self.humidity,
            "wind_kmh": self.wind_kmh,
            "wind_dir": self.wind_dir,
            "cloud_cover": self.cloud_cover,
            "precip_mm": self.precip_mm,
            "current_code": self.current_code,
            "current_icon": self.current_icon,
            "current_desc": self.current_desc,
            "today_min": self.today_min,
            "today_max": self.today_max,
            "today_rain_prob": self.today_rain_prob,
            "today_code": self.today_code,
            "today_icon": self.today_icon,
            "today_desc": self.today_desc,
            "needs_umbrella": self.needs_umbrella,
            "fetched_at": self.fetched_at,
            "hourly": [
                {
                    "time_label": h.time_label,
                    "temp": h.temp,
                    "rain_prob": h.rain_prob,
                    "code": h.code,
                    "icon": h.icon,
                    "desc": h.desc,
                    "precip_mm": h.precip_mm,
                }
                for h in self.hourly
            ],
            "daily": [
                {
                    "date_iso": d.date_iso,
                    "day_label": d.day_label,
                    "temp_min": d.temp_min,
                    "temp_max": d.temp_max,
                    "rain_prob": d.rain_prob,
                    "code": d.code,
                    "icon": d.icon,
                    "desc": d.desc,
                    "precip_mm": d.precip_mm,
                }
                for d in self.daily
            ],
        }

    @classmethod
    def from_dict(cls, raw: dict[str, Any]) -> LocationWeather | None:
        if not isinstance(raw, dict) or not raw.get("name"):
            return None
        hourly = [
            WeatherHourSlot(
                time_label=str(h.get("time_label") or ""),
                temp=_safe_int(h.get("temp")),
                rain_prob=_safe_int(h.get("rain_prob")),
                code=_safe_int(h.get("code")),
                icon=str(h.get("icon") or "🌡️"),
                desc=str(h.get("desc") or ""),
                precip_mm=_safe_float(h.get("precip_mm")),
            )
            for h in (raw.get("hourly") or [])
            if isinstance(h, dict)
        ]
        daily = [
            WeatherDayForecast(
                date_iso=str(d.get("date_iso") or ""),
                day_label=str(d.get("day_label") or ""),
                temp_min=_safe_int(d.get("temp_min")),
                temp_max=_safe_int(d.get("temp_max")),
                rain_prob=_safe_int(d.get("rain_prob")),
                code=_safe_int(d.get("code")),
                icon=str(d.get("icon") or "🌡️"),
                desc=str(d.get("desc") or ""),
                precip_mm=_safe_float(d.get("precip_mm")),
            )
            for d in (raw.get("daily") or [])
            if isinstance(d, dict)
        ]
        return cls(
            location_id=str(raw.get("location_id") or ""),
            name=str(raw.get("name") or ""),
            region=str(raw.get("region") or ""),
            lat=_safe_float(raw.get("lat")) or 0.0,
            lon=_safe_float(raw.get("lon")) or 0.0,
            primary=bool(raw.get("primary", False)),
            adm4=valid_adm4(raw.get("adm4")),
            source=str(raw.get("source") or "Open-Meteo"),
            bmkg_area=str(raw.get("bmkg_area") or ""),
            current_temp=_safe_int(raw.get("current_temp")),
            feels_like=_safe_int(raw.get("feels_like")),
            humidity=_safe_int(raw.get("humidity")),
            wind_kmh=_safe_int(raw.get("wind_kmh")),
            wind_dir=str(raw.get("wind_dir") or ""),
            cloud_cover=_safe_int(raw.get("cloud_cover")),
            precip_mm=_safe_float(raw.get("precip_mm")),
            current_code=_safe_int(raw.get("current_code")),
            current_icon=str(raw.get("current_icon") or "🌡️"),
            current_desc=str(raw.get("current_desc") or "Tidak diketahui"),
            today_min=_safe_int(raw.get("today_min")),
            today_max=_safe_int(raw.get("today_max")),
            today_rain_prob=_safe_int(raw.get("today_rain_prob")),
            today_code=_safe_int(raw.get("today_code")),
            today_icon=str(raw.get("today_icon") or "🌡️"),
            today_desc=str(raw.get("today_desc") or "Tidak diketahui"),
            hourly=hourly,
            daily=daily,
            fetched_at=str(raw.get("fetched_at") or ""),
        )


@dataclass
class WeatherFetchResult:
    ok: bool
    items: list[LocationWeather] = field(default_factory=list)
    fetched_at: str = ""
    from_cache: bool = False
    error: str = ""
    resolved_adm4s: dict[str, str] = field(default_factory=dict)


@dataclass
class WeatherSearchResult:
    ok: bool
    results: list[dict[str, Any]] = field(default_factory=list)
    error: str = ""


def _http_get_json(url: str, params: dict[str, Any] | None = None, timeout: float = 10.0) -> Any:
    full_url = f"{url}?{urllib.parse.urlencode(params)}" if params else url
    req = urllib.request.Request(
        full_url,
        headers={"User-Agent": WEATHER_USER_AGENT, "Accept": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _friendly_net_error(exc: Exception) -> str:
    if isinstance(exc, urllib.error.HTTPError):
        if exc.code == 429:
            return "Weather API rate limited — try again in a minute."
        return f"Weather API HTTP {exc.code}."
    if isinstance(exc, (urllib.error.URLError, TimeoutError, OSError)):
        return "Offline or weather service unreachable."
    return f"Weather request failed ({type(exc).__name__})."


# ---------------------------------------------------------------------------
# Indonesian Administrative Wilayah (`adm4`) Dynamic Resolver (for BMKG API)
# ---------------------------------------------------------------------------
def _norm_admin_strict(s: Any) -> str:
    txt = str(s or "").lower().strip()
    txt = re.sub(r"\bkab\.?\b", "kabupaten", txt)
    txt = re.sub(r"\badm\.?\b", "", txt)
    txt = re.sub(
        r"^(provinsi|kecamatan|kec\.?|kelurahan|kel\.?|desa|kapanewon|kalurahan)\s+",
        "",
        txt,
    )
    return re.sub(r"[^a-z0-9]+", " ", txt).strip()


def _norm_admin_loose(s: Any) -> str:
    txt = _norm_admin_strict(s)
    return re.sub(
        r"^(daerah istimewa|daerah khusus ibukota|dki|kabupaten|kota)\s+",
        "",
        txt,
    ).strip()


def _match_wilayah_item(
    items: list[dict[str, str]],
    candidates: list[str | None],
    *,
    prefer_kota: bool = False,
) -> dict[str, str] | None:
    if not items:
        return None
    strict_cands: list[str] = []
    loose_cands: list[str] = []
    for raw in candidates:
        if not raw:
            continue
        ns = _norm_admin_strict(raw)
        nl = _norm_admin_loose(raw)
        if not ns:
            continue
        mapped = _ID_ALIASES.get(ns) or _ID_ALIASES.get(nl)
        if mapped:
            strict_cands.append(_norm_admin_strict(mapped))
            loose_cands.append(_norm_admin_loose(mapped))
        strict_cands.append(ns)
        loose_cands.append(nl)
        if prefer_kota and not ns.startswith(("kota ", "kabupaten ")):
            strict_cands.insert(0, f"kota {ns}")

    # Pass 1: exact strict match (preserves Kota vs Kabupaten)
    for c in strict_cands:
        for it in items:
            if _norm_admin_strict(it.get("name")) == c:
                return it
    # Pass 2: exact loose match (prefers Kota when prefer_kota=True)
    ordered = (
        sorted(items, key=lambda x: 0 if _norm_admin_strict(x.get("name")).startswith("kota ") else 1)
        if prefer_kota
        else items
    )
    for c in loose_cands:
        for it in ordered:
            if _norm_admin_loose(it.get("name")) == c:
                return it
    # Pass 3: safe substring match
    for c in loose_cands:
        if len(c) < 3:
            continue
        for it in ordered:
            n = _norm_admin_loose(it.get("name"))
            if n and (c in n or n in c):
                return it
    return None


def _fetch_wilayah_list(endpoint: str, timeout: float = 6.0) -> list[dict[str, str]]:
    with _WILAYAH_LOCK:
        cached = _WILAYAH_CACHE.get(endpoint)
        if cached is not None:
            return cached
    data = _http_get_json(f"{WILAYAH_API_BASE}/{endpoint}", timeout=timeout)
    raw_items = data.get("data") if isinstance(data, dict) else data
    cleaned = [
        {"code": str(it.get("code") or ""), "name": str(it.get("name") or "")}
        for it in (raw_items or [])
        if isinstance(it, dict) and it.get("code") and it.get("name")
    ]
    with _WILAYAH_LOCK:
        if len(_WILAYAH_CACHE) >= _WILAYAH_CACHE_MAX:
            _WILAYAH_CACHE.clear()
        _WILAYAH_CACHE[endpoint] = cleaned
    return cleaned


def resolve_bmkg_adm4(
    lat: float,
    lon: float,
    *,
    address_hint: dict[str, Any] | None = None,
    display_name: str = "",
    timeout: float = 6.0,
) -> tuple[str, str]:
    """Resolve an official Kemendagri/BMKG `adm4` code for an Indonesian coordinate.

    Returns `(adm4_code, official_area_label)` or `("", "")` if non-Indonesian or unavailable.
    """
    if not is_indonesia_coord(lat, lon):
        return ("", "")

    addr: dict[str, Any] = dict(address_hint) if isinstance(address_hint, dict) else {}
    disp = str(display_name or "")
    if not addr:
        try:
            rev = _http_get_json(
                NOMINATIM_REVERSE_URL,
                {
                    "lat": f"{float(lat):.5f}",
                    "lon": f"{float(lon):.5f}",
                    "format": "jsonv2",
                    "addressdetails": 1,
                    "accept-language": "id",
                },
                timeout=timeout,
            )
            if isinstance(rev, dict):
                addr = rev.get("address") if isinstance(rev.get("address"), dict) else {}
                if not disp:
                    disp = str(rev.get("display_name") or "")
        except Exception:
            return ("", "")

    cc = str(addr.get("country_code") or "").lower()
    if cc and cc != "id":
        return ("", "")

    disp_parts = [p.strip() for p in disp.split(",") if p.strip() and not p.strip().isdigit()]
    try:
        provs = _fetch_wilayah_list("provinces.json", timeout=timeout)
        prov = _match_wilayah_item(provs, [addr.get("state"), addr.get("city"), addr.get("region"), *disp_parts[-3:]])
        if not prov:
            return ("", "")

        regs = _fetch_wilayah_list(f"regencies/{prov['code']}.json", timeout=timeout)
        is_city_only = bool(addr.get("city")) and not addr.get("county")
        r_cands = [
            addr.get("county"),
            addr.get("city_district") if prov["code"] == "31" else None,
            addr.get("city"),
            addr.get("state_district"),
            *disp_parts,
        ]
        reg = _match_wilayah_item(regs, r_cands, prefer_kota=is_city_only)
        if not reg:
            return ("", "")

        dists = _fetch_wilayah_list(f"districts/{reg['code']}.json", timeout=timeout)
        # Prefer explicit district keys & display_name segments BEFORE county (avoids county==district mismatch like Gejayan)
        d_cands = [
            addr.get("municipality"),
            addr.get("city_district"),
            addr.get("suburb"),
            addr.get("town"),
            *disp_parts,
            addr.get("county"),
        ]
        dist = _match_wilayah_item(dists, d_cands) or (dists[0] if dists else None)
        if not dist:
            return ("", "")

        vills = _fetch_wilayah_list(f"villages/{dist['code']}.json", timeout=timeout)
        v_cands = [
            addr.get("village"),
            addr.get("suburb"),
            addr.get("neighbourhood"),
            addr.get("quarter"),
            addr.get("hamlet"),
            *disp_parts,
        ]
        vill = _match_wilayah_item(vills, v_cands) or (vills[0] if vills else None)
        if not vill:
            return ("", "")
        code = valid_adm4(vill["code"])
        label = f"{vill['name']}, {dist['name']}, {reg['name']}"
        return (code, label)
    except Exception:
        return ("", "")


# ---------------------------------------------------------------------------
# Hierarchical Multi-Provider Location Search (Open-Meteo + OSM Nominatim)
# ---------------------------------------------------------------------------
def _format_nominatim_region(addr: dict[str, Any], name: str) -> str:
    low_name = name.lower()
    parts: list[str] = []
    for key in ("village", "suburb", "municipality", "city_district", "county", "city", "state", "country"):
        val = str(addr.get(key) or "").strip()
        if not val or val.lower() == low_name:
            continue
        if any(val.lower() == p.lower() for p in parts):
            continue
        parts.append(val)
    return ", ".join(parts[:4])


def _search_nominatim(query: str, count: int = 6, timeout: float = 7.0) -> list[dict[str, Any]]:
    data = _http_get_json(
        NOMINATIM_SEARCH_URL,
        {
            "q": query,
            "format": "jsonv2",
            "addressdetails": 1,
            "accept-language": "id",
            "limit": max(1, min(10, int(count))),
        },
        timeout=timeout,
    )
    if not isinstance(data, list):
        return []
    out: list[dict[str, Any]] = []
    for r in data:
        if not isinstance(r, dict):
            continue
        lat = _safe_float(r.get("lat"))
        lon = _safe_float(r.get("lon"))
        if lat is None or lon is None:
            continue
        addr = r.get("address") if isinstance(r.get("address"), dict) else {}
        disp = str(r.get("display_name") or "").strip()
        name = str(r.get("name") or "").strip()
        if not name and disp:
            name = disp.split(",")[0].strip()
        if not name:
            continue
        region = _format_nominatim_region(addr, name)
        out.append({
            "name": name,
            "region": region,
            "lat": round(lat, 4),
            "lon": round(lon, 4),
            "adm4": "",
            "address_hint": addr,
            "display_name": disp,
        })
    return out


def search_weather_locations(query: str, *, count: int = 8, timeout: float = 8.0) -> WeatherSearchResult:
    """Search locations globally with Indonesian subdistrict/village support.

    Supports:
      - Detailed hierarchical queries: "Gejayan, Sleman, DIY", "Condongcatur, Depok, Sleman"
      - City/district queries: "Sleman", "Yogyakarta", "Tokyo"
      - Raw coordinates: "-7.7542, 110.3971"
    """
    q = (query or "").strip()
    if len(q) < 2:
        return WeatherSearchResult(ok=False, error="Ketik minimal 2 huruf nama desa/kecamatan/kota.")

    # Direct coordinate input support (e.g. "-7.7542, 110.3971")
    cm = _COORDS_RE.match(q)
    if cm:
        lat = _safe_float(cm.group(1))
        lon = _safe_float(cm.group(2))
        if lat is None or lon is None or not (-90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0):
            return WeatherSearchResult(ok=False, error="Koordinat tidak valid (contoh: -7.7542, 110.3971).")
        name = f"Titik {lat:.3f}, {lon:.3f}"
        region = f"{lat:.4f}, {lon:.4f}"
        addr_hint: dict[str, Any] = {}
        disp = ""
        adm4 = ""
        try:
            rev = _http_get_json(
                NOMINATIM_REVERSE_URL,
                {
                    "lat": f"{lat:.5f}",
                    "lon": f"{lon:.5f}",
                    "format": "jsonv2",
                    "addressdetails": 1,
                    "accept-language": "id",
                },
                timeout=timeout,
            )
            if isinstance(rev, dict):
                addr_hint = rev.get("address") if isinstance(rev.get("address"), dict) else {}
                disp = str(rev.get("display_name") or "")
                picked = (
                    addr_hint.get("hamlet")
                    or addr_hint.get("village")
                    or addr_hint.get("suburb")
                    or addr_hint.get("city_district")
                    or addr_hint.get("town")
                    or addr_hint.get("city")
                )
                if picked:
                    name = str(picked).strip()
                reg = _format_nominatim_region(addr_hint, name)
                if reg:
                    region = reg
        except Exception:
            pass
        if is_indonesia_coord(lat, lon):
            adm4, _ = resolve_bmkg_adm4(lat, lon, address_hint=addr_hint or None, display_name=disp, timeout=min(timeout, 6.0))
        return WeatherSearchResult(
            ok=True,
            results=[{
                "name": name,
                "region": region,
                "lat": round(lat, 4),
                "lon": round(lon, 4),
                "adm4": adm4,
            }],
        )

    is_hierarchical = ("," in q) or (len(q.split()) >= 2)
    combined: list[dict[str, Any]] = []
    last_err = ""

    # 1) Query Nominatim FIRST for hierarchical/multi-word queries ("Gejayan, Sleman, DIY")
    if is_hierarchical:
        try:
            combined.extend(_search_nominatim(q, count=6, timeout=min(timeout, 7.0)))
        except Exception as exc:
            last_err = _friendly_net_error(exc)

    # 2) Query Open-Meteo Geocoding (now preserving admin3 & admin2 so Kab. Sleman vs Bantul is clear!)
    om_query = q.split(",")[0].strip() if "," in q else q
    if len(om_query) >= 2:
        try:
            data = _http_get_json(
                OPEN_METEO_GEOCODE_URL,
                {"name": om_query, "count": max(1, min(15, int(count))), "language": "id", "format": "json"},
                timeout=timeout,
            )
            raw_list = data.get("results") if isinstance(data, dict) else None
            if isinstance(raw_list, list):
                for r in raw_list:
                    if not isinstance(r, dict):
                        continue
                    name = str(r.get("name") or "").strip()
                    lat = _safe_float(r.get("latitude"))
                    lon = _safe_float(r.get("longitude"))
                    if not name or lat is None or lon is None:
                        continue
                    parts: list[str] = []
                    for k in ("admin3", "admin2", "admin1", "country"):
                        v = str(r.get(k) or "").strip()
                        if v and v.lower() != name.lower() and not any(v.lower() == p.lower() for p in parts):
                            parts.append(v)
                    combined.append({
                        "name": name,
                        "region": ", ".join(parts),
                        "lat": round(lat, 4),
                        "lon": round(lon, 4),
                        "adm4": "",
                    })
        except Exception as exc:
            if not last_err:
                last_err = _friendly_net_error(exc)

    # 3) Fallback to Nominatim for single-word queries if Open-Meteo returned < 4 matches (e.g. "Condongcatur")
    if not is_hierarchical and len(combined) < 4:
        try:
            combined.extend(_search_nominatim(q, count=5, timeout=min(timeout, 7.0)))
        except Exception as exc:
            if not last_err:
                last_err = _friendly_net_error(exc)

    if not combined and last_err:
        return WeatherSearchResult(ok=False, error=last_err)

    # Deduplicate by (name+region) or near-identical coordinates (~1km)
    out: list[dict[str, Any]] = []
    for cand in combined:
        dup = False
        for ex in out:
            if (
                cand["name"].lower() == ex["name"].lower()
                and cand["region"].lower() == ex["region"].lower()
            ):
                dup = True
                break
            if abs(cand["lat"] - ex["lat"]) < 0.01 and abs(cand["lon"] - ex["lon"]) < 0.01 and cand["name"].lower() == ex["name"].lower():
                dup = True
                break
        if not dup:
            out.append(cand)
        if len(out) >= max(1, int(count)):
            break

    return WeatherSearchResult(ok=True, results=out)


# ---------------------------------------------------------------------------
# Hybrid BMKG + Open-Meteo Forecast Fetching & Merging
# ---------------------------------------------------------------------------
def _day_label_from_iso(date_iso: str, idx: int) -> str:
    if idx == 0:
        return "Hari ini"
    if idx == 1:
        return "Besok"
    try:
        dt = datetime.strptime(date_iso[:10], "%Y-%m-%d")
        return DAY_SHORT_ID[dt.weekday()]
    except ValueError:
        return date_iso[-5:]


def _parse_single_open_meteo(loc: dict[str, Any], payload: dict[str, Any], fetched_at: str) -> LocationWeather:
    cur = payload.get("current") if isinstance(payload.get("current"), dict) else {}
    daily = payload.get("daily") if isinstance(payload.get("daily"), dict) else {}
    hourly = payload.get("hourly") if isinstance(payload.get("hourly"), dict) else {}

    cur_code = _safe_int(cur.get("weather_code"))
    cur_desc, cur_icon = wmo_info(cur_code)

    d_times = daily.get("time") if isinstance(daily.get("time"), list) else []
    d_codes = daily.get("weather_code") if isinstance(daily.get("weather_code"), list) else []
    d_mins = daily.get("temperature_2m_min") if isinstance(daily.get("temperature_2m_min"), list) else []
    d_maxs = daily.get("temperature_2m_max") if isinstance(daily.get("temperature_2m_max"), list) else []
    d_rains = daily.get("precipitation_probability_max") if isinstance(daily.get("precipitation_probability_max"), list) else []
    d_precs = daily.get("precipitation_sum") if isinstance(daily.get("precipitation_sum"), list) else []

    daily_list: list[WeatherDayForecast] = []
    for i, d_iso in enumerate(d_times[:5]):
        d_code = _safe_int(d_codes[i]) if i < len(d_codes) else None
        d_desc, d_icon = wmo_info(d_code)
        p_sum = _safe_float(d_precs[i]) if i < len(d_precs) else None
        daily_list.append(WeatherDayForecast(
            date_iso=str(d_iso),
            day_label=_day_label_from_iso(str(d_iso), i),
            temp_min=_safe_int(d_mins[i]) if i < len(d_mins) else None,
            temp_max=_safe_int(d_maxs[i]) if i < len(d_maxs) else None,
            rain_prob=_safe_int(d_rains[i]) if i < len(d_rains) else None,
            code=d_code,
            icon=d_icon,
            desc=d_desc,
            precip_mm=round(p_sum, 1) if p_sum is not None else None,
        ))

    # Pick next 8 slots at 1-hour cadence starting from current local hour
    h_times = hourly.get("time") if isinstance(hourly.get("time"), list) else []
    h_temps = hourly.get("temperature_2m") if isinstance(hourly.get("temperature_2m"), list) else []
    h_rains = hourly.get("precipitation_probability") if isinstance(hourly.get("precipitation_probability"), list) else []
    h_precs = hourly.get("precipitation") if isinstance(hourly.get("precipitation"), list) else []
    h_codes = hourly.get("weather_code") if isinstance(hourly.get("weather_code"), list) else []
    cur_time_str = str(cur.get("time") or "")

    start_idx = 0
    if cur_time_str and h_times:
        cur_hour_prefix = cur_time_str[:13]
        for i, ht in enumerate(h_times):
            if str(ht)[:13] >= cur_hour_prefix:
                start_idx = i
                break

    hourly_list: list[WeatherHourSlot] = []
    for step in range(8):
        idx = start_idx + step
        if idx >= len(h_times):
            break
        ht = str(h_times[idx])
        time_lbl = ht[11:16] if len(ht) >= 16 else ht
        hc = _safe_int(h_codes[idx]) if idx < len(h_codes) else None
        hd, hi = wmo_info(hc)
        hp = _safe_float(h_precs[idx]) if idx < len(h_precs) else None
        hourly_list.append(WeatherHourSlot(
            time_label=time_lbl,
            temp=_safe_int(h_temps[idx]) if idx < len(h_temps) else None,
            rain_prob=_safe_int(h_rains[idx]) if idx < len(h_rains) else None,
            code=hc,
            icon=hi,
            desc=hd,
            precip_mm=round(hp, 1) if hp is not None else None,
        ))

    today = daily_list[0] if daily_list else None
    cur_prec = _safe_float(cur.get("precipitation"))
    return LocationWeather(
        location_id=str(loc.get("id") or ""),
        name=str(loc.get("name") or "Unknown"),
        region=str(loc.get("region") or ""),
        lat=_safe_float(loc.get("lat")) or 0.0,
        lon=_safe_float(loc.get("lon")) or 0.0,
        primary=bool(loc.get("primary", False)),
        adm4=valid_adm4(loc.get("adm4")),
        source="Open-Meteo",
        current_temp=_safe_int(cur.get("temperature_2m")),
        feels_like=_safe_int(cur.get("apparent_temperature")),
        humidity=_safe_int(cur.get("relative_humidity_2m")),
        wind_kmh=_safe_int(cur.get("wind_speed_10m")),
        cloud_cover=_safe_int(cur.get("cloud_cover")),
        precip_mm=round(cur_prec, 1) if cur_prec is not None else None,
        current_code=cur_code,
        current_icon=cur_icon,
        current_desc=cur_desc,
        today_min=today.temp_min if today else None,
        today_max=today.temp_max if today else None,
        today_rain_prob=today.rain_prob if today else None,
        today_code=today.code if today else cur_code,
        today_icon=today.icon if today else cur_icon,
        today_desc=today.desc if today else cur_desc,
        hourly=hourly_list,
        daily=daily_list,
        fetched_at=fetched_at,
    )


def _fetch_bmkg_payload(adm4: str, timeout: float = 6.0) -> dict[str, Any] | None:
    code = valid_adm4(adm4)
    if not code:
        return None
    try:
        raw = _http_get_json(BMKG_FORECAST_URL, {"adm4": code}, timeout=timeout)
        if isinstance(raw, dict) and isinstance(raw.get("data"), list) and raw["data"]:
            return raw
    except Exception:
        return None
    return None


def _apply_bmkg_overlay(
    base: LocationWeather | None,
    loc: dict[str, Any],
    adm4: str,
    bmkg_raw: dict[str, Any],
    fetched_at: str,
) -> LocationWeather | None:
    """Overlay official BMKG kelurahan-level forecast onto Open-Meteo base (or standalone if base is None)."""
    entry = bmkg_raw["data"][0] if isinstance(bmkg_raw.get("data"), list) and bmkg_raw["data"] else None
    if not isinstance(entry, dict):
        return base
    loc_meta = bmkg_raw.get("lokasi") if isinstance(bmkg_raw.get("lokasi"), dict) else entry.get("lokasi") or {}
    area_parts = [
        str(loc_meta.get(k) or "").strip()
        for k in ("desa", "kecamatan", "kotkab")
        if str(loc_meta.get(k) or "").strip()
    ]
    bmkg_area = ", ".join(area_parts)

    days_raw = entry.get("cuaca") if isinstance(entry.get("cuaca"), list) else []
    flat_slots: list[dict[str, Any]] = []
    by_date: dict[str, list[dict[str, Any]]] = {}
    for group in days_raw:
        if not isinstance(group, list):
            continue
        for s in group:
            if not isinstance(s, dict):
                continue
            ldt = str(s.get("local_datetime") or "")
            if len(ldt) < 16:
                continue
            flat_slots.append(s)
            by_date.setdefault(ldt[:10], []).append(s)

    if not flat_slots:
        return base

    # Pick BMKG slot nearest to current local time
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M")
    cur_slot = flat_slots[0]
    for s in flat_slots:
        if str(s.get("local_datetime") or "")[:16] <= now_str:
            cur_slot = s
        else:
            break

    bm_code = _safe_int(cur_slot.get("weather"))
    wmo_desc, bm_icon = wmo_info(bm_code)
    bm_desc = str(cur_slot.get("weather_desc") or "").strip() or wmo_desc
    bm_temp = _safe_int(cur_slot.get("t"))
    bm_hu = _safe_int(cur_slot.get("hu"))
    bm_ws = _safe_int(cur_slot.get("ws"))
    bm_wd = str(cur_slot.get("wd") or "").strip()
    bm_tcc = _safe_int(cur_slot.get("tcc"))
    bm_tp = _safe_float(cur_slot.get("tp"))

    # Build BMKG daily summaries (3 official days)
    bm_daily_by_date: dict[str, WeatherDayForecast] = {}
    for d_idx, d_iso in enumerate(sorted(by_date.keys())[:3]):
        slots = by_date[d_iso]
        temps = [_safe_int(s.get("t")) for s in slots if _safe_int(s.get("t")) is not None]
        tps = [_safe_float(s.get("tp")) or 0.0 for s in slots]
        # Representative condition: highest severity code across the day
        best_slot = max(slots, key=lambda s: _wmo_severity(_safe_int(s.get("weather"))))
        dc = _safe_int(best_slot.get("weather"))
        wd_txt, wi = wmo_info(dc)
        dd = str(best_slot.get("weather_desc") or "").strip() or wd_txt
        bm_daily_by_date[d_iso] = WeatherDayForecast(
            date_iso=d_iso,
            day_label=_day_label_from_iso(d_iso, d_idx),
            temp_min=min(temps) if temps else None,
            temp_max=max(temps) if temps else None,
            rain_prob=None,
            code=dc,
            icon=wi,
            desc=dd,
            precip_mm=round(sum(tps), 1) if tps else None,
        )

    if base is None:
        # Standalone BMKG fallback when Open-Meteo is unreachable
        hourly_fallback: list[WeatherHourSlot] = []
        for s in flat_slots[:6]:
            ldt = str(s.get("local_datetime") or "")
            sc_code = _safe_int(s.get("weather"))
            sd_txt, si = wmo_info(sc_code)
            sd = str(s.get("weather_desc") or "").strip() or sd_txt
            stp = _safe_float(s.get("tp"))
            hourly_fallback.append(WeatherHourSlot(
                time_label=ldt[11:16],
                temp=_safe_int(s.get("t")),
                rain_prob=None,
                code=sc_code,
                icon=si,
                desc=sd,
                precip_mm=round(stp, 1) if stp is not None else None,
            ))
        d_list = list(bm_daily_by_date.values())
        today_d = d_list[0] if d_list else None
        return LocationWeather(
            location_id=str(loc.get("id") or ""),
            name=str(loc.get("name") or "Unknown"),
            region=str(loc.get("region") or bmkg_area),
            lat=_safe_float(loc.get("lat")) or 0.0,
            lon=_safe_float(loc.get("lon")) or 0.0,
            primary=bool(loc.get("primary", False)),
            adm4=adm4,
            source="BMKG",
            bmkg_area=bmkg_area,
            current_temp=bm_temp,
            feels_like=bm_temp,
            humidity=bm_hu,
            wind_kmh=bm_ws,
            wind_dir=bm_wd,
            cloud_cover=bm_tcc,
            precip_mm=round(bm_tp, 1) if bm_tp is not None else None,
            current_code=bm_code,
            current_icon=bm_icon,
            current_desc=bm_desc,
            today_min=today_d.temp_min if today_d else bm_temp,
            today_max=today_d.temp_max if today_d else bm_temp,
            today_rain_prob=None,
            today_code=today_d.code if today_d else bm_code,
            today_icon=today_d.icon if today_d else bm_icon,
            today_desc=today_d.desc if today_d else bm_desc,
            hourly=hourly_fallback,
            daily=d_list,
            fetched_at=fetched_at,
        )

    # Hybrid merge: BMKG official current + 3-day local calibration ON TOP OF Open-Meteo
    merged_daily: list[WeatherDayForecast] = []
    for d in base.daily:
        bm_d = bm_daily_by_date.get(d.date_iso[:10])
        if bm_d is not None:
            merged_daily.append(WeatherDayForecast(
                date_iso=d.date_iso,
                day_label=d.day_label,
                temp_min=bm_d.temp_min if bm_d.temp_min is not None else d.temp_min,
                temp_max=bm_d.temp_max if bm_d.temp_max is not None else d.temp_max,
                rain_prob=d.rain_prob,
                code=bm_d.code if bm_d.code is not None else d.code,
                icon=bm_d.icon or d.icon,
                desc=bm_d.desc or d.desc,
                precip_mm=bm_d.precip_mm if bm_d.precip_mm is not None else d.precip_mm,
            ))
        else:
            merged_daily.append(d)

    today_m = merged_daily[0] if merged_daily else None
    base.adm4 = adm4
    base.source = "BMKG + Open-Meteo"
    base.bmkg_area = bmkg_area
    if bm_temp is not None:
        base.current_temp = bm_temp
    if bm_hu is not None:
        base.humidity = bm_hu
    if bm_ws is not None:
        base.wind_kmh = bm_ws
    if bm_wd:
        base.wind_dir = bm_wd
    if bm_tcc is not None:
        base.cloud_cover = bm_tcc
    if bm_tp is not None:
        base.precip_mm = round(bm_tp, 1)
    if bm_code is not None:
        base.current_code = bm_code
        base.current_icon = bm_icon
        base.current_desc = bm_desc
    if today_m is not None:
        base.today_min = today_m.temp_min
        base.today_max = today_m.temp_max
        base.today_code = today_m.code
        base.today_icon = today_m.icon
        base.today_desc = today_m.desc
    base.daily = merged_daily
    return base


def fetch_weather_forecasts(
    locations: list[dict[str, Any]],
    *,
    timeout: float = 10.0,
) -> WeatherFetchResult:
    """Fetch hybrid BMKG (Indonesia kelurahan) + Open-Meteo (global 1h/5d) forecasts."""
    valid_locs = [
        loc for loc in (locations or [])
        if isinstance(loc, dict)
        and str(loc.get("name") or "").strip()
        and _safe_float(loc.get("lat")) is not None
        and _safe_float(loc.get("lon")) is not None
    ][:MAX_WEATHER_LOCATIONS]
    if not valid_locs:
        return WeatherFetchResult(ok=False, error="No weather locations configured.")

    fetched_at = datetime.now().strftime("%H:%M")

    # 1) Single batched Open-Meteo request for all locations
    lats = ",".join(f"{float(loc['lat']):.4f}" for loc in valid_locs)
    lons = ",".join(f"{float(loc['lon']):.4f}" for loc in valid_locs)
    params = {
        "latitude": lats,
        "longitude": lons,
        "timezone": "auto",
        "forecast_days": 5,
        "current": "temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,cloud_cover,precipitation",
        "hourly": "temperature_2m,precipitation_probability,precipitation,weather_code",
        "daily": "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,precipitation_sum",
    }
    om_items: list[LocationWeather | None] = [None] * len(valid_locs)
    om_error = ""
    try:
        raw = _http_get_json(OPEN_METEO_FORECAST_URL, params, timeout=timeout)
        payloads = raw if isinstance(raw, list) else ([raw] if isinstance(raw, dict) else [])
        for idx, (loc, payload) in enumerate(zip(valid_locs, payloads)):
            if isinstance(payload, dict):
                om_items[idx] = _parse_single_open_meteo(loc, payload, fetched_at)
    except Exception as exc:
        om_error = _friendly_net_error(exc)

    # 2) Hybrid BMKG overlay for Indonesian locations (using saved or lazily-resolved adm4)
    resolved_adm4s: dict[str, str] = {}
    items: list[LocationWeather] = []
    bmkg_timeout = min(float(timeout), 6.0)
    for idx, loc in enumerate(valid_locs):
        base = om_items[idx]
        lat = float(loc["lat"])
        lon = float(loc["lon"])
        adm4 = valid_adm4(loc.get("adm4"))
        if not adm4 and is_indonesia_coord(lat, lon):
            adm4, _ = resolve_bmkg_adm4(lat, lon, timeout=bmkg_timeout)
            if adm4 and loc.get("id"):
                resolved_adm4s[str(loc["id"])] = adm4
        if adm4:
            bmkg_raw = _fetch_bmkg_payload(adm4, timeout=bmkg_timeout)
            if bmkg_raw is not None:
                merged = _apply_bmkg_overlay(base, loc, adm4, bmkg_raw, fetched_at)
                if merged is not None:
                    base = merged
        if base is not None:
            items.append(base)

    if not items:
        return WeatherFetchResult(ok=False, error=om_error or "Weather forecast data was empty.")

    # Primary location first
    items.sort(key=lambda w: (0 if w.primary else 1))
    return WeatherFetchResult(
        ok=True,
        items=items,
        fetched_at=fetched_at,
        from_cache=False,
        resolved_adm4s=resolved_adm4s,
    )


def format_briefing_weather_line(item: LocationWeather | dict[str, Any]) -> str:
    """Format concise single-line weather summary matching bot-wa's morning report style."""
    if isinstance(item, LocationWeather):
        name = item.name
        icon = item.today_icon or item.current_icon
        desc = item.today_desc or item.current_desc
        tmin, tmax = item.today_min, item.today_max
        cur = item.current_temp
        rain = item.today_rain_prob
        precip = item.precip_mm
    else:
        name = str(item.get("name") or "Lokasi")
        icon = str(item.get("today_icon") or item.get("current_icon") or "🌡️")
        desc = str(item.get("today_desc") or item.get("current_desc") or "Tidak diketahui")
        tmin = _safe_int(item.get("today_min"))
        tmax = _safe_int(item.get("today_max"))
        cur = _safe_int(item.get("current_temp"))
        rain = _safe_int(item.get("today_rain_prob"))
        precip = _safe_float(item.get("precip_mm"))

    parts = [f"{icon} {name}: {desc.lower()}"]
    if tmin is not None and tmax is not None:
        parts.append(f"{tmin}–{tmax}°C")
    elif cur is not None:
        parts.append(f"{cur}°C")
    if rain is not None:
        tail = f"hujan {rain}%"
        if rain >= 50:
            tail += " (bawa payung!)"
        parts.append(tail)
    elif precip is not None and precip >= 0.5:
        parts.append(f"curah {precip:.1f}mm (bawa payung!)")
    return ", ".join(parts)


def morgana_weather_remark(item: LocationWeather) -> str:
    """In-character Morgana tip for the selected location's weather."""
    rain = item.today_rain_prob or 0
    code = item.current_code if item.current_code is not None else item.today_code
    tmax = item.today_max if item.today_max is not None else item.current_temp
    precip = item.precip_mm or 0.0
    if code in (95, 96, 97, 99):
        return f"Badai petir di {item.name}! Kalau tidak mendesak, tetap di dalam ruangan ya!"
    if rain >= 60 or precip >= 1.5 or is_rainy_wmo(code):
        mm_hint = f" (~{precip:.1f}mm)" if precip >= 0.5 else ""
        pct_hint = f" ({rain}%)" if rain > 0 else ""
        return f"Ada potensi hujan{pct_hint}{mm_hint} di {item.name}—jangan lupa bawa payung atau jas hujan!"
    if rain >= 40:
        return f"Langit {item.name} agak labil ({rain}% hujan). Siapkan payung lipat buat jaga-jaga!"
    if tmax is not None and tmax >= 34:
        return f"Panas terik di {item.name} ({tmax}°C)! Jangan lupa minum air yang cukup!"
    if tmax is not None and tmax <= 20:
        return f"Udara di {item.name} cukup sejuk ({tmax}°C)—cocok pakai jaket tipis!"
    return f"Cuaca {item.name} cukup bersahabat ({item.today_desc.lower()}). Waktu yang pas buat produktif!"


def save_weather_cache(path: Path, items: list[LocationWeather], fetched_at: str) -> None:
    """Persist lightweight offline weather cache atomically."""
    try:
        payload = {
            "version": 1,
            "fetched_at": fetched_at,
            "items": [w.to_briefing_dict() for w in items[:MAX_WEATHER_LOCATIONS]],
        }
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=1), encoding="utf-8")
        tmp.replace(path)
    except OSError:
        pass


def load_weather_cache(path: Path) -> WeatherFetchResult | None:
    """Load cached weather forecast when offline, or None if unavailable."""
    try:
        if not path.is_file():
            return None
        raw = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return None
        items = [
            w for w in (LocationWeather.from_dict(x) for x in (raw.get("items") or []))
            if w is not None
        ]
        if not items:
            return None
        return WeatherFetchResult(
            ok=True,
            items=items,
            fetched_at=str(raw.get("fetched_at") or ""),
            from_cache=True,
        )
    except (OSError, json.JSONDecodeError, TypeError):
        return None
