import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'storage.dart';

/// Pure-Dart multi-location Weather service using Open-Meteo (free, no API key).
/// Matches desktop `weather_service.py` and `bot-wa` (`CUACA_WMO` Indonesian table).

const String kOpenMeteoForecastUrl = 'https://api.open-meteo.com/v1/forecast';
const String kOpenMeteoGeocodeUrl = 'https://geocoding-api.open-meteo.com/v1/search';
const int kMaxWeatherLocations = 10;

const Map<int, (String desc, String icon)> kWmoWeather = {
  0: ('Cerah', '☀️'),
  1: ('Cerah berawan', '🌤️'),
  2: ('Berawan sebagian', '⛅'),
  3: ('Mendung', '☁️'),
  45: ('Berkabut', '🌫️'),
  48: ('Berkabut', '🌫️'),
  51: ('Gerimis ringan', '🌦️'),
  53: ('Gerimis', '🌦️'),
  55: ('Gerimis lebat', '🌦️'),
  56: ('Gerimis dingin', '🌦️'),
  57: ('Gerimis dingin', '🌦️'),
  61: ('Hujan ringan', '🌧️'),
  63: ('Hujan sedang', '🌧️'),
  65: ('Hujan lebat', '🌧️'),
  66: ('Hujan dingin', '🌧️'),
  67: ('Hujan dingin', '🌧️'),
  71: ('Salju ringan', '🌨️'),
  73: ('Salju sedang', '🌨️'),
  75: ('Salju lebat', '❄️'),
  77: ('Butiran salju', '❄️'),
  80: ('Hujan lokal ringan', '🌦️'),
  81: ('Hujan lokal', '🌧️'),
  82: ('Hujan lokal deras', '🌧️'),
  85: ('Hujan salju ringan', '🌨️'),
  86: ('Hujan salju lebat', '❄️'),
  95: ('Badai petir', '⛈️'),
  96: ('Badai petir & hujan es', '⛈️'),
  99: ('Badai petir & hujan es', '⛈️'),
};

const List<String> kDayShortId = ['Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'];

const List<Map<String, dynamic>> kIndonesiaCityPresets = [
  {'name': 'Yogyakarta', 'region': 'DI Yogyakarta, Indonesia', 'lat': -7.7956, 'lon': 110.3695},
  {'name': 'Jakarta', 'region': 'DKI Jakarta, Indonesia', 'lat': -6.2088, 'lon': 106.8456},
  {'name': 'Bandung', 'region': 'Jawa Barat, Indonesia', 'lat': -6.9175, 'lon': 107.6191},
  {'name': 'Surabaya', 'region': 'Jawa Timur, Indonesia', 'lat': -7.2575, 'lon': 112.7521},
  {'name': 'Semarang', 'region': 'Jawa Tengah, Indonesia', 'lat': -6.9667, 'lon': 110.4167},
  {'name': 'Solo', 'region': 'Jawa Tengah, Indonesia', 'lat': -7.5755, 'lon': 110.8243},
  {'name': 'Malang', 'region': 'Jawa Timur, Indonesia', 'lat': -7.9666, 'lon': 112.6326},
  {'name': 'Denpasar', 'region': 'Bali, Indonesia', 'lat': -8.6705, 'lon': 115.2126},
  {'name': 'Medan', 'region': 'Sumatera Utara, Indonesia', 'lat': 3.5952, 'lon': 98.6722},
  {'name': 'Makassar', 'region': 'Sulawesi Selatan, Indonesia', 'lat': -5.1477, 'lon': 119.4327},
];

(String desc, String icon) wmoInfo(int? code) {
  if (code == null) return ('Cuaca tidak diketahui', '🌡️');
  return kWmoWeather[code] ?? ('Cuaca tidak diketahui', '🌡️');
}

bool isRainyWmo(int? code) {
  if (code == null) return false;
  return const {51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99}.contains(code);
}

double? _safeDouble(Object? raw) {
  if (raw == null || raw is bool) return null;
  if (raw is num) return raw.isNaN || raw.isInfinite ? null : raw.toDouble();
  return double.tryParse(raw.toString().trim());
}

int? _safeInt(Object? raw) {
  final d = _safeDouble(raw);
  return d?.round();
}

String _dayLabelFromIso(String dateIso, int idx) {
  if (idx == 0) return 'Hari ini';
  if (idx == 1) return 'Besok';
  final dt = DateTime.tryParse(dateIso.length >= 10 ? dateIso.substring(0, 10) : dateIso);
  if (dt != null) return kDayShortId[(dt.weekday - 1).clamp(0, 6)];
  return dateIso.length >= 5 ? dateIso.substring(dateIso.length - 5) : dateIso;
}

class WeatherHourSlot {
  final String timeLabel;
  final int? temp;
  final int? rainProb;
  final int? code;
  final String icon;
  final String desc;

  const WeatherHourSlot({
    required this.timeLabel,
    this.temp,
    this.rainProb,
    this.code,
    required this.icon,
    required this.desc,
  });

  Map<String, dynamic> toJson() => {
        'time_label': timeLabel,
        'temp': temp,
        'rain_prob': rainProb,
        'code': code,
        'icon': icon,
        'desc': desc,
      };

  static WeatherHourSlot fromJson(Map<String, dynamic> raw) => WeatherHourSlot(
        timeLabel: (raw['time_label'] ?? '').toString(),
        temp: _safeInt(raw['temp']),
        rainProb: _safeInt(raw['rain_prob']),
        code: _safeInt(raw['code']),
        icon: (raw['icon'] ?? '🌡️').toString(),
        desc: (raw['desc'] ?? '').toString(),
      );
}

class WeatherDayForecast {
  final String dateIso;
  final String dayLabel;
  final int? tempMin;
  final int? tempMax;
  final int? rainProb;
  final int? code;
  final String icon;
  final String desc;

  const WeatherDayForecast({
    required this.dateIso,
    required this.dayLabel,
    this.tempMin,
    this.tempMax,
    this.rainProb,
    this.code,
    required this.icon,
    required this.desc,
  });

  Map<String, dynamic> toJson() => {
        'date_iso': dateIso,
        'day_label': dayLabel,
        'temp_min': tempMin,
        'temp_max': tempMax,
        'rain_prob': rainProb,
        'code': code,
        'icon': icon,
        'desc': desc,
      };

  static WeatherDayForecast fromJson(Map<String, dynamic> raw) => WeatherDayForecast(
        dateIso: (raw['date_iso'] ?? '').toString(),
        dayLabel: (raw['day_label'] ?? '').toString(),
        tempMin: _safeInt(raw['temp_min']),
        tempMax: _safeInt(raw['temp_max']),
        rainProb: _safeInt(raw['rain_prob']),
        code: _safeInt(raw['code']),
        icon: (raw['icon'] ?? '🌡️').toString(),
        desc: (raw['desc'] ?? '').toString(),
      );
}

class LocationWeather {
  final String locationId;
  final String name;
  final String region;
  final double lat;
  final double lon;
  final bool primary;
  final int? currentTemp;
  final int? feelsLike;
  final int? humidity;
  final int? windKmh;
  final int? currentCode;
  final String currentIcon;
  final String currentDesc;
  final int? todayMin;
  final int? todayMax;
  final int? todayRainProb;
  final int? todayCode;
  final String todayIcon;
  final String todayDesc;
  final List<WeatherHourSlot> hourly;
  final List<WeatherDayForecast> daily;
  final String fetchedAt;

  const LocationWeather({
    required this.locationId,
    required this.name,
    this.region = '',
    required this.lat,
    required this.lon,
    this.primary = false,
    this.currentTemp,
    this.feelsLike,
    this.humidity,
    this.windKmh,
    this.currentCode,
    this.currentIcon = '🌡️',
    this.currentDesc = 'Tidak diketahui',
    this.todayMin,
    this.todayMax,
    this.todayRainProb,
    this.todayCode,
    this.todayIcon = '🌡️',
    this.todayDesc = 'Tidak diketahui',
    this.hourly = const [],
    this.daily = const [],
    this.fetchedAt = '',
  });

  bool get needsUmbrella => (todayRainProb != null && todayRainProb! >= 50) || isRainyWmo(currentCode);

  Map<String, dynamic> toJson() => {
        'location_id': locationId,
        'name': name,
        'region': region,
        'lat': lat,
        'lon': lon,
        'primary': primary,
        'current_temp': currentTemp,
        'feels_like': feelsLike,
        'humidity': humidity,
        'wind_kmh': windKmh,
        'current_code': currentCode,
        'current_icon': currentIcon,
        'current_desc': currentDesc,
        'today_min': todayMin,
        'today_max': todayMax,
        'today_rain_prob': todayRainProb,
        'today_code': todayCode,
        'today_icon': todayIcon,
        'today_desc': todayDesc,
        'needs_umbrella': needsUmbrella,
        'fetched_at': fetchedAt,
        'hourly': hourly.map((e) => e.toJson()).toList(),
        'daily': daily.map((e) => e.toJson()).toList(),
      };

  static LocationWeather? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final name = (map['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final hourly = (map['hourly'] is List)
        ? (map['hourly'] as List)
            .whereType<Map>()
            .map((e) => WeatherHourSlot.fromJson(Map<String, dynamic>.from(e)))
            .toList()
        : <WeatherHourSlot>[];
    final daily = (map['daily'] is List)
        ? (map['daily'] as List)
            .whereType<Map>()
            .map((e) => WeatherDayForecast.fromJson(Map<String, dynamic>.from(e)))
            .toList()
        : <WeatherDayForecast>[];
    return LocationWeather(
      locationId: (map['location_id'] ?? '').toString(),
      name: name,
      region: (map['region'] ?? '').toString(),
      lat: _safeDouble(map['lat']) ?? 0.0,
      lon: _safeDouble(map['lon']) ?? 0.0,
      primary: map['primary'] == true,
      currentTemp: _safeInt(map['current_temp']),
      feelsLike: _safeInt(map['feels_like']),
      humidity: _safeInt(map['humidity']),
      windKmh: _safeInt(map['wind_kmh']),
      currentCode: _safeInt(map['current_code']),
      currentIcon: (map['current_icon'] ?? '🌡️').toString(),
      currentDesc: (map['current_desc'] ?? 'Tidak diketahui').toString(),
      todayMin: _safeInt(map['today_min']),
      todayMax: _safeInt(map['today_max']),
      todayRainProb: _safeInt(map['today_rain_prob']),
      todayCode: _safeInt(map['today_code']),
      todayIcon: (map['today_icon'] ?? '🌡️').toString(),
      todayDesc: (map['today_desc'] ?? 'Tidak diketahui').toString(),
      hourly: hourly,
      daily: daily,
      fetchedAt: (map['fetched_at'] ?? '').toString(),
    );
  }
}

class WeatherFetchResult {
  final bool ok;
  final List<LocationWeather> items;
  final String fetchedAt;
  final bool fromCache;
  final String error;

  const WeatherFetchResult({
    required this.ok,
    this.items = const [],
    this.fetchedAt = '',
    this.fromCache = false,
    this.error = '',
  });
}

class WeatherSearchResult {
  final bool ok;
  final List<Map<String, dynamic>> results;
  final String error;

  const WeatherSearchResult({
    required this.ok,
    this.results = const [],
    this.error = '',
  });
}

String formatBriefingWeatherLine(LocationWeather item) {
  final icon = item.todayIcon.isNotEmpty ? item.todayIcon : item.currentIcon;
  final desc = (item.todayDesc.isNotEmpty ? item.todayDesc : item.currentDesc).toLowerCase();
  final parts = <String>['$icon ${item.name}: $desc'];
  if (item.todayMin != null && item.todayMax != null) {
    parts.add('${item.todayMin}–${item.todayMax}°C');
  } else if (item.currentTemp != null) {
    parts.add('${item.currentTemp}°C');
  }
  if (item.todayRainProb != null) {
    final rain = item.todayRainProb!;
    parts.add(rain >= 50 ? 'hujan $rain% (bawa payung!)' : 'hujan $rain%');
  }
  return parts.join(', ');
}

String morganaWeatherRemark(LocationWeather item) {
  final rain = item.todayRainProb ?? 0;
  final code = item.currentCode ?? item.todayCode;
  final tmax = item.todayMax ?? item.currentTemp;
  if (code == 95 || code == 96 || code == 99) {
    return 'Badai petir di ${item.name}! Kalau tidak mendesak, tetap di dalam ruangan ya!';
  }
  if (rain >= 60 || isRainyWmo(code)) {
    return 'Peluang hujan $rain% di ${item.name}—jangan lupa bawa payung atau jas hujan!';
  }
  if (rain >= 40) {
    return 'Langit ${item.name} agak labil ($rain% hujan). Siapkan payung lipat buat jaga-jaga!';
  }
  if (tmax != null && tmax >= 34) {
    return 'Panas terik di ${item.name} ($tmax°C)! Jangan lupa minum air yang cukup!';
  }
  if (tmax != null && tmax <= 20) {
    return 'Udara di ${item.name} cukup sejuk ($tmax°C)—cocok pakai jaket tipis!';
  }
  return 'Cuaca ${item.name} cukup bersahabat (${item.todayDesc.toLowerCase()}). Waktu yang pas buat produktif!';
}

class WeatherService {
  final http.Client _http;

  WeatherService({http.Client? client}) : _http = client ?? http.Client();

  static LocationWeather parseSinglePayload(
    Map<String, dynamic> loc,
    Map<String, dynamic> payload,
    String fetchedAt,
  ) {
    final cur = payload['current'] is Map ? Map<String, dynamic>.from(payload['current'] as Map) : <String, dynamic>{};
    final daily = payload['daily'] is Map ? Map<String, dynamic>.from(payload['daily'] as Map) : <String, dynamic>{};
    final hourly = payload['hourly'] is Map ? Map<String, dynamic>.from(payload['hourly'] as Map) : <String, dynamic>{};

    final curCode = _safeInt(cur['weather_code']);
    final (curDesc, curIcon) = wmoInfo(curCode);

    final dTimes = daily['time'] is List ? daily['time'] as List : const [];
    final dCodes = daily['weather_code'] is List ? daily['weather_code'] as List : const [];
    final dMins = daily['temperature_2m_min'] is List ? daily['temperature_2m_min'] as List : const [];
    final dMaxs = daily['temperature_2m_max'] is List ? daily['temperature_2m_max'] as List : const [];
    final dRains = daily['precipitation_probability_max'] is List
        ? daily['precipitation_probability_max'] as List
        : const [];

    final dailyList = <WeatherDayForecast>[];
    final dLimit = dTimes.length < 5 ? dTimes.length : 5;
    for (var i = 0; i < dLimit; i++) {
      final dIso = dTimes[i].toString();
      final dc = i < dCodes.length ? _safeInt(dCodes[i]) : null;
      final (dd, di) = wmoInfo(dc);
      dailyList.add(WeatherDayForecast(
        dateIso: dIso,
        dayLabel: _dayLabelFromIso(dIso, i),
        tempMin: i < dMins.length ? _safeInt(dMins[i]) : null,
        tempMax: i < dMaxs.length ? _safeInt(dMaxs[i]) : null,
        rainProb: i < dRains.length ? _safeInt(dRains[i]) : null,
        code: dc,
        icon: di,
        desc: dd,
      ));
    }

    final hTimes = hourly['time'] is List ? hourly['time'] as List : const [];
    final hTemps = hourly['temperature_2m'] is List ? hourly['temperature_2m'] as List : const [];
    final hRains = hourly['precipitation_probability'] is List ? hourly['precipitation_probability'] as List : const [];
    final hCodes = hourly['weather_code'] is List ? hourly['weather_code'] as List : const [];
    final curTimeStr = (cur['time'] ?? '').toString();

    var startIdx = 0;
    if (curTimeStr.length >= 13 && hTimes.isNotEmpty) {
      final prefix = curTimeStr.substring(0, 13);
      for (var i = 0; i < hTimes.length; i++) {
        final hs = hTimes[i].toString();
        if (hs.length >= 13 && hs.substring(0, 13).compareTo(prefix) >= 0) {
          startIdx = i;
          break;
        }
      }
    }

    final hourlyList = <WeatherHourSlot>[];
    for (var step = 0; step < 6; step++) {
      final idx = startIdx + step * 3;
      if (idx >= hTimes.length) break;
      final ht = hTimes[idx].toString();
      final lbl = ht.length >= 16 ? ht.substring(11, 16) : ht;
      final hc = idx < hCodes.length ? _safeInt(hCodes[idx]) : null;
      final (hd, hi) = wmoInfo(hc);
      hourlyList.add(WeatherHourSlot(
        timeLabel: lbl,
        temp: idx < hTemps.length ? _safeInt(hTemps[idx]) : null,
        rainProb: idx < hRains.length ? _safeInt(hRains[idx]) : null,
        code: hc,
        icon: hi,
        desc: hd,
      ));
    }

    final today = dailyList.isNotEmpty ? dailyList.first : null;
    return LocationWeather(
      locationId: (loc['id'] ?? '').toString(),
      name: (loc['name'] ?? 'Unknown').toString(),
      region: (loc['region'] ?? '').toString(),
      lat: _safeDouble(loc['lat']) ?? 0.0,
      lon: _safeDouble(loc['lon']) ?? 0.0,
      primary: loc['primary'] == true,
      currentTemp: _safeInt(cur['temperature_2m']),
      feelsLike: _safeInt(cur['apparent_temperature']),
      humidity: _safeInt(cur['relative_humidity_2m']),
      windKmh: _safeInt(cur['wind_speed_10m']),
      currentCode: curCode,
      currentIcon: curIcon,
      currentDesc: curDesc,
      todayMin: today?.tempMin,
      todayMax: today?.tempMax,
      todayRainProb: today?.rainProb,
      todayCode: today?.code ?? curCode,
      todayIcon: today?.icon ?? curIcon,
      todayDesc: today?.desc ?? curDesc,
      hourly: hourlyList,
      daily: dailyList,
      fetchedAt: fetchedAt,
    );
  }

  /// Fetch all configured locations in ONE batched Open-Meteo HTTP call.
  Future<WeatherFetchResult> fetchForecasts(List<Map<String, dynamic>> locations) async {
    final valid = locations
        .where((loc) =>
            (loc['name'] ?? '').toString().trim().isNotEmpty &&
            _safeDouble(loc['lat']) != null &&
            _safeDouble(loc['lon']) != null)
        .take(kMaxWeatherLocations)
        .toList();
    if (valid.isEmpty) {
      return const WeatherFetchResult(ok: false, error: 'No weather locations configured.');
    }

    final lats = valid.map((l) => _safeDouble(l['lat'])!.toStringAsFixed(4)).join(',');
    final lons = valid.map((l) => _safeDouble(l['lon'])!.toStringAsFixed(4)).join(',');
    final uri = Uri.parse(kOpenMeteoForecastUrl).replace(queryParameters: {
      'latitude': lats,
      'longitude': lons,
      'timezone': 'auto',
      'forecast_days': '5',
      'current': 'temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m',
      'hourly': 'temperature_2m,precipitation_probability,weather_code',
      'daily': 'weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max',
    });

    try {
      final resp = await _http
          .get(uri, headers: {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode == 429) {
        return const WeatherFetchResult(ok: false, error: 'Weather API rate limited — try again soon.');
      }
      if (resp.statusCode != 200) {
        return WeatherFetchResult(ok: false, error: 'Weather API HTTP ${resp.statusCode}.');
      }
      final raw = jsonDecode(resp.body);
      final List<Map<String, dynamic>> payloads;
      if (raw is List) {
        payloads = raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      } else if (raw is Map) {
        payloads = [Map<String, dynamic>.from(raw)];
      } else {
        return const WeatherFetchResult(ok: false, error: 'Unexpected weather response.');
      }

      final now = DateTime.now();
      final hhmm = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
      final items = <LocationWeather>[];
      final count = valid.length < payloads.length ? valid.length : payloads.length;
      for (var i = 0; i < count; i++) {
        items.add(parseSinglePayload(valid[i], payloads[i], hhmm));
      }
      if (items.isEmpty) {
        return const WeatherFetchResult(ok: false, error: 'Weather forecast data was empty.');
      }
      items.sort((a, b) => (a.primary ? 0 : 1).compareTo(b.primary ? 0 : 1));
      return WeatherFetchResult(ok: true, items: items, fetchedAt: hhmm, fromCache: false);
    } catch (_) {
      return const WeatherFetchResult(ok: false, error: 'Offline or weather service unreachable.');
    }
  }

  /// Search cities worldwide via Open-Meteo Geocoding API (no API key required).
  Future<WeatherSearchResult> searchLocations(String query, {int count = 8}) async {
    final q = query.trim();
    if (q.length < 2) {
      return const WeatherSearchResult(ok: false, error: 'Ketik minimal 2 huruf untuk mencari kota.');
    }
    final uri = Uri.parse(kOpenMeteoGeocodeUrl).replace(queryParameters: {
      'name': q,
      'count': '${count.clamp(1, 15)}',
      'language': 'id',
      'format': 'json',
    });
    try {
      final resp = await _http
          .get(uri, headers: {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) {
        return WeatherSearchResult(ok: false, error: 'Search API HTTP ${resp.statusCode}.');
      }
      final body = jsonDecode(resp.body);
      final rawList = body is Map ? body['results'] : null;
      if (rawList is! List || rawList.isEmpty) {
        return const WeatherSearchResult(ok: true, results: []);
      }
      final out = <Map<String, dynamic>>[];
      final seen = <String>{};
      for (final item in rawList) {
        if (item is! Map) continue;
        final name = (item['name'] ?? '').toString().trim();
        final lat = _safeDouble(item['latitude']);
        final lon = _safeDouble(item['longitude']);
        if (name.isEmpty || lat == null || lon == null) continue;
        final admin1 = (item['admin1'] ?? '').toString().trim();
        final country = (item['country'] ?? '').toString().trim();
        final parts = <String>[
          if (admin1.isNotEmpty && admin1.toLowerCase() != name.toLowerCase()) admin1,
          if (country.isNotEmpty && country.toLowerCase() != name.toLowerCase()) country,
        ];
        final region = parts.join(', ');
        final key = '${name.toLowerCase()}|${region.toLowerCase()}';
        if (!seen.add(key)) continue;
        out.add({
          'name': name,
          'region': region,
          'lat': double.parse(lat.toStringAsFixed(4)),
          'lon': double.parse(lon.toStringAsFixed(4)),
        });
      }
      return WeatherSearchResult(ok: true, results: out);
    } catch (_) {
      return const WeatherSearchResult(ok: false, error: 'Offline or city search unreachable.');
    }
  }

  static Future<void> saveCache(File file, List<LocationWeather> items, String fetchedAt) async {
    await writeJsonAtomic(file, {
      'version': 1,
      'fetched_at': fetchedAt,
      'items': items.take(kMaxWeatherLocations).map((w) => w.toJson()).toList(),
    });
  }

  static Future<WeatherFetchResult?> loadCache(File file) async {
    final raw = await readJsonSafe(file);
    if (raw is! Map) return null;
    final list = raw['items'];
    if (list is! List) return null;
    final items = list.map(LocationWeather.fromJson).whereType<LocationWeather>().toList();
    if (items.isEmpty) return null;
    return WeatherFetchResult(
      ok: true,
      items: items,
      fetchedAt: (raw['fetched_at'] ?? '').toString(),
      fromCache: true,
    );
  }
}
