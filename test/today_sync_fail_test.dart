import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_service.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// A sync() that fails in a pre-step (here: reading the native answer records
/// throws) still arms every alarm before rethrowing. That throw used to abort
/// TodayPage._load before the doses were read, so on a cold start the whole
/// screen was just "Couldn't load today's doses" -- no dose tiles, although the
/// doses were in the database and their alarms were armed. The load must go on
/// and surface the failure as a warning card instead (the way MedicationsPage
/// already treats a failed post-save sync).
///
/// Own file on purpose: BackupService is a singleton whose serial-run guard is
/// rooted in the zone of the first widget test that touches it (see the comment
/// above widget_test.dart's screen-reader group), and this test completes full
/// refreshes.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_today_sync_fail_test')).path);
  });

  testWidgets('a failing sync still lists the doses and shows a Retry warning',
      (tester) async {
    var scheduleCalls = 0;
    var readCalls = 0;
    var writeCalls = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
            'scheduleDose' => () {
                scheduleCalls++;
                return true;
              }(),
            'cancelDose' => null,
            // A persistently failing native read: sync catches it as a step
            // failure, arms anyway, then rethrows.
            'readPendingActions' => () {
                readCalls++;
                throw PlatformException(code: 'read_failed');
              }(),
            'readFiredEvents' => <Object?>[],
            'outstandingDismissedThrough' => 0,
            'updateOutstandingNotification' => null,
            'clearOutstandingNotification' => null,
            'canScheduleExact' => true,
            'isIgnoringBatteryOptimizations' => true,
            'hasNotificationPermission' => true,
            'isBatteryLow' => false,
            'backupStatus' => <String, Object?>{'folderName': 'Backups'},
            'writeBackup' => () {
                writeCalls++;
                return null;
              }(),
            'listBackups' => <String>[],
            _ => null,
          },
    );
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Sertraline',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay));
      final now = DateTime.now();
      await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day, 9));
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
        reason: 'the dose tile must render even though sync() rethrew');
    expect(find.textContaining("Couldn't finish the alarm refresh"), findsOneWidget,
        reason: 'the sync failure is surfaced as a warning card, not a blank screen');
    expect(scheduleCalls, greaterThan(0),
        reason: 'sync armed the alarms before rethrowing, and that must stay true');
    expect(find.text("Couldn't load today's doses"), findsNothing,
        reason: 'the load must not be reported as failed when the doses were read');
    // The automatic backup must NOT have replaced today's file: the drain failed,
    // so a snapshot now could omit the queued alarm-screen answers.
    expect(writeCalls, 0,
        reason: 'a degraded refresh must not overwrite the daily recovery file');
    expect(BackupService.instance.lastError, contains('left unchanged'),
        reason: 'the skipped backup is reported, not silent');

    final readsBefore = readCalls;
    await tester.tap(find.text('Retry'));
    for (var i = 0; i < 50 && readCalls == readsBefore; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(readCalls, greaterThan(readsBefore),
        reason: 'Retry runs the sync again');
    expect(find.text('Sertraline'), findsOneWidget,
        reason: 'the tile stays after the retry (the failure persists in this fake)');
    expect(writeCalls, 0,
        reason: 'the retry also skips the backup while the drain keeps failing');
    expect(tester.takeException(), isNull);
  });
}
