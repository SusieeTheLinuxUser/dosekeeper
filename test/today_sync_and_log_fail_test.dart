import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// When BOTH the alarm refresh fails (sync() rethrows after arming) AND an
/// as-needed log row is damaged (takenTimesForMedication throws), the Today warning
/// must show both: one says the list may lack alarm-screen answers, the other
/// that an as-needed medication is hidden. Before, `_loadError = logError ??
/// syncError` showed only the first non-null one and hid the other.
///
/// Own file on purpose: BackupService is a singleton whose serial-run guard is
/// rooted in the zone of the first widget test that touches it, and this test
/// completes full refreshes.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_today_both_fail_test')).path);
  });

  testWidgets('a sync failure and a damaged PRN log both show in the warning',
      (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
            'scheduleDose' => true,
            'cancelDose' => null,
            // The alarm refresh fails in a pre-step, after arming.
            'readPendingActions' => throw PlatformException(code: 'read_failed'),
            'readFiredEvents' => <Object?>[],
            'outstandingDismissedThrough' => 0,
            'canScheduleExact' => true,
            'isIgnoringBatteryOptimizations' => true,
            'hasNotificationPermission' => true,
            'isBatteryLow' => false,
            'backupStatus' => <String, Object?>{}, // backups off: no write path
            _ => null,
          },
    );
    await tester.runAsync(() async {
      final conn = await DoseDatabase.instance.database;
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Sertraline',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay));
      final now = DateTime.now();
      await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day, 9));
      final prnId = await DoseDatabase.instance.upsertMedication(const Medication(
        name: 'Pain relief',
        timesOfDay: [],
        daysOfWeek: {},
        asNeeded: true,
      ));
      // A damaged as-needed log row: taken_at holds text, so the usage read throws.
      await conn.rawInsert('INSERT INTO prn_logs (medication_id, taken_at) VALUES (?, ?)',
          [prnId, 'not-a-number']);
    });
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: TodayPage(scheduler: DoseScheduler()))));
    for (var i = 0;
        i < 400 &&
            find
                .textContaining("Couldn't finish the alarm refresh")
                .evaluate()
                .isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.text('Sertraline'), findsOneWidget,
        reason: 'the dose tile still renders');
    expect(find.textContaining("Couldn't finish the alarm refresh"), findsOneWidget,
        reason: 'the sync failure is shown');
    expect(find.textContaining('A damaged as-needed log'), findsOneWidget,
        reason: 'the damaged PRN log is shown too, not masked by the sync error');
    expect(tester.takeException(), isNull);
  });
}
