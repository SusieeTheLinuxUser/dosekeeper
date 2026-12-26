import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_service.dart';

/// A written backup must restore. A hand-edited row whose times no longer
/// parse reads back with no times; restore rejects such a file whole, so the
/// automatic backup must not overwrite today's good file with it. Own file:
/// BackupService's serial-run guard roots in the first zone that uses it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_unrestorable_test'))
            .path);
  });

  test('a backup that would not restore is not written and says why', () async {
    final written = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'backupStatus' => <String, Object?>{'folderName': 'Backups'},
        'writeBackup' => written.add((call.arguments as Map)['name'] as String),
        'listBackups' => <Object?>[],
        _ => null,
      },
    );
    final db = DoseDatabase.instance;
    final id = await db.upsertMedication(const Medication(
        name: 'Sertraline', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    await (await db.database)
        .update('medications', {'times_of_day': 'x'}, where: 'id = ?', whereArgs: [id]);

    expect(await BackupService.instance.backUpQuietly(), isNull);
    expect(written, isEmpty, reason: 'an unrestorable backup must not replace a good one');
    expect(BackupService.instance.lastError, contains("can't be restored"));

    // Fixed by hand: the next run writes again and clears the error.
    await (await db.database)
        .update('medications', {'times_of_day': '540'}, where: 'id = ?', whereArgs: [id]);
    expect(await BackupService.instance.backUpQuietly(), isNotNull);
    expect(written, hasLength(1));
    expect(BackupService.instance.lastError, isNull);
  });

  test('an out-of-range time in a hand-edited row is not written as a shifted time',
      () async {
    final written = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'backupStatus' => <String, Object?>{'folderName': 'Backups'},
        'writeBackup' => written.add((call.arguments as Map)['name'] as String),
        'listBackups' => <Object?>[],
        _ => null,
      },
    );
    final db = DoseDatabase.instance;
    final id = await db.upsertMedication(const Medication(
        name: 'Hand-edited', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    // fromRow keeps any parsed time (it only range-checks days), so a hand-edited
    // row can hold 1500. formatTime would encode it as "01:00" -- a backup that
    // restores to a daily 01:00 schedule, armed at the wrong time.
    await (await db.database)
        .update('medications', {'times_of_day': '1500'}, where: 'id = ?', whereArgs: [id]);

    expect(await BackupService.instance.backUpQuietly(), isNull);
    expect(written, isEmpty,
        reason: 'a backup restoring to a different schedule must not replace a good one');
    expect(BackupService.instance.lastError, contains("can't be restored"));

    // Fixed by hand: the next run writes again and clears the error.
    await (await db.database)
        .update('medications', {'times_of_day': '540'}, where: 'id = ?', whereArgs: [id]);
    expect(await BackupService.instance.backUpQuietly(), isNotNull);
    expect(written, hasLength(1));
    expect(BackupService.instance.lastError, isNull);
  });

  test('a backup that would silently omit a damaged dose row is not written and says why',
      () async {
    final written = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'backupStatus' => <String, Object?>{'folderName': 'Backups'},
        'writeBackup' => written.add((call.arguments as Map)['name'] as String),
        'listBackups' => <Object?>[],
        _ => null,
      },
    );
    final db = DoseDatabase.instance;
    final id = await db.upsertMedication(const Medication(
        name: 'Sertraline', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    await db.ensureDose(id, DateTime(2026, 11, 9, 9));
    final good = await db.allDoses();
    // A hand-corrupted row: SQLite happily stores the text 'corrupt' in the INTEGER
    // medication_id column (only NULL is rejected), and Dose.fromRow skips the row --
    // so the queries see one fewer dose than the table holds, with no error anywhere.
    final conn = await db.database;
    await conn.execute('PRAGMA foreign_keys = OFF'); // the dangling id needs it
    await conn.execute(
        "INSERT INTO doses (medication_id, scheduled_at, status) VALUES ('corrupt', 1700000000000, 'pending')");
    await conn.execute('PRAGMA foreign_keys = ON');
    addTearDown(() async =>
        conn.execute("DELETE FROM doses WHERE medication_id = 'corrupt'"));
    expect(await db.doseRowCount(), good.length + 1,
        reason: 'the damaged row is a stored dose the snapshot cannot read');
    expect(await db.allDoses(), hasLength(good.length));

    expect(await BackupService.instance.backUpQuietly(), isNull);
    expect(written, isEmpty,
        reason: 'a backup missing a stored dose must not replace a good one');
    expect(BackupService.instance.lastError, contains('damaged dose row'));
    // The damaged row is not in any app list, so the error must not promise it is.
    expect(BackupService.instance.lastError, contains('left unchanged'));
    expect(BackupService.instance.lastError, isNot(contains('still show in the app')));
  });

  test('an unreadable as-needed log reports a backup error and keeps the file', () async {
    var writes = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'backupStatus' => <String, Object?>{'folderName': 'Backups'},
        'writeBackup' => ++writes,
        _ => null,
      },
    );
    final db = DoseDatabase.instance;
    final id = await db.upsertMedication(const Medication(
        name: 'Test', asNeeded: true, timesOfDay: [], daysOfWeek: {}));
    final conn = await db.database;
    final log = await conn.insert('prn_logs', {'medication_id': id, 'taken_at': 'invalid'});
    addTearDown(() => db.deletePrnLog(log));
    expect(await BackupService.instance.backUpQuietly(), isNull);
    expect(writes, 0);
    expect(BackupService.instance.lastError, contains('as-needed log'));
  });

  test('no medications and only damaged dose rows still reports the damage', () async {
    final written = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'backupStatus' => <String, Object?>{'folderName': 'Backups'},
        'writeBackup' => written.add((call.arguments as Map)['name'] as String),
        'listBackups' => <Object?>[],
        _ => null,
      },
    );
    final db = DoseDatabase.instance;
    final conn = await db.database;
    await conn.execute('PRAGMA foreign_keys = OFF');
    await conn.delete('doses');
    await conn.delete('medications');
    // Only a damaged dose row left: the snapshot looks empty, but the empty-snapshot
    // return must not skip the damage warning -- the row is a stored dose.
    await conn.execute(
        "INSERT INTO doses (medication_id, scheduled_at, status) VALUES ('corrupt', 1700000000000, 'pending')");
    addTearDown(() async {
      await conn.execute('PRAGMA foreign_keys = OFF');
      await conn.execute("DELETE FROM doses WHERE medication_id = 'corrupt'");
      await conn.execute('PRAGMA foreign_keys = ON');
    });

    expect(await BackupService.instance.backUpQuietly(), isNull);
    expect(written, isEmpty, reason: 'today\'s backup file must stay unchanged');
    expect(BackupService.instance.lastError, contains('damaged dose row'));
  });

  test('a backup is not written from a medication flag that could not be read', () async {
    final written = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'backupStatus' => <String, Object?>{'folderName': 'Backups'},
        'writeBackup' => written.add((call.arguments as Map)['name'] as String),
        'listBackups' => <Object?>[],
        _ => null,
      },
    );
    final db = DoseDatabase.instance;
    final id = await db.upsertMedication(const Medication(
        name: 'Paused', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    await (await db.database)
        .execute("UPDATE medications SET active = 'yes' WHERE id = ?", [id]);
    addTearDown(() async => (await db.database)
        .execute('UPDATE medications SET active = 0 WHERE id = ?', [id]));

    expect(await BackupService.instance.backUpQuietly(), isNull);
    expect(written, isEmpty,
        reason: 'a guessed active flag must not replace today\'s backup');
    expect(BackupService.instance.lastError, contains('could not be read faithfully'));
  });
}
