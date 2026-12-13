import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// User preferences that persist between launches.
///
/// A single shared instance, loaded once in `main()`. Until [load] completes
/// (and in widget tests, which never call it) every value sits at its default
/// and changes are kept in memory only.
class AppSettings extends ChangeNotifier {
  AppSettings._();

  static final AppSettings instance = AppSettings._();

  // Summary poll interval. The floor stops the app asking the device for a
  // summary more than once a second.
  static const int minPollSeconds = 1;
  static const int maxPollSeconds = 600;
  static const int defaultPollSeconds = 5;

  // How long the last good GPS fix is held before the GPS pane warns.
  static const int minGpsTimeoutSeconds = 1;
  static const int maxGpsTimeoutSeconds = 3600;
  static const int defaultGpsTimeoutSeconds = 30;

  /// Stable ids for the summary panes, in their default order.
  static const List<String> defaultSectionOrder = [
    'acquisition',
    'recorder',
    'gps',
    'nmea',
    'analog',
    'temperature',
    'database',
  ];

  static const _pollKey = 'summary_poll_seconds';
  static const _gpsTimeoutKey = 'gps_timeout_seconds';
  static const _sectionOrderKey = 'summary_section_order';

  SharedPreferences? _prefs;

  int _pollSeconds = defaultPollSeconds;
  int _gpsTimeoutSeconds = defaultGpsTimeoutSeconds;
  List<String> _sectionOrder = List.of(defaultSectionOrder);

  int get pollSeconds => _pollSeconds;
  Duration get pollInterval => Duration(seconds: _pollSeconds);

  int get gpsTimeoutSeconds => _gpsTimeoutSeconds;
  Duration get gpsTimeout => Duration(seconds: _gpsTimeoutSeconds);

  List<String> get sectionOrder => List.unmodifiable(_sectionOrder);

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      _pollSeconds = _clampPoll(prefs.getInt(_pollKey) ?? defaultPollSeconds);
      _gpsTimeoutSeconds = _clampGps(
        prefs.getInt(_gpsTimeoutKey) ?? defaultGpsTimeoutSeconds,
      );
      _sectionOrder = normaliseOrder(prefs.getStringList(_sectionOrderKey));
      notifyListeners();
    } catch (e) {
      // Fall back to defaults; the app still works, it just won't remember.
      debugPrint('AppSettings: failed to load preferences: $e');
    }
  }

  set pollSeconds(int value) {
    final v = _clampPoll(value);
    if (v == _pollSeconds) return;
    _pollSeconds = v;
    _prefs?.setInt(_pollKey, v);
    notifyListeners();
  }

  set gpsTimeoutSeconds(int value) {
    final v = _clampGps(value);
    if (v == _gpsTimeoutSeconds) return;
    _gpsTimeoutSeconds = v;
    _prefs?.setInt(_gpsTimeoutKey, v);
    notifyListeners();
  }

  set sectionOrder(List<String> order) {
    final v = normaliseOrder(order);
    if (listEquals(v, _sectionOrder)) return;
    _sectionOrder = v;
    _prefs?.setStringList(_sectionOrderKey, v);
    notifyListeners();
  }

  /// Moves [id] one place up ([delta] = -1) or down ([delta] = 1), past the
  /// nearest neighbour that is in [visible]. Panes that the current summary
  /// doesn't show keep their slots, so a move always has a visible effect.
  void moveSection(String id, int delta, Iterable<String> visible) {
    final shown = visible.toSet();
    final order = List.of(_sectionOrder);
    final from = order.indexOf(id);
    if (from < 0) return;
    var to = from + delta;
    while (to >= 0 && to < order.length && !shown.contains(order[to])) {
      to += delta;
    }
    if (to < 0 || to >= order.length) return;
    order[from] = order[to];
    order[to] = id;
    sectionOrder = order;
  }

  void resetSectionOrder() => sectionOrder = defaultSectionOrder;

  /// Keeps known ids in the saved order, drops unknown ones, and appends any
  /// that are missing (e.g. a pane added in a later app version).
  static List<String> normaliseOrder(List<String>? saved) {
    final result = <String>[];
    for (final id in saved ?? const <String>[]) {
      if (defaultSectionOrder.contains(id) && !result.contains(id)) {
        result.add(id);
      }
    }
    for (final id in defaultSectionOrder) {
      if (!result.contains(id)) result.add(id);
    }
    return result;
  }

  static int _clampPoll(int v) => v.clamp(minPollSeconds, maxPollSeconds);
  static int _clampGps(int v) =>
      v.clamp(minGpsTimeoutSeconds, maxGpsTimeoutSeconds);

  /// Restores defaults without touching storage. For tests only.
  @visibleForTesting
  void resetForTest() {
    _prefs = null;
    _pollSeconds = defaultPollSeconds;
    _gpsTimeoutSeconds = defaultGpsTimeoutSeconds;
    _sectionOrder = List.of(defaultSectionOrder);
  }
}
