// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/weather_service.dart';
import '../theme/p5_theme.dart';
import '../widgets/p5_widgets.dart';

/// Persona 5 Royal Multi-Location Weather Forecast screen on Android.
/// Mirrors desktop `WeatherDialog` & `bot-wa` Indonesian Open-Meteo WMO forecasts.
class WeatherScreen extends StatefulWidget {
  final MorganaAppState app;

  const WeatherScreen({super.key, required this.app});

  @override
  State<WeatherScreen> createState() => _WeatherScreenState();
}

class _WeatherScreenState extends State<WeatherScreen> {
  String _selectedLocId = '';
  bool _showAddPanel = false;
  bool _searching = false;
  String _searchError = '';
  List<Map<String, dynamic>> _searchResults = const [];
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _runSearch() async {
    final q = _searchCtrl.text.trim();
    if (q.length < 2) {
      setState(() {
        _searchError = 'Ketik minimal 2 huruf nama desa/kecamatan/kota.';
        _searchResults = const [];
      });
      return;
    }
    setState(() {
      _searching = true;
      _searchError = '';
    });
    final res = await widget.app.searchWeatherCities(q);
    if (!mounted) return;
    setState(() {
      _searching = false;
      if (res.ok) {
        _searchResults = res.results;
        if (res.results.isEmpty) {
          _searchError = "Lokasi '$q' tidak ditemukan. Coba format 'Desa, Kecamatan, Kab/Kota'.";
        }
      } else {
        _searchResults = const [];
        _searchError = res.error;
      }
    });
  }

  Future<void> _addCity(Map<String, dynamic> city) async {
    final lat = (city['lat'] as num?)?.toDouble();
    final lon = (city['lon'] as num?)?.toDouble();
    final name = (city['name'] ?? '').toString();
    final region = (city['region'] ?? '').toString();
    final adm4 = (city['adm4'] ?? '').toString();
    if (lat == null || lon == null || name.isEmpty) return;
    final (added, err) = await widget.app.addWeatherLocation(
      name: name,
      region: region,
      lat: lat,
      lon: lon,
      adm4: adm4,
    );
    if (!mounted) return;
    if (added != null) {
      setState(() {
        _selectedLocId = added['id'].toString();
        _showAddPanel = false;
        _searchCtrl.clear();
        _searchResults = const [];
        _searchError = '';
      });
    } else if (err.isNotEmpty) {
      widget.app.notify(err, tone: P5ToastTone.warn);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final savedLocs = app.weatherLocations.all();
    final forecasts = app.weatherData?.items ?? const <LocationWeather>[];

    // Map forecasts by locationId for quick lookup
    final byId = <String, LocationWeather>{for (final f in forecasts) f.locationId: f};

    // Ensure a valid selected location ID
    String activeId = _selectedLocId;
    if (activeId.isEmpty || !savedLocs.any((l) => l['id'] == activeId)) {
      activeId = savedLocs.isNotEmpty ? savedLocs.first['id'].toString() : '';
    }
    final activeLoc = savedLocs.firstWhere(
      (l) => l['id'] == activeId,
      orElse: () => savedLocs.isNotEmpty ? savedLocs.first : <String, dynamic>{},
    );
    final activeWeather = byId[activeId] ?? (forecasts.isNotEmpty ? forecasts.first : null);

    // Status pill
    final String badgeText;
    final Color badgeBg;
    final Color badgeFg;
    if (app.weatherBusy) {
      badgeText = 'SYNCING';
      badgeBg = const Color(0xFF332910);
      badgeFg = P5Colors.gold;
    } else if (app.weatherData != null && app.weatherData!.ok) {
      if (app.weatherData!.fromCache) {
        badgeText = 'CACHE ${app.weatherData!.fetchedAt}';
        badgeBg = const Color(0xFF332910);
        badgeFg = P5Colors.gold;
      } else {
        badgeText = 'LIVE ${app.weatherData!.fetchedAt}';
        badgeBg = const Color(0xFF123322);
        badgeFg = P5Colors.mint;
      }
    } else if (app.weatherError.isNotEmpty) {
      badgeText = 'OFFLINE';
      badgeBg = const Color(0xFF3A1218);
      badgeFg = P5Colors.redFg;
    } else {
      badgeText = 'HYBRID';
      badgeBg = const Color(0xFF222634);
      badgeFg = P5Colors.muted;
    }

    return Column(
      children: [
        P5Header(
          title: 'WEATHER',
          onAvatarTap: () => app.navigateTo('home'),
          actions: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: badgeBg,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: badgeFg.withValues(alpha: 0.45)),
              ),
              child: Text(badgeText, style: P5Text.display(10, color: badgeFg)),
            ),
            const SizedBox(width: 5),
            P5Button(
              label: _showAddPanel ? 'CLOSE' : '+ LOKASI',
              variant: _showAddPanel ? P5BtnVariant.soft : P5BtnVariant.gold,
              height: 28,
              fontSize: 10,
              onTap: () => setState(() => _showAddPanel = !_showAddPanel),
            ),
            const SizedBox(width: 5),
            P5Button(
              label: '',
              icon: Icons.refresh,
              variant: P5BtnVariant.soft,
              height: 28,
              fontSize: 14,
              onTap: app.weatherBusy ? null : () => app.refreshWeather(silent: false),
            ),
          ],
        ),

        // City selector pills strip
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          color: P5Colors.bgDeep,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final loc in savedLocs) ...[
                  _cityPill(
                    loc: loc,
                    weather: byId[loc['id'].toString()],
                    active: loc['id'].toString() == activeId,
                    onTap: () {
                      app.audio.playSfx('hover');
                      setState(() => _selectedLocId = loc['id'].toString());
                    },
                  ),
                  const SizedBox(width: 6),
                ],
              ],
            ),
          ),
        ),

        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 86),
            children: [
              // Collapsible Add Location panel (Search + Indonesia presets)
              if (_showAddPanel) ...[
                _buildAddLocationCard(savedLocs),
                const SizedBox(height: 10),
              ],

              // Offline/error banner (only when no cached forecast at all or explicit error)
              if (app.weatherError.isNotEmpty) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A1216),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: P5Colors.red),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.cloud_off, size: 16, color: P5Colors.redFg),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          app.weatherError,
                          style: P5Text.body(12, color: P5Colors.redFg),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              if (activeWeather != null) ...[
                _buildHeroCard(app, activeWeather, activeLoc, savedLocs.length),
                const SizedBox(height: 10),
                if (activeWeather.hourly.isNotEmpty) ...[
                  _buildHourlyCard(activeWeather),
                  const SizedBox(height: 10),
                ],
                if (activeWeather.daily.isNotEmpty) ...[
                  _buildDailyCard(activeWeather),
                  const SizedBox(height: 10),
                ],
              ] else ...[
                P5Card(
                  child: Column(
                    children: [
                      const Icon(Icons.wb_cloudy_outlined, size: 36, color: P5Colors.gold),
                      const SizedBox(height: 8),
                      Text(
                        app.weatherBusy ? 'Mengambil prakiraan cuaca...' : 'Belum ada data cuaca.',
                        style: P5Text.display(14, color: P5Colors.white),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Tekan tombol refresh untuk memuat cuaca Hybrid BMKG (Indonesia) + Open-Meteo (gratis, tanpa API key).',
                        textAlign: TextAlign.center,
                        style: P5Text.body(12, color: P5Colors.muted),
                      ),
                      const SizedBox(height: 10),
                      P5Button(
                        label: 'MUAT CUACA SEKARANG',
                        variant: P5BtnVariant.primary,
                        height: 36,
                        onTap: app.weatherBusy ? null : () => app.refreshWeather(silent: false),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
              ],

              // Multi-location morning briefing summary card
              if (forecasts.length > 1) _buildAllCitiesSummaryCard(forecasts, activeId),
            ],
          ),
        ),
      ],
    );
  }

  Widget _cityPill({
    required Map<String, dynamic> loc,
    required LocationWeather? weather,
    required bool active,
    required VoidCallback onTap,
  }) {
    final isPrimary = loc['primary'] == true;
    final icon = weather?.currentIcon ?? '📍';
    final tempStr = weather?.currentTemp != null ? ' ${weather!.currentTemp}°' : '';
    final label = '${isPrimary ? '★ ' : ''}$icon ${loc['name']}$tempStr';
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active ? P5Colors.red : P5Colors.card,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? P5Colors.white : (isPrimary ? P5Colors.goldBorder : P5Colors.border),
            width: active ? 1.5 : 1.0,
          ),
        ),
        child: Text(
          label,
          style: P5Text.display(11.5, color: active ? P5Colors.white : P5Colors.text),
        ),
      ),
    );
  }

  Widget _buildAddLocationCard(List<Map<String, dynamic>> savedLocs) {
    final savedNames = savedLocs.map((e) => (e['name'] ?? '').toString().toLowerCase()).toSet();
    return P5Card(
      borderColor: P5Colors.goldBorder,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'TAMBAH LOKASI CUACA',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: P5Text.display(12.5, color: P5Colors.gold),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${savedLocs.length}/$kMaxWeatherLocations LOKASI',
                style: P5Text.display(10.5, color: P5Colors.muted),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  style: P5Text.body(13, color: P5Colors.white),
                  decoration: const InputDecoration(
                    hintText: 'Cari desa/kecamatan/kota (mis. Gejayan, Sleman, DIY)...',
                    isDense: true,
                    prefixIcon: Icon(Icons.search, color: P5Colors.gold, size: 18),
                  ),
                  onSubmitted: (_) => _runSearch(),
                ),
              ),
              const SizedBox(width: 6),
              P5Button(
                label: _searching ? '...' : 'CARI',
                variant: P5BtnVariant.primary,
                height: 40,
                fontSize: 11.5,
                onTap: _searching ? null : _runSearch,
              ),
            ],
          ),
          if (_searchError.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(_searchError, style: P5Text.body(12, color: P5Colors.redFg)),
          ],
          if (_searchResults.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final r in _searchResults.take(6))
              Container(
                margin: const EdgeInsets.only(bottom: 5),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: P5Colors.surface,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: P5Colors.border),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            (r['name'] ?? '').toString(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: P5Text.body(13, color: P5Colors.white, bold: true),
                          ),
                          if ((r['region'] ?? '').toString().isNotEmpty)
                            Text(
                              r['region'].toString(),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: P5Text.body(11, color: P5Colors.muted),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    P5Button(
                      label: '+ TAMBAH',
                      variant: P5BtnVariant.mint,
                      height: 28,
                      fontSize: 10.5,
                      onTap: () => _addCity(r),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 8),
          Text('PRESET CEPAT INDONESIA (RESMI BMKG)', style: P5Text.display(10.5, color: P5Colors.muted)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final preset in kIndonesiaCityPresets)
                P5Button(
                  label: savedNames.contains((preset['name'] as String).toLowerCase())
                      ? '✓ ${preset['name']}'
                      : '+ ${preset['name']}',
                  variant: savedNames.contains((preset['name'] as String).toLowerCase())
                      ? P5BtnVariant.soft
                      : P5BtnVariant.gold,
                  height: 28,
                  fontSize: 10.5,
                  onTap: savedNames.contains((preset['name'] as String).toLowerCase())
                      ? null
                      : () => _addCity(preset),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sourceBadge(String source) {
    final up = (source.isEmpty ? 'Open-Meteo' : source).toUpperCase();
    final Color bg;
    final Color fg;
    final Color border;
    if (up.contains('BMKG') && up.contains('OPEN-METEO')) {
      bg = const Color(0xFF102F22);
      fg = P5Colors.mint;
      border = const Color(0xFF26704B);
    } else if (up.contains('BMKG')) {
      bg = const Color(0xFF332910);
      fg = P5Colors.gold;
      border = const Color(0xFF6E5818);
    } else {
      bg = const Color(0xFF1F2433);
      fg = P5Colors.muted;
      border = P5Colors.border;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: border),
      ),
      child: Text(up, style: P5Text.display(9.5, color: fg)),
    );
  }

  Widget _buildHeroCard(
    MorganaAppState app,
    LocationWeather w,
    Map<String, dynamic> loc,
    int totalLocs,
  ) {
    final isPrimary = w.primary || loc['primary'] == true;
    final tempDisplay = w.currentTemp != null ? '${w.currentTemp}°C' : '--°C';
    final rangeDisplay = (w.todayMin != null && w.todayMax != null) ? '${w.todayMin}–${w.todayMax}°C' : '--';
    final rainDisplay = w.todayRainProb != null
        ? '${w.todayRainProb}%'
        : (w.precipMm != null ? '${w.precipMm!.toStringAsFixed(1)} mm' : '--');
    final subArea = w.bmkgArea.isNotEmpty ? '📍 ${w.bmkgArea}' : w.region;
    final windVal = w.windKmh != null
        ? '${w.windKmh} km/j${w.windDir.isNotEmpty ? ' ${w.windDir}' : ''}'
        : '--';

    final String umbrellaMsg;
    if (w.todayRainProb != null) {
      final mmExtra = (w.precipMm != null && w.precipMm! >= 0.5)
          ? ' · ${w.precipMm!.toStringAsFixed(1)} mm'
          : '';
      umbrellaMsg = 'Peluang hujan tinggi (${w.todayRainProb}%$mmExtra) — jangan lupa bawa payung!';
    } else if (w.precipMm != null && w.precipMm! >= 0.5) {
      umbrellaMsg = 'Curah hujan terdeteksi (${w.precipMm!.toStringAsFixed(1)} mm) — jangan lupa bawa payung!';
    } else {
      umbrellaMsg = 'Potensi hujan (${w.currentDesc}) — jangan lupa bawa payung!';
    }

    return P5Card(
      topColor: w.needsUmbrella ? const Color(0xFF172238) : const Color(0xFF281218),
      borderColor: w.needsUmbrella ? const Color(0xFF4CA8FF) : P5Colors.red,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (isPrimary)
                          Container(
                            margin: const EdgeInsets.only(right: 6),
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: P5Colors.goldBg,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: P5Colors.goldBorder),
                            ),
                            child: Text('★ UTAMA', style: P5Text.display(9.5, color: P5Colors.gold)),
                          ),
                        Flexible(
                          child: Text(
                            w.name.toUpperCase(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: P5Text.heading(18, color: P5Colors.white),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _sourceBadge(w.source),
                        if (subArea.isNotEmpty)
                          Text(
                            subArea,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: P5Text.body(11.5, color: P5Colors.muted),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (!isPrimary && w.locationId.isNotEmpty)
                P5Button(
                  label: '★ UTAMA',
                  variant: P5BtnVariant.gold,
                  height: 26,
                  fontSize: 10,
                  onTap: () => app.setPrimaryWeatherLocation(w.locationId),
                ),
              if (totalLocs > 1 && w.locationId.isNotEmpty) ...[
                const SizedBox(width: 5),
                P5Button(
                  label: '',
                  icon: Icons.delete_outline,
                  variant: P5BtnVariant.danger,
                  height: 26,
                  fontSize: 14,
                  onTap: () async {
                    final ok = await app.removeWeatherLocation(w.locationId);
                    if (ok && mounted) setState(() => _selectedLocId = '');
                  },
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Text(w.currentIcon, style: const TextStyle(fontSize: 42)),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Text(tempDisplay, style: P5Text.display(30, color: P5Colors.white)),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            w.currentDesc,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: P5Text.body(14, color: P5Colors.goldFg, bold: true),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Hari ini $rangeDisplay · Peluang hujan $rainDisplay',
                      style: P5Text.body(12, color: P5Colors.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _metricChip('TERASA', w.feelsLike != null ? '${w.feelsLike}°C' : '--'),
              _metricChip('LEMBAP', w.humidity != null ? '${w.humidity}%' : '--'),
              _metricChip('ANGIN', windVal),
              _metricChip('HUJAN', rainDisplay, highlight: w.needsUmbrella),
              if (w.precipMm != null && w.precipMm! > 0)
                _metricChip('CURAH', '${w.precipMm!.toStringAsFixed(1)} mm', highlight: w.precipMm! >= 0.5),
              if (w.cloudCover != null) _metricChip('AWAN', '${w.cloudCover}%'),
            ],
          ),
          if (w.needsUmbrella) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFF153452),
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: const Color(0xFF4CA8FF)),
              ),
              child: Row(
                children: [
                  const Text('☔', style: TextStyle(fontSize: 15)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      umbrellaMsg,
                      style: P5Text.body(12, color: P5Colors.white, bold: true),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: const Color(0xFF0E0E15),
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: P5Colors.border),
            ),
            child: Text(
              'Morgana: "${morganaWeatherRemark(w)}"',
              style: P5Text.body(12, color: P5Colors.goldFg),
            ),
          ),
        ],
      ),
    );
  }

  Widget _metricChip(String label, String value, {bool highlight = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: highlight ? const Color(0xFF153452) : P5Colors.surface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: highlight ? const Color(0xFF4CA8FF) : P5Colors.border),
      ),
      child: RichText(
        text: TextSpan(
          children: [
            TextSpan(text: '$label ', style: P5Text.display(10, color: P5Colors.muted)),
            TextSpan(text: value, style: P5Text.display(11, color: P5Colors.white)),
          ],
        ),
      ),
    );
  }

  Widget _buildHourlyCard(LocationWeather w) {
    return P5Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('PRAKIRAAN PER JAM', style: P5Text.display(12.5, color: P5Colors.gold)),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final slot in w.hourly.take(8))
                  Container(
                    width: 72,
                    margin: const EdgeInsets.only(right: 7),
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 8),
                    decoration: BoxDecoration(
                      color: P5Colors.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: (slot.rainProb ?? 0) >= 50 || (slot.precipMm ?? 0) >= 0.5
                            ? const Color(0xFF4CA8FF)
                            : P5Colors.border,
                      ),
                    ),
                    child: Column(
                      children: [
                        Text(slot.timeLabel, style: P5Text.display(11, color: P5Colors.muted)),
                        const SizedBox(height: 4),
                        Text(slot.icon, style: const TextStyle(fontSize: 20)),
                        const SizedBox(height: 4),
                        Text(
                          slot.temp != null ? '${slot.temp}°' : '--',
                          style: P5Text.display(13, color: P5Colors.white),
                        ),
                        if (slot.rainProb != null)
                          Text(
                            '💧${slot.rainProb}%',
                            style: P5Text.body(10.5, color: const Color(0xFF7BC4FF)),
                          )
                        else if (slot.precipMm != null)
                          Text(
                            '🌧${slot.precipMm!.toStringAsFixed(1)}mm',
                            style: P5Text.body(10, color: const Color(0xFF7BC4FF)),
                          ),
                        if (slot.rainProb != null && slot.precipMm != null && slot.precipMm! >= 0.2)
                          Text(
                            '${slot.precipMm!.toStringAsFixed(1)}mm',
                            style: P5Text.display(9.5, color: const Color(0xFF78D6FF)),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDailyCard(LocationWeather w) {
    return P5Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('PRAKIRAAN 5 HARI', style: P5Text.display(12.5, color: P5Colors.gold)),
          const SizedBox(height: 8),
          for (var i = 0; i < w.daily.length; i++) ...[
            if (i > 0) const Divider(color: P5Colors.border, height: 10),
            Row(
              children: [
                SizedBox(
                  width: 62,
                  child: Text(
                    w.daily[i].dayLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: P5Text.display(12, color: i == 0 ? P5Colors.goldFg : P5Colors.white),
                  ),
                ),
                Text(w.daily[i].icon, style: const TextStyle(fontSize: 18)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    w.daily[i].desc,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: P5Text.body(12, color: P5Colors.muted),
                  ),
                ),
                if (w.daily[i].rainProb != null) ...[
                  const SizedBox(width: 6),
                  Text(
                    '💧${w.daily[i].rainProb}%${(w.daily[i].precipMm ?? 0) >= 0.5 ? ' · ${w.daily[i].precipMm!.toStringAsFixed(1)}mm' : ''}',
                    style: P5Text.display(
                      10.5,
                      color: (w.daily[i].rainProb ?? 0) >= 50 || (w.daily[i].precipMm ?? 0) >= 2.0
                          ? const Color(0xFF7BC4FF)
                          : P5Colors.dim,
                    ),
                  ),
                ] else if ((w.daily[i].precipMm ?? 0) >= 0.5) ...[
                  const SizedBox(width: 6),
                  Text(
                    '🌧${w.daily[i].precipMm!.toStringAsFixed(1)}mm',
                    style: P5Text.display(10.5, color: const Color(0xFF78D6FF)),
                  ),
                ],
                const SizedBox(width: 8),
                Text(
                  '${w.daily[i].tempMin ?? '--'}° / ${w.daily[i].tempMax ?? '--'}°',
                  style: P5Text.display(12, color: P5Colors.white),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAllCitiesSummaryCard(List<LocationWeather> forecasts, String activeId) {
    return P5Card(
      borderColor: P5Colors.goldBorder,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('RINGKASAN SEMUA LOKASI (BRIEFING PAGI)', style: P5Text.display(12, color: P5Colors.gold)),
          const SizedBox(height: 6),
          for (final item in forecasts)
            InkWell(
              onTap: () => setState(() => _selectedLocId = item.locationId),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
                decoration: BoxDecoration(
                  color: item.locationId == activeId ? P5Colors.red.withValues(alpha: 0.14) : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  children: [
                    Text(item.todayIcon, style: const TextStyle(fontSize: 17)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${item.primary ? '★ ' : ''}${item.name} · ${item.todayDesc}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: P5Text.body(12.5, color: P5Colors.white, bold: item.primary),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${item.todayMin ?? '--'}–${item.todayMax ?? '--'}°C',
                      style: P5Text.display(11.5, color: P5Colors.goldFg),
                    ),
                    if (item.todayRainProb != null) ...[
                      const SizedBox(width: 6),
                      Text(
                        '${item.needsUmbrella ? '☔' : '💧'}${item.todayRainProb}%',
                        style: P5Text.display(11, color: item.needsUmbrella ? const Color(0xFF7BC4FF) : P5Colors.muted),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
