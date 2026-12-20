import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The automatic backup path (backUpQuietly, called from the Today refresh) must
/// never throw, whatever the backup fails with. It used to catch only
/// PlatformException and FormatException: a sqflite error from the snapshot
/// transaction (full disk) then escaped into TodayPage._load, which aborts
/// before rendering -- the user got "Couldn't load today's doses" and no dose
/// tiles, although the doses were fine and the alarms were armed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_quiet_fail_test')).path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
            'backupStatus' => <String, Object?>{'folderName': 'Backups'},
            _ => null,
          },
    );
  });

  setUp(() async {
    BackupService.instance.lastError = null;
    final conn = await DoseDatabase.instance.database;
    await conn.delete('prn_logs');
    await conn.delete('doses');
    await conn.delete('medications');
    await DoseDatabase.instance.upsertMedication(const Medication(
        name: 'A', timesOfDay: [540], daysOfWeek: Medication.everyDay));
  });

  test('a sqflite failure inside the snapshot is recorded, not thrown', () async {
    // Close the handle underneath the singleton, so the snapshot transaction
    // fails with a DatabaseException -- the full-disk shape.
    final db = await DoseDatabase.instance.database;
    await db.close();

    await expectLater(BackupService.instance.backUp(),
        throwsA(isA<DatabaseException>()));
    final status = await BackupService.instance.backUpQuietly();
    expect(status, isNull, reason: 'backUpQuietly must swallow every failure type');
    expect(BackupService.instance.lastError, isNotNull);
    expect(BackupService.instance.lastError, contains('database_closed'));
  });
}
