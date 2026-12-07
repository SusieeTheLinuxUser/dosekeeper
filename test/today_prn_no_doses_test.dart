import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// A PRN medication never appears as a scheduled dose on Today, even if a
/// hand-edited row still lists a time: sync() materialises nothing for it.
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_no_doses'));
  setUp(prnHarnessSetUp);

  testWidgets('a PRN medication never appears as a scheduled dose tile', (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed());
    await tester.runAsync(() async {
      // Even a hand-edited PRN row that still lists a time must not materialise.
      final med = (await prnDb.medications()).singleWhere((m) => m.id == prnId);
      await prnDb.upsertMedication(med.copyWith(timesOfDay: [540]));
    });

    await pumpTodayUntil(tester, find.text('As needed'));
    // sync() ran during the page load: no dose rows may exist for the PRN med.
    final doses = await prnRun(tester, () => prnDb.allDoses());
    expect(doses.where((d) => d.medicationId == prnId), isEmpty);
    // And the Today dose list shows only the As needed section, no dose tile.
    expect(find.text('Taken'), findsNothing);
  });
}
