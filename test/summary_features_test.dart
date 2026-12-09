import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whalepi_flutter/models/pamguard_summary.dart';
import 'package:whalepi_flutter/screens/settings_screen.dart';
import 'package:whalepi_flutter/screens/summary_screen.dart';
import 'package:whalepi_flutter/services/app_settings.dart';

String _summaryXml({required String gpsStatus}) =>
    '''
<WhalePiSummary>
  <RawDataSummary>
    <channel index="0"><mean>0.000100</mean><peakdB>-35.4</peakdB><rmsdB>-46.7</rmsdB></channel>
  </RawDataSummary>
  <GPSSummary>
    <status>$gpsStatus</status>
    <timestamp>2026-08-26T19:31:47</timestamp>
    <latitude>34.002308</latitude>
    <longitude>-118.994487</longitude>
    <headingDeg>312.5</headingDeg>
  </GPSSummary>
  <RecorderSummary><button>OFF</button><state>Idle</state><freeSpaceMB>1.0</freeSpaceMB><fileSizeMB>0.0</fileSizeMB></RecorderSummary>
  <PiTemperature>45.0</PiTemperature>
</WhalePiSummary>''';

void main() {
  setUp(() => AppSettings.instance.resetForTest());

  group('analog value formatting', () {
    test('three significant figures below 1000', () {
      expect(AnalogSensorData.formatValue(58.1273), '58.1');
      expect(AnalogSensorData.formatValue(2.52314), '2.52');
      expect(AnalogSensorData.formatValue(0.0123456), '0.0123');
      expect(AnalogSensorData.formatValue(-4.5678), '-4.57');
      expect(AnalogSensorData.formatValue(0), '0.00');
      expect(AnalogSensorData.formatValue(999.4), '999');
    });

    test('nearest whole number from 1000 up', () {
      expect(AnalogSensorData.formatValue(1234.567), '1235');
      expect(AnalogSensorData.formatValue(999.7), '1000');
      expect(AnalogSensorData.formatValue(-20480.4), '-20480');
    });
  });

  group('AppSettings', () {
    test('poll interval never drops below one second', () {
      final s = AppSettings.instance;
      expect(s.pollSeconds, 5);
      s.pollSeconds = 0;
      expect(s.pollSeconds, 1);
    });

    test('gps timeout defaults to 30 seconds', () {
      expect(AppSettings.instance.gpsTimeoutSeconds, 30);
    });

    test('moveSection skips panes that are not visible', () {
      final s = AppSettings.instance;
      // nmea and analog hidden: moving temperature up passes over them.
      s.moveSection('temperature', -1, [
        'acquisition',
        'recorder',
        'gps',
        'temperature',
        'database',
      ]);
      expect(s.sectionOrder, [
        'acquisition',
        'recorder',
        'temperature',
        'nmea',
        'analog',
        'gps',
        'database',
      ]);
    });

    test('normaliseOrder drops unknown ids and appends missing ones', () {
      expect(AppSettings.normaliseOrder(['gps', 'bogus', 'gps', 'recorder']), [
        'gps',
        'recorder',
        'acquisition',
        'nmea',
        'analog',
        'temperature',
        'database',
      ]);
    });
  });

  Future<StreamControllerHarness> pump(WidgetTester tester) async {
    final harness = StreamControllerHarness();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SummaryScreen(
            summaryStream: harness.stream,
            initialSummary: PamGuardSummary.parse(_summaryXml(gpsStatus: 'ok')),
          ),
        ),
      ),
    );
    return harness;
  }

  testWidgets('holds the last good GPS fix until the timeout', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(600, 2000);
    addTearDown(tester.view.reset);
    AppSettings.instance.gpsTimeoutSeconds = 10;
    final harness = await pump(tester);
    expect(find.text('OK'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    harness.add(PamGuardSummary.parse(_summaryXml(gpsStatus: 'no data'))!);
    await tester.pump();
    await tester.pump();
    expect(find.text('OK'), findsOneWidget);
    expect(find.textContaining('Last fix'), findsOneWidget);

    await tester.pump(const Duration(seconds: 7));
    expect(find.text('NO DATA'), findsOneWidget);
    expect(find.textContaining('Last fix'), findsNothing);
    await harness.close();
  });

  testWidgets('tapping a pane lets it move up and remembers the order', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(600, 2000);
    addTearDown(tester.view.reset);
    final harness = await pump(tester);

    double top(String t) => tester.getTopLeft(find.text(t)).dy;
    expect(top('Sound Recorder'), lessThan(top('GPS')));

    await tester.tap(find.text('GPS'));
    await tester.pump();
    await tester.tap(find.byTooltip('Move up'));
    await tester.pump();

    expect(top('GPS'), lessThan(top('Sound Recorder')));
    expect(AppSettings.instance.sectionOrder.indexOf('gps'), 1);
    await harness.close();
  });

  testWidgets('settings screen fits a phone and clamps typed values', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(375, 812);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
    expect(find.text('5 s'), findsOneWidget);
    expect(find.text('30 s'), findsOneWidget);

    await tester.tap(find.text('5 s'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '0');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(AppSettings.instance.pollSeconds, 1);
    expect(find.text('1 s'), findsOneWidget);
  });
}

class StreamControllerHarness {
  final _c = StreamController<PamGuardSummary>.broadcast();
  Stream<PamGuardSummary> get stream => _c.stream;
  void add(PamGuardSummary s) => _c.add(s);
  Future<void> close() => _c.close();
}
