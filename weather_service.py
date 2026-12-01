# -*- coding: utf-8 -*-
"""Qt-free multi-location Weather service using Open-Meteo (free, no API key).

Matches the exact Open-Meteo WMO weather codes and Indonesian descriptions used
by `bot-wa`, extended with multi-location batched fetching (1 HTTP request for
all saved cities), city geocoding search, hourly today outlook, 5-day forecast,
and Morning Briefing summary formatting.

Uses Python standard library only (`urllib.request`, `urllib.parse`, `json`).
"""
from __future__ import annotations

import json
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Any

OPEN_METEO_FORECAST_URL = "https://api.open-meteo.com/v1/forecast"
OPEN_METEO_GEOCODE_URL = "https://geocoding-api.open-meteo.com/v1/search"
WEATHER_USER_AGENT = "Morgana-Companion/1.6"
MAX_WEATHER_LOCATIONS = 10

# Exact WMO weather code table matching bot-wa (`CUACA_WMO`)
WMO_WEATHER: dict[int, tuple[str, str]] = {
    0: ("Cerah", "☀️"),
    1: ("Cerah berawan", "🌤️"),
    2: ("Berawan sebagian", "⛅"),
    3: ("Mendung", "☁️"),
    45: ("Berkabut", "🌫️"),
    48: ("Berkabut", "🌫️"),
    51: ("Gerimis ringan", "🌦️"),
    53: ("Gerimis", "🌦️"),
    55: ("Gerimis lebat", "🌦️"),
    56: ("Gerimis dingin", "🌦️"),
    57: ("Gerimis dingin", "🌦️"),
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
    99: ("Badai petir & hujan es", "⛈️"),
}

DAY_SHORT_ID: tuple[str, ...] = ("Sen", "Sel", "Rab", "Kam", "Jum", "Sab", "Min")

# Quick 1-click Indonesian city presets (default first matches bot-wa's LOKASI_CUACA)
INDONESIA_CITY_PRESETS: tuple[dict[str, Any], ...] = (
    {"name": "Yogyakarta", "region": "DI Yogyakarta, Indonesia", "lat": -7.7956, "lon": 110.3695},
    {"name": "Jakarta", "region": "DKI Jakarta, Indonesia", "lat": -6.2088, "lon": 106.8456},
    {"name": "Bandung", "region": "Jawa Barat, Indonesia", "lat": -6.9175, "lon": 107.6191},
    {"name": "Surabaya", "region": "Jawa Timur, Indonesia", "lat": -7.2575, "lon": 112.7521},
    {"name": "Semarang", "region": "Jawa Tengah, Indonesia", "lat": -6.9667, "lon": 110.4167},
    {"name": "Solo", "region": "Jawa Tengah, Indonesia", "lat": -7.5755, "lon": 110.8243},
    {"name": "Malang", "region": "Jawa Timur, Indonesia", "lat": -7.9666, "lon": 112.6326},
    {"name": "Denpasar", "region": "Bali, Indonesia", "lat": -8.6705, "lon": 115.2126},
    {"name": "Medan", "region": "Sumatera Utara, Indonesia", "lat": 3.5952, "lon": 98.6722},
    {"name": "Makassar", "region": "Sulawesi Selatan, Indonesia", "lat": -5.1477, "lon": 119.4327},
)


def wmo_info(code: int | None) -> tuple[str, str]:
    """Return `(Indonesian description, emoji icon)` for an Open-Meteo WMO code."""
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
    return c in (51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99)


def _safe_float(val: Any) -> float | None:
    if val is None or isinstance(val, bool):
        return None
    try:
        return float(val)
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


@dataclass
class LocationWeather:
    location_id: str
    name: str
    region: str
    lat: float
    lon: float
    primary: bool = False
    current_temp: int | None = None
    feels_like: int | None = None
    humidity: int | None = None
    wind_kmh: int | None = None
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
        return (self.today_rain_prob is not None and self.today_rain_prob >= 50) or is_rainy_wmo(self.current_code)

    def to_briefing_dict(self) -> dict[str, Any]:
        """Compact JSON-safe summary dict for Daily Briefing & cache storage."""
        return {
            "location_id": self.location_id,
            "name": self.name,
            "region": self.region,
            "lat": self.lat,
            "lon": self.lon,
            "primary": self.primary,
            "current_temp": self.current_temp,
            "feels_like": self.feels_like,
            "humidity": self.humidity,
            "wind_kmh": self.wind_kmh,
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
            current_temp=_safe_int(raw.get("current_temp")),
            feels_like=_safe_int(raw.get("feels_like")),
            humidity=_safe_int(raw.get("humidity")),
            wind_kmh=_safe_int(raw.get("wind_kmh")),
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


@dataclass
class WeatherSearchResult:
    ok: bool
    results: list[dict[str, Any]] = field(default_factory=list)
    error: str = ""


def _http_get_json(url: str, params: dict[str, Any], timeout: float = 10.0) -> Any:
    qs = urllib.parse.urlencode(params)
    req = urllib.request.Request(
        f"{url}?{qs}",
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


def search_weather_locations(query: str, *, count: int = 8, timeout: float = 8.0) -> WeatherSearchResult:
    """Search global cities via Open-Meteo Geocoding API (no API key required)."""
    q = (query or "").strip()
    if len(q) < 2:
        return WeatherSearchResult(ok=False, error="Type at least 2 characters to search a city.")
    try:
        data = _http_get_json(
            OPEN_METEO_GEOCODE_URL,
            {"name": q, "count": max(1, min(15, int(count))), "language": "id", "format": "json"},
            timeout=timeout,
        )
    except Exception as exc:
        return WeatherSearchResult(ok=False, error=_friendly_net_error(exc))

    raw_list = data.get("results") if isinstance(data, dict) else None
    if not isinstance(raw_list, list) or not raw_list:
        return WeatherSearchResult(ok=True, results=[])

    out: list[dict[str, Any]] = []
    seen: set[tuple[str, str]] = set()
    for r in raw_list:
        if not isinstance(r, dict):
            continue
        name = str(r.get("name") or "").strip()
        lat = _safe_float(r.get("latitude"))
        lon = _safe_float(r.get("longitude"))
        if not name or lat is None or lon is None:
            continue
        admin1 = str(r.get("admin1") or "").strip()
        country = str(r.get("country") or "").strip()
        region_parts = [p for p in (admin1, country) if p and p.lower() != name.lower()]
        region = ", ".join(region_parts)
        dedup = (name.lower(), region.lower())
        if dedup in seen:
            continue
        seen.add(dedup)
        out.append({
            "name": name,
            "region": region,
            "lat": round(lat, 4),
            "lon": round(lon, 4),
        })
    return WeatherSearchResult(ok=True, results=out)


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
    d_rains = (
        daily.get("precipitation_probability_max")
        if isinstance(daily.get("precipitation_probability_max"), list)
        else []
    )

    daily_list: list[WeatherDayForecast] = []
    for i, d_iso in enumerate(d_times[:5]):
        d_code = _safe_int(d_codes[i]) if i < len(d_codes) else None
        d_desc, d_icon = wmo_info(d_code)
        daily_list.append(WeatherDayForecast(
            date_iso=str(d_iso),
            day_label=_day_label_from_iso(str(d_iso), i),
            temp_min=_safe_int(d_mins[i]) if i < len(d_mins) else None,
            temp_max=_safe_int(d_maxs[i]) if i < len(d_maxs) else None,
            rain_prob=_safe_int(d_rains[i]) if i < len(d_rains) else None,
            code=d_code,
            icon=d_icon,
            desc=d_desc,
        ))

    # Pick next 6 slots at 3-hour cadence starting from current local hour in location's payload
    h_times = hourly.get("time") if isinstance(hourly.get("time"), list) else []
    h_temps = hourly.get("temperature_2m") if isinstance(hourly.get("temperature_2m"), list) else []
    h_rains = (
        hourly.get("precipitation_probability")
        if isinstance(hourly.get("precipitation_probability"), list)
        else []
    )
    h_codes = hourly.get("weather_code") if isinstance(hourly.get("weather_code"), list) else []
    cur_time_str = str(cur.get("time") or "")
    start_idx = 0
    if cur_time_str and h_times:
        cur_hour_prefix = cur_time_str[:13]  # "YYYY-MM-DDTHH"
        for i, ht in enumerate(h_times):
            if str(ht)[:13] >= cur_hour_prefix:
                start_idx = i
                break

    hourly_list: list[WeatherHourSlot] = []
    for step in range(6):
        idx = start_idx + step * 3
        if idx >= len(h_times):
            break
        ht = str(h_times[idx])
        time_lbl = ht[11:16] if len(ht) >= 16 else ht
        hc = _safe_int(h_codes[idx]) if idx < len(h_codes) else None
        hd, hi = wmo_info(hc)
        hourly_list.append(WeatherHourSlot(
            time_label=time_lbl,
            temp=_safe_int(h_temps[idx]) if idx < len(h_temps) else None,
            rain_prob=_safe_int(h_rains[idx]) if idx < len(h_rains) else None,
            code=hc,
            icon=hi,
            desc=hd,
        ))

    today = daily_list[0] if daily_list else None
    return LocationWeather(
        location_id=str(loc.get("id") or ""),
        name=str(loc.get("name") or "Unknown"),
        region=str(loc.get("region") or ""),
        lat=_safe_float(loc.get("lat")) or 0.0,
        lon=_safe_float(loc.get("lon")) or 0.0,
        primary=bool(loc.get("primary", False)),
        current_temp=_safe_int(cur.get("temperature_2m")),
        feels_like=_safe_int(cur.get("apparent_temperature")),
        humidity=_safe_int(cur.get("relative_humidity_2m")),
        wind_kmh=_safe_int(cur.get("wind_speed_10m")),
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


def fetch_weather_forecasts(
    locations: list[dict[str, Any]],
    *,
    timeout: float = 10.0,
) -> WeatherFetchResult:
    """Fetch forecasts for all saved locations in ONE batched Open-Meteo request."""
    valid_locs = [
        loc for loc in (locations or [])
        if isinstance(loc, dict)
        and str(loc.get("name") or "").strip()
        and _safe_float(loc.get("lat")) is not None
        and _safe_float(loc.get("lon")) is not None
    ][:MAX_WEATHER_LOCATIONS]
    if not valid_locs:
        return WeatherFetchResult(ok=False, error="No weather locations configured.")

    lats = ",".join(f"{float(loc['lat']):.4f}" for loc in valid_locs)
    lons = ",".join(f"{float(loc['lon']):.4f}" for loc in valid_locs)
    params = {
        "latitude": lats,
        "longitude": lons,
        "timezone": "auto",
        "forecast_days": 5,
        "current": "temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m",
        "hourly": "temperature_2m,precipitation_probability,weather_code",
        "daily": "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max",
    }
    try:
        raw = _http_get_json(OPEN_METEO_FORECAST_URL, params, timeout=timeout)
    except Exception as exc:
        return WeatherFetchResult(ok=False, error=_friendly_net_error(exc))

    # Open-Meteo returns a dict for 1 location, and a list of dicts for 2+ locations
    if isinstance(raw, list):
        payloads = raw
    elif isinstance(raw, dict):
        payloads = [raw]
    else:
        return WeatherFetchResult(ok=False, error="Unexpected weather API response.")

    fetched_at = datetime.now().strftime("%H:%M")
    items: list[LocationWeather] = []
    for loc, payload in zip(valid_locs, payloads):
        if isinstance(payload, dict):
            items.append(_parse_single_open_meteo(loc, payload, fetched_at))
    if not items:
        return WeatherFetchResult(ok=False, error="Weather forecast data was empty.")
    # Primary location first
    items.sort(key=lambda w: (0 if w.primary else 1))
    return WeatherFetchResult(ok=True, items=items, fetched_at=fetched_at, from_cache=False)


def format_briefing_weather_line(item: LocationWeather | dict[str, Any]) -> str:
    """Format concise single-line weather summary matching bot-wa's morning report style."""
    if isinstance(item, LocationWeather):
        name = item.name
        icon = item.today_icon or item.current_icon
        desc = item.today_desc or item.current_desc
        tmin, tmax = item.today_min, item.today_max
        cur = item.current_temp
        rain = item.today_rain_prob
    else:
        name = str(item.get("name") or "Lokasi")
        icon = str(item.get("today_icon") or item.get("current_icon") or "🌡️")
        desc = str(item.get("today_desc") or item.get("current_desc") or "Tidak diketahui")
        tmin = _safe_int(item.get("today_min"))
        tmax = _safe_int(item.get("today_max"))
        cur = _safe_int(item.get("current_temp"))
        rain = _safe_int(item.get("today_rain_prob"))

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
    return ", ".join(parts)


def morgana_weather_remark(item: LocationWeather) -> str:
    """In-character Morgana tip for the selected city's weather."""
    rain = item.today_rain_prob or 0
    code = item.current_code if item.current_code is not None else item.today_code
    tmax = item.today_max if item.today_max is not None else item.current_temp
    if code in (95, 96, 99):
        return f"Badai petir di {item.name}! Kalau tidak mendesak, tetap di dalam ruangan ya!"
    if rain >= 60 or is_rainy_wmo(code):
        return f"Peluang hujan {rain}% di {item.name}—jangan lupa bawa payung atau jas hujan!"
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
