import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Every row, as stored.
Future<Map<String, List<Map<String, Object?>>>> rowsOf(Database db) async => {
      for (final table in ['medications', 'doses', 'prn_logs'])
        table: [
          for (final row in await db.query(table, orderBy: 'id')) {...row},
        ],
    };

/// Plants the database that an app with schema v4 leaves after three weeks of use (made-up
/// medications), and returns its rows. With [paused], this build has been there before and
/// paused the first medication, and the oldest build has opened the file since.
Future<Map<String, List<Map<String, Object?>>>> plantV4({bool paused = false}) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final dir = await Directory.systemTemp.createTemp('dosekeeper_migration_v4');
  await databaseFactory.setDatabasesPath(dir.path);
  final v4 = await databaseFactory.openDatabase(p.join(dir.path, 'dosekeeper.db'));
  for (final sql in [
    '''CREATE TABLE medications (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        dosage TEXT NOT NULL DEFAULT '',
        times_of_day TEXT NOT NULL,
        days_of_week TEXT NOT NULL,
        active INTEGER NOT NULL DEFAULT 1,
        notes TEXT NOT NULL DEFAULT '',
        deleted INTEGER NOT NULL DEFAULT 0,
        as_needed INTEGER NOT NULL DEFAULT 0,
        min_gap_minutes INTEGER,
        max_per_24h INTEGER
      )''',
    '''CREATE TABLE doses (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        medication_id INTEGER NOT NULL,
        scheduled_at INTEGER NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        actioned_at INTEGER,
        fired_at INTEGER,
        UNIQUE (medication_id, scheduled_at),
        FOREIGN KEY (medication_id) REFERENCES medications (id) ON DELETE CASCADE
      )''',
    'CREATE INDEX idx_doses_scheduled ON doses (scheduled_at)',
    '''CREATE TABLE prn_logs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        medication_id INTEGER NOT NULL,
        taken_at INTEGER NOT NULL,
        FOREIGN KEY (medication_id) REFERENCES medications (id) ON DELETE CASCADE
      )''',
    'CREATE INDEX idx_prn_logs_taken ON prn_logs (taken_at)',
    'CREATE INDEX idx_prn_logs_med_taken ON prn_logs (medication_id, taken_at)',
    '''INSERT INTO medications
        (id, name, dosage, times_of_day, days_of_week, active, notes, deleted,
         as_needed, min_gap_minutes, max_per_24h) VALUES
        (1, 'Alphazine', '50mg', '480,1260', '1,2,3,4,5,6,7', 1, 'with food', 0, 0, NULL, NULL),
        (2, 'Betaferol', '', '750', '1,3,5', 1, '', 0, 0, NULL, NULL),
        (3, 'Gammadol', '200mg', '', '', 1, '', 0, 1, 240, 3),
        (5, 'Old one', '1 tablet', '540', '1,2,3,4,5,6,7', 0, 'done in May', 1, 0, NULL, NULL)''',
    'PRAGMA user_version = ${paused ? 1 : 4}',
    if (paused) ...[
      'ALTER TABLE medications ADD COLUMN active_changed_at INTEGER',
      'UPDATE medications SET active = 0, active_changed_at = 1795300000000 WHERE id = 1',
    ],
  ]) {
    await v4.execute(sql);
  }
  // Nov 1 to 21, and the week ahead that is already planned.
  for (var day = 1; day <= 29; day++) {
    for (final (med, minutes) in [(1, 480), (1, 1260), (2, 750), (5, 540)]) {
      final at = DateTime(2026, 11, day, 0, minutes);
      if (med == 2 && !const {1, 3, 5}.contains(at.weekday) || med == 5 && day > 9) continue;
      final (status, fired) = switch (day) {
        > 21 => ('pending', false),
        4 => ('pending', true), // rang, never answered
        11 => ('pending', false), // never rang
        8 || 17 => ('skipped', true),
        _ => ('taken', true),
      };
      await v4.insert('doses', {
        'medication_id': med,
        'scheduled_at': at.millisecondsSinceEpoch,
        'status': status,
        'actioned_at':
            status == 'pending' ? null : at.add(Duration(minutes: day)).millisecondsSinceEpoch,
        'fired_at': fired ? at.millisecondsSinceEpoch + 214 : null,
      });
    }
  }
  for (final day in [2, 2, 9, 20]) {
    await v4.insert('prn_logs', {
      'medication_id': 3,
      'taken_at': DateTime(2026, 11, day, 15, 7, 42, 913).millisecondsSinceEpoch,
    });
  }
  final rows = await rowsOf(v4);
  await v4.close();
  return rows;
}

/// Own file: DoseDatabase's singleton opens once per process (as in migration_from_v1_test).
void main() {
  test('an upgrade from v4 changes no row, and then a medication can be paused', () async {
    final before = await plantV4();
    expect(before['doses'], hasLength(greaterThan(70)));

    final db = DoseDatabase.instance;
    final conn = await db.database;
    expect(await conn.getVersion(), 5);
    expect(await rowsOf(conn), {
      ...before,
      'medications': [
        for (final row in before['medications']!) {...row, 'active_changed_at': null},
      ],
    });

    final med = (await db.medications()).first;
    expect((med.name, med.active, med.activeChangedAt), ('Alphazine', true, null));
    expect(await DoseScheduler().setPaused(med.id!, true, now: DateTime(2026, 11, 22, 7)), isTrue);
    expect((await db.medication(med.id!))!.pausedLabel, 'Paused since 22 Nov 2026');
    expect((await rowsOf(conn))['doses'], before['doses']);
  });
}
