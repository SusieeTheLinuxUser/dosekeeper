import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A restore whose post-replacement sync fails (here: the native answer-record
/// read starts throwing only after the pre-replacement drain succeeded) must not
/// report the restore as failed: replaceAll is committed and sync() armed the
/// restored alarms before rethrowing. Before, that throw made BackupPage toast
/// "Failed. Try again." although the data WAS replaced, and in the pick-a-folder
/// flow it skipped confirming the new backup folder (it got discarded). The
/// failing step stays queued and the next sync reports it again.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  var armed = <int, int>{};
  var cancelled = <int>[];
  var reads = 0;
  // Reads 1-2 are the seed sync's two drains, read 3 is restore()'s
  // pre-replacement drain (must succeed); from read 4 on (the post-replacement
  // sync) the native read fails. Mutable so the final "healthy again" sync can
  // turn the failure off.
  var failFromRead = 4;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_restore_sync_fail_test')).path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const {};
        switch (call.method) {
          case 'scheduleDose':
            armed[args['doseId'] as int] = (args['triggerAt'] as num).toInt();
            return true;
          case 'cancelDose':
            cancelled.add(args['doseId'] as int);
            return null;
          case 'readPendingActions':
            reads++;
            if (reads >= failFromRead) {
              throw PlatformException(code: 'read_failed');
            }
            return <Object?>[];
          case 'readFiredEvents':
            return <Object?>[];
          case 'outstandingDismissedThrough':
            return 0;
          default:
            return null;
        }
      },
    );
  });

  setUp(() async {
    armed = {};
    cancelled = [];
    reads = 0;
    failFromRead = 4;
    final conn = await DoseDatabase.instance.database;
    await conn.delete('prn_logs');
    await conn.delete('doses');
    await conn.delete('medications');
    // The queue table only exists after the first restore.
    final table = await conn.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='restore_cancellations'");
    if (table.isNotEmpty) await conn.execute('DELETE FROM restore_cancellations');
  });

  final db = DoseDatabase.instance;
  final scheduler = DoseScheduler();
  // A Monday 08:30, so a 10:00 slot is still in the future.
  final now = DateTime(2026, 11, 9, 8, 30);

  test('a post-replacement sync failure does not fail the restore', () async {
    // Current on-phone data: one med with a pending future dose.
    await db.upsertMedication(const Medication(
        name: 'Old', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    await scheduler.sync(now: now);
    final oldDoses = await db.allDoses();
    expect(oldDoses, isNotEmpty);
    final oldDoseId = oldDoses.first.id!;

    final backup = Backup(
      exportedAt: now,
      medications: const [
        Medication(
            id: 1, name: 'Restored', timesOfDay: [600], daysOfWeek: Medication.everyDay),
      ],
      doses: const [],
    );

    // Before the fix this threw the read failure; the replacement had already
    // committed, so the caller reported a failed restore for a landed one.
    await scheduler.restore(backup, now: now);

    // The swallowed sync error is surfaced for the caller (the backup page
    // toasts "couldn't be fully updated" instead of "Alarms re-armed").
    expect(scheduler.lastRestoreSyncError, isNotNull);
    expect(scheduler.lastRestoreSyncError, contains('read_failed'));

    final meds = await db.medications();
    expect(meds.single.name, 'Restored',
        reason: 'the backup was applied -- restore must not undo or fail it now');
    expect(cancelled, contains(oldDoseId),
        reason: 'the old pending dose’s alarm is still cancelled via the restore queue');
    final restoredDoses = await db.allDoses();
    expect(restoredDoses, isNotEmpty, reason: 'the restored schedule is materialised');
    final inArmWindow = restoredDoses.where((d) =>
        !d.scheduledAt.isBefore(now.subtract(Dose.missedAfter)) &&
        d.scheduledAt.isBefore(now.add(DoseScheduler.horizon)));
    expect(inArmWindow, isNotEmpty);
    expect(inArmWindow.every((d) => armed.containsKey(d.id)), isTrue,
        reason: 'the restored doses inside the arm window were armed before the '
            'sync error was rethrown');

    // With the native read healthy again, the next sync succeeds: the failure
    // was transient, not a stuck state.
    failFromRead = 1 << 30;
    await scheduler.sync(now: now);
  });

  test('nor does a database read that fails right after the replacement', () async {
    failFromRead = 1 << 30; // here only the database fails
    await db.upsertMedication(const Medication(
        name: 'Old', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    await scheduler.sync(now: now);
    final oldDoseId = (await db.allDoses()).first.id!;

    // Stores bytes that are no text in every restored dose that already rang, so each read
    // that returns one throws -- the first one after the replacement included.
    final conn = await db.database;
    await conn.execute('CREATE TRIGGER unreadable AFTER INSERT ON doses '
        'WHEN NEW.fired_at IS NOT NULL BEGIN '
        "UPDATE doses SET actioned_at = CAST(x'ff' AS TEXT) WHERE id = NEW.id; END");

    // Rang half an hour ago and still unanswered: snoozed at that moment, say.
    final rangAt = DateTime(2026, 11, 9, 8);
    await scheduler.restore(
      Backup(
        exportedAt: now,
        medications: const [
          Medication(
              id: 1, name: 'Restored', timesOfDay: [480], daysOfWeek: Medication.everyDay),
        ],
        doses: [Dose(medicationId: 1, scheduledAt: rangAt, firedAt: rangAt)],
      ),
      now: now,
    );

    expect(scheduler.lastRestoreSyncError, isNotNull,
        reason: 'the backup page must not claim "Alarms re-armed"');
    expect((await db.medications()).single.name, 'Restored');
    expect(cancelled, contains(oldDoseId), reason: 'the sync must run all the same');

    // The database reads again: the next sync makes up for all of it.
    await conn.execute('DROP TRIGGER unreadable');
    await conn.execute('UPDATE doses SET actioned_at = NULL');
    await scheduler.sync(now: now);
    final restored = await db.allDoses();
    expect(restored, hasLength(greaterThan(1)), reason: 'the coming days are there too');
    expect(armed.keys, containsAll(restored.map((d) => d.id)),
        reason: 'also the one that rang: its snooze went with the old alarms');
  });
}
