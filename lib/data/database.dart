import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/medication.dart';

/// Local SQLite store. Everything lives on-device; there is no server and no account.
class DoseDatabase {
  DoseDatabase._();
  static final DoseDatabase instance = DoseDatabase._();

  Database? _db;

  Future<Database> get database async => _db ??= await _open();

  Future<Database> _open() async {
    final path = p.join(await getDatabasesPath(), 'dosekeeper.db');
    return openDatabase(
      path,
      version: 3,
      onCreate: (db, _) async {
        await db.execute('''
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
        await db.execute('''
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
        await db.execute(
          'CREATE INDEX idx_doses_scheduled ON doses (scheduled_at)',
        );
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        // v1 -> v2: fired_at records when an alarm actually rang, independent of what
        // the user did about it. Lets a missed dose be attributed to "never fired"
        // (a real bug) vs. "fired and was ignored" (not a bug), instead of a mystery.
        if (oldVersion < 2) {
          await db.execute('ALTER TABLE doses ADD COLUMN fired_at INTEGER');
        }
        // v2 -> v3: soft delete. Deleting a medication used to hard-delete the row,
        // and ON DELETE CASCADE took its whole dose history with it -- while the
        // confirm dialog promised the history was kept.
        if (oldVersion < 3) {
          await db.execute(
            'ALTER TABLE medications ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0',
          );
        }
      },
      onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
    );
  }

  // --- medications ---

  /// Deleted medications are hidden unless [includeDeleted] is set -- callers that
  /// map doses back to names (notifications, backups) need them, user-facing lists
  /// don't.
  Future<List<Medication>> medications({
    bool activeOnly = false,
    bool includeDeleted = false,
  }) async {
    final db = await database;
    final where = [
      if (activeOnly) 'active = 1',
      if (!includeDeleted) 'deleted = 0',
    ].join(' AND ');
    final rows = await db.query(
      'medications',
      where: where.isEmpty ? null : where,
      orderBy: 'name COLLATE NOCASE',
    );
    return rows.map(Medication.fromRow).toList();
  }

  Future<int> upsertMedication(Medication med) async {
    final db = await database;
    if (med.id == null) return db.insert('medications', med.toRow());
    await db.update('medications', med.toRow(),
        where: 'id = ?', whereArgs: [med.id]);
    return med.id!;
  }

  /// Soft delete: keeps the row (and its dose history, via the doses table) and
  /// flags it instead of removing it. Also deactivates, so nothing schedules for
  /// it even if a caller ignores [Medication.deleted].
  Future<void> deleteMedication(int id) async {
    final db = await database;
    await db.update(
      'medications',
      {'deleted': 1, 'active': 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // --- doses ---

  /// Inserts a dose unless one already exists for that medication+time.
  Future<int?> ensureDose(int medicationId, DateTime scheduledAt) async {
    final db = await database;
    return db.insert(
      'doses',
      Dose(medicationId: medicationId, scheduledAt: scheduledAt).toRow(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  Future<List<Dose>> dosesBetween(DateTime from, DateTime to) async {
    final db = await database;
    final rows = await db.query(
      'doses',
      where: 'scheduled_at >= ? AND scheduled_at < ?',
      whereArgs: [from.millisecondsSinceEpoch, to.millisecondsSinceEpoch],
      orderBy: 'scheduled_at',
    );
    // fromRow is null on a hand-corrupted row (null medication_id/scheduled_at):
    // skip it instead of throwing out of every query.
    return rows.map(Dose.fromRow).whereType<Dose>().toList();
  }

  Future<Dose?> dose(int id) async {
    final db = await database;
    final rows = await db.query('doses', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Dose.fromRow(rows.first);
  }

  /// Removes a dose row outright, rather than marking it skipped -- for a dose that
  /// should never have existed in the first place (its medication's schedule no longer
  /// includes that time/day), not one a real decision was made about.
  Future<void> deleteDose(int id) async {
    final db = await database;
    await db.delete('doses', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> setDoseStatus(int doseId, DoseStatus status,
      {DateTime? at}) async {
    final db = await database;
    await db.update(
      'doses',
      {
        'status': status.name,
        'actioned_at': (at ?? DateTime.now()).millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [doseId],
    );
  }

  /// Records when a dose's alarm actually fired. Only sets it the first time -- a
  /// snoozed dose re-fires under the same dose ID, and the first ring is the one that
  /// matters for "did it fire on time".
  Future<void> setDoseFiredAt(int doseId, DateTime firedAt) async {
    final db = await database;
    await db.update(
      'doses',
      {'fired_at': firedAt.millisecondsSinceEpoch},
      where: 'id = ? AND fired_at IS NULL',
      whereArgs: [doseId],
    );
  }

  /// Every dose ever recorded, oldest first -- for backups.
  Future<List<Dose>> allDoses() async => (await allDosesWithRowCount()).doses;

  /// The parsed doses AND the raw row count, from ONE read of the doses table.
  /// Backups compare the two to notice a stored row [Dose.fromRow] skipped (a
  /// hand-corrupted row can hold a non-integer medication_id/scheduled_at). Two
  /// separate queries could disagree when a background sync inserts a dose between
  /// them, falsely reporting damaged rows and refusing a healthy backup.
  Future<({List<Dose> doses, int rowCount})> allDosesWithRowCount() async {
    final db = await database;
    final rows = await db.query('doses', orderBy: 'scheduled_at');
    return (
      doses: rows.map(Dose.fromRow).whereType<Dose>().toList(),
      rowCount: rows.length,
    );
  }

  /// Raw count of dose rows, including any too damaged for [Dose.fromRow] to read.
  /// Backups use [allDosesWithRowCount] instead, so the count and the parsed list
  /// come from the same read; this stays for inspection and tests.
  Future<int> doseRowCount() async {
    final db = await database;
    final rows = await db.rawQuery('SELECT COUNT(*) AS n FROM doses');
    return (rows.first['n'] as num).toInt();
  }

  /// Whether a dose row exists, WITHOUT parsing it: [Dose.fromRow] returns null for a
  /// damaged row, but answers and status updates apply to the row by id, so callers
  /// that key off existence must not use the parsed [dose].
  Future<bool> doseRowExists(int id) async {
    final db = await database;
    final rows = await db.query('doses',
        columns: ['id'], where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isNotEmpty;
  }

  /// Ids of ALL still-pending dose rows, without parsing them. [Dose.fromRow]
  /// rejects a damaged row, but its native alarm may still be armed, and the
  /// cancellation paths (restore) must see the id. Display and scheduling lists
  /// keep using the parsed queries.
  Future<List<int>> pendingDoseIds() async {
    final db = await database;
    final rows = await db.query('doses',
        columns: ['id'], where: 'status = ?', whereArgs: [DoseStatus.pending.name]);
    return [for (final r in rows) r['id']].whereType<int>().toList();
  }

  /// Same, windowed to upcoming [from, to): the orphan-reconciliation path cancels
  /// only upcoming doses' alarms.
  Future<List<int>> pendingDoseIdsBetween(DateTime from, DateTime to) async {
    final db = await database;
    final rows = await db.query('doses',
        columns: ['id'],
        where: 'scheduled_at >= ? AND scheduled_at < ? AND status = ?',
        whereArgs: [
          from.millisecondsSinceEpoch,
          to.millisecondsSinceEpoch,
          DoseStatus.pending.name,
        ]);
    return [for (final r in rows) r['id']].whereType<int>().toList();
  }

  /// Same, for one medication at any time: a snoozed dose keeps its passed
  /// scheduled time while its alarm is still armed, so the window can't start now.
  Future<List<int>> pendingDoseIdsForMedication(int medicationId) async {
    final db = await database;
    final rows = await db.query('doses',
        columns: ['id'],
        where: 'medication_id = ? AND status = ?',
        whereArgs: [medicationId, DoseStatus.pending.name]);
    return [for (final r in rows) r['id']].whereType<int>().toList();
  }

  /// Medications (including deleted) and ALL dose rows, read in ONE transaction:
  /// a restore committing between two separate reads would give a mixed snapshot
  /// (restored medications with the old doses), which must never be written as a
  /// backup. The raw dose row count comes from the same read, so the damaged-row
  /// check compares counts from the same snapshot too.
  Future<({List<Medication> medications, List<Dose> doses, int doseRowCount})>
      readSnapshot() async {
    final db = await database;
    return db.transaction((txn) async {
      final medRows =
          await txn.query('medications', orderBy: 'name COLLATE NOCASE');
      final doseRows = await txn.query('doses', orderBy: 'scheduled_at');
      return (
        medications: medRows.map(Medication.fromRow).toList(),
        doses: doseRows.map(Dose.fromRow).whereType<Dose>().toList(),
        doseRowCount: doseRows.length,
      );
    });
  }

  /// Replaces all medications and doses with [meds] and [doses], atomically: either the
  /// restore lands completely or the old data is left exactly as it was.
  ///
  /// Everything gets a fresh id (doses are re-pointed at their medication's new id).
  /// AUTOINCREMENT never reuses an id, so nothing restored can collide with a native
  /// alarm or an undrained alarm-screen outcome still keyed by an old dose id.
  Future<void> replaceAll(List<Medication> meds, List<Dose> doses) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('doses');
      await txn.delete('medications');
      final newIds = <int?, int>{};
      for (final m in meds) {
        newIds[m.id] = await txn.insert(
          'medications',
          Medication(
            name: m.name,
            dosage: m.dosage,
            timesOfDay: m.timesOfDay,
            daysOfWeek: m.daysOfWeek,
            active: m.active,
            notes: m.notes,
            deleted: m.deleted,
          ).toRow(),
        );
      }
      for (final d in doses) {
        final medId = newIds[d.medicationId];
        if (medId == null) continue;
        await txn.insert(
          'doses',
          Dose(
            medicationId: medId,
            scheduledAt: d.scheduledAt,
            status: d.status,
            actionedAt: d.actionedAt,
            firedAt: d.firedAt,
          ).toRow(),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    });
  }

  /// Still-pending doses whose scheduled time has already passed. The caller decides
  /// how much grace to allow before treating one as missed.
  Future<List<Dose>> pendingDosesBefore(DateTime cutoff) async {
    final db = await database;
    final rows = await db.query(
      'doses',
      where: 'scheduled_at < ? AND status = ?',
      whereArgs: [cutoff.millisecondsSinceEpoch, DoseStatus.pending.name],
      orderBy: 'scheduled_at',
    );
    return rows.map(Dose.fromRow).whereType<Dose>().toList();
  }

  /// Doses still in the future, used to arm native alarms.
  Future<List<Dose>> upcomingPendingDoses(DateTime now, DateTime until) async {
    final db = await database;
    final rows = await db.query(
      'doses',
      where: 'scheduled_at >= ? AND scheduled_at < ? AND status = ?',
      whereArgs: [
        now.millisecondsSinceEpoch,
        until.millisecondsSinceEpoch,
        DoseStatus.pending.name,
      ],
      orderBy: 'scheduled_at',
    );
    return rows.map(Dose.fromRow).whereType<Dose>().toList();
  }

  /// Per-day taken/total counts, for the activity grid.
  Future<Map<DateTime, ({int taken, int total})>> dailyAdherence(
    DateTime from,
    DateTime to,
  ) async {
    final doses = await dosesBetween(from, to);
    final now = DateTime.now();
    final out = <DateTime, ({int taken, int total})>{};
    for (final d in doses) {
      // A dose that hasn't reached its scheduled time yet isn't missed or taken --
      // it just hasn't happened. Don't let it drag today's ratio down before it's due.
      if (d.scheduledAt.isAfter(now)) continue;
      final day = DateTime(d.scheduledAt.year, d.scheduledAt.month, d.scheduledAt.day);
      final prev = out[day] ?? (taken: 0, total: 0);
      final counted = d.effectiveStatus(now) == DoseStatus.taken;
      out[day] = (taken: prev.taken + (counted ? 1 : 0), total: prev.total + 1);
    }
    return out;
  }
}
