import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// "Took one" must check the medication's CURRENT state, not the page's
/// snapshot: if the med was converted to scheduled (or deleted) after Today
/// loaded, tapping must not insert a PRN log -- it reports and refreshes the
/// stale tile instead. (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_ineligible'));
  setUp(prnHarnessSetUp);

  testWidgets('a med converted away from PRN after load cannot be logged', (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed());
    await pumpTodayUntil(tester, find.text('Took one'));

    // Convert it to a scheduled med while Today still shows the PRN tile.
    await prnRun(tester, () async {
      final med = (await prnDb.medications()).singleWhere((m) => m.id == prnId);
      await prnDb.upsertMedication(med.copyWith(
        asNeeded: false,
        timesOfDay: [540],
        daysOfWeek: Medication.everyDay,
      ));
    });

    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining("Couldn't log the dose"));

    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(prnId)), isEmpty,
        reason: 'no log may be inserted for a medication that is no longer PRN');
  });
}
