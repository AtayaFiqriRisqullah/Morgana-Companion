import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'audio_service.dart';
import 'command_engine.dart';
import 'emotions.dart';
import 'gemini_ai.dart';
import 'native_bridge.dart';
import 'rupiah.dart';
import 'sheets_sync.dart';
import 'storage.dart';
import 'weather_service.dart';

enum P5ToastTone { ok, gold, warn, err, info }

class P5ToastMessage {
  final int id;
  final String text;
  final P5ToastTone tone;
  final int durationMs;

  const P5ToastMessage({
    required this.id,
    required this.text,
    required this.tone,
    this.durationMs = 2400,
  });
}

class ManualTimerItem {
  final String id;
  final String label;
  final int totalSeconds;
  int remainingSeconds;

  ManualTimerItem({
    required this.id,
    required this.label,
    required this.totalSeconds,
    required this.remainingSeconds,
  });
}

/// Central ChangeNotifier orchestrating all 8 stores, live Finance Sheets sync,
/// multi-location Weather forecasts, Morgana state, Focus/Manual timers, and toasts.
class MorganaAppState extends ChangeNotifier {
  late final FinanceStore finance;
  late final TaskStore tasks;
  late final NoteStore notes;
  late final LocalEventStore events;
  late final SocialStatsStore stats;
  late final HabitStore habits;
  late final WeatherLocationStore weatherLocations;
  late final SettingsStore settings;
  late final File _weatherCacheFile;

  final MorganaAudioService audio;
  final GoogleSheetsFinanceClient sheetsClient;
  final MorganaAiClient aiClient;
  final WeatherService weatherService;

  bool ready = false;
  String activeTab = 'home';

  // Morgana live stage state
  String morganaEmotion = 'neutral';
  String morganaSpeech = '';
  bool morganaTalking = false;
  int _quipIdx = 0;
  bool _initialMorningGreeting = false;

  // Global floating Persona 5 toast
  P5ToastMessage? currentToast;
  int _toastSeq = 0;

  // Finance Google Sheets live sync state
  int financeYear = DateTime.now().year;
  int financeMonth = DateTime.now().month;
  bool sheetBusy = false;
  String sheetError = '';
  bool sheetMissingTab = false;
  final Map<String, FinanceSheetMonthData> _sheetCache = {};
  FinanceSheetMonthData? sheetData;

  // Multi-location Weather state (Open-Meteo, no API key)
  bool weatherBusy = false;
  String weatherError = '';
  WeatherFetchResult? weatherData;
  DateTime? _lastWeatherFetch;

  // Focus & Manual Timers
  bool focusRunning = false;
  String focusPhase = 'focus'; // 'focus' | 'rest'
  int focusLeftSec = 25 * 60;
  int focusTotalSec = 25 * 60;
  int focusCompleted = 0;
  final List<ManualTimerItem> manualTimers = [];

  // Floating Bubble Overlay status
  bool overlayPermission = false;
  bool overlayRunning = false;

  // Alerts deferred silently while user is asleep (Sleep Mode)
  final List<String> _deferredAlerts = [];

  // 2-Way Companion JSON Sync state (Tasks, Notes, Stats, Events, Habits, Weather Locations)
  bool companionSyncBusy = false;
  String companionSyncError = '';
  String companionLastSyncedAt = '';
  DateTime? _lastCompanionSyncTime;
  bool _companionDirty = false;

  Timer? _clockTimer;
  Timer? _sheetPollTimer;
  Timer? _companionDebounceTimer;
  Timer? _companionPollTimer;
  Timer? _weatherPollTimer;
  Timer? _talkTimer;
  bool _disposed = false;

  bool get sleepMode => ready && settings['sleep_mode'] == true;
  bool get isDataSyncActive => ready && settings.dataSheetsActive;

  MorganaAppState({
    MorganaAudioService? audioService,
    GoogleSheetsFinanceClient? sheets,
    MorganaAiClient? ai,
    WeatherService? weather,
  })  : audio = audioService ?? MorganaAudioService(),
        sheetsClient = sheets ?? GoogleSheetsFinanceClient(),
        aiClient = ai ?? MorganaAiClient(),
        weatherService = weather ?? WeatherService();

  Future<void> init({Directory? storageDirOverride, bool enablePlatformHooks = true}) async {
    final dir = storageDirOverride ?? await getApplicationDocumentsDirectory();
    finance = FinanceStore(File('${dir.path}/finance.json'));
    tasks = TaskStore(File('${dir.path}/tasks.json'));
    notes = NoteStore(File('${dir.path}/notes.json'));
    events = LocalEventStore(File('${dir.path}/local_events.json'));
    stats = SocialStatsStore(File('${dir.path}/social_stats.json'));
    habits = HabitStore(File('${dir.path}/habits.json'));
    weatherLocations = WeatherLocationStore(File('${dir.path}/weather_locations.json'));
    settings = SettingsStore(File('${dir.path}/settings.json'));
    _weatherCacheFile = File('${dir.path}/weather_cache.json');

    await Future.wait([
      finance.load(),
      tasks.load(),
      notes.load(),
      events.load(),
      stats.load(),
      habits.load(),
      weatherLocations.load(),
      settings.load(),
    ]);

    weatherData = await WeatherService.loadCache(_weatherCacheFile);

    // Auto-schedule 2-way Google Sheets sync whenever any companion store is mutated locally
    tasks.onMutated = scheduleCompanionSync;
    notes.onMutated = scheduleCompanionSync;
    events.onMutated = scheduleCompanionSync;
    stats.onMutated = scheduleCompanionSync;
    habits.onMutated = scheduleCompanionSync;
    weatherLocations.onMutated = scheduleCompanionSync;

    audio.applySettings(
      soundEnabled: settings['sound_enabled'] == true,
      voiceVol: (settings['voice_volume'] as num?)?.toInt() ?? 80,
      sfxVol: (settings['sfx_volume'] as num?)?.toInt() ?? 75,
    );
    focusLeftSec = ((settings['focus_min'] as num?)?.toInt() ?? 25) * 60;
    focusTotalSec = focusLeftSec;

    final nowHour = DateTime.now().hour;
    if (settings['sleep_mode'] == true) {
      morganaSpeech = "Sleep Mode is on—I'll assume you're asleep and keep everything quiet. Tap AWAKE when you're back!";
      morganaEmotion = 'neutral';
    } else {
      final baseGreet = greetingForHour(nowHour, (settings['ai_call_user'] ?? 'Joker').toString());
      _initialMorningGreeting = nowHour >= 4 && nowHour < 12;
      if (_initialMorningGreeting && weatherData != null && weatherData!.items.isNotEmpty) {
        morganaSpeech = '$baseGreet ${formatBriefingWeatherLine(weatherData!.items.first)}';
      } else {
        morganaSpeech = baseGreet;
      }
      morganaEmotion = resolveReaction(
        baseGreet,
        fallback: 'wink',
        context: 'startup',
        hour: nowHour,
      ).emotion;
    }
    ready = true;
    notifyListeners();

    if (enablePlatformHooks) {
      NativeBridge.listenOpenTab((tab) => navigateTo(tab));
      final launchTab = await NativeBridge.getPendingLaunchTab();
      if (launchTab != null && launchTab.isNotEmpty) {
        activeTab = launchTab;
      }
      await refreshOverlayStatus();
      if (settings['floating_bubble_enabled'] == true && overlayPermission && !overlayRunning) {
        await NativeBridge.startOverlay();
        await refreshOverlayStatus();
      }
      if (settings.financeSheetsActive) {
        unawaited(refreshFinanceSheet(silent: true));
      }
      if (settings.dataSheetsActive) {
        unawaited(syncCompanionData(silent: true));
      }
      unawaited(refreshWeather(silent: true));
      _startSheetAutoRefresh();
    }
    notifyListeners();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void notify(String text, {P5ToastTone tone = P5ToastTone.ok, int ms = 2400}) {
    final msg = text.trim();
    if (msg.isEmpty) return;
    currentToast = P5ToastMessage(id: ++_toastSeq, text: msg, tone: tone, durationMs: ms);
    _safeNotify();
  }

  void dismissToast(int id) {
    if (currentToast?.id == id) {
      currentToast = null;
      _safeNotify();
    }
  }

  void navigateTo(String tab) {
    activeTab = tab;
    if (tab == 'finance' && settings.financeSheetsActive) {
      unawaited(refreshFinanceSheet(silent: sheetData != null));
    } else if (tab == 'weather') {
      final last = _lastWeatherFetch;
      if (last == null || DateTime.now().difference(last).inMinutes >= 10) {
        unawaited(refreshWeather(silent: weatherData != null));
      }
    }
    if (const {'tasks', 'notes', 'events', 'stats', 'weather'}.contains(tab) && settings.dataSheetsActive) {
      final last = _lastCompanionSyncTime;
      if (last == null || DateTime.now().difference(last).inSeconds >= 15) {
        unawaited(syncCompanionData(silent: true));
      }
    }
    _safeNotify();
  }

  void morganaSay(
    String line, {
    String? emotion,
    String? voice,
    String context = '',
    bool playVoice = true,
  }) {
    _initialMorningGreeting = false;
    morganaSpeech = line;
    final resolved = resolveReaction(
      line,
      emotion: emotion,
      voice: voice,
      context: context,
      hour: DateTime.now().hour,
    );
    morganaEmotion = resolved.emotion;
    morganaTalking = true;
    _talkTimer?.cancel();
    _talkTimer = Timer(const Duration(milliseconds: 1650), () {
      morganaTalking = false;
      if (sleepMode) {
        morganaEmotion = 'neutral';
      }
      _safeNotify();
    });
    final allowSleepVoice = context == 'sleep_on' || context == 'wake_up';
    if (playVoice && settings['manual_dnd'] != true && (!sleepMode || allowSleepVoice)) {
      audio.playVoice(resolved.voice);
    }
    _safeNotify();
  }

  Future<void> setSleepMode(bool enable, {bool announce = true}) async {
    final want = enable;
    if (sleepMode == want) return;
    await settings.updateAll({'sleep_mode': want});
    if (want) {
      if (announce) {
        morganaSay(
          "Sleep Mode is on—I'll assume you're already asleep and keep alerts quiet. Good night!",
          emotion: 'wink',
          voice: 'sleep_on',
          context: 'sleep_on',
        );
      } else {
        morganaTalking = false;
        morganaEmotion = 'neutral';
        morganaSpeech = "Sleep Mode is on—I'll assume you're asleep and keep everything quiet. Tap AWAKE when you're back!";
      }
      notify('Sleep Mode ON (Quiet while you sleep)', tone: P5ToastTone.gold);
    } else {
      final hour = DateTime.now().hour;
      final greet = (hour >= 4 && hour < 12) ? 'Good morning!' : 'Welcome back!';
      final vkey = (hour >= 4 && hour < 12) ? 'ohayou' : 'choushi';
      if (_deferredAlerts.isNotEmpty) {
        final queued = List<String>.from(_deferredAlerts);
        _deferredAlerts.clear();
        morganaSay(
          '$greet While you were asleep: ${queued.take(3).join(' · ')}',
          emotion: 'wink',
          voice: vkey,
          context: 'wake_up',
        );
      } else if (announce) {
        morganaSay(
          "$greet Sleep Mode is off—I'm wide awake and ready whenever you are!",
          emotion: 'wink',
          voice: vkey,
          context: 'wake_up',
        );
      } else {
        morganaEmotion = 'wink';
      }
      notify("Sleep Mode OFF — I'm awake!", tone: P5ToastTone.ok);
    }
    _safeNotify();
  }

  void tapMorgana() {
    if (sleepMode) {
      morganaSay(
        "Shh... Sleep Mode is on (assuming you're asleep). Tap AWAKE or type 'bangun' whenever you're up!",
        emotion: 'wink',
        playVoice: false,
      );
      return;
    }
    final line = kMorganaTapQuips[_quipIdx % kMorganaTapQuips.length];
    _quipIdx++;
    morganaSay(line);
  }

  // -- Finance Active Data & Google Sheets Live Sync -------------------------
  String _ymKey(int y, int m) => '$y-${m.toString().padLeft(2, '0')}';

  bool get isSheetMode => settings.financeSheetsActive;

  ({Map<String, int> balances, Map<String, dynamic> summary, List<Map<String, dynamic>> transactions})
      activeFinanceData() {
    if (isSheetMode) {
      final d = sheetData;
      if (d != null && d.ok && d.year == financeYear && d.month == financeMonth) {
        return (balances: d.balances, summary: d.summary, transactions: d.transactions);
      }
      return (
        balances: const {'Tunai': 0, 'BNI': 0, 'Mandiri': 0, 'Total': 0},
        summary: const {
          'income': 0,
          'expense': 0,
          'net': 0,
          'today_expense': 0,
          'count': 0,
          'by_category': {'Jajan': 0, 'Alat': 0, 'Mingguan&Bulanan': 0, 'Hiburan': 0},
        },
        transactions: const [],
      );
    }
    return (
      balances: finance.walletBalances(),
      summary: finance.monthSummary(financeYear, financeMonth),
      transactions: finance.monthTransactions(financeYear, financeMonth),
    );
  }

  void setFinancePeriod(int year, int month) {
    financeYear = year;
    financeMonth = month;
    if (isSheetMode) {
      sheetData = _sheetCache[_ymKey(year, month)];
      sheetError = '';
      sheetMissingTab = false;
      unawaited(refreshFinanceSheet(silent: sheetData != null));
    }
    _safeNotify();
  }

  void shiftFinanceMonth(int delta) {
    var m = financeMonth + delta;
    var y = financeYear;
    if (m < 1) {
      m = 12;
      y--;
    } else if (m > 12) {
      m = 1;
      y++;
    }
    setFinancePeriod(y, m);
  }

  void _startSheetAutoRefresh() {
    _sheetPollTimer?.cancel();
    _sheetPollTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (activeTab == 'finance' && isSheetMode && !sheetBusy) {
        unawaited(refreshFinanceSheet(silent: true));
      }
    });
    _companionPollTimer?.cancel();
    _companionPollTimer = Timer.periodic(const Duration(seconds: 90), (_) {
      if (!sleepMode && isDataSyncActive && !companionSyncBusy) {
        unawaited(syncCompanionData(silent: true));
      }
    });
    _weatherPollTimer?.cancel();
    _weatherPollTimer = Timer.periodic(const Duration(minutes: 30), (_) {
      if (!sleepMode && !weatherBusy) {
        unawaited(refreshWeather(silent: true));
      }
    });
  }

  void scheduleCompanionSync() {
    if (!ready || !settings.dataSheetsActive) return;
    _companionDirty = true;
    _companionDebounceTimer?.cancel();
    _companionDebounceTimer = Timer(const Duration(milliseconds: 1800), () {
      if (!_disposed && isDataSyncActive) {
        unawaited(syncCompanionData(silent: true));
      }
    });
  }

  Future<CompanionSheetSyncResult> syncCompanionData({
    bool silent = false,
    bool forceDeadlines = false,
    String? sheetIdOverride,
    String? keyJsonOverride,
    String? deadlineTabOverride,
  }) async {
    final sheetId = (sheetIdOverride ?? settings['sheets_sync_id'] ?? '').toString().trim();
    final keyJson = (keyJsonOverride ?? settings['sheets_key_json'] ?? '').toString().trim();
    final deadlineTab = (deadlineTabOverride ?? settings.sheetsSyncTab).trim();
    if (sheetId.isEmpty || keyJson.isEmpty) {
      const errRes = CompanionSheetSyncResult(
        ok: false,
        error: 'Configure Sheet ID & kunci-google.json in Settings first.',
      );
      if (!silent) notify(errRes.error, tone: P5ToastTone.warn, ms: 2800);
      return errRes;
    }
    if (companionSyncBusy) {
      _companionDirty = true;
      if (!silent) notify('Sync already in progress...', tone: P5ToastTone.info, ms: 1400);
      return const CompanionSheetSyncResult(ok: false, error: 'Sync already in progress.');
    }

    _companionDirty = false;
    companionSyncBusy = true;
    companionSyncError = '';
    if (!silent) {
      notify('Syncing Tasks, Notes, Stats, Events & Weather...', tone: P5ToastTone.info, ms: 1600);
    }
    _safeNotify();

    final localStores = <String, ({List<Map<String, dynamic>> items, Map<String, String> tombstones})>{
      'tasks': (items: tasks.all(), tombstones: tasks.tombstones()),
      'notes': (items: notes.all(), tombstones: notes.tombstones()),
      'social_stats': (items: stats.all(), tombstones: stats.tombstones()),
      'local_events': (items: events.all(), tombstones: events.tombstones()),
      'habits': (items: habits.all(), tombstones: habits.tombstones()),
      'weather_locations': (items: weatherLocations.all(), tombstones: weatherLocations.tombstones()),
    };

    final res = await sheetsClient.syncCompanionData(
      rawSheetId: sheetId,
      keyJson: keyJson,
      deadlineTab: deadlineTab.isEmpty ? 'Morgana' : deadlineTab,
      localStores: localStores,
      pushDeadlines: true,
      forceDeadlines: forceDeadlines,
    );

    companionSyncBusy = false;
    if (res.ok) {
      _lastCompanionSyncTime = DateTime.now();
      companionLastSyncedAt = res.syncedAt;
      companionSyncError = '';
      Future<void> applyMerged(
        String key,
        List<Map<String, dynamic>> Function() getItems,
        Map<String, String> Function() getTombs,
        Future<void> Function(List<Map<String, dynamic>>, Map<String, String>) replaceFn,
      ) async {
        if (!res.localChanged.contains(key) || res.merged[key] == null) return;
        final m = res.merged[key]!;
        if (_companionDirty) {
          final safe = mergeStorePayload(
            storeKey: key,
            localItems: getItems(),
            localTombstones: getTombs(),
            remoteItems: m.items,
            remoteTombstones: m.tombstones,
          );
          await replaceFn(safe.items, safe.tombstones);
        } else {
          await replaceFn(m.items, m.tombstones);
        }
      }

      await applyMerged('tasks', tasks.all, tasks.tombstones, tasks.replaceSynced);
      await applyMerged('notes', notes.all, notes.tombstones, notes.replaceSynced);
      await applyMerged('social_stats', stats.all, stats.tombstones, stats.replaceSynced);
      await applyMerged('local_events', events.all, events.tombstones, events.replaceSynced);
      await applyMerged('habits', habits.all, habits.tombstones, habits.replaceSynced);
      await applyMerged('weather_locations', weatherLocations.all, weatherLocations.tombstones, weatherLocations.replaceSynced);
      if (res.localChanged.contains('weather_locations') && !_disposed) {
        unawaited(refreshWeather(silent: true));
      }
      if (!silent) {
        final c = res.counts;
        notify(
          "Synced! T:${c['tasks'] ?? 0} · N:${c['notes'] ?? 0} · S:${c['social_stats'] ?? 0} · E:${c['local_events'] ?? 0}",
          tone: P5ToastTone.ok,
          ms: 2800,
        );
      }
    } else {
      companionSyncError = res.error;
      if (!silent) {
        notify(res.error, tone: P5ToastTone.err, ms: 3200);
      }
    }
    _safeNotify();

    if (_companionDirty && isDataSyncActive && !_disposed) {
      scheduleCompanionSync();
    }
    return res;
  }

  Future<void> refreshFinanceSheet({bool silent = false}) async {
    if (!isSheetMode || sheetBusy) return;
    final y = financeYear;
    final m = financeMonth;
    sheetBusy = true;
    sheetError = '';
    sheetMissingTab = false;
    if (!silent) {
      notify("Syncing '${monthTabName(m)}' from Google Sheets...", tone: P5ToastTone.info, ms: 1600);
    }
    _safeNotify();

    final res = await sheetsClient.fetchMonth(
      rawSheetId: (settings['sheets_sync_id'] ?? '').toString(),
      keyJson: (settings['sheets_key_json'] ?? '').toString(),
      year: y,
      month: m,
    );
    sheetBusy = false;
    if (res.ok) {
      _sheetCache[_ymKey(y, m)] = res;
      if (financeYear == y && financeMonth == m) {
        sheetData = res;
        sheetError = '';
        sheetMissingTab = false;
      }
      if (!silent) {
        notify("Synced '${res.tab}' · ${res.transactions.length} entries", tone: P5ToastTone.ok);
      }
    } else {
      sheetError = res.error;
      if (financeYear == y && financeMonth == m) {
        sheetMissingTab = res.missingTab;
      }
      if (!silent) {
        notify(res.error, tone: P5ToastTone.err, ms: 3200);
      }
    }
    _safeNotify();
  }

  Future<FinanceSheetWriteResult> createFinanceSheetTab({
    required int year,
    required int month,
    String tabName = '',
    String kind = 'monthly',
    bool carryOver = true,
  }) async {
    if (!settings.sheetsCredentialsReady) {
      const err = FinanceSheetWriteResult(
        ok: false,
        tab: '',
        error: 'Configure Sheet ID & kunci-google.json in Settings first.',
      );
      notify(err.error, tone: P5ToastTone.warn, ms: 2800);
      return err;
    }
    if (sheetBusy) {
      notify('Google Sheets sedang sibuk, tunggu sebentar...', tone: P5ToastTone.info, ms: 1400);
      return const FinanceSheetWriteResult(ok: false, tab: '', error: 'Google Sheets busy.');
    }
    final targetLabel = tabName.trim().isNotEmpty ? tabName.trim() : monthTabName(month);
    sheetBusy = true;
    sheetError = '';
    notify("Membuat tab '$targetLabel' di Google Sheets...", tone: P5ToastTone.info, ms: 1800);
    _safeNotify();

    final res = await sheetsClient.createFinanceMonthTab(
      rawSheetId: (settings['sheets_sync_id'] ?? '').toString(),
      keyJson: (settings['sheets_key_json'] ?? '').toString(),
      year: year,
      month: month,
      tabName: tabName,
      kind: kind,
      carryOver: carryOver,
    );
    sheetBusy = false;
    if (res.ok) {
      audio.playSfx('select');
      sheetMissingTab = false;
      notify(res.message, tone: P5ToastTone.ok, ms: 3000);
      morganaSay("Tab '${res.tab}' sudah dibuat di Google Sheets!", emotion: 'excited', voice: 'dekita');
      if (kind == 'monthly') {
        _sheetCache.remove(_ymKey(year, month));
        financeYear = year;
        financeMonth = month;
        if (isSheetMode) {
          await refreshFinanceSheet(silent: true);
        }
      }
    } else {
      sheetError = res.error;
      notify(res.error, tone: P5ToastTone.err, ms: 3400);
    }
    _safeNotify();
    return res;
  }

  // -- Multi-Location Weather (Open-Meteo, no API key) -----------------------
  bool _weatherDirty = false;

  Future<void> refreshWeather({bool silent = false}) async {
    if (_disposed) return;
    if (weatherBusy) {
      _weatherDirty = true;
      return;
    }
    final locs = weatherLocations.all();
    if (locs.isEmpty) return;

    _weatherDirty = false;
    weatherBusy = true;
    weatherError = '';
    if (!silent) {
      notify('Memuat prakiraan cuaca ${locs.length} lokasi...', tone: P5ToastTone.info, ms: 1500);
    }
    _safeNotify();

    final res = await weatherService.fetchForecasts(locs);
    weatherBusy = false;
    if (res.ok) {
      if (res.resolvedAdm4s.isNotEmpty) {
        for (final entry in res.resolvedAdm4s.entries) {
          await weatherLocations.setAdm4(entry.key, entry.value, emit: false);
        }
      }
      weatherData = res;
      weatherError = '';
      _lastWeatherFetch = DateTime.now();
      unawaited(WeatherService.saveCache(_weatherCacheFile, res.items, res.fetchedAt));
      if (_initialMorningGreeting && !sleepMode && res.items.isNotEmpty) {
        final baseGreet = greetingForHour(DateTime.now().hour, (settings['ai_call_user'] ?? 'Joker').toString());
        morganaSpeech = '$baseGreet ${formatBriefingWeatherLine(res.items.first)}';
      }
      if (!silent) {
        notify('Cuaca diperbarui (${res.items.length} lokasi · ${res.fetchedAt})', tone: P5ToastTone.ok);
      }
    } else {
      weatherError = res.error;
      if (weatherData == null) {
        final cached = await WeatherService.loadCache(_weatherCacheFile);
        if (cached != null) weatherData = cached;
      }
      if (!silent) {
        notify(res.error, tone: P5ToastTone.warn, ms: 3000);
      }
    }
    _safeNotify();

    if (_weatherDirty && !_disposed) {
      _weatherDirty = false;
      unawaited(refreshWeather(silent: true));
    }
  }

  Future<WeatherSearchResult> searchWeatherCities(String query) => weatherService.searchLocations(query);

  Future<(Map<String, dynamic>?, String)> addWeatherLocation({
    required String name,
    String region = '',
    required double lat,
    required double lon,
    String adm4 = '',
    bool makePrimary = false,
  }) async {
    final (added, err) = await weatherLocations.addLocation(
      name: name,
      region: region,
      lat: lat,
      lon: lon,
      adm4: adm4,
      makePrimary: makePrimary,
    );
    if (added == null) return (null, err);
    audio.playSfx('select');
    notify("Lokasi '${added['name']}' ditambahkan!", tone: P5ToastTone.ok);
    _safeNotify();
    unawaited(refreshWeather(silent: true));
    return (added, '');
  }

  Future<bool> setPrimaryWeatherLocation(String id) async {
    final ok = await weatherLocations.setPrimary(id);
    if (!ok) return false;
    audio.playSfx('select');
    notify("Lokasi utama: ${weatherLocations.primary['name']}", tone: P5ToastTone.gold);
    _safeNotify();
    unawaited(refreshWeather(silent: true));
    return true;
  }

  Future<bool> removeWeatherLocation(String id) async {
    final (removed, err) = await weatherLocations.removeLocation(id);
    if (removed == null) {
      if (err.isNotEmpty) notify(err, tone: P5ToastTone.warn);
      return false;
    }
    audio.playSfx('close');
    notify("Lokasi '${removed['name']}' dihapus", tone: P5ToastTone.info);
    _safeNotify();
    unawaited(refreshWeather(silent: true));
    return true;
  }

  Future<bool> enableFinanceSheetQuick() async {
    if (!settings.sheetsCredentialsReady) {
      navigateTo('settings');
      notify('Configure Sheet ID & kunci-google.json in Settings', tone: P5ToastTone.info);
      return false;
    }
    await settings.updateAll({'finance_sheets_enabled': true});
    notify('Switching to live Google Sheets sync...', tone: P5ToastTone.info, ms: 1600);
    await refreshFinanceSheet(silent: false);
    return true;
  }

  Future<FinanceSheetWriteResult> submitSheetTransaction({
    required String type,
    required int amount,
    required String title,
    required String category,
    required String wallet,
    required String toWallet,
    required String dateStr,
    Map<String, dynamic>? editingOldTx,
  }) async {
    sheetBusy = true;
    _safeNotify();
    final sheetId = (settings['sheets_sync_id'] ?? '').toString();
    final keyJson = (settings['sheets_key_json'] ?? '').toString();

    if (editingOldTx != null && editingOldTx['sheet_cells'] is List) {
      final oldCells = (editingOldTx['sheet_cells'] as List).cast<Map<String, dynamic>>();
      final clr = await sheetsClient.clearCells(rawSheetId: sheetId, keyJson: keyJson, cells: oldCells);
      if (!clr.ok) {
        sheetBusy = false;
        _safeNotify();
        notify(clr.error, tone: P5ToastTone.err, ms: 3200);
        return clr;
      }
    }

    final res = await sheetsClient.writeTransaction(
      rawSheetId: sheetId,
      keyJson: keyJson,
      type: type,
      amount: amount,
      title: title,
      category: category,
      wallet: wallet,
      toWallet: toWallet,
      dateStr: dateStr,
    );
    sheetBusy = false;
    if (res.ok) {
      audio.playSfx('select');
      notify(res.message, tone: editingOldTx != null ? P5ToastTone.gold : P5ToastTone.ok);
      await refreshFinanceSheet(silent: true);
    } else {
      notify(res.error, tone: P5ToastTone.err, ms: 3200);
      _safeNotify();
    }
    return res;
  }

  Future<bool> deleteSheetTransaction(Map<String, dynamic> tx) async {
    if (tx['sheet_kind'] == 'qris_pool') {
      notify('QRIS monthly pool rows update automatically.', tone: P5ToastTone.info);
      return false;
    }
    final cells = (tx['sheet_cells'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
    if (cells.isEmpty) return false;
    sheetBusy = true;
    _safeNotify();
    final res = await sheetsClient.clearCells(
      rawSheetId: (settings['sheets_sync_id'] ?? '').toString(),
      keyJson: (settings['sheets_key_json'] ?? '').toString(),
      cells: cells,
    );
    sheetBusy = false;
    if (res.ok) {
      audio.playSfx('close');
      notify("Deleted '${tx['title']}' in Google Sheets", tone: P5ToastTone.info);
      await refreshFinanceSheet(silent: true);
      return true;
    }
    notify(res.error, tone: P5ToastTone.err, ms: 3200);
    _safeNotify();
    return false;
  }

  // -- Tasks + Auto Social Stat Reward ---------------------------------------
  Future<void> toggleTaskDone(String id, bool done) async {
    final task = tasks.get(id);
    if (task == null) return;
    await tasks.setDone(id, done);
    if (done) {
      audio.playSfx('select');
      var msg = "Completed '${task['title']}'!";
      if (settings['auto_stat_rewards'] == true && task['rewarded'] != true) {
        await tasks.markRewarded(id);
        final sk = TaskStore.statOf(task);
        final (_, oldLv, newLv) = await stats.add(
          sk,
          task['title'] as String,
          points: task['priority'] == 'high' ? 3 : 2,
          source: 'task',
          refId: 'task:$id',
        );
        final sShort = kSocialStats[sk]?.short ?? 'PRO';
        msg = "Completed! +${task['priority'] == 'high' ? 3 : 2} $sShort";
        if (newLv > oldLv) {
          audio.playSfx('rank_up');
          morganaSay('Rank up! ${kSocialStats[sk]!.label} reached Lv $newLv!', emotion: 'excited', context: 'rank_up');
        } else {
          morganaSay("Checked off '${task['title']}'!", emotion: 'excited', context: 'task_done');
        }
      }
      notify(msg, tone: P5ToastTone.ok);
    } else {
      audio.playSfx('cancel');
      notify('Marked task as pending', tone: P5ToastTone.info, ms: 1600);
    }
    _safeNotify();
  }

  // -- Focus & Manual Timers Engine ------------------------------------------
  void _ensureClockRunning() {
    if (_clockTimer != null) return;
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) => _onClockTick());
  }

  void _stopClockIfIdle() {
    if (!focusRunning && manualTimers.isEmpty) {
      _clockTimer?.cancel();
      _clockTimer = null;
    }
  }

  void _onClockTick() {
    var changed = false;
    if (focusRunning) {
      focusLeftSec--;
      changed = true;
      if (focusLeftSec <= 0) {
        if (focusPhase == 'focus') {
          focusCompleted++;
          final fStat = (settings['focus_stat'] ?? 'knowledge').toString();
          if (fStat != 'none' && kSocialStats.containsKey(fStat)) {
            unawaited(stats.add(fStat, 'Focus session (${focusTotalSec ~/ 60}m)', points: 2, source: 'focus'));
          }
          focusPhase = 'rest';
          focusTotalSec = ((settings['rest_min'] as num?)?.toInt() ?? 5) * 60;
          focusLeftSec = focusTotalSec;
          if (sleepMode) {
            _deferredAlerts.add('Focus session complete!');
          } else {
            morganaSay("Focus complete! Take a ${focusTotalSec ~/ 60}-minute breather!", emotion: 'excited', voice: 'gokurou');
            notify('Focus session complete! Time for a break.', tone: P5ToastTone.ok, ms: 3200);
            unawaited(NativeBridge.showNotification(
              title: 'Focus Complete!',
              body: 'Great work! Take a ${focusTotalSec ~/ 60}-minute break and stretch.',
              tab: 'timer',
            ));
          }
        } else {
          focusRunning = false;
          focusPhase = 'focus';
          focusTotalSec = ((settings['focus_min'] as num?)?.toInt() ?? 25) * 60;
          focusLeftSec = focusTotalSec;
          if (sleepMode) {
            _deferredAlerts.add('Break finished!');
          } else {
            morganaSay("Break's over! Ready for another Focus sprint?", emotion: 'excited', voice: 'oh_excited');
            notify('Break finished — ready for next Focus!', tone: P5ToastTone.gold, ms: 3000);
            unawaited(NativeBridge.showNotification(
              title: 'Break Over!',
              body: "Morgana says: Ready for another Focus sprint?",
              tab: 'timer',
            ));
          }
        }
      }
    }

    if (manualTimers.isNotEmpty) {
      final finished = <ManualTimerItem>[];
      for (final tm in manualTimers) {
        tm.remainingSeconds--;
        if (tm.remainingSeconds <= 0) finished.add(tm);
      }
      changed = true;
      for (final tm in finished) {
        manualTimers.remove(tm);
        if (sleepMode) {
          _deferredAlerts.add("Timer '${tm.label}' finished!");
        } else {
          morganaSay("Time's up for '${tm.label}'!", emotion: 'shout', context: 'timer_up');
          notify("Time's up: ${tm.label}!", tone: P5ToastTone.gold, ms: 3500);
          unawaited(NativeBridge.showNotification(
            title: "Time's Up!",
            body: "Timer finished: ${tm.label}",
            tab: 'timer',
          ));
        }
      }
    }

    _stopClockIfIdle();
    if (changed) _safeNotify();
  }

  void startFocus(int focusMin, int restMin) {
    final fm = focusMin.clamp(1, 180);
    final rm = restMin.clamp(1, 60);
    settings.updateAll({'focus_min': fm, 'rest_min': rm});
    focusRunning = true;
    focusPhase = 'focus';
    focusTotalSec = fm * 60;
    focusLeftSec = focusTotalSec;
    _ensureClockRunning();
    audio.playSfx('select');
    morganaSay("Locked in for ${fm}m! I'll watch the clock!", emotion: 'smug', context: 'focus_start');
    notify('Focus started: ${fm}m focus / ${rm}m break!', tone: P5ToastTone.ok);
    _safeNotify();
  }

  void stopFocus() {
    focusRunning = false;
    focusPhase = 'focus';
    focusTotalSec = ((settings['focus_min'] as num?)?.toInt() ?? 25) * 60;
    focusLeftSec = focusTotalSec;
    _stopClockIfIdle();
    audio.playSfx('cancel');
    notify('Focus session stopped', tone: P5ToastTone.info);
    _safeNotify();
  }

  void addManualTimer(int totalSeconds, String label) {
    if (totalSeconds <= 0) return;
    final clean = label.trim().isEmpty ? 'Manual Timer' : label.trim();
    manualTimers.add(ManualTimerItem(
      id: '${DateTime.now().microsecondsSinceEpoch}',
      label: clean,
      totalSeconds: totalSeconds,
      remainingSeconds: totalSeconds,
    ));
    _ensureClockRunning();
    audio.playSfx('select');
    notify("Started timer: $clean (${formatHms(totalSeconds)})", tone: P5ToastTone.ok);
    _safeNotify();
  }

  void cancelManualTimer(String id) {
    manualTimers.removeWhere((t) => t.id == id);
    _stopClockIfIdle();
    audio.playSfx('cancel');
    notify('Timer cancelled', tone: P5ToastTone.info, ms: 1500);
    _safeNotify();
  }

  static String formatHms(int seconds) {
    final s = seconds < 0 ? 0 : seconds;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    if (h > 0) {
      return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  // -- Quick Command & AI Dispatcher -----------------------------------------
  Future<({String reply, String badge, String actionLabel, String actionTab, bool accentRed})> runQuickCommand(
      String input) async {
    final cmd = parseQuickCommand(input);
    switch (cmd.kind) {
      case CommandKind.addTask:
        final t = await tasks.add(cmd.text);
        notify("Added task: ${cmd.text}", tone: P5ToastTone.ok);
        morganaSay("Got it! Added '${cmd.text}' to your Tasks!", emotion: 'smug', voice: 'kettei');
        _safeNotify();
        return (
          reply: "Added '${t?['title'] ?? cmd.text}' to Tasks! I'll keep an eye on it.",
          badge: 'TASK ADDED',
          actionLabel: 'OPEN TASKS',
          actionTab: 'tasks',
          accentRed: false,
        );
      case CommandKind.addNote:
        await notes.add(cmd.text.length > 44 ? cmd.text.substring(0, 44) : cmd.text, cmd.text);
        notify("Saved note: ${cmd.text}", tone: P5ToastTone.ok);
        morganaSay("Jotted that down in Notes!", emotion: 'wink', context: 'note_save');
        _safeNotify();
        return (
          reply: "Saved quick note '${cmd.text}' in your Notebook!",
          badge: 'NOTE SAVED',
          actionLabel: 'OPEN NOTES',
          actionTab: 'notes',
          accentRed: false,
        );
      case CommandKind.addEvent:
        final st = DateTime.now().add(const Duration(hours: 1));
        await events.add(cmd.text, DateTime(st.year, st.month, st.day, st.hour, 0));
        notify("Added event: ${cmd.text}", tone: P5ToastTone.ok);
        morganaSay("Scheduled '${cmd.text}' on your 7-day timeline!", emotion: 'wink', voice: 'kettei');
        _safeNotify();
        return (
          reply: "Scheduled '${cmd.text}' starting at ${st.hour.toString().padLeft(2, '0')}:00!",
          badge: 'EVENT ADDED',
          actionLabel: 'OPEN EVENTS',
          actionTab: 'events',
          accentRed: false,
        );
      case CommandKind.startFocus:
        startFocus(cmd.minutes, (settings['rest_min'] as num?)?.toInt() ?? 5);
        return (
          reply: "Focus sprint started for ${cmd.minutes} minutes! Stay locked in!",
          badge: 'FOCUS ${cmd.minutes}M',
          actionLabel: 'OPEN TIMER',
          actionTab: 'timer',
          accentRed: true,
        );
      case CommandKind.startBreak:
        addManualTimer(cmd.minutes * 60, '${cmd.minutes}m Break');
        morganaSay("${cmd.minutes}-minute break started! Stretch and hydrate!", emotion: 'wink', voice: 'gokurou');
        return (
          reply: "${cmd.minutes}-minute break started! Stretch your shoulders and grab some water.",
          badge: 'BREAK ${cmd.minutes}M',
          actionLabel: 'OPEN TIMER',
          actionTab: 'timer',
          accentRed: false,
        );
      case CommandKind.checkBalance:
        final d = activeFinanceData();
        final b = d.balances;
        final src = isSheetMode ? 'Google Sheets' : 'Local';
        final line =
            "[$src] Total: ${formatRupiah(b['Total'] ?? 0)} — Tunai ${formatRupiah(b['Tunai'] ?? 0)} · BNI ${formatRupiah(b['BNI'] ?? 0)} · Mandiri ${formatRupiah(b['Mandiri'] ?? 0)}";
        morganaSay(line, emotion: 'smug');
        return (
          reply: line,
          badge: isSheetMode ? 'SHEETS SALDO' : 'LOCAL SALDO',
          actionLabel: 'OPEN FINANCE',
          actionTab: 'finance',
          accentRed: false,
        );
      case CommandKind.toggleDnd:
        final nxt = cmd.boolFlag ?? (settings['manual_dnd'] != true);
        await settings.updateAll({'manual_dnd': nxt});
        notify(nxt ? 'Do Not Disturb enabled' : 'Do Not Disturb disabled', tone: P5ToastTone.gold);
        _safeNotify();
        return (
          reply: nxt
              ? "Got it—I'll keep quiet while Do Not Disturb is active."
              : "Do Not Disturb is off! I'm back on duty!",
          badge: nxt ? 'DND ON' : 'DND OFF',
          actionLabel: '',
          actionTab: '',
          accentRed: nxt,
        );
      case CommandKind.toggleSleep:
        final nxt = cmd.boolFlag ?? !sleepMode;
        await setSleepMode(nxt, announce: true);
        return (
          reply: nxt
              ? "Sleep Mode is on—I'll assume you're asleep and keep everything quiet. Good night!"
              : "Welcome back! Sleep Mode is off—I'm wide awake!",
          badge: nxt ? 'SLEEP ON' : 'AWAKE',
          actionLabel: '',
          actionTab: '',
          accentRed: false,
        );
      case CommandKind.checkStatus:
        final pend = tasks.pending().length;
        final todPts = stats.todayPoints();
        final hSum = habits.todaySummary();
        final bal = activeFinanceData().balances['Total'] ?? 0;
        final line =
            "Status recap: $pend pending tasks · ${hSum.done}/${hSum.total} habits done · +$todPts stat pts today · Balance ${formatRupiah(bal)}.";
        morganaSay(line, emotion: 'wink');
        return (
          reply: line,
          badge: 'DAILY RECAP',
          actionLabel: 'OPEN STATS',
          actionTab: 'stats',
          accentRed: false,
        );
      case CommandKind.openTab:
        if (cmd.amount != null && cmd.tab == 'finance') {
          await finance.addTransaction(
            type: 'expense',
            amount: cmd.amount!,
            title: cmd.text.isEmpty ? 'Quick Expense' : cmd.text,
          );
          notify('Recorded -${formatRupiah(cmd.amount!)}', tone: P5ToastTone.ok);
          _safeNotify();
          return (
            reply: "Recorded expense ${formatRupiah(cmd.amount!)} (${cmd.text.isEmpty ? 'Jajan' : cmd.text})!",
            badge: 'RECORDED',
            actionLabel: 'OPEN FINANCE',
            actionTab: 'finance',
            accentRed: false,
          );
        }
        navigateTo(cmd.tab);
        return (
          reply: "Opening ${cmd.tab.toUpperCase()}!",
          badge: 'NAVIGATE',
          actionLabel: '',
          actionTab: '',
          accentRed: false,
        );
      case CommandKind.chat:
        if (settings['ai_enabled'] == true) {
          final ctx =
              'Pending tasks: ${tasks.pending().length}, Balance: ${formatRupiah(activeFinanceData().balances['Total'] ?? 0)}, Today stat pts: ${stats.todayPoints()}';
          final res = await aiClient.ask(
            provider: (settings['ai_provider'] ?? 'gemini').toString(),
            apiKey: (settings['ai_api_key'] ?? '').toString(),
            model: (settings['ai_model'] ?? 'gemini-3.5-flash-lite').toString(),
            endpoint: (settings['ai_endpoint'] ?? '').toString(),
            callUser: (settings['ai_call_user'] ?? 'Joker').toString(),
            userText: cmd.text,
            contextNote: ctx,
          );
          morganaSay(res.text, emotion: res.emotion, voice: res.voice);
          var jumpTab = '';
          var jumpLbl = '';
          if (res.action.startsWith('open_')) {
            jumpTab = res.action.replaceFirst('open_', '');
            jumpLbl = 'OPEN ${jumpTab.toUpperCase()}';
          }
          return (
            reply: res.text,
            badge: res.badge,
            actionLabel: jumpLbl,
            actionTab: jumpTab,
            accentRed: !res.ok,
          );
        }
        final low = cmd.text.toLowerCase();
        final isCat = low.contains('cat') || low.contains('kucing');
        final reply = isCat
            ? "Hey! For the last time, I am NOT a cat! I'm Morgana—and I'm here to keep you sharp!"
            : "Try commands like 'task finish report', 'note great idea #work', 'saldo', 'sleep', 'bangun', or enable Gemini AI in Settings!";
        morganaSay(
          reply,
          emotion: isCat ? 'angry' : 'wink',
          voice: isCat ? 'chigau' : null,
          context: isCat ? 'cat_tease' : '',
        );
        return (
          reply: reply,
          badge: 'MORGANA',
          actionLabel: 'SETTINGS',
          actionTab: 'settings',
          accentRed: false,
        );
    }
  }

  // -- Floating Bubble Overlay -----------------------------------------------
  Future<void> refreshOverlayStatus() async {
    overlayPermission = await NativeBridge.canDrawOverlays();
    overlayRunning = await NativeBridge.isOverlayRunning();
    _safeNotify();
  }

  Future<void> setFloatingBubbleEnabled(bool enable) async {
    if (enable) {
      final ok = await NativeBridge.canDrawOverlays();
      if (!ok) {
        notify('Grant "Display over other apps" permission for Morgana', tone: P5ToastTone.gold, ms: 3200);
        await NativeBridge.requestOverlayPermission();
        return;
      }
      final started = await NativeBridge.startOverlay();
      await settings.updateAll({'floating_bubble_enabled': started});
      await refreshOverlayStatus();
      notify(started ? 'Floating Morgana bubble is live!' : 'Could not start floating bubble',
          tone: started ? P5ToastTone.ok : P5ToastTone.warn);
    } else {
      await NativeBridge.stopOverlay();
      await settings.updateAll({'floating_bubble_enabled': false});
      await refreshOverlayStatus();
      notify('Floating Morgana bubble hidden', tone: P5ToastTone.info);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _clockTimer?.cancel();
    _sheetPollTimer?.cancel();
    _companionDebounceTimer?.cancel();
    _companionPollTimer?.cancel();
    _weatherPollTimer?.cancel();
    _talkTimer?.cancel();
    unawaited(audio.dispose());
    super.dispose();
  }
}
