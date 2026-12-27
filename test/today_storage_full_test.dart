import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';

import 'full_database.dart';
import 'prn_widget_harness.dart';

void main() {
  setUpAll(() => prnHarnessSetUpAll('today_storage_full'));

  testWidgets('a full database warns about old alarm times until Retry succeeds', (tester) async {
    final freeSpace = await prnRun(tester, () async {
      await prnDb.upsertMedication(const Medication(
          name: 'Test med', timesOfDay: [540], daysOfWeek: Medication.everyDay));
      return fillDatabase(await prnDb.database);
    });

    final warning = find.textContaining('Storage is full');
    await pumpTodayUntil(tester, warning);
    expect(find.textContaining('Check what you already took'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(platformCalls, isNot(contains('writeBackup')));

    await tester.runAsync(freeSpace);
    await tester.tap(find.text('Retry'));
    for (var i = 0; i < 400 && warning.evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(warning, findsNothing);
    expect(armedIds, isNotEmpty);
  });
}
