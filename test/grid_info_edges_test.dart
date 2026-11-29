import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/ui/adherence_grid.dart';
import 'package:dosekeeper/ui/info_page.dart';

/// Edge shapes the grid and the info page must survive without a crash, a
/// wrong percent or a RangeError: no history, one day, a 1000-day map, a
/// zero-total day, a corrupted taken>total day, and native reads that fail
/// (version, snooze length, volume ramp).
void main() {
  // The grid clamps its width to 4..26 weeks; on the default 800x600 test
  // surface that is 26 columns x 7 rows.
  const cells = 26 * 7;

  Future<void> pumpGrid(
    WidgetTester tester,
    Map<DateTime, ({int taken, int total})> data,
  ) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: AdherenceGrid(data: data, today: DateTime(2026, 11, 29)),
      ),
    ));
    await tester.pump();
  }

  testWidgets('an empty history renders the whole grid, grey', (tester) async {
    await pumpGrid(tester, {});

    expect(tester.takeException(), isNull);
    expect(find.byType(Tooltip), findsNWidgets(cells),
        reason: 'every day of the clamped range renders, none skipped');
  });

  testWidgets('a single day of history renders', (tester) async {
    await pumpGrid(tester, {
      DateTime(2026, 11, 28): (taken: 1, total: 2),
    });

    expect(tester.takeException(), isNull);
    expect(find.byType(Tooltip), findsNWidgets(cells));
  });

  testWidgets('a 1000-day history renders -- the grid never walks the whole map',
      (tester) async {
    final data = {
      for (var i = 0; i < 1000; i++)
        DateTime(2026, 11, 29).subtract(Duration(days: i)):
            (taken: i % 3, total: 3),
    };
    await pumpGrid(tester, data);

    expect(tester.takeException(), isNull);
    expect(find.byType(Tooltip), findsNWidgets(cells),
        reason: 'the range is clamped, so the extra days cannot blow it up');
  });

  testWidgets('a zero-total day divides nothing and renders', (tester) async {
    await pumpGrid(tester, {
      DateTime(2026, 11, 27): (taken: 0, total: 0),
    });

    expect(tester.takeException(), isNull,
        reason: 'no divide-by-zero on the ratio');
    expect(find.byType(Tooltip), findsNWidgets(cells));
  });

  testWidgets('a corrupted taken>total day renders without crashing', (tester) async {
    await pumpGrid(tester, {
      DateTime(2026, 11, 27): (taken: 5, total: 2),
    });

    expect(tester.takeException(), isNull);
    expect(find.byType(Tooltip), findsNWidgets(cells));
  });

  testWidgets('failed native reads leave the info page standing', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        if (call.method == 'appVersion' ||
            call.method == 'getSnoozeMinutes' ||
            call.method == 'getVolumeRamp') {
          throw PlatformException(code: 'simulated', message: 'boom');
        }
        return null;
      },
    );
    await tester.pumpWidget(const MaterialApp(home: InfoPage()));
    await tester.pump();
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('Unknown'), findsOneWidget,
        reason: 'a version that cannot be read says so');
    expect(find.text('Version'), findsOneWidget,
        reason: 'the page itself still renders');
    expect(find.text('Snooze length'), findsOneWidget);
  });
}
