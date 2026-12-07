import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// If reading the stored PRN logs fails when "Took one" is tapped, the tap must
/// say so and log nothing -- it must not fall back to the stale tile list (the
/// limit check has to see every stored dose) and must not throw unhandled.
/// (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_read_fail'));
  setUp(prnHarnessSetUp);

  testWidgets('a failing PRN log read shows a retry message and logs nothing',
      (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed(minGapMinutes: 240));
    // Seed a log 1h ago, so the page's cached list is non-empty: if a regression
    // fell back to that stale list after the read fails, the gap warning dialog
    // would open and this test would catch it.
    await prnRun(tester, () => prnDb.insertPrnLog(
        prnId, DateTime.now().subtract(const Duration(hours: 1))));
    await pumpTodayUntil(tester, find.text('Took one'));

    // Break the read after the page has loaded (dropping the table makes the
    // tap's fresh read throw, like a sqflite error would).
    await tester.runAsync(() async {
      final db = await prnDb.database;
      await db.execute('DROP TABLE prn_logs');
    });

    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining("Couldn't log the dose"));

    // The failure is reported, and the flow stops before the limit check/dialog:
    // it must not continue with the stale list.
    expect(find.text('Log anyway'), findsNothing,
        reason: 'a failed read must not continue to the limit check at all');
  });
}
