import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// A fast second tap on "Took one" while a log for that medication is still in
/// flight must not store a second dose: the limit check would otherwise run
/// against the stale log list. (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_double_tap'));
  setUp(prnHarnessSetUp);

  testWidgets('a fast second tap while a log is in flight does not log twice',
      (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed(minGapMinutes: 240));
    await pumpTodayUntil(tester, find.text('Took one'));

    // Two taps with no pump in between: the first log is still in flight when
    // the second tap runs, so the second must be ignored rather than run its
    // limit check against the stale (empty) log list.
    await tester.tap(find.text('Took one'));
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining('Logged Pain relief at'));

    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(prnId)), hasLength(1),
        reason: 'a second tap during an in-flight log must not store a second dose');
  });
}
