import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_untimed'));
  setUp(prnHarnessSetUp);

  testWidgets('only a recent missing Taken time prevents logging',
      (tester) async {
    final id = await prnRun(tester, () => addPrnMed(minGapMinutes: 240, maxPer24h: 1));
    Future<int> untimed(int hoursAgo) => prnRun(tester, () async {
          final db = await prnDb.database;
          final dose = Dose(
            medicationId: id,
            scheduledAt: DateTime.now().subtract(Duration(hours: hoursAgo)),
            status: DoseStatus.taken,
          );
          return db.insert('doses', dose.toRow());
        });

    await untimed(72);
    await pumpTodayUntil(tester, find.text('Took one'));
    expect(find.text('taken before · time unknown · 0 in last 24h'), findsOneWidget);

    // A recent answer without a time appears after the tile was drawn.
    final recent = await untimed(1);
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining("Couldn't log the dose"));
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(id)), isEmpty);

    await tester.runAsync(() => prnDb.deleteDose(recent));
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining('last known dose'));
    expect(find.textContaining('1 in last 24h'), findsOneWidget);
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(id)), hasLength(1));
    await tester.pump(const Duration(seconds: 11));
  });
}
