import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../main.dart';
import '../models/pamguard_summary.dart';
import '../models/whalepi_status.dart';
import '../services/app_settings.dart';
import '../services/bluetooth_le_service.dart';
import '../services/mock_bluetooth_service.dart';

enum _PamState { running, idle, stalled, unknown }

class SummaryScreen extends StatefulWidget {
  final BluetoothDevice? device;
  final BluetoothLeService? bluetoothService;
  final MockBluetoothService? mockService;
  final bool isTestMode;
  final Stream<PamGuardSummary> summaryStream;
  final PamGuardSummary? initialSummary;
  final Stream<WhalePiStatus>? statusStream;

  /// True while the parent is still handling a previous exchange (e.g. the
  /// status request it sends after each summary). Auto-refresh skips a tick
  /// rather than send a summary request into the middle of it.
  final bool Function()? isBusy;

  const SummaryScreen({
    super.key,
    this.device,
    this.bluetoothService,
    this.mockService,
    this.isTestMode = false,
    required this.summaryStream,
    this.initialSummary,
    this.statusStream,
    this.isBusy,
  });

  @override
  State<SummaryScreen> createState() => _SummaryScreenState();
}

class _SummaryScreenState extends State<SummaryScreen>
    with WidgetsBindingObserver {
  PamGuardSummary? _summary;
  StreamSubscription<PamGuardSummary>? _summarySubscription;
  WhalePiStatus? _pamStatus;
  StreamSubscription<WhalePiStatus>? _statusSubscription;
  String? _pendingAction; // 'start' | 'stop' | null
  Timer? _commandTimer;
  bool _isSending = false;
  DateTime? _lastUpdate;
  // Auto-refresh starts on, so a fresh connection shows live data straight
  // away without the user having to find the AUTO button.
  bool _autoRefresh = true;
  Timer? _pollTimer;
  Duration? _pollTimerInterval;
  bool _wasConnected = false;

  // Set when an auto-refresh summary request goes out, cleared when the
  // summary arrives, so slow responses don't pile up requests behind them.
  DateTime? _awaitingSummaryUntil;
  static const _summaryResponseTimeout = Duration(seconds: 4);

  // The most recent summary whose GPS reported OK. PAMGuard's GPS updates
  // more slowly than we poll, so summaries in between often carry no fix.
  GpsSummary? _lastGoodGps;
  DateTime? _lastGoodGpsAt;
  Timer? _gpsHoldTimer;

  /// Pane the user has tapped to reorder, or null.
  String? _selectedSection;

  final AppSettings _settings = AppSettings.instance;

  bool get _isConnected => widget.isTestMode
      ? (widget.mockService?.isConnected ?? false)
      : (widget.bluetoothService?.isConnected ?? false);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings.addListener(_onSettingsChanged);
    _summary = widget.initialSummary;
    if (_summary != null) {
      _lastUpdate = DateTime.now();
      _noteGps(_summary!);
    }
    _summarySubscription = widget.summaryStream.listen((summary) {
      if (!mounted) return;
      _awaitingSummaryUntil = null;
      setState(() {
        _summary = summary;
        _lastUpdate = DateTime.now();
        _noteGps(summary);
      });
    });

    _wasConnected = _isConnected;
    if (_autoRefresh) {
      _startPolling();
      if (_wasConnected) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _pollNow();
        });
      }
    }

    if (widget.statusStream != null) {
      _statusSubscription = widget.statusStream!.listen((status) {
        if (!mounted) return;
        final prevState = _pamStateFromStatus(_pamStatus);
        setState(() => _pamStatus = status);
        final newState = _pamStateFromStatus(status);
        // Clear pending action as soon as the status transitions
        if (_pendingAction != null && prevState != newState) {
          _commandTimer?.cancel();
          setState(() => _pendingAction = null);
        }
      });
    }
  }

  _PamState _pamStateFromStatus(WhalePiStatus? status) {
    if (status == null) return _PamState.unknown;
    switch (status.pamguardStatus.toUpperCase()) {
      case 'RUNNING':
        return _PamState.running;
      case 'STOPPED':
      case 'IDLE':
        return _PamState.idle;
      case 'STALLED':
      case 'ERROR':
        return _PamState.stalled;
      default:
        return _PamState.unknown;
    }
  }

  @override
  void didUpdateWidget(covariant SummaryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // If parent rebuilds with a newer initialSummary, pick it up
    if (widget.initialSummary != null && widget.initialSummary != _summary) {
      setState(() {
        _summary = widget.initialSummary;
        _lastUpdate = DateTime.now();
        _noteGps(_summary!);
      });
    }

    // The parent rebuilds when the link comes up: ask for a summary at once
    // rather than wait for the next poll tick.
    final connected = _isConnected;
    if (connected && !_wasConnected && _autoRefresh) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pollNow();
      });
    }
    _wasConnected = connected;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _settings.removeListener(_onSettingsChanged);
    _pollTimer?.cancel();
    _gpsHoldTimer?.cancel();
    _summarySubscription?.cancel();
    _statusSubscription?.cancel();
    _commandTimer?.cancel();
    super.dispose();
  }

  void _onSettingsChanged() {
    if (!mounted) return;
    if (_pollTimer != null && _pollTimerInterval != _settings.pollInterval) {
      _startPolling();
    }
    // GPS timeout or pane order may have changed.
    setState(() {});
    _scheduleGpsHoldExpiry();
  }

  void _noteGps(PamGuardSummary summary) {
    if (summary.gps.status.toLowerCase() == 'ok') {
      _lastGoodGps = summary.gps;
      _lastGoodGpsAt = clock.now();
    }
    _scheduleGpsHoldExpiry();
  }

  /// Rebuilds when the held fix expires, so the warning appears on time even
  /// if no further summaries arrive.
  void _scheduleGpsHoldExpiry() {
    _gpsHoldTimer?.cancel();
    final at = _lastGoodGpsAt;
    if (at == null) return;
    final remaining = at.add(_settings.gpsTimeout).difference(clock.now());
    if (remaining.isNegative) return;
    _gpsHoldTimer = Timer(remaining + const Duration(milliseconds: 50), () {
      if (mounted) setState(() {});
    });
  }

  /// The GPS to show, and how old it is if it was held over from an earlier
  /// summary because the current one has no fix.
  ({GpsSummary gps, Duration? heldFor}) _displayGps() {
    final current = _summary!.gps;
    if (current.status.toLowerCase() == 'ok') {
      return (gps: current, heldFor: null);
    }
    final at = _lastGoodGpsAt;
    if (_lastGoodGps != null && at != null) {
      final age = clock.now().difference(at);
      if (age <= _settings.gpsTimeout) {
        return (gps: _lastGoodGps!, heldFor: age);
      }
    }
    return (gps: current, heldFor: null);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _stopPolling();
    } else if (state == AppLifecycleState.resumed && _autoRefresh) {
      _startPolling();
    }
  }

  void _toggleAutoRefresh() {
    setState(() {
      _autoRefresh = !_autoRefresh;
    });
    if (_autoRefresh) {
      _pollNow(); // immediate first request
      _startPolling();
    } else {
      _stopPolling();
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    final interval = _settings.pollInterval;
    _pollTimerInterval = interval;
    _pollTimer = Timer.periodic(interval, (_) => _pollNow());
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollTimerInterval = null;
  }

  /// Sends an auto-refresh summary request unless one is already in flight.
  void _pollNow() {
    if (!_isConnected || _isSending) return;
    if (widget.isBusy?.call() ?? false) return;
    final waitUntil = _awaitingSummaryUntil;
    if (waitUntil != null && DateTime.now().isBefore(waitUntil)) return;
    _awaitingSummaryUntil = DateTime.now().add(_summaryResponseTimeout);
    _sendCommand('summary');
  }

  Future<void> _sendCommand(String command) async {
    if (_isSending || !_isConnected) return;

    setState(() => _isSending = true);

    if (command == 'start' || command == 'stop') {
      _commandTimer?.cancel();
      setState(() => _pendingAction = command);
      _commandTimer = Timer(const Duration(seconds: 10), () {
        if (mounted) setState(() => _pendingAction = null);
      });
    }

    if (widget.isTestMode) {
      await widget.mockService?.sendString(command);
    } else {
      await widget.bluetoothService?.sendString(command);
    }
    if (mounted) setState(() => _isSending = false);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: TerminalColors.background,
      child: Column(
        children: [
          // Status header
          _buildHeader(),

          // Main content
          Expanded(
            child: _summary == null
                ? _buildWaitingView()
                : _buildSummaryContent(),
          ),

          // Command buttons
          _buildCommandBar(),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    final deviceName = widget.isTestMode
        ? 'WhalePi Simulator'
        : (widget.device?.platformName.isNotEmpty == true
              ? widget.device!.platformName
              : 'WhalePi');
    final isConnected = _isConnected;
    final timeStr = _lastUpdate != null
        ? '${_lastUpdate!.hour.toString().padLeft(2, '0')}:${_lastUpdate!.minute.toString().padLeft(2, '0')}:${_lastUpdate!.second.toString().padLeft(2, '0')}'
        : '--:--:--';

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: TerminalColors.surface,
        border: Border(
          bottom: BorderSide(
            color: TerminalColors.primary.withValues(alpha: 0.5),
          ),
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.radio_button_checked,
            color: isConnected ? TerminalColors.accent : TerminalColors.grey,
            size: 14,
          ),
          const SizedBox(width: 8),
          Text(
            deviceName,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontWeight: FontWeight.bold,
              color: TerminalColors.text,
            ),
          ),
          if (widget.isTestMode) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              decoration: BoxDecoration(
                color: TerminalColors.yellow,
                borderRadius: BorderRadius.circular(3),
              ),
              child: const Text(
                'TEST',
                style: TextStyle(
                  fontSize: 8,
                  color: TerminalColors.background,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
          const Spacer(),
          Text(
            isConnected ? 'CONNECTED' : 'DISCONNECTED',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: isConnected ? TerminalColors.accent : TerminalColors.red,
            ),
          ),
          const SizedBox(width: 16),
          Text(
            'Last: $timeStr',
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: TerminalColors.grey,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWaitingView() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.sensors, size: 64, color: TerminalColors.primary),
          const SizedBox(height: 16),
          const Text(
            '> Waiting for data...',
            style: TextStyle(
              fontFamily: 'monospace',
              color: TerminalColors.textDim,
            ),
          ),
          const SizedBox(height: 24),
          _CommandButton(
            label: 'REQUEST SUMMARY',
            onPressed: () => _sendCommand('summary'),
            isLoading: _isSending,
          ),
        ],
      ),
    );
  }

  /// Width at which the module summary panes split into two columns.
  ///
  /// Phones and portrait 11" iPads (834pt) stay on one column; landscape iPads
  /// and portrait 12.9" iPads (1024pt) get two. Keyed off width rather than
  /// orientation so iPad Split View slices behave sensibly too.
  static const double _twoColumnBreakpoint = 900;

  /// The module panes in the user's chosen order, without spacing between
  /// them.
  ///
  /// Each pane carries a rough count of the content rows it renders, which the
  /// two-column layout uses to keep the columns a similar length.
  List<({int rows, Widget card})> _summarySections() {
    final recorder = _summary!.recorder;
    final gps = _displayGps();
    final panes = <String, ({int rows, String title, Widget child})>{
      'acquisition': (
        rows: _summary!.audioChannels.isEmpty
            ? 1
            : _summary!.audioChannels.length * 2,
        title: 'Sound Acquisition',
        child: Column(
          children: [
            for (final ch in _summary!.audioChannels) ...[
              _AudioChannelRow(channel: ch),
              if (ch != _summary!.audioChannels.last) const SizedBox(height: 8),
            ],
            if (_summary!.audioChannels.isEmpty)
              const Text(
                'No audio data',
                style: TextStyle(
                  fontFamily: 'monospace',
                  color: TerminalColors.grey,
                ),
              ),
          ],
        ),
      ),
      'recorder': (
        rows: recorder.fileName.isNotEmpty ? 4 : 3,
        title: 'Sound Recorder',
        child: _RecorderSection(recorder: recorder),
      ),
      'gps': (
        rows: gps.heldFor != null ? 4 : 3,
        title: 'GPS',
        child: _GpsSection(gps: gps.gps, heldFor: gps.heldFor),
      ),
      if (_summary!.nmeaSentence.isNotEmpty)
        'nmea': (
          rows: 1,
          title: 'NMEA',
          child: Text(
            _summary!.nmeaSentence,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 11,
              color: TerminalColors.text,
            ),
          ),
        ),
      if (_summary!.analogSensors.isNotEmpty)
        'analog': (
          rows: _summary!.analogSensors.length,
          title: 'Analog Sensors',
          child: Column(
            children: _summary!.analogSensors.map((sensor) {
              return _AnalogSensorRow(sensor: sensor);
            }).toList(),
          ),
        ),
      'temperature': (
        rows: 1,
        title: 'Pi Temperature',
        child: _TemperatureBar(temperature: _summary!.piTemperature),
      ),
      if (_summary!.database != null)
        'database': (
          rows: 3,
          title: 'PAMGuard Database',
          child: _DatabaseSection(database: _summary!.database!),
        ),
    };

    final visible = [
      for (final id in _settings.sectionOrder)
        if (panes.containsKey(id)) id,
    ];
    return [
      for (var i = 0; i < visible.length; i++)
        (
          rows: panes[visible[i]]!.rows,
          card: _SectionCard(
            key: ValueKey('section-${visible[i]}'),
            title: panes[visible[i]]!.title,
            selected: _selectedSection == visible[i],
            onTap: () => setState(() {
              _selectedSection = _selectedSection == visible[i]
                  ? null
                  : visible[i];
            }),
            onMoveUp: i > 0
                ? () => _settings.moveSection(visible[i], -1, visible)
                : null,
            onMoveDown: i < visible.length - 1
                ? () => _settings.moveSection(visible[i], 1, visible)
                : null,
            onDone: () => setState(() => _selectedSection = null),
            child: panes[visible[i]]!.child,
          ),
        ),
    ];
  }

  /// Interleaves fixed-height spacers between [children].
  List<Widget> _withGaps(List<Widget> children) {
    return [
      for (var i = 0; i < children.length; i++) ...[
        if (i > 0) const SizedBox(height: 12),
        children[i],
      ],
    ];
  }

  Widget _buildSummaryContent() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final sections = _summarySections();
        // PAMGuard Time (only shown when available) spans the full width.
        final banner = _summary!.pamGuardTime != null
            ? _PamGuardTimeRow(pamGuardTime: _summary!.pamGuardTime!)
            : null;

        if (constraints.maxWidth < _twoColumnBreakpoint) {
          return ListView(
            padding: const EdgeInsets.all(12),
            children: _withGaps([
              ?banner,
              for (final section in sections) section.card,
            ]),
          );
        }

        // Each pane goes to whichever column is currently shorter, so the two
        // stay a similar length whatever sections this summary contains.
        final left = <Widget>[];
        final right = <Widget>[];
        var leftRows = 0;
        var rightRows = 0;
        for (final section in sections) {
          if (leftRows <= rightRows) {
            left.add(section.card);
            leftRows += section.rows;
          } else {
            right.add(section.card);
            rightRows += section.rows;
          }
        }

        return SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (banner != null) ...[banner, const SizedBox(height: 12)],
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: _withGaps(left),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: _withGaps(right),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCommandBar() {
    final isConnected = _isConnected;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: TerminalColors.surface,
        border: Border(
          top: BorderSide(color: TerminalColors.primary.withValues(alpha: 0.5)),
        ),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  onTap: isConnected ? _toggleAutoRefresh : null,
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: _autoRefresh
                            ? TerminalColors.primary
                            : TerminalColors.grey,
                      ),
                      color: _autoRefresh
                          ? TerminalColors.primary.withValues(alpha: 0.15)
                          : TerminalColors.background,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          _autoRefresh ? Icons.sync : Icons.sync_disabled,
                          size: 16,
                          color: _autoRefresh
                              ? TerminalColors.primary
                              : TerminalColors.grey,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _autoRefresh ? 'AUTO ON' : 'AUTO OFF',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            color: _autoRefresh
                                ? TerminalColors.primary
                                : TerminalColors.grey,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _CommandButton(
                  label: 'REFRESH',
                  onPressed: isConnected ? () => _sendCommand('summary') : null,
                  isLoading: _isSending,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Builder(
            builder: (context) {
              final pamState = _pamStateFromStatus(_pamStatus);
              final startLoading = _pendingAction == 'start';
              final stopLoading = _pendingAction == 'stop';
              // START looks dimmed when PAMGuard is running or stalled
              final startDimmed =
                  !startLoading &&
                  (pamState == _PamState.running ||
                      pamState == _PamState.stalled);
              // STOP looks dimmed when PAMGuard is idle or stalled
              final stopDimmed =
                  !stopLoading &&
                  (pamState == _PamState.idle || pamState == _PamState.stalled);
              return Row(
                children: [
                  Expanded(
                    child: _CommandButton(
                      label: 'START',
                      color: TerminalColors.accent,
                      onPressed: isConnected
                          ? () => _sendCommand('start')
                          : null,
                      isLoading: startLoading,
                      dimmed: startDimmed,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _CommandButton(
                      label: 'STOP',
                      color: TerminalColors.red,
                      onPressed: isConnected
                          ? () => _sendCommand('stop')
                          : null,
                      isLoading: stopLoading,
                      dimmed: stopDimmed,
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

// Command button widget
class _CommandButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final bool isLoading;

  /// Greyed-out look but button remains tappable.
  final bool dimmed;
  final Color? color;

  const _CommandButton({
    required this.label,
    this.onPressed,
    this.isLoading = false,
    this.dimmed = false,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final buttonColor = color ?? TerminalColors.primary;
    // A button is visually disabled if no callback or loading (not for dimmed —
    // dimmed is clickable).
    final isEnabled = onPressed != null && !isLoading;
    final effectiveColor = dimmed
        ? TerminalColors.grey
        : (isEnabled ? buttonColor : TerminalColors.grey);

    return GestureDetector(
      // dimmed buttons are still tappable
      onTap: (onPressed != null && !isLoading) ? onPressed : null,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          border: Border.all(color: effectiveColor),
          color: TerminalColors.background,
        ),
        child: Center(
          child: isLoading
              ? SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: buttonColor,
                  ),
                )
              : Text(
                  label,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.bold,
                    color: effectiveColor,
                  ),
                ),
        ),
      ),
    );
  }
}

// Section card widget. Tapping it selects it for reordering, which shows
// move up / move down controls in its title bar.
class _SectionCard extends StatelessWidget {
  final String title;
  final Widget child;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final VoidCallback? onDone;

  const _SectionCard({
    super.key,
    required this.title,
    required this.child,
    this.selected = false,
    this.onTap,
    this.onMoveUp,
    this.onMoveDown,
    this.onDone,
  });

  @override
  Widget build(BuildContext context) {
    final borderColor = selected
        ? TerminalColors.yellow
        : TerminalColors.primary.withValues(alpha: 0.4);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: borderColor, width: selected ? 2 : 1),
          color: TerminalColors.surface,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: borderColor)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.bold,
                        color: selected
                            ? TerminalColors.yellow
                            : TerminalColors.primary,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  if (selected) ...[
                    _HeaderIconButton(
                      icon: Icons.arrow_upward,
                      tooltip: 'Move up',
                      onPressed: onMoveUp,
                    ),
                    const SizedBox(width: 12),
                    _HeaderIconButton(
                      icon: Icons.arrow_downward,
                      tooltip: 'Move down',
                      onPressed: onMoveDown,
                    ),
                    const SizedBox(width: 12),
                    _HeaderIconButton(
                      icon: Icons.check,
                      tooltip: 'Done',
                      onPressed: onDone,
                    ),
                  ],
                ],
              ),
            ),
            Padding(padding: const EdgeInsets.all(12), child: child),
          ],
        ),
      ),
    );
  }
}

/// A compact icon button that fits the section title bar without making it
/// taller, so selecting a pane doesn't shift the layout.
class _HeaderIconButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  const _HeaderIconButton({
    required this.icon,
    required this.tooltip,
    this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Icon(
            icon,
            size: 16,
            color: onPressed != null
                ? TerminalColors.yellow
                : TerminalColors.grey,
          ),
        ),
      ),
    );
  }
}

// PAMGuard time row — highlights red when >10s from phone UTC
class _PamGuardTimeRow extends StatelessWidget {
  final DateTime pamGuardTime;

  const _PamGuardTimeRow({required this.pamGuardTime});

  @override
  Widget build(BuildContext context) {
    final nowUtc = DateTime.now().toUtc();
    // pamGuardTime was parsed without timezone info, treat as UTC
    final pamUtc = pamGuardTime.isUtc
        ? pamGuardTime
        : DateTime.utc(
            pamGuardTime.year,
            pamGuardTime.month,
            pamGuardTime.day,
            pamGuardTime.hour,
            pamGuardTime.minute,
            pamGuardTime.second,
            pamGuardTime.millisecond,
          );
    final diff = nowUtc.difference(pamUtc).abs();
    final isStale = diff.inSeconds > 10;

    final timeStr =
        '${pamUtc.year}-${pamUtc.month.toString().padLeft(2, '0')}-${pamUtc.day.toString().padLeft(2, '0')} '
        '${pamUtc.hour.toString().padLeft(2, '0')}:${pamUtc.minute.toString().padLeft(2, '0')}:${pamUtc.second.toString().padLeft(2, '0')} UTC';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        border: Border.all(
          color: isStale
              ? TerminalColors.red.withValues(alpha: 0.6)
              : TerminalColors.primary.withValues(alpha: 0.4),
        ),
        color: TerminalColors.surface,
      ),
      child: Row(
        children: [
          const Text(
            'PAMGuard Time: ',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: TerminalColors.grey,
            ),
          ),
          Text(
            timeStr,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: isStale ? TerminalColors.red : TerminalColors.text,
            ),
          ),
        ],
      ),
    );
  }
}

// Audio channel row
class _AudioChannelRow extends StatelessWidget {
  final ChannelData channel;

  const _AudioChannelRow({required this.channel});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _buildMeterRow(
          'Ch ${channel.index} RMS',
          channel.rmsdB,
          channel.rmsNormalized,
        ),
        const SizedBox(height: 4),
        _buildMeterRow(
          'Ch ${channel.index} Pk ',
          channel.peakdB,
          channel.peakNormalized,
          suffix: '[${channel.levelCategory}]',
        ),
      ],
    );
  }

  Widget _buildMeterRow(
    String label,
    double dB,
    double normalized, {
    String? suffix,
  }) {
    return Row(
      children: [
        SizedBox(
          width: 70,
          child: Text(
            label,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: TerminalColors.text,
            ),
          ),
        ),
        SizedBox(
          width: 60,
          child: Text(
            '${dB.toStringAsFixed(1)} dB',
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: TerminalColors.textDim,
            ),
          ),
        ),
        Expanded(child: _ProgressBar(value: normalized)),
        if (suffix != null) ...[
          const SizedBox(width: 8),
          Text(
            suffix,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 10,
              color: _getLevelColor(suffix),
            ),
          ),
        ],
      ],
    );
  }

  Color _getLevelColor(String level) {
    if (level.contains('HIGH')) return TerminalColors.red;
    if (level.contains('MED')) return TerminalColors.yellow;
    return TerminalColors.accent;
  }
}

// Progress bar widget
class _ProgressBar extends StatelessWidget {
  final double value;
  final Color? color;

  const _ProgressBar({required this.value, this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 12,
      decoration: BoxDecoration(
        border: Border.all(
          color: TerminalColors.primary.withValues(alpha: 0.5),
          width: 1,
        ),
      ),
      child: FractionallySizedBox(
        alignment: Alignment.centerLeft,
        widthFactor: value.clamp(0.0, 1.0),
        child: Container(color: color ?? TerminalColors.primary),
      ),
    );
  }
}

// Recorder section
class _RecorderSection extends StatelessWidget {
  final RecorderSummary recorder;

  const _RecorderSection({required this.recorder});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'State: ',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.grey,
              ),
            ),
            Icon(
              Icons.circle,
              size: 10,
              color: recorder.isRecording
                  ? TerminalColors.accent
                  : TerminalColors.grey,
            ),
            const SizedBox(width: 4),
            Text(
              recorder.state.toUpperCase(),
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: recorder.isRecording
                    ? TerminalColors.accent
                    : TerminalColors.grey,
              ),
            ),
            const Spacer(),
            Text(
              'Button: ${recorder.button}',
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.grey,
              ),
            ),
          ],
        ),
        if (recorder.fileName.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'File: ',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: TerminalColors.grey,
                ),
              ),
              Expanded(
                child: Text(
                  recorder.fileName,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: TerminalColors.text,
                  ),
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        Text(
          'File size: ${recorder.fileSizeMB.toStringAsFixed(1)} MB  (${recorder.fileSizeGB.toStringAsFixed(3)} GB)',
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            color: TerminalColors.text,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Text(
              'Disk free: ',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.grey,
              ),
            ),
            Expanded(
              child: _ProgressBar(
                value: 1.0 - recorder.diskUsageFraction,
                color: TerminalColors.primary,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${recorder.freeSpaceGB.toStringAsFixed(1)} GB',
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.text,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// GPS section
class _GpsSection extends StatelessWidget {
  final GpsSummary gps;

  /// Set when [gps] is the last good fix held over from an earlier summary.
  final Duration? heldFor;

  const _GpsSection({required this.gps, this.heldFor});

  @override
  Widget build(BuildContext context) {
    final timeStr = gps.timestamp != null
        ? '${gps.timestamp!.year}-${gps.timestamp!.month.toString().padLeft(2, '0')}-${gps.timestamp!.day.toString().padLeft(2, '0')} ${gps.timestamp!.hour.toString().padLeft(2, '0')}:${gps.timestamp!.minute.toString().padLeft(2, '0')}:${gps.timestamp!.second.toString().padLeft(2, '0')}'
        : '--';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'Status: ',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.grey,
              ),
            ),
            Text(
              gps.status.toUpperCase(),
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: gps.status.toLowerCase() == 'ok'
                    ? TerminalColors.accent
                    : TerminalColors.red,
              ),
            ),
            const SizedBox(width: 16),
            const Text(
              'Time: ',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.grey,
              ),
            ),
            Expanded(
              child: Text(
                timeStr,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: TerminalColors.text,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // Lat and lon drop onto separate lines when the pane is too narrow for
        // both — two-column layouts halve the width a pane has to play with.
        Wrap(
          spacing: 16,
          runSpacing: 4,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Lat: ',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: TerminalColors.grey,
                  ),
                ),
                Text(
                  gps.formattedLat,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: TerminalColors.text,
                  ),
                ),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Lon: ',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: TerminalColors.grey,
                  ),
                ),
                Text(
                  gps.formattedLon,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: TerminalColors.text,
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Text(
              'Heading: ',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.grey,
              ),
            ),
            Text(
              '${gps.headingDeg.toStringAsFixed(1)}° ${gps.headingCardinal}',
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.text,
              ),
            ),
            const SizedBox(width: 8),
            _HeadingIndicator(heading: gps.headingDeg),
          ],
        ),
        if (heldFor != null) ...[
          const SizedBox(height: 8),
          Text(
            'Last fix ${heldFor!.inSeconds}s ago',
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 11,
              color: TerminalColors.textDim,
            ),
          ),
        ],
      ],
    );
  }
}

// Heading indicator
class _HeadingIndicator extends StatelessWidget {
  final double heading;

  const _HeadingIndicator({required this.heading});

  @override
  Widget build(BuildContext context) {
    return Transform.rotate(
      angle: heading * 3.14159 / 180,
      child: const Icon(Icons.navigation, size: 20, color: TerminalColors.cyan),
    );
  }
}

// Analog sensor row
class _AnalogSensorRow extends StatelessWidget {
  final AnalogSensorData sensor;

  const _AnalogSensorRow({required this.sensor});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 80,
          child: Text(
            sensor.name,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: TerminalColors.grey,
            ),
          ),
        ),
        Text(
          'val: ${sensor.formattedValue}',
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            color: TerminalColors.text,
          ),
        ),
        const SizedBox(width: 16),
        Text(
          'V: ${sensor.voltage.toStringAsFixed(4)} V',
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            color: TerminalColors.textDim,
          ),
        ),
      ],
    );
  }
}

// Temperature bar
class _TemperatureBar extends StatelessWidget {
  final double temperature;

  const _TemperatureBar({required this.temperature});

  @override
  Widget build(BuildContext context) {
    // Normalize to 0-1 (assuming 20-80°C range)
    final normalized = ((temperature - 20) / 60).clamp(0.0, 1.0);
    final color = temperature > 70
        ? TerminalColors.red
        : temperature > 50
        ? TerminalColors.yellow
        : TerminalColors.accent;

    return Row(
      children: [
        Expanded(
          child: _ProgressBar(value: normalized, color: color),
        ),
        const SizedBox(width: 12),
        Text(
          '${temperature.toStringAsFixed(1)} °C',
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 14,
            fontWeight: FontWeight.bold,
            color: color,
          ),
        ),
      ],
    );
  }
}

// Database section
class _DatabaseSection extends StatelessWidget {
  final DatabaseSummary database;

  const _DatabaseSection({required this.database});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'DB: ',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.grey,
              ),
            ),
            Expanded(
              child: Text(
                database.dbName,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  color: TerminalColors.text,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            _DbStat(
              label: 'WRITES',
              value: database.writes.toString(),
              color: TerminalColors.accent,
            ),
            const SizedBox(width: 16),
            _DbStat(
              label: 'FAILS',
              value: database.fails.toString(),
              color: database.hasFailures
                  ? TerminalColors.red
                  : TerminalColors.accent,
            ),
            const SizedBox(width: 16),
            _DbStat(
              label: 'AUTOCOMMIT',
              value: database.autoCommit == 1 ? 'ON' : 'OFF',
              color: TerminalColors.textDim,
            ),
          ],
        ),
      ],
    );
  }
}

class _DbStat extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _DbStat({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 10,
            color: TerminalColors.grey,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 14,
            fontWeight: FontWeight.bold,
            color: color,
          ),
        ),
      ],
    );
  }
}
