import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// A leftover pending dose row of an as-needed med (e.g. its cancel failed during
/// conversion cleanup, so the row survived sync) must never render as a
/// scheduled/missed dose tile on Today -- only the As needed section shows the
/// med. (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_no_missed_tile'));
  setUp(prnHarnessSetUp);

  testWidgets('a pending dose row of a PRN med is not shown as a missed tile',
      (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed());
    final now = DateTime.now();
    final doseId = await prnRun(tester, () => prnDb.ensureDose(
        prnId, DateTime(now.year, now.month, now.day, 9)));
    // Make the reconcile cancel fail, so the pending row survives the page's sync.
    failCancelIds.add(doseId!);

    await pumpTodayUntil(tester, find.text('As needed'));

    expect(find.text('Took one'), findsOneWidget,
        reason: 'the PRN section still offers logging');
    expect(find.text('Taken'), findsNothing,
        reason: 'no scheduled-dose Taken button for a PRN med');
    expect(find.textContaining('missed'), findsNothing,
        reason: 'a PRN dose row must never render as missed');
  });
}
