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
}
