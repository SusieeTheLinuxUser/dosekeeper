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
/// materialise/_armAlarms) must not toast "Alarms re-armed": the data is restored,
/// but that run never reached scheduleDose. ANY post-restore sync error -- not only
/// an arming failure -- must produce the "couldn't be fully updated" toast, and it
/// must win over the refusal-only toasts, folding their detail in (here the seed
/// sync left a refused cancellation behind, so old alarms may still ring).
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

  testWidgets('a restore whose post-restore sync never arms does not claim re-armed',
      (tester) async {
    var scheduleCalls = 0;
    final failCancelIds = <int>{};
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const {};
        switch (call.method) {
          case 'backupStatus':
            return <String, Object?>{}; // backups off: no write path
          case 'googleBackupEnabled':
            return false;
          case 'pickBackupFile':
            return Backup(
              exportedAt: DateTime(2026, 11, 29, 8),
              medications: const [
                Medication(
                    id: 1,
                    name: 'Restored',
                    timesOfDay: [600],
                    daysOfWeek: Medication.everyDay),
              ],
              doses: const [],
            ).encode();
          case 'readPendingActions':
            return <Object?>[];
          case 'readFiredEvents':
            return <Object?>[];
          case 'outstandingDismissedThrough':
            return 0;
          case 'cancelDose':
            if (failCancelIds.contains(args['doseId'])) {
              throw PlatformException(code: 'cancel_failed');
            }
            return null;
          case 'scheduleDose':
            scheduleCalls++;
            return true;
          default:
            return null;
        }
      },
    );

    // sync() dies at entry while the flag is set -- before any arming -- exactly
    // the shape of a materialise/_armAlarms DB failure after replaceAll committed.
    final scheduler = _NoArmScheduler();
    // Current on-phone data, plus an orphan pending dose whose cancel is refused,
    // so the seed sync leaves uncancelledOrphans = 1 behind.
    await tester.runAsync(() async {
      final oldMedId = await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Old', timesOfDay: [540], daysOfWeek: Medication.everyDay));
      final now = DateTime.now();
      // Tomorrow 07:00: guaranteed future, inside the arm window, and not on the
      // med's schedule (09:00 only) -- an orphan whose cancel the fake refuses.
      final orphanId = (await DoseDatabase.instance.ensureDose(
          oldMedId, DateTime(now.year, now.month, now.day + 1, 7)))!;
      failCancelIds.add(orphanId);
      await scheduler.sync();
    });
    expect(scheduler.uncancelledOrphans, 1,
        reason: 'precondition: the seed sync had a refused cancellation');
    scheduleCalls = 0;
    scheduler.failSync = true;

    await tester.pumpWidget(MaterialApp(home: BackupPage(scheduler: scheduler)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Restore from a backup file'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
    for (var i = 0;
        i < 1200 && find.textContaining("couldn't be fully updated").evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 100)); // build the snackbar frame

    expect(find.textContaining("couldn't be fully updated"), findsOneWidget,
        reason: 'ANY post-restore sync error must produce this toast');
    expect(find.textContaining('old alarms may still ring'), findsOneWidget,
        reason: 'the refused-cancellation detail is folded into the same toast');
    expect(find.textContaining('Alarms re-armed'), findsNothing,
        reason: 'must not claim the alarms were re-armed when arming never ran');
    expect(scheduleCalls, 0, reason: 'precondition: scheduleDose was never reached');
    expect(scheduler.lastRestoreSyncError, isNotNull,
        reason: 'the swallowed sync error is surfaced to the caller');
    final meds = await tester.runAsync(() => DoseDatabase.instance.medications());
    expect(meds!.single.name, 'Restored',
        reason: 'the restore itself still landed -- only the alarm update failed');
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
