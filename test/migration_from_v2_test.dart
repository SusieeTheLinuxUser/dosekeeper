import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Runs the REAL v2 -> v3 migration: same trick as migration_from_v1_test, but the
/// planted database is in the v2 shape (doses already have fired_at; medications
/// have no deleted column) and marked user_version = 2. Each migration scenario
/// lives in its own file because DoseDatabase's singleton opens once per process.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an upgrade from v2 keeps doses with their fired_at and adds deleted',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final dir = await Directory.systemTemp.createTemp('dosekeeper_migration_v2');
    await databaseFactory.setDatabasesPath(dir.path);

    final path = p.join(await databaseFactory.getDatabasesPath(), 'dosekeeper.db');
    final v2 = await databaseFactory.openDatabase(path);
    await v2.execute('''
      CREATE TABLE medications (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        dosage TEXT NOT NULL DEFAULT '',
        times_of_day TEXT NOT NULL,
        days_of_week TEXT NOT NULL,
        active INTEGER NOT NULL DEFAULT 1,
        notes TEXT NOT NULL DEFAULT ''
      )
    ''');
    await v2.execute('''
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
    await v2.execute('CREATE INDEX idx_doses_scheduled ON doses (scheduled_at)');
    final medId = await v2.insert('medications', {
      'name': 'Kept med',
      'dosage': '',
      'times_of_day': '420,1290',
      'days_of_week': '1,3,5',
      'active': 1,
      'notes': '',
    });
    final firedAt = DateTime(2026, 11, 9, 7, 0, 2);
    final doseId = await v2.insert('doses', {
      'medication_id': medId,
      'scheduled_at': DateTime(2026, 11, 9, 7).millisecondsSinceEpoch,
      'status': 'pending',
      'actioned_at': null,
      // A v2-era app had already recorded the ring; the upgrade must not lose it.
      'fired_at': firedAt.millisecondsSinceEpoch,
    });
    await v2.execute('PRAGMA user_version = 2');
    await v2.close();

    final db = await DoseDatabase.instance.database;
    expect(await db.getVersion(), 4);

    final meds = await DoseDatabase.instance.medications();
    expect(meds, hasLength(1), reason: 'the v2 medication must survive the upgrade');
    expect(meds.single.name, 'Kept med');
    expect(meds.single.timesOfDay, [420, 1290]);
    expect(meds.single.daysOfWeek, {1, 3, 5});

    final doses = await DoseDatabase.instance.allDoses();
    expect(doses, hasLength(1));
    expect(doses.single.id, doseId);
    expect(doses.single.status, DoseStatus.pending);
    expect(doses.single.firedAt, firedAt,
        reason: 'a recorded ring must survive the upgrade -- it is the proof '
            'of whether the alarm fired');

    // The v2 -> v3 column is there and the soft delete works on it.
    await DoseDatabase.instance.deleteMedication(medId);
    expect(
      (await DoseDatabase.instance.medications(includeDeleted: true)).single.deleted,
      isTrue,
      reason: 'the v2->v3 migration must have added medications.deleted',
    );
  });
}
