import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'storage.dart';

/// Pure-Dart Hybrid BMKG + Open-Meteo multi-location Weather service (free, no API key).
/// Matches desktop `weather_service.py` and `bot-wa` (`CUACA_WMO` Indonesian table):
///   1. Hierarchical Location Search: Open-Meteo Geocoding (`admin2`/`admin3`) +
///      OpenStreetMap Nominatim (subdistrict/village queries like "Gejayan, Sleman, DIY"
///      or raw coordinates "-7.7542, 110.3971").
///   2. Official BMKG Kelurahan/Desa (`adm4`) Forecasts for Indonesia, dynamically
///      resolved via Kemendagri `wilayah.id` and cached in memory (max 256 entries).
///   3. Open-Meteo 1-batched Forecast: per-1-hour next 8 hours, rain probability %,
///      feels-like temperature, and full 5-day global coverage.

const String kOpenMeteoForecastUrl = 'https://api.open-meteo.com/v1/forecast';
const String kOpenMeteoGeocodeUrl = 'https://geocoding-api.open-meteo.com/v1/search';
const String kNominatimSearchUrl = 'https://nominatim.openstreetmap.org/search';
const String kNominatimReverseUrl = 'https://nominatim.openstreetmap.org/reverse';
const String kWilayahApiBase = 'https://wilayah.id/api';
const String kBmkgForecastUrl = 'https://api.bmkg.go.id/publik/prakiraan-cuaca';

const String kWeatherUserAgent =
    'Morgana-Companion/1.7.1 (https://github.com/AtayaFiqriRisqullah/Morgana-Companion)';
const int kMaxWeatherLocations = 10;

final RegExp _adm4Re = RegExp(r'^\d{2}\.\d{2}\.\d{2}\.\d{4}$');
final RegExp _coordsRe = RegExp(r'^\s*(-?\d{1,2}(?:\.\d+)?)\s*[,;\s]\s*(-?\d{1,3}(?:\.\d+)?)\s*$');
const int _wilayahCacheMax = 256;

const Map<int, (String desc, String icon)> kWmoWeather = {
  0: ('Cerah', '☀️'),
  1: ('Cerah berawan', '🌤️'),
  2: ('Berawan sebagian', '⛅'),
  3: ('Berawan', '☁️'),
  4: ('Berawan tebal', '☁️'),
  5: ('Udara kabur', '🌫️'),
  10: ('Asap', '🌫️'),
  45: ('Berkabut', '🌫️'),
  48: ('Berkabut', '🌫️'),
  51: ('Gerimis ringan', '🌦️'),
  53: ('Gerimis', '🌦️'),
  55: ('Gerimis lebat', '🌦️'),
  56: ('Gerimis dingin', '🌦️'),
  57: ('Gerimis dingin', '🌦️'),
  60: ('Hujan ringan', '🌧️'),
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
  97: ('Hujan petir', '⛈️'),
  99: ('Badai petir & hujan es', '⛈️'),
};

const List<String> kDayShortId = ['Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'];

/// Pre-verified Indonesian presets with official BMKG/Kemendagri `adm4` codes.
const List<Map<String, dynamic>> kIndonesiaCityPresets = [
  {
    'name': 'Yogyakarta',
    'region': 'Kota Yogyakarta, DI Yogyakarta, Indonesia',
    'lat': -7.7956,
    'lon': 110.3695,
    'adm4': '34.71.04.1001',
  },
  {
    'name': 'Jakarta',
    'region': 'DKI Jakarta, Indonesia',
    'lat': -6.2088,
    'lon': 106.8456,
    'adm4': '31.74.01.1001',
  },
  {
    'name': 'Bandung',
    'region': 'Kota Bandung, Jawa Barat, Indonesia',
    'lat': -6.9175,
    'lon': 107.6191,
    'adm4': '32.73.01.1001',
  },
  {
    'name': 'Surabaya',
    'region': 'Kota Surabaya, Jawa Timur, Indonesia',
    'lat': -7.2575,
    'lon': 112.7521,
    'adm4': '35.78.07.1004',
  },
  {
    'name': 'Semarang',
    'region': 'Kota Semarang, Jawa Tengah, Indonesia',
    'lat': -6.9667,
    'lon': 110.4167,
    'adm4': '33.74.01.1001',
  },
  {
    'name': 'Solo',
    'region': 'Kota Surakarta, Jawa Tengah, Indonesia',
    'lat': -7.5755,
    'lon': 110.8243,
    'adm4': '33.72.03.1009',
  },
  {
    'name': 'Malang',
    'region': 'Kota Malang, Jawa Timur, Indonesia',
    'lat': -7.9666,
    'lon': 112.6326,
    'adm4': '35.73.01.1001',
  },
  {
    'name': 'Denpasar',
    'region': 'Kota Denpasar, Bali, Indonesia',
    'lat': -8.6705,
    'lon': 115.2126,
    'adm4': '51.71.03.2004',
  },
  {
    'name': 'Medan',
    'region': 'Kota Medan, Sumatera Utara, Indonesia',
    'lat': 3.5952,
    'lon': 98.6722,
    'adm4': '12.71.05.1002',
  },
  {
    'name': 'Makassar',
    'region': 'Kota Makassar, Sulawesi Selatan, Indonesia',
    'lat': -5.1477,
    'lon': 119.4327,
    'adm4': '73.71.13.1001',
  },
];

const Map<String, String> _idAliases = {
  'yogyakarta': 'daerah istimewa yogyakarta',
  'diy': 'daerah istimewa yogyakarta',
  'jogja': 'daerah istimewa yogyakarta',
  'special region of yogyakarta': 'daerah istimewa yogyakarta',
  'daerah khusus ibukota jakarta': 'dki jakarta',
  'jakarta': 'dki jakarta',
  'special capital region of jakarta': 'dki jakarta',
  'solo': 'kota surakarta',
  'surakarta': 'kota surakarta',
  'central jakarta': 'kota jakarta pusat',
  'south jakarta': 'kota jakarta selatan',
  'west jakarta': 'kota jakarta barat',
  'east jakarta': 'kota jakarta timur',
  'north jakarta': 'kota jakarta utara',
  'jakarta pusat': 'kota jakarta pusat',
  'jakarta selatan': 'kota jakarta selatan',
  'jakarta barat': 'kota jakarta barat',
  'jakarta timur': 'kota jakarta timur',
  'jakarta utara': 'kota jakarta utara',
  'west java': 'jawa barat',
  'central java': 'jawa tengah',
  'east java': 'jawa timur',
  'north sumatra': 'sumatera utara',
  'west sumatra': 'sumatera barat',
  'south sumatra': 'sumatera selatan',
  'south sulawesi': 'sulawesi selatan',
  'north sulawesi': 'sulawesi utara',
  'east kalimantan': 'kalimantan timur',
  'west kalimantan': 'kalimantan barat',
  'south kalimantan': 'kalimantan selatan',
  'central kalimantan': 'kalimantan tengah',
};

String validAdm4(Object? raw) {
  final s = (raw ?? '').toString().trim();
  return _adm4Re.hasMatch(s) ? s : '';
}

bool isIndonesiaCoord(double lat, double lon) =>
    lat >= -11.5 && lat <= 6.5 && lon >= 94.5 && lon <= 141.5;

(String desc, String icon) wmoInfo(int? code) {
  if (code == null) return ('Cuaca tidak diketahui', '🌡️');
  return kWmoWeather[code] ?? ('Cuaca tidak diketahui', '🌡️');
}

bool isRainyWmo(int? code) {
  if (code == null) return false;
  return const {51, 53, 55, 56, 57, 60, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 97, 99}
      .contains(code);
}

int _wmoSeverity(int? code) {
  if (code == null) return 0;
  if (const {95, 96, 97, 99}.contains(code)) return 6;
  if (const {65, 82}.contains(code)) return 5;
  if (const {63, 81}.contains(code)) return 4;
  if (const {60, 61, 80, 55}.contains(code)) return 3;
  if (const {51, 53, 56, 57}.contains(code)) return 2;
  if (const {3, 4, 45, 48}.contains(code)) return 1;
  return 0;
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

double? _round1(double? v) => v == null ? null : double.parse(v.toStringAsFixed(1));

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
  final double? precipMm;

  const WeatherHourSlot({
    required this.timeLabel,
    this.temp,
    this.rainProb,
    this.code,
    required this.icon,
    required this.desc,
    this.precipMm,
  });

  Map<String, dynamic> toJson() => {
        'time_label': timeLabel,
        'temp': temp,
        'rain_prob': rainProb,
        'code': code,
        'icon': icon,
        'desc': desc,
        'precip_mm': precipMm,
      };

  static WeatherHourSlot fromJson(Map<String, dynamic> raw) => WeatherHourSlot(
        timeLabel: (raw['time_label'] ?? '').toString(),
        temp: _safeInt(raw['temp']),
        rainProb: _safeInt(raw['rain_prob']),
        code: _safeInt(raw['code']),
        icon: (raw['icon'] ?? '🌡️').toString(),
        desc: (raw['desc'] ?? '').toString(),
        precipMm: _safeDouble(raw['precip_mm']),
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
  final double? precipMm;

  const WeatherDayForecast({
    required this.dateIso,
    required this.dayLabel,
    this.tempMin,
    this.tempMax,
    this.rainProb,
    this.code,
    required this.icon,
    required this.desc,
    this.precipMm,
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
        'precip_mm': precipMm,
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
        precipMm: _safeDouble(raw['precip_mm']),
      );
}

class LocationWeather {
  final String locationId;
  final String name;
  final String region;
  final double lat;
  final double lon;
  final bool primary;
  final String adm4;
  final String source;
  final String bmkgArea;
  final int? currentTemp;
  final int? feelsLike;
  final int? humidity;
  final int? windKmh;
  final String windDir;
  final int? cloudCover;
  final double? precipMm;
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
    this.adm4 = '',
    this.source = 'Open-Meteo',
    this.bmkgArea = '',
    this.currentTemp,
    this.feelsLike,
    this.humidity,
    this.windKmh,
    this.windDir = '',
    this.cloudCover,
    this.precipMm,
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

  bool get needsUmbrella =>
      (todayRainProb != null && todayRainProb! >= 50) ||
      (precipMm != null && precipMm! >= 0.5) ||
      isRainyWmo(currentCode) ||
      isRainyWmo(todayCode);

  Map<String, dynamic> toJson() => {
        'location_id': locationId,
        'name': name,
        'region': region,
        'lat': lat,
        'lon': lon,
        'primary': primary,
        'adm4': adm4,
        'source': source,
        'bmkg_area': bmkgArea,
        'current_temp': currentTemp,
        'feels_like': feelsLike,
        'humidity': humidity,
        'wind_kmh': windKmh,
        'wind_dir': windDir,
        'cloud_cover': cloudCover,
        'precip_mm': precipMm,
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
      adm4: validAdm4(map['adm4']),
      source: (map['source'] ?? 'Open-Meteo').toString(),
      bmkgArea: (map['bmkg_area'] ?? '').toString(),
      currentTemp: _safeInt(map['current_temp']),
      feelsLike: _safeInt(map['feels_like']),
      humidity: _safeInt(map['humidity']),
      windKmh: _safeInt(map['wind_kmh']),
      windDir: (map['wind_dir'] ?? '').toString(),
      cloudCover: _safeInt(map['cloud_cover']),
      precipMm: _safeDouble(map['precip_mm']),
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
  final Map<String, String> resolvedAdm4s;

  const WeatherFetchResult({
    required this.ok,
    this.items = const [],
    this.fetchedAt = '',
    this.fromCache = false,
    this.error = '',
    this.resolvedAdm4s = const {},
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
  } else if (item.precipMm != null && item.precipMm! >= 0.5) {
    parts.add('curah ${item.precipMm!.toStringAsFixed(1)}mm (bawa payung!)');
  }
  return parts.join(', ');
}

String morganaWeatherRemark(LocationWeather item) {
  final rain = item.todayRainProb ?? 0;
  final code = item.currentCode ?? item.todayCode;
  final tmax = item.todayMax ?? item.currentTemp;
  final precip = item.precipMm ?? 0.0;
  if (code == 95 || code == 96 || code == 97 || code == 99) {
    return 'Badai petir di ${item.name}! Kalau tidak mendesak, tetap di dalam ruangan ya!';
  }
  if (rain >= 60 || precip >= 1.5 || isRainyWmo(code)) {
    final pctHint = rain > 0 ? ' ($rain%)' : '';
    final mmHint = precip >= 0.5 ? ' (~${precip.toStringAsFixed(1)}mm)' : '';
    return 'Ada potensi hujan$pctHint$mmHint di ${item.name}—jangan lupa bawa payung atau jas hujan!';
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

// ---------------------------------------------------------------------------
// Wilayah Administrative Normalization & 3-Pass Matcher (for BMKG adm4)
// ---------------------------------------------------------------------------
final RegExp _reKab = RegExp(r'\bkab\.?\b');
final RegExp _reAdm = RegExp(r'\badm\.?\b');
final RegExp _reStrictPrefix =
    RegExp(r'^(provinsi|kecamatan|kec\.?|kelurahan|kel\.?|desa|kapanewon|kalurahan)\s+');
final RegExp _reLoosePrefix =
    RegExp(r'^(daerah istimewa|daerah khusus ibukota|dki|kabupaten|kota)\s+');
final RegExp _reNonAlnum = RegExp(r'[^a-z0-9]+');

String _normAdminStrict(Object? raw) {
  var txt = (raw ?? '').toString().toLowerCase().trim();
  txt = txt.replaceAll(_reKab, 'kabupaten');
  txt = txt.replaceAll(_reAdm, '');
  txt = txt.replaceFirst(_reStrictPrefix, '');
  return txt.replaceAll(_reNonAlnum, ' ').trim();
}

String _normAdminLoose(Object? raw) {
  final txt = _normAdminStrict(raw);
  return txt.replaceFirst(_reLoosePrefix, '').trim();
}

Map<String, String>? _matchWilayahItem(
  List<Map<String, String>> items,
  List<Object?> candidates, {
  bool preferKota = false,
}) {
  if (items.isEmpty) return null;
  final strictCands = <String>[];
  final looseCands = <String>[];
  for (final raw in candidates) {
    if (raw == null) continue;
    final ns = _normAdminStrict(raw);
    final nl = _normAdminLoose(raw);
    if (ns.isEmpty) continue;
    final mapped = _idAliases[ns] ?? _idAliases[nl];
    if (mapped != null) {
      strictCands.add(_normAdminStrict(mapped));
      looseCands.add(_normAdminLoose(mapped));
    }
    strictCands.add(ns);
    looseCands.add(nl);
    if (preferKota && !ns.startsWith('kota ') && !ns.startsWith('kabupaten ')) {
      strictCands.insert(0, 'kota $ns');
    }
  }

  // Pass 1: exact strict match (preserves Kota vs Kabupaten)
  for (final c in strictCands) {
    for (final it in items) {
      if (_normAdminStrict(it['name']) == c) return it;
    }
  }

  // Pass 2: exact loose match (prefers Kota when preferKota=true)
  final ordered = List<Map<String, String>>.from(items);
  if (preferKota) {
    ordered.sort((a, b) {
      final aKota = _normAdminStrict(a['name']).startsWith('kota ') ? 0 : 1;
      final bKota = _normAdminStrict(b['name']).startsWith('kota ') ? 0 : 1;
      return aKota.compareTo(bKota);
    });
  }
  for (final c in looseCands) {
    for (final it in ordered) {
      if (_normAdminLoose(it['name']) == c) return it;
    }
  }

  // Pass 3: safe substring match
  for (final c in looseCands) {
    if (c.length < 3) continue;
    for (final it in ordered) {
      final n = _normAdminLoose(it['name']);
      if (n.isNotEmpty && (c.contains(n) || n.contains(c))) return it;
    }
  }
  return null;
}

String _formatNominatimRegion(Map<String, dynamic> addr, String name) {
  final lowName = name.toLowerCase();
  final parts = <String>[];
  const keys = [
    'village',
    'suburb',
    'municipality',
    'city_district',
    'county',
    'city',
    'state',
    'country',
  ];
  for (final k in keys) {
    final val = (addr[k] ?? '').toString().trim();
    if (val.isEmpty || val.toLowerCase() == lowName) continue;
    if (parts.any((p) => p.toLowerCase() == val.toLowerCase())) continue;
    parts.add(val);
  }
  return parts.take(4).join(', ');
}

class WeatherService {
  final http.Client _http;
  final Map<String, List<Map<String, String>>> _wilayahCache = {};

  WeatherService({http.Client? client}) : _http = client ?? http.Client();

  Map<String, String> get _headers => const {
        'User-Agent': kWeatherUserAgent,
        'Accept': 'application/json',
      };

  Future<Object?> _getJson(Uri uri, {Duration timeout = const Duration(seconds: 8)}) async {
    final resp = await _http.get(uri, headers: _headers).timeout(timeout);
    if (resp.statusCode != 200) {
      throw HttpException('HTTP ${resp.statusCode}', uri: uri);
    }
    return jsonDecode(resp.body);
  }

  Future<List<Map<String, String>>> _fetchWilayahList(
    String endpoint, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final cached = _wilayahCache[endpoint];
    if (cached != null) return cached;
    final raw = await _getJson(Uri.parse('$kWilayahApiBase/$endpoint'), timeout: timeout);
    final rawItems = raw is Map ? raw['data'] : raw;
    final cleaned = <Map<String, String>>[];
    if (rawItems is List) {
      for (final it in rawItems) {
        if (it is Map) {
          final code = (it['code'] ?? '').toString().trim();
          final name = (it['name'] ?? '').toString().trim();
          if (code.isNotEmpty && name.isNotEmpty) {
            cleaned.add({'code': code, 'name': name});
          }
        }
      }
    }
    if (_wilayahCache.length >= _wilayahCacheMax) {
      _wilayahCache.clear();
    }
    _wilayahCache[endpoint] = cleaned;
    return cleaned;
  }

  /// Dynamically resolve official Kemendagri/BMKG `adm4` code for an Indonesian coordinate.
  Future<(String adm4, String areaLabel)> resolveBmkgAdm4(
    double lat,
    double lon, {
    Map<String, dynamic>? addressHint,
    String displayName = '',
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (!isIndonesiaCoord(lat, lon)) return ('', '');

    var addr = addressHint != null ? Map<String, dynamic>.from(addressHint) : <String, dynamic>{};
    var disp = displayName;
    if (addr.isEmpty) {
      try {
        final revUri = Uri.parse(kNominatimReverseUrl).replace(queryParameters: {
          'lat': lat.toStringAsFixed(5),
          'lon': lon.toStringAsFixed(5),
          'format': 'jsonv2',
          'addressdetails': '1',
          'accept-language': 'id',
        });
        final rev = await _getJson(revUri, timeout: timeout);
        if (rev is Map) {
          if (rev['address'] is Map) {
            addr = Map<String, dynamic>.from(rev['address'] as Map);
          }
          if (disp.isEmpty) disp = (rev['display_name'] ?? '').toString();
        }
      } catch (_) {
        return ('', '');
      }
    }

    final cc = (addr['country_code'] ?? '').toString().toLowerCase();
    if (cc.isNotEmpty && cc != 'id') return ('', '');

    final dispParts = disp
        .split(',')
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty && int.tryParse(p) == null)
        .toList();

    try {
      final provs = await _fetchWilayahList('provinces.json', timeout: timeout);
      final tail3 = dispParts.length > 3 ? dispParts.sublist(dispParts.length - 3) : dispParts;
      final prov = _matchWilayahItem(
        provs,
        [addr['state'], addr['city'], addr['region'], ...tail3],
      );
      if (prov == null) return ('', '');

      final regs = await _fetchWilayahList('regencies/${prov['code']}.json', timeout: timeout);
      final isCityOnly = (addr['city'] ?? '').toString().isNotEmpty &&
          (addr['county'] ?? '').toString().isEmpty;
      final reg = _matchWilayahItem(
        regs,
        [
          addr['county'],
          prov['code'] == '31' ? addr['city_district'] : null,
          addr['city'],
          addr['state_district'],
          ...dispParts,
        ],
        preferKota: isCityOnly,
      );
      if (reg == null) return ('', '');

      final dists = await _fetchWilayahList('districts/${reg['code']}.json', timeout: timeout);
      final dist = _matchWilayahItem(dists, [
            addr['municipality'],
            addr['city_district'],
            addr['suburb'],
            addr['town'],
            ...dispParts,
            addr['county'],
          ]) ??
          (dists.isNotEmpty ? dists.first : null);
      if (dist == null) return ('', '');

      final vills = await _fetchWilayahList('villages/${dist['code']}.json', timeout: timeout);
      final vill = _matchWilayahItem(vills, [
            addr['village'],
            addr['suburb'],
            addr['neighbourhood'],
            addr['quarter'],
            addr['hamlet'],
            ...dispParts,
          ]) ??
          (vills.isNotEmpty ? vills.first : null);
      if (vill == null) return ('', '');

      final code = validAdm4(vill['code']);
      final label = '${vill['name']}, ${dist['name']}, ${reg['name']}';
      return (code, label);
    } catch (_) {
      return ('', '');
    }
  }

  static LocationWeather parseSinglePayload(
    Map<String, dynamic> loc,
    Map<String, dynamic> payload,
    String fetchedAt,
  ) {
    final cur = payload['current'] is Map
        ? Map<String, dynamic>.from(payload['current'] as Map)
        : <String, dynamic>{};
    final daily = payload['daily'] is Map
        ? Map<String, dynamic>.from(payload['daily'] as Map)
        : <String, dynamic>{};
    final hourly = payload['hourly'] is Map
        ? Map<String, dynamic>.from(payload['hourly'] as Map)
        : <String, dynamic>{};

    final curCode = _safeInt(cur['weather_code']);
    final (curDesc, curIcon) = wmoInfo(curCode);

    final dTimes = daily['time'] is List ? daily['time'] as List : const [];
    final dCodes = daily['weather_code'] is List ? daily['weather_code'] as List : const [];
    final dMins = daily['temperature_2m_min'] is List ? daily['temperature_2m_min'] as List : const [];
    final dMaxs = daily['temperature_2m_max'] is List ? daily['temperature_2m_max'] as List : const [];
    final dRains = daily['precipitation_probability_max'] is List
        ? daily['precipitation_probability_max'] as List
        : const [];
    final dPrecs = daily['precipitation_sum'] is List ? daily['precipitation_sum'] as List : const [];

    final dailyList = <WeatherDayForecast>[];
    final dLimit = dTimes.length < 5 ? dTimes.length : 5;
    for (var i = 0; i < dLimit; i++) {
      final dIso = dTimes[i].toString();
      final dc = i < dCodes.length ? _safeInt(dCodes[i]) : null;
      final (dd, di) = wmoInfo(dc);
      final pSum = i < dPrecs.length ? _safeDouble(dPrecs[i]) : null;
      dailyList.add(WeatherDayForecast(
        dateIso: dIso,
        dayLabel: _dayLabelFromIso(dIso, i),
        tempMin: i < dMins.length ? _safeInt(dMins[i]) : null,
        tempMax: i < dMaxs.length ? _safeInt(dMaxs[i]) : null,
        rainProb: i < dRains.length ? _safeInt(dRains[i]) : null,
        code: dc,
        icon: di,
        desc: dd,
        precipMm: _round1(pSum),
      ));
    }

    // Pick next 8 slots at 1-hour cadence starting from current local hour
    final hTimes = hourly['time'] is List ? hourly['time'] as List : const [];
    final hTemps = hourly['temperature_2m'] is List ? hourly['temperature_2m'] as List : const [];
    final hRains = hourly['precipitation_probability'] is List
        ? hourly['precipitation_probability'] as List
        : const [];
    final hPrecs = hourly['precipitation'] is List ? hourly['precipitation'] as List : const [];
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
    for (var step = 0; step < 8; step++) {
      final idx = startIdx + step;
      if (idx >= hTimes.length) break;
      final ht = hTimes[idx].toString();
      final lbl = ht.length >= 16 ? ht.substring(11, 16) : ht;
      final hc = idx < hCodes.length ? _safeInt(hCodes[idx]) : null;
      final (hd, hi) = wmoInfo(hc);
      final hp = idx < hPrecs.length ? _safeDouble(hPrecs[idx]) : null;
      hourlyList.add(WeatherHourSlot(
        timeLabel: lbl,
        temp: idx < hTemps.length ? _safeInt(hTemps[idx]) : null,
        rainProb: idx < hRains.length ? _safeInt(hRains[idx]) : null,
        code: hc,
        icon: hi,
        desc: hd,
        precipMm: _round1(hp),
      ));
    }

    final today = dailyList.isNotEmpty ? dailyList.first : null;
    final curPrec = _safeDouble(cur['precipitation']);
    return LocationWeather(
      locationId: (loc['id'] ?? '').toString(),
      name: (loc['name'] ?? 'Unknown').toString(),
      region: (loc['region'] ?? '').toString(),
      lat: _safeDouble(loc['lat']) ?? 0.0,
      lon: _safeDouble(loc['lon']) ?? 0.0,
      primary: loc['primary'] == true,
      adm4: validAdm4(loc['adm4']),
      source: 'Open-Meteo',
      currentTemp: _safeInt(cur['temperature_2m']),
      feelsLike: _safeInt(cur['apparent_temperature']),
      humidity: _safeInt(cur['relative_humidity_2m']),
      windKmh: _safeInt(cur['wind_speed_10m']),
      cloudCover: _safeInt(cur['cloud_cover']),
      precipMm: _round1(curPrec),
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

  Future<Map<String, dynamic>?> _fetchBmkgPayload(
    String adm4, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final code = validAdm4(adm4);
    if (code.isEmpty) return null;
    try {
      final uri = Uri.parse(kBmkgForecastUrl).replace(queryParameters: {'adm4': code});
      final raw = await _getJson(uri, timeout: timeout);
      if (raw is Map && raw['data'] is List && (raw['data'] as List).isNotEmpty) {
        return Map<String, dynamic>.from(raw);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /// Overlay official BMKG kelurahan-level forecast onto Open-Meteo base (or standalone if base is null).
  static LocationWeather? applyBmkgOverlay({
    required LocationWeather? base,
    required Map<String, dynamic> loc,
    required String adm4,
    required Map<String, dynamic> bmkgRaw,
    required String fetchedAt,
  }) {
    final dataList = bmkgRaw['data'];
    if (dataList is! List || dataList.isEmpty || dataList.first is! Map) return base;
    final entry = Map<String, dynamic>.from(dataList.first as Map);
    final locMetaRaw = bmkgRaw['lokasi'] is Map
        ? bmkgRaw['lokasi'] as Map
        : (entry['lokasi'] is Map ? entry['lokasi'] as Map : const {});
    final areaParts = <String>[
      for (final k in const ['desa', 'kecamatan', 'kotkab'])
        if ((locMetaRaw[k] ?? '').toString().trim().isNotEmpty)
          locMetaRaw[k].toString().trim(),
    ];
    final bmkgArea = areaParts.join(', ');

    final daysRaw = entry['cuaca'] is List ? entry['cuaca'] as List : const [];
    final flatSlots = <Map<String, dynamic>>[];
    final byDate = <String, List<Map<String, dynamic>>>{};
    for (final group in daysRaw) {
      if (group is! List) continue;
      for (final s in group) {
        if (s is! Map) continue;
        final sm = Map<String, dynamic>.from(s);
        final ldt = (sm['local_datetime'] ?? '').toString();
        if (ldt.length < 16) continue;
        flatSlots.add(sm);
        byDate.putIfAbsent(ldt.substring(0, 10), () => []).add(sm);
      }
    }
    if (flatSlots.isEmpty) return base;

    final now = DateTime.now();
    final nowStr =
        '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    var curSlot = flatSlots.first;
    for (final s in flatSlots) {
      final ldt = (s['local_datetime'] ?? '').toString();
      if (ldt.substring(0, 16).compareTo(nowStr) <= 0) {
        curSlot = s;
      } else {
        break;
      }
    }

    final bmCode = _safeInt(curSlot['weather']);
    final (wmoDesc, bmIcon) = wmoInfo(bmCode);
    final bmDescRaw = (curSlot['weather_desc'] ?? '').toString().trim();
    final bmDesc = bmDescRaw.isNotEmpty ? bmDescRaw : wmoDesc;
    final bmTemp = _safeInt(curSlot['t']);
    final bmHu = _safeInt(curSlot['hu']);
    final bmWs = _safeInt(curSlot['ws']);
    final bmWd = (curSlot['wd'] ?? '').toString().trim();
    final bmTcc = _safeInt(curSlot['tcc']);
    final bmTp = _safeDouble(curSlot['tp']);

    final sortedDates = byDate.keys.toList()..sort();
    final bmDailyByDate = <String, WeatherDayForecast>{};
    for (var i = 0; i < sortedDates.length && i < 3; i++) {
      final dIso = sortedDates[i];
      final slots = byDate[dIso]!;
      final temps = slots.map((s) => _safeInt(s['t'])).whereType<int>().toList();
      final tpSum = slots.fold<double>(0.0, (acc, s) => acc + (_safeDouble(s['tp']) ?? 0.0));
      var bestSlot = slots.first;
      var bestSev = _wmoSeverity(_safeInt(bestSlot['weather']));
      for (final s in slots.skip(1)) {
        final sev = _wmoSeverity(_safeInt(s['weather']));
        if (sev > bestSev) {
          bestSev = sev;
          bestSlot = s;
        }
      }
      final dc = _safeInt(bestSlot['weather']);
      final (wdTxt, wi) = wmoInfo(dc);
      final ddRaw = (bestSlot['weather_desc'] ?? '').toString().trim();
      final dd = ddRaw.isNotEmpty ? ddRaw : wdTxt;
      bmDailyByDate[dIso] = WeatherDayForecast(
        dateIso: dIso,
        dayLabel: _dayLabelFromIso(dIso, i),
        tempMin: temps.isNotEmpty ? temps.reduce((a, b) => a < b ? a : b) : null,
        tempMax: temps.isNotEmpty ? temps.reduce((a, b) => a > b ? a : b) : null,
        rainProb: null,
        code: dc,
        icon: wi,
        desc: dd,
        precipMm: _round1(tpSum),
      );
    }

    if (base == null) {
      // Standalone BMKG fallback when Open-Meteo is unreachable
      final hourlyFallback = <WeatherHourSlot>[];
      for (final s in flatSlots.take(6)) {
        final ldt = (s['local_datetime'] ?? '').toString();
        final scCode = _safeInt(s['weather']);
        final (sdTxt, si) = wmoInfo(scCode);
        final sdRaw = (s['weather_desc'] ?? '').toString().trim();
        hourlyFallback.add(WeatherHourSlot(
          timeLabel: ldt.substring(11, 16),
          temp: _safeInt(s['t']),
          rainProb: null,
          code: scCode,
          icon: si,
          desc: sdRaw.isNotEmpty ? sdRaw : sdTxt,
          precipMm: _round1(_safeDouble(s['tp'])),
        ));
      }
      final dList = bmDailyByDate.values.toList();
      final todayD = dList.isNotEmpty ? dList.first : null;
      return LocationWeather(
        locationId: (loc['id'] ?? '').toString(),
        name: (loc['name'] ?? 'Unknown').toString(),
        region: (loc['region'] ?? '').toString().isNotEmpty
            ? (loc['region'] ?? '').toString()
            : bmkgArea,
        lat: _safeDouble(loc['lat']) ?? 0.0,
        lon: _safeDouble(loc['lon']) ?? 0.0,
        primary: loc['primary'] == true,
        adm4: adm4,
        source: 'BMKG',
        bmkgArea: bmkgArea,
        currentTemp: bmTemp,
        feelsLike: bmTemp,
        humidity: bmHu,
        windKmh: bmWs,
        windDir: bmWd,
        cloudCover: bmTcc,
        precipMm: _round1(bmTp),
        currentCode: bmCode,
        currentIcon: bmIcon,
        currentDesc: bmDesc,
        todayMin: todayD?.tempMin ?? bmTemp,
        todayMax: todayD?.tempMax ?? bmTemp,
        todayRainProb: null,
        todayCode: todayD?.code ?? bmCode,
        todayIcon: todayD?.icon ?? bmIcon,
        todayDesc: todayD?.desc ?? bmDesc,
        hourly: hourlyFallback,
        daily: dList,
        fetchedAt: fetchedAt,
      );
    }

    // Hybrid merge: BMKG official current + 3-day local calibration ON TOP OF Open-Meteo
    final mergedDaily = <WeatherDayForecast>[];
    for (final d in base.daily) {
      final key = d.dateIso.length >= 10 ? d.dateIso.substring(0, 10) : d.dateIso;
      final bmD = bmDailyByDate[key];
      if (bmD != null) {
        mergedDaily.add(WeatherDayForecast(
          dateIso: d.dateIso,
          dayLabel: d.dayLabel,
          tempMin: bmD.tempMin ?? d.tempMin,
          tempMax: bmD.tempMax ?? d.tempMax,
          rainProb: d.rainProb,
          code: bmD.code ?? d.code,
          icon: bmD.icon.isNotEmpty ? bmD.icon : d.icon,
          desc: bmD.desc.isNotEmpty ? bmD.desc : d.desc,
          precipMm: bmD.precipMm ?? d.precipMm,
        ));
      } else {
        mergedDaily.add(d);
      }
    }

    final todayM = mergedDaily.isNotEmpty ? mergedDaily.first : null;
    return LocationWeather(
      locationId: base.locationId,
      name: base.name,
      region: base.region,
      lat: base.lat,
      lon: base.lon,
      primary: base.primary,
      adm4: adm4,
      source: 'BMKG + Open-Meteo',
      bmkgArea: bmkgArea,
      currentTemp: bmTemp ?? base.currentTemp,
      feelsLike: base.feelsLike,
      humidity: bmHu ?? base.humidity,
      windKmh: bmWs ?? base.windKmh,
      windDir: bmWd.isNotEmpty ? bmWd : base.windDir,
      cloudCover: bmTcc ?? base.cloudCover,
      precipMm: bmTp != null ? _round1(bmTp) : base.precipMm,
      currentCode: bmCode ?? base.currentCode,
      currentIcon: bmCode != null ? bmIcon : base.currentIcon,
      currentDesc: bmCode != null ? bmDesc : base.currentDesc,
      todayMin: todayM?.tempMin ?? base.todayMin,
      todayMax: todayM?.tempMax ?? base.todayMax,
      todayRainProb: base.todayRainProb,
      todayCode: todayM?.code ?? base.todayCode,
      todayIcon: todayM?.icon ?? base.todayIcon,
      todayDesc: todayM?.desc ?? base.todayDesc,
      hourly: base.hourly,
      daily: mergedDaily,
      fetchedAt: base.fetchedAt,
    );
  }

  /// Fetch hybrid BMKG (Indonesia kelurahan) + Open-Meteo (global 1h/5d) forecasts.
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

    final now = DateTime.now();
    final hhmm = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

    // 1) Single batched Open-Meteo request for all locations
    final lats = valid.map((l) => _safeDouble(l['lat'])!.toStringAsFixed(4)).join(',');
    final lons = valid.map((l) => _safeDouble(l['lon'])!.toStringAsFixed(4)).join(',');
    final uri = Uri.parse(kOpenMeteoForecastUrl).replace(queryParameters: {
      'latitude': lats,
      'longitude': lons,
      'timezone': 'auto',
      'forecast_days': '5',
      'current':
          'temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,cloud_cover,precipitation',
      'hourly': 'temperature_2m,precipitation_probability,precipitation,weather_code',
      'daily':
          'weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,precipitation_sum',
    });

    final omItems = List<LocationWeather?>.filled(valid.length, null);
    var omError = '';
    try {
      final resp = await _http.get(uri, headers: _headers).timeout(const Duration(seconds: 10));
      if (resp.statusCode == 429) {
        omError = 'Weather API rate limited — try again soon.';
      } else if (resp.statusCode != 200) {
        omError = 'Weather API HTTP ${resp.statusCode}.';
      } else {
        final raw = jsonDecode(resp.body);
        final List<Map<String, dynamic>> payloads;
        if (raw is List) {
          payloads = raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
        } else if (raw is Map) {
          payloads = [Map<String, dynamic>.from(raw)];
        } else {
          payloads = const [];
          omError = 'Unexpected weather response.';
        }
        final count = valid.length < payloads.length ? valid.length : payloads.length;
        for (var i = 0; i < count; i++) {
          omItems[i] = parseSinglePayload(valid[i], payloads[i], hhmm);
        }
      }
    } catch (_) {
      omError = 'Offline or weather service unreachable.';
    }

    // 2) Hybrid BMKG overlay for Indonesian locations (saved or lazily-resolved adm4)
    final resolvedAdm4s = <String, String>{};
    final items = <LocationWeather>[];
    for (var i = 0; i < valid.length; i++) {
      final loc = valid[i];
      var base = omItems[i];
      final lat = _safeDouble(loc['lat'])!;
      final lon = _safeDouble(loc['lon'])!;
      var adm4 = validAdm4(loc['adm4']);
      if (adm4.isEmpty && isIndonesiaCoord(lat, lon)) {
        final (resolved, _) = await resolveBmkgAdm4(lat, lon);
        adm4 = resolved;
        final lid = (loc['id'] ?? '').toString();
        if (adm4.isNotEmpty && lid.isNotEmpty) {
          resolvedAdm4s[lid] = adm4;
        }
      }
      if (adm4.isNotEmpty) {
        final bmkgRaw = await _fetchBmkgPayload(adm4);
        if (bmkgRaw != null) {
          final merged = applyBmkgOverlay(
            base: base,
            loc: loc,
            adm4: adm4,
            bmkgRaw: bmkgRaw,
            fetchedAt: hhmm,
          );
          if (merged != null) base = merged;
        }
      }
      if (base != null) items.add(base);
    }

    if (items.isEmpty) {
      return WeatherFetchResult(
        ok: false,
        error: omError.isNotEmpty ? omError : 'Weather forecast data was empty.',
      );
    }
    items.sort((a, b) => (a.primary ? 0 : 1).compareTo(b.primary ? 0 : 1));
    return WeatherFetchResult(
      ok: true,
      items: items,
      fetchedAt: hhmm,
      fromCache: false,
      resolvedAdm4s: resolvedAdm4s,
    );
  }

  Future<List<Map<String, dynamic>>> _searchNominatim(String query, {int count = 6}) async {
    final uri = Uri.parse(kNominatimSearchUrl).replace(queryParameters: {
      'q': query,
      'format': 'jsonv2',
      'addressdetails': '1',
      'accept-language': 'id',
      'limit': '${count.clamp(1, 10)}',
    });
    final raw = await _getJson(uri, timeout: const Duration(seconds: 7));
    if (raw is! List) return const [];
    final out = <Map<String, dynamic>>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final lat = _safeDouble(item['lat']);
      final lon = _safeDouble(item['lon']);
      if (lat == null || lon == null) continue;
      final addr = item['address'] is Map
          ? Map<String, dynamic>.from(item['address'] as Map)
          : <String, dynamic>{};
      final disp = (item['display_name'] ?? '').toString().trim();
      var name = (item['name'] ?? '').toString().trim();
      if (name.isEmpty && disp.isNotEmpty) {
        name = disp.split(',').first.trim();
      }
      if (name.isEmpty) continue;
      final region = _formatNominatimRegion(addr, name);
      out.add({
        'name': name,
        'region': region,
        'lat': double.parse(lat.toStringAsFixed(4)),
        'lon': double.parse(lon.toStringAsFixed(4)),
        'adm4': '',
      });
    }
    return out;
  }

  /// Hierarchical location search: OSM Nominatim + Open-Meteo (`admin3`/`admin2`) + raw coords.
  Future<WeatherSearchResult> searchLocations(String query, {int count = 8}) async {
    final q = query.trim();
    if (q.length < 2) {
      return const WeatherSearchResult(
        ok: false,
        error: 'Ketik minimal 2 huruf nama desa/kecamatan/kota.',
      );
    }

    // Direct coordinate input support (e.g. "-7.7542, 110.3971")
    final cm = _coordsRe.firstMatch(q);
    if (cm != null) {
      final lat = double.tryParse(cm.group(1)!);
      final lon = double.tryParse(cm.group(2)!);
      if (lat == null || lon == null || lat < -90 || lat > 90 || lon < -180 || lon > 180) {
        return const WeatherSearchResult(
          ok: false,
          error: 'Koordinat tidak valid (contoh: -7.7542, 110.3971).',
        );
      }
      var name = 'Titik ${lat.toStringAsFixed(3)}, ${lon.toStringAsFixed(3)}';
      var region = '${lat.toStringAsFixed(4)}, ${lon.toStringAsFixed(4)}';
      var addrHint = <String, dynamic>{};
      var disp = '';
      var adm4 = '';
      try {
        final revUri = Uri.parse(kNominatimReverseUrl).replace(queryParameters: {
          'lat': lat.toStringAsFixed(5),
          'lon': lon.toStringAsFixed(5),
          'format': 'jsonv2',
          'addressdetails': '1',
          'accept-language': 'id',
        });
        final rev = await _getJson(revUri, timeout: const Duration(seconds: 7));
        if (rev is Map) {
          if (rev['address'] is Map) {
            addrHint = Map<String, dynamic>.from(rev['address'] as Map);
          }
          disp = (rev['display_name'] ?? '').toString();
          final picked = addrHint['hamlet'] ??
              addrHint['village'] ??
              addrHint['suburb'] ??
              addrHint['city_district'] ??
              addrHint['town'] ??
              addrHint['city'];
          if (picked != null && picked.toString().trim().isNotEmpty) {
            name = picked.toString().trim();
          }
          final reg = _formatNominatimRegion(addrHint, name);
          if (reg.isNotEmpty) region = reg;
        }
      } catch (_) {}
      if (isIndonesiaCoord(lat, lon)) {
        final (code, _) = await resolveBmkgAdm4(
          lat,
          lon,
          addressHint: addrHint.isNotEmpty ? addrHint : null,
          displayName: disp,
        );
        adm4 = code;
      }
      return WeatherSearchResult(
        ok: true,
        results: [
          {
            'name': name,
            'region': region,
            'lat': double.parse(lat.toStringAsFixed(4)),
            'lon': double.parse(lon.toStringAsFixed(4)),
            'adm4': adm4,
          },
        ],
      );
    }

    final isHierarchical = q.contains(',') || q.split(RegExp(r'\s+')).length >= 2;
    final combined = <Map<String, dynamic>>[];
    var lastErr = '';

    // 1) Nominatim FIRST for hierarchical / multi-word queries ("Gejayan, Sleman, DIY")
    if (isHierarchical) {
      try {
        combined.addAll(await _searchNominatim(q, count: 6));
      } catch (_) {
        lastErr = 'Offline or location search unreachable.';
      }
    }

    // 2) Open-Meteo Geocoding with admin3 + admin2 + admin1 + country
    final omQuery = q.contains(',') ? q.split(',').first.trim() : q;
    if (omQuery.length >= 2) {
      final uri = Uri.parse(kOpenMeteoGeocodeUrl).replace(queryParameters: {
        'name': omQuery,
        'count': '${count.clamp(1, 15)}',
        'language': 'id',
        'format': 'json',
      });
      try {
        final body = await _getJson(uri, timeout: const Duration(seconds: 8));
        final rawList = body is Map ? body['results'] : null;
        if (rawList is List) {
          for (final item in rawList) {
            if (item is! Map) continue;
            final name = (item['name'] ?? '').toString().trim();
            final lat = _safeDouble(item['latitude']);
            final lon = _safeDouble(item['longitude']);
            if (name.isEmpty || lat == null || lon == null) continue;
            final parts = <String>[];
            for (final k in const ['admin3', 'admin2', 'admin1', 'country']) {
              final v = (item[k] ?? '').toString().trim();
              if (v.isEmpty || v.toLowerCase() == name.toLowerCase()) continue;
              if (parts.any((p) => p.toLowerCase() == v.toLowerCase())) continue;
              parts.add(v);
            }
            combined.add({
              'name': name,
              'region': parts.join(', '),
              'lat': double.parse(lat.toStringAsFixed(4)),
              'lon': double.parse(lon.toStringAsFixed(4)),
              'adm4': '',
            });
          }
        }
      } catch (_) {
        if (lastErr.isEmpty) lastErr = 'Offline or location search unreachable.';
      }
    }

    // 3) Fallback to Nominatim for single-word queries if Open-Meteo returned < 4 results
    if (!isHierarchical && combined.length < 4) {
      try {
        combined.addAll(await _searchNominatim(q, count: 5));
      } catch (_) {
        if (lastErr.isEmpty) lastErr = 'Offline or location search unreachable.';
      }
    }

    if (combined.isEmpty && lastErr.isNotEmpty) {
      return WeatherSearchResult(ok: false, error: lastErr);
    }

    // Deduplicate by (name+region) or near-identical coordinates (~1km) with same name
    final out = <Map<String, dynamic>>[];
    for (final cand in combined) {
      final cName = (cand['name'] ?? '').toString().toLowerCase();
      final cReg = (cand['region'] ?? '').toString().toLowerCase();
      final cLat = (cand['lat'] as num).toDouble();
      final cLon = (cand['lon'] as num).toDouble();
      var dup = false;
      for (final ex in out) {
        final eName = (ex['name'] ?? '').toString().toLowerCase();
        final eReg = (ex['region'] ?? '').toString().toLowerCase();
        final eLat = (ex['lat'] as num).toDouble();
        final eLon = (ex['lon'] as num).toDouble();
        if (cName == eName && cReg == eReg) {
          dup = true;
          break;
        }
        if (cName == eName && (cLat - eLat).abs() < 0.01 && (cLon - eLon).abs() < 0.01) {
          dup = true;
          break;
        }
      }
      if (!dup) out.add(cand);
      if (out.length >= count.clamp(1, 15)) break;
    }
    return WeatherSearchResult(ok: true, results: out);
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
