import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/backup_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The backup snapshot reads medications, doses and PRN logs in ONE transaction
/// (DoseDatabase.consistentSnapshot), so a PRN log written while the snapshot
/// runs can never reference a medication the same snapshot missed -- the
/// invariant that keeps Backup.decode from rejecting the encoded file.
///
/// Own file because DoseDatabase's singleton caches the first connection it
/// opens per process (same as the migration tests).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('reads medications, doses and PRN logs as one state', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_snapshot_test')).path);

    final db = DoseDatabase.instance;
    final medId = await db.upsertMedication(const Medication(
      name: 'Pain relief',
      timesOfDay: [],
      daysOfWeek: {},
      asNeeded: true,
    ));
    await db.insertPrnLog(medId, DateTime(2026, 9, 24, 8, 15));
    await db.ensureDose(medId, DateTime(2026, 9, 24, 9, 0));

    final snap = await db.consistentSnapshot();
    expect(snap.medications.map((m) => m.name), ['Pain relief']);
    expect(snap.doses, hasLength(1));
    expect(snap.prnLogs, hasLength(1));
    // Every log's medication is in the same snapshot.
    final medIds = {for (final m in snap.medications) m.id};
    expect(snap.prnLogs.every((l) => medIds.contains(l.medicationId)), isTrue);

    // Exercise the file actually written by automatic and manual backups.
    late String content;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        switch (call.method) {
          case 'backupStatus':
            return {'folderName': 'Backups'};
          case 'writeBackup':
            content = (call.arguments as Map)['content'] as String;
        }
        return null;
      },
    );
    await BackupService.instance.backUp();
    final file = Backup.decode(content);
    await db.replaceAll(file.medications, file.doses, file.prnLogs);
    final restored = (await db.medications()).single;
    final logs = await db.prnLogsForMedication(restored.id!);
    expect(logs, hasLength(1));
    expect(logs.single.takenAt, snap.prnLogs.single.takenAt);
  });
}
