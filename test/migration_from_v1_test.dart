import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Runs the REAL v1 -> v3 migration: a database in the exact v1 shape (doses
/// without fired_at, medications without deleted) is planted where DoseDatabase
/// opens it, marked user_version = 1, and then opened through the production
/// singleton -- so the onUpgrade code in lib/data/database.dart itself does the
/// work. Each migration scenario lives in its own file because DoseDatabase's
/// singleton opens exactly once per process.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an upgrade from v1 keeps every medication and dose and adds fired_at',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final dir = await Directory.systemTemp.createTemp('dosekeeper_migration_v1');
    await databaseFactory.setDatabasesPath(dir.path);

    final path = p.join(await databaseFactory.getDatabasesPath(), 'dosekeeper.db');
    final v1 = await databaseFactory.openDatabase(path);
    await v1.execute('''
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
    await v1.execute('''
      CREATE TABLE doses (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        medication_id INTEGER NOT NULL,
        scheduled_at INTEGER NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        actioned_at INTEGER,
        UNIQUE (medication_id, scheduled_at),
        FOREIGN KEY (medication_id) REFERENCES medications (id) ON DELETE CASCADE
      )
    ''');
    await v1.execute('CREATE INDEX idx_doses_scheduled ON doses (scheduled_at)');
    final medId = await v1.insert('medications', {
      'name': 'Old med',
      'dosage': '1 tablet',
      'times_of_day': '540',
      'days_of_week': '1,2,3,4,5,6,7',
      'active': 1,
      'notes': 'with food',
    });
    final doseId = await v1.insert('doses', {
      'medication_id': medId,
      'scheduled_at': DateTime(2026, 11, 9, 9).millisecondsSinceEpoch,
      'status': 'taken',
      'actioned_at': DateTime(2026, 11, 9, 9, 30).millisecondsSinceEpoch,
    });
    await v1.execute('PRAGMA user_version = 1');
    await v1.close();

    // The production open path: sees user_version 1 < 3 and runs the real onUpgrade.
    final db = await DoseDatabase.instance.database;
    expect(await db.getVersion(), 3);

    // Everything the pre-migration app stored is still there.
    final meds = await DoseDatabase.instance.medications();
    expect(meds, hasLength(1), reason: 'the v1 medication must survive the upgrade');
    expect(meds.single.name, 'Old med');
    expect(meds.single.dosage, '1 tablet');
    expect(meds.single.timesOfDay, [540]);
    expect(meds.single.notes, 'with food');
    expect(meds.single.deleted, isFalse,
        reason: 'the added deleted column must default to not deleted');

    final doses = await DoseDatabase.instance.allDoses();
    expect(doses, hasLength(1), reason: 'the v1 dose record must survive the upgrade');
    expect(doses.single.id, doseId);
    expect(doses.single.medicationId, medId);
    expect(doses.single.scheduledAt, DateTime(2026, 11, 9, 9));
    expect(doses.single.status, DoseStatus.taken);
    expect(doses.single.actionedAt, DateTime(2026, 11, 9, 9, 30));
    expect(doses.single.firedAt, isNull);

    // The columns the migrations add are really there and usable: fired_at
    // (v1 -> v2) ...
    await DoseDatabase.instance
        .setDoseFiredAt(doseId, DateTime(2026, 11, 9, 9, 0, 2));
    expect(
      (await DoseDatabase.instance.dose(doseId))?.firedAt,
      DateTime(2026, 11, 9, 9, 0, 2),
      reason: 'the v1->v2 migration must have added doses.fired_at',
    );
    // ... and the soft delete (v2 -> v3).
    await DoseDatabase.instance.deleteMedication(medId);
    expect(
      (await DoseDatabase.instance.medications(includeDeleted: true)).single.deleted,
      isTrue,
      reason: 'the v2->v3 migration must have added medications.deleted',
    );
    expect(await DoseDatabase.instance.allDoses(), hasLength(1),
        reason: 'a soft delete keeps the dose history');
  });
}
