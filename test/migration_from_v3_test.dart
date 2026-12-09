import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Runs the REAL v3 -> v4 migration: the planted database is in the v3 shape
/// (medications have `deleted`, no as-needed columns; no prn_logs table) and
/// marked user_version = 3, with a medication and dose history in it. Every old
/// row must survive the upgrade unchanged, and the new v4 surface (as_needed,
/// min_gap_minutes, max_per_24h, prn_logs) must work afterwards.
///
/// Own file because DoseDatabase's singleton opens once per process (same as
/// migration_from_v1/v2_test).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an upgrade from v3 keeps every old row and adds the PRN columns/table',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final dir = await Directory.systemTemp.createTemp('dosekeeper_migration_v3');
    await databaseFactory.setDatabasesPath(dir.path);

    final path = p.join(await databaseFactory.getDatabasesPath(), 'dosekeeper.db');
    final v3 = await databaseFactory.openDatabase(path);
    await v3.execute('''
      CREATE TABLE medications (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        dosage TEXT NOT NULL DEFAULT '',
        times_of_day TEXT NOT NULL,
        days_of_week TEXT NOT NULL,
        active INTEGER NOT NULL DEFAULT 1,
        notes TEXT NOT NULL DEFAULT '',
        deleted INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await v3.execute('''
      CREATE TABLE doses (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        medication_id INTEGER NOT NULL,
        scheduled_at INTEGER NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        actioned_at INTEGER,
        fired_at INTEGER,
        UNIQUE (medication_id, scheduled_at),
        FOREIGN KEY (medication_id) REFERENCES medications (id) ON DELETE CASCADE
      )
    ''');
    await v3.execute('CREATE INDEX idx_doses_scheduled ON doses (scheduled_at)');
    final medId = await v3.insert('medications', {
      'name': 'Kept med',
      'dosage': '50mg',
      'times_of_day': '420,1290',
      'days_of_week': '1,3,5',
      'active': 1,
      'notes': 'with food',
      'deleted': 0,
    });
    final scheduledAt = DateTime(2026, 11, 9, 7);
    final firedAt = DateTime(2026, 11, 9, 7, 0, 2);
    final actionedAt = DateTime(2026, 11, 9, 7, 4);
    final doseId = await v3.insert('doses', {
      'medication_id': medId,
      'scheduled_at': scheduledAt.millisecondsSinceEpoch,
      'status': 'taken',
      'actioned_at': actionedAt.millisecondsSinceEpoch,
      'fired_at': firedAt.millisecondsSinceEpoch,
    });
    await v3.execute('PRAGMA user_version = 3');
    await v3.close();

    final db = await DoseDatabase.instance.database;
    expect(await db.getVersion(), 4);

    // The v3 medication survives unchanged, and reads as a plain scheduled med:
    // the new columns exist but default.
    final meds = await DoseDatabase.instance.medications();
    expect(meds, hasLength(1));
    expect(meds.single.id, medId);
    expect(meds.single.name, 'Kept med');
    expect(meds.single.dosage, '50mg');
    expect(meds.single.timesOfDay, [420, 1290]);
    expect(meds.single.daysOfWeek, {1, 3, 5});
    expect(meds.single.notes, 'with food');
    expect(meds.single.deleted, isFalse);
    expect(meds.single.asNeeded, isFalse,
        reason: 'a v3 row must read as not as-needed after the upgrade');
    expect(meds.single.minGapMinutes, isNull);
    expect(meds.single.maxDosesPer24h, isNull);

    // The dose history survives unchanged, fired_at and actioned_at included.
    final doses = await DoseDatabase.instance.allDoses();
    expect(doses, hasLength(1));
    expect(doses.single.id, doseId);
    expect(doses.single.medicationId, medId);
    expect(doses.single.scheduledAt, scheduledAt);
    expect(doses.single.status, DoseStatus.taken);
    expect(doses.single.actionedAt, actionedAt);
    expect(doses.single.firedAt, firedAt);

    // The v4 surface works on the migrated database: the prn_logs table exists
    // and round-trips a log.
    final logId = await DoseDatabase.instance.insertPrnLog(
      medId,
      DateTime(2026, 11, 10, 15, 30),
    );
    final logs = await DoseDatabase.instance.prnLogsForMedication(medId);
    expect(logs, hasLength(1));
    expect(logs.single.id, logId);
    expect(logs.single.medicationId, medId);
    expect(logs.single.takenAt, DateTime(2026, 11, 10, 15, 30));
    expect((await DoseDatabase.instance.allPrnLogs()), hasLength(1));
    await DoseDatabase.instance.deletePrnLog(logId);
    expect(await DoseDatabase.instance.allPrnLogs(), isEmpty);

    // And the as-needed columns are writable on the migrated row.
    await DoseDatabase.instance.upsertMedication(meds.single.copyWith(
      asNeeded: true,
      minGapMinutes: 240,
      maxDosesPer24h: 3,
      timesOfDay: const [],
      daysOfWeek: const {},
    ));
    final updated = (await DoseDatabase.instance.medications()).single;
    expect(updated.asNeeded, isTrue);
    expect(updated.minGapMinutes, 240);
    expect(updated.maxDosesPer24h, 3);
    expect(updated.timesOfDay, isEmpty);
    expect(updated.daysOfWeek, isEmpty);
  });
}
