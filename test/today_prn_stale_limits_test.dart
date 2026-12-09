import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// The limit check must use the medication's CURRENT stored limits, not the
/// snapshot from when the page loaded: if the user sets max=1 on an unlimited
/// PRN med after logging one dose, the next "Took one" must still warn.
/// (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_stale_limits'));
  setUp(prnHarnessSetUp);

  testWidgets('limits edited after the page loaded are still enforced', (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed()); // no limits at load
    await prnRun(tester, () => prnDb.insertPrnLog(
        prnId, DateTime.now().subtract(const Duration(hours: 1))));
    await pumpTodayUntil(tester, find.text('Took one'));

    // The user edits the med to max 1/24h while Today still holds the old,
    // unlimited snapshot.
    await prnRun(tester, () async {
      final med =
          (await prnDb.medications()).singleWhere((m) => m.id == prnId);
      await prnDb.upsertMedication(med.copyWith(maxDosesPer24h: 1));
    });

    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(
        tester, find.textContaining('1 in the last 24h, the limit is 1.'));
    expect(find.text('Log anyway'), findsOneWidget,
        reason: 'the current stored limit must trigger the warning, and the '
            'warning stays advisory (Log anyway), never a block');
  });
}
