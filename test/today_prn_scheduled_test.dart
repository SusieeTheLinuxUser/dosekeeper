import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_scheduled'));
  setUp(prnHarnessSetUp);

  testWidgets('switching to as-needed keeps scheduled Taken times in both limits',
      (tester) async {
    const med = Medication(name: 'Test med', timesOfDay: [480], daysOfWeek: Medication.everyDay);
    final now = DateTime.now();
    final id = await prnRun(tester, () => prnDb.upsertMedication(med));
    final first = await prnRun(tester, () async {
      // The slot is outside 24 h. The time it was marked Taken is inside.
      final dose = (await prnDb.ensureDose(id, now.subtract(const Duration(hours: 30))))!;
      await prnDb.setDoseStatus(dose, DoseStatus.taken, at: now.subtract(const Duration(hours: 1)));
      await prnDb.upsertMedication(med.copyWith(
        id: id, asNeeded: true, timesOfDay: [], daysOfWeek: {}, minGapMinutes: 240, maxDosesPer24h: 2,
      ));
      return dose;
    });
    await pumpTodayUntil(tester, find.text('Took one'));
    expect(find.textContaining('last taken 1h ago · 1 in last 24h'), findsOneWidget);

    // Since the tile loaded: another log and a later alarm answer for the same dose.
    await prnRun(tester, () => prnDb.insertPrnLog(id, now.subtract(const Duration(hours: 3))));
    pendingActions.add({
      'doseId': first,
      'action': 'TAKEN',
      'at': now.subtract(const Duration(minutes: 30)).millisecondsSinceEpoch,
    });
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.text('Log anyway'));
    expect(find.textContaining('Last dose was 30m ago, the minimum gap is 4h.'), findsOneWidget);
    expect(find.textContaining('2 in the last 24h, the limit is 2.'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(id)), hasLength(1));

    // The log table still works, but the scheduled answer can't be read.
    pendingActions.clear();
    await tester.runAsync(() async {
      final db = await prnDb.database;
      await db.update('doses', {'actioned_at': 'broken'}, where: 'id = ?', whereArgs: [first]);
    });
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining("Couldn't log the dose"));
    expect(find.text('Log anyway'), findsNothing);
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(id)), hasLength(1));
  });
}
