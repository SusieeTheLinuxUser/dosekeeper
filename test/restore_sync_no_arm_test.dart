import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/backup_page.dart';

/// A restore whose post-replacement sync fails BEFORE arming runs (a full disk in
/// materialise/_armAlarms, or a failed read of the cancellation queue) must not
/// toast "Alarms re-armed": the data is restored, but that run never reached
/// scheduleDose. The toast must be "couldn't be fully updated" AND must ALWAYS say
/// "old alarms may still ring" -- even when uncancelledOrphans == 0, because a
/// failed queue read counts no refusals while every old alarm may still be set.
/// Nor may it replace today's backup file, like any other failed sync.
///
/// Own file on purpose: BackupService's serial-run guard is rooted in the zone of
/// the first widget test that touches it, so a test whose restore completes a full
/// backUpQuietly can only share a process with tests that never do.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_restore_no_arm_test')).path);
  });

  testWidgets('a failed post-restore sync never claims re-armed and always warns about old alarms',
      (tester) async {
    var scheduleCalls = 0;
    var backupsWritten = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
            'backupStatus' => {'folderName': 'Backups'},
            'writeBackup' => backupsWritten++,
            'googleBackupEnabled' => false,
            'pickBackupFile' => Backup(
                exportedAt: DateTime(2026, 11, 29, 8),
                medications: const [
                  Medication(
                      id: 1,
                      name: 'Restored',
                      timesOfDay: [600],
                      daysOfWeek: Medication.everyDay),
                ],
                doses: const [],
              ).encode(),
            'readPendingActions' => <Object?>[],
            'readFiredEvents' => <Object?>[],
            'outstandingDismissedThrough' => 0,
            'cancelDose' => null,
            'scheduleDose' => () {
                scheduleCalls++;
                return true;
              }(),
            _ => null,
          },
    );

    // sync() dies at entry while the flag is set -- before any arming and before
    // the cancellation queue is processed -- exactly the shape of a DB failure
    // after replaceAll committed. uncancelledOrphans therefore stays 0.
    final scheduler = _NoArmScheduler();
    await tester.runAsync(() async {
      await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Old', timesOfDay: [540], daysOfWeek: Medication.everyDay));
      await scheduler.sync();
    });
    expect(scheduler.uncancelledOrphans, 0,
        reason: 'precondition: the queue was never processed, so no refusals counted');
    scheduleCalls = 0;
    scheduler.failSync = true;

    await tester.pumpWidget(MaterialApp(home: BackupPage(scheduler: scheduler)));
    await tester.pumpAndSettle();

    Future<void> restoreUntil(bool Function() done) async {
      await tester.tap(find.text('Restore from a backup file'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      for (var i = 0; i < 1200 && !done(); i++) {
        await tester
            .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 100)); // build the snackbar frame
    }

    await restoreUntil(
        () => find.textContaining("couldn't be fully updated").evaluate().isNotEmpty);

    final toast = tester.widget<Text>(find.textContaining("couldn't be fully updated"));
    expect(toast.data, contains('Restored 1 medication(s)'));
    expect(toast.data, contains('old alarms may still ring'),
        reason: 'ALWAYS shown on a post-restore sync failure, even with '
            'uncancelledOrphans == 0 (a failed queue read counts no refusals, '
            'but every old alarm may still be set)');
    expect(find.textContaining('Alarms re-armed'), findsNothing,
        reason: 'must not claim the alarms were re-armed when arming never ran');
    expect(scheduleCalls, 0, reason: 'precondition: scheduleDose was never reached');
    expect(scheduler.lastRestoreSyncError, isNotNull,
        reason: 'the swallowed sync error is surfaced to the caller');
    final meds = await tester.runAsync(() => DoseDatabase.instance.medications());
    expect(meds!.single.name, 'Restored',
        reason: 'the restore itself still landed -- only the alarm update failed');
    expect(backupsWritten, 0,
        reason: "answers can be missing after a failed sync: today's file stays as it was");

    scheduler.failSync = false;
    await restoreUntil(() => backupsWritten > 0);
    expect(backupsWritten, 1, reason: 'a restore whose sync worked is backed up at once');
    expect(tester.takeException(), isNull);
  });
}

/// sync() throws while the flag is set: the post-restore sync never reaches
/// _armAlarms, as after a DB failure in materialise.
class _NoArmScheduler extends DoseScheduler {
  bool failSync = false;

  @override
  Future<void> sync({DateTime? now, DateTime? classifyAt}) async {
    if (failSync) throw Exception('simulated materialise/arming failure');
    return super.sync(now: now, classifyAt: classifyAt);
  }
}
