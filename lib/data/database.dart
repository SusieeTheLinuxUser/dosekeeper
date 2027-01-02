import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/medication.dart';

/// Local SQLite store. Everything lives on-device; there is no server and no account.
class DoseDatabase {
  DoseDatabase._();
  static final DoseDatabase instance = DoseDatabase._();

  static const _version = 5;

  Database? _db;

  Future<Database> get database async => _db ??= await _open();

  Future<Database> _open() async {
    final path = p.join(await getDatabasesPath(), 'dosekeeper.db');
    final options = OpenDatabaseOptions(
      // The app and the background sync share one connection, and it outlives them both. A
      // transaction still open on it can be an older build's failed restore that closed before it
      // could undo it. Undo it now, or all that is saved from here on would be lost with it.
      // Android finishes any batch still running first.
      rollbackActiveTransactionOnOpen: true,
      onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
      // Not sqflite's version, onCreate and onUpgrade: those are one transaction of many calls
      // to Android, which can end this program between two of them (a new system font is enough).
      // The transaction then stayed open until the process ended, and so did the loading circle.
      //
      // This is one call, and Android always finishes it. Each statement is saved on its own and
      // can run again, with the version last: if the phone dies halfway, the next open goes on.
      onOpen: (db) async {
        final oldVersion = await db.getVersion();
        if (oldVersion == _version) return;
        final batch = db.batch();
        batch.execute('''
          CREATE TABLE IF NOT EXISTS medications (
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
            max_per_24h INTEGER,
            active_changed_at INTEGER
          )
        ''');
        batch.execute('''
          CREATE TABLE IF NOT EXISTS doses (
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
        batch.execute(
          'CREATE INDEX IF NOT EXISTS idx_doses_scheduled ON doses (scheduled_at)',
        );
        batch.execute('''
          CREATE TABLE IF NOT EXISTS prn_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            medication_id INTEGER NOT NULL,
            taken_at INTEGER NOT NULL,
            FOREIGN KEY (medication_id) REFERENCES medications (id) ON DELETE CASCADE
          )
        ''');
        batch.execute(
          'CREATE INDEX IF NOT EXISTS idx_prn_logs_taken ON prn_logs (taken_at)',
        );
        batch.execute(
          'CREATE INDEX IF NOT EXISTS idx_prn_logs_med_taken ON prn_logs (medication_id, taken_at)',
        );

        // Every step must also work on a file that already has its change. An older build that
        // opens this file lowers its version but keeps what was added, and adding it twice would
        // fail every open after that: no list, no sync, no alarms.
        Future<void> addColumn(String table, String column, String type) async {
          final columns = await db.rawQuery('PRAGMA table_info($table)');
          // No table yet? Then the statement above makes it, with this column.
          if (columns.isEmpty || columns.any((c) => c['name'] == column)) return;
          batch.execute('ALTER TABLE $table ADD COLUMN $column $type');
        }

        // v1 -> v2: fired_at records when an alarm actually rang, independent of what
        // the user did about it. Lets a missed dose be attributed to "never fired"
        // (a real bug) vs. "fired and was ignored" (not a bug), instead of a mystery.
        if (oldVersion < 2) await addColumn('doses', 'fired_at', 'INTEGER');
        // v2 -> v3: soft delete. Deleting a medication used to hard-delete the row,
        // and ON DELETE CASCADE took its whole dose history with it -- while the
        // confirm dialog promised the history was kept.
        if (oldVersion < 3) {
          await addColumn('medications', 'deleted', 'INTEGER NOT NULL DEFAULT 0');
        }
        // v3 -> v4: as-needed (PRN) medications. Additive only: new columns with
        // defaults and a new table (above) for hand-logged PRN doses. Existing rows read
        // as plain scheduled medications with no limits, and prn_logs starts empty.
        if (oldVersion < 4) {
          await addColumn('medications', 'as_needed', 'INTEGER NOT NULL DEFAULT 0');
          await addColumn('medications', 'min_gap_minutes', 'INTEGER');
          await addColumn('medications', 'max_per_24h', 'INTEGER');
        }
        // v4 -> v5: when a medication was last paused or resumed.
        if (oldVersion < 5) await addColumn('medications', 'active_changed_at', 'INTEGER');

        batch.execute('PRAGMA user_version = $_version');
        try {
          await batch.apply(noResult: true);
        } on DatabaseException {
          // The app and the background sync can get here together. The second one to add a
          // column fails, but by then the first one has done it all.
          if (await db.getVersion() != _version) rethrow;
        }
      },
    );
    return databaseFactory.openDatabase(path, options: options);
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
    final row = med.toRow();
    if (med.id == null) return db.insert('medications', row);
    // An edit never pauses, resumes or deletes. The editor can hold a copy from before one
    // of those, and saving it back would silently leave a resumed medication without alarms.
    row.removeWhere((column, _) => const {'active', 'active_changed_at', 'deleted'}.contains(column));
    await db.update('medications', row, where: 'id = ?', whereArgs: [med.id]);
    return med.id!;
  }

  /// Pauses or resumes a medication as of [at]. False when there was nothing to change:
  /// it already was, or it has been deleted.
  Future<bool> setMedicationActive(int id, bool active, DateTime at) async {
    final db = await database;
    final value = active ? 1 : 0;
    return await db.update(
          'medications',
          {'active': value, 'active_changed_at': at.millisecondsSinceEpoch},
          where: 'id = ? AND deleted = 0 AND active != ?',
          whereArgs: [id, value],
        ) >
        0;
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

  /// New slots and moves must land together. Either half alone hides the clock change
  /// from the next sync, which can then create a second dose beside a snoozed one.
  Future<void> saveDoseChanges(int medicationId, Iterable<DateTime> times,
      List<Dose> open, Duration? jump) async {
    // One row per destination. A move keeps its id even if the same slot was requested twice.
    final slots = <int, Dose?>{
      for (final at in times) at.millisecondsSinceEpoch: null,
      for (final d in open) d.scheduledAt.subtract(jump!).millisecondsSinceEpoch: d,
    };
    if (slots.isEmpty) return;
    final rows = [
      for (final MapEntry(key: at, value: dose) in slots.entries)
        dose == null
            ? '(NULL, NULL, $at)'
            : '(${dose.id!}, ${dose.scheduledAt.millisecondsSinceEpoch}, $at)',
    ];
    final db = await database;
    // One statement: on a full phone a separate ROLLBACK can undo a Taken from the
    // other engine on this same connection. Read answers and fired times here too.
    // REPLACE must only replace the moving dose itself. Start at free slots, then
    // follow the slots those moves free up, in order. A blocked chain never starts.
    await db.execute('''
      INSERT OR REPLACE INTO doses (id, medication_id, scheduled_at, status, actioned_at, fired_at)
      WITH RECURSIVE
        plan(id, old_at, new_at) AS (VALUES ${rows.join(', ')}),
        valid AS (
          SELECT p.*, d.actioned_at, d.fired_at
          FROM plan p LEFT JOIN doses d ON d.id = p.id
          WHERE p.id IS NULL OR
            (d.medication_id = $medicationId AND d.status = 'pending' AND d.scheduled_at = p.old_at)
        ),
        ready AS (
          SELECT v.*, 0 AS depth FROM valid v
          WHERE NOT EXISTS (SELECT 1 FROM doses
                            WHERE medication_id = $medicationId AND scheduled_at = v.new_at)
          UNION ALL
          SELECT v.*, r.depth + 1 FROM valid v JOIN ready r ON v.new_at = r.old_at
          WHERE v.id IS NOT NULL
        )
      SELECT id, $medicationId, new_at, 'pending', actioned_at, fired_at FROM ready ORDER BY depth
    ''');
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

  /// The medications that are on, and every dose from [from] on. One batch, like
  /// [consistentSnapshot]: a restore can't land between the two. For the home-screen widget.
  Future<({List<Medication> medications, List<Dose> doses})> activeDosesFrom(DateTime from) async {
    final batch = (await database).batch()
      ..query('medications', where: 'active = 1 AND deleted = 0')
      ..query(
        'doses',
        where: 'scheduled_at >= ?',
        whereArgs: [from.millisecondsSinceEpoch],
        orderBy: 'scheduled_at',
      );
    final [meds, doses] = [
      for (final rows in await batch.apply()) (rows as List).cast<Map<String, Object?>>(),
    ];
    return (
      medications: meds.map(Medication.fromRow).toList(),
      doses: doses.map(Dose.fromRow).whereType<Dose>().toList(),
    );
  }

  Future<Dose?> dose(int id) async {
    final db = await database;
    final rows = await db.query('doses', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Dose.fromRow(rows.first);
  }

  Future<Medication?> medication(int id) async {
    final db = await database;
    final rows =
        await db.query('medications', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Medication.fromRow(rows.first);
  }

  /// Removes a dose row outright, rather than marking it skipped -- for a dose that
  /// should never have existed in the first place (its medication's schedule no longer
  /// includes that time/day), not one a real decision was made about.
  Future<void> deleteDose(int id) async {
    final db = await database;
    await db.delete('doses', where: 'id = ?', whereArgs: [id]);
  }

  /// A sync can answer a dose or move it without changing its id. Check both
  /// in the delete itself, even if the caller just read the row.
  Future<int> deleteDoseIfPending(int id, DateTime scheduledAt) async {
    final db = await database;
    return db.delete(
      'doses',
      where: 'id = ? AND status = ? AND scheduled_at = ?',
      whereArgs: [id, DoseStatus.pending.name, scheduledAt.millisecondsSinceEpoch],
    );
  }

  /// False if the row disappeared or no longer accepts this answer. Check and
  /// write together: a sync can replace the dose between a read and an update.
  Future<bool> setDoseStatus(int doseId, DoseStatus status,
      {DateTime? at,
      bool onlyIfPending = false,
      DoseStatus? ifStatus,
      DateTime? ifActionedAt,
      bool matchObserved = false}) async {
    final db = await database;
    final changed = await db.update(
      'doses',
      {
        'status': status.name,
        'actioned_at': (at ?? DateTime.now()).millisecondsSinceEpoch,
      },
      // A replayed native action must not overwrite a later Today correction.
      // A History correction instead matches the answer the user saw: the phone
      // clock can move backward, and that must not look like a newer answer.
      where: [
        'id = ?',
        if (onlyIfPending) 'status = ?',
        if (ifStatus != null) 'status = ?',
        if (matchObserved && ifActionedAt == null) 'actioned_at IS NULL',
        if (matchObserved && ifActionedAt != null) 'actioned_at = ?',
        if (!matchObserved && at != null) '(actioned_at IS NULL OR actioned_at <= ?)',
      ].join(' AND '),
      whereArgs: [
        doseId,
        if (onlyIfPending) DoseStatus.pending.name,
        if (ifStatus != null) ifStatus.name,
        if (matchObserved && ifActionedAt != null) ifActionedAt.millisecondsSinceEpoch,
        if (!matchObserved && at != null) at.millisecondsSinceEpoch,
      ],
    );
    return changed == 1;
  }

  /// Undo of a Taken/Skip tap: back to pending, but only while the dose still holds
  /// [from] -- an answer that landed since (the alarm screen, a second tap) is newer
  /// and must not be overwritten. False when nothing was reverted.
  Future<bool> revertDoseToPending(int doseId, {required DoseStatus from}) async {
    final db = await database;
    return await db.update(
          'doses',
          {'status': DoseStatus.pending.name, 'actioned_at': null},
          where: 'id = ? AND status = ?',
          whereArgs: [doseId, from.name],
        ) >
        0;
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

  /// Whether this database had dose [id] once, and a restore or a changed schedule deleted it.
  /// False for an id higher than any it has used: Android starts a new file when this one is
  /// damaged, and then the alarms from before are all the user has left.
  Future<bool> doseWasDeleted(int id) async {
    final db = await database;
    final rows = await db.rawQuery(
        "SELECT 1 FROM sqlite_sequence WHERE name = 'doses' AND seq >= ? "
        'AND NOT EXISTS (SELECT 1 FROM doses WHERE id = ?)',
        [id, id]);
    return rows.isNotEmpty;
  }

  /// Dose ids survive moves (even INSERT OR REPLACE), never a restore. Before
  /// cancellation, only queue the original slot. An earlier move kept its alarm.
  Future<void> rememberAlarmRetry(int id, {DateTime? beforeCancelling}) async {
    final batch = (await database).batch();
    batch.execute('CREATE TABLE IF NOT EXISTS alarm_retries (id INTEGER PRIMARY KEY)');
    batch.execute('''DELETE FROM alarm_retries WHERE NOT EXISTS
        (SELECT 1 FROM doses WHERE doses.id = alarm_retries.id AND status = 'pending')''');
    batch.execute(
      'INSERT OR IGNORE INTO alarm_retries '
      "SELECT id FROM doses WHERE id = ? AND status = 'pending' "
      '${beforeCancelling == null ? '' : 'AND scheduled_at = ?'}',
      [id, if (beforeCancelling != null) beforeCancelling.millisecondsSinceEpoch],
    );
    await batch.apply(noResult: true);
  }

  Future<Set<int>> alarmRetries() async {
    final db = await database;
    final table = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='alarm_retries'");
    if (table.isEmpty) return {};
    final rows = await db.rawQuery('''SELECT r.id FROM alarm_retries r
        JOIN doses d ON d.id = r.id WHERE d.status = 'pending' ''');
    return {for (final row in rows) row['id'] as int};
  }

  Future<void> forgetAlarmRetry(int id) async {
    await (await database).delete('alarm_retries', where: 'id = ?', whereArgs: [id]);
  }

  /// Only a restore creates this queue. A crash or failed cancel leaves the
  /// old ids available for the next sync, even though their doses are gone.
  Future<List<int>> _leftByRestore() async {
    final db = await database;
    final table = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='restore_cancellations'");
    if (table.isEmpty) return [];
    return [for (final row in await db.query('restore_cancellations')) row['id'] as int];
  }

  /// Not a dose in that queue, their ids start at 1: the restore was from a folder the user had
  /// just picked, which still has to become the backup folder. An older build takes this for one
  /// more alarm to cancel, and finds none.
  static const _pickedFolder = 0;

  Future<List<int>> restoredAlarmCancellations() async =>
      (await _leftByRestore())..remove(_pickedFolder);

  Future<bool> restoredFolderWaits() async => (await _leftByRestore()).contains(_pickedFolder);

  Future<void> restoredFolderConfirmed() => acknowledgeCancellations([_pickedFolder]);

  Future<void> acknowledgeCancellations(List<int> ids) async {
    if (ids.isEmpty) return;
    final batch = (await database).batch();
    for (final id in ids) {
      batch.delete('restore_cancellations', where: 'id = ?', whereArgs: [id]);
    }
    await batch.apply(noResult: true); // No transaction, see [_open].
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

  // --- as-needed (PRN) logs ---

  /// Records one hand-logged dose of an as-needed medication at [takenAt] (the
  /// exact time, not a slot). Returns the new row's id, for undo.
  Future<int> insertPrnLog(int medicationId, DateTime takenAt) async {
    final db = await database;
    return db.insert(
      'prn_logs',
      PrnLog(medicationId: medicationId, takenAt: takenAt).toRow(),
    );
  }

  /// Removes a hand-logged dose (undo from the Today snackbar, or deleting a wrong
  /// entry from the History page).
  Future<void> deletePrnLog(int id) async {
    final db = await database;
    await db.delete('prn_logs', where: 'id = ?', whereArgs: [id]);
  }

  /// The same history for both the usage line and the limit check. A medicine can
  /// switch back and forth. Never copy a scheduled answer into the log: History
  /// can still change it, and two distinct doses can share a timestamp.
  Future<PrnUsage> prnUsage(Medication med, DateTime now) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT taken_at, NULL AS scheduled_at FROM prn_logs WHERE medication_id = ?
      UNION ALL
      SELECT actioned_at, scheduled_at FROM doses WHERE medication_id = ? AND status = ?
    ''', [med.id!, med.id!, DoseStatus.taken.name]);
    // A backup can omit the mark time. Allow a day for travel and early or late
    // answers beyond both limits. Never pass the scheduled time off as a mark.
    const day = Duration(days: 1);
    final gap = Duration(minutes: med.minGapMinutes ?? 0);
    final cutoff = now.subtract((gap > day ? gap : day) + day).millisecondsSinceEpoch;
    final times = <DateTime>[];
    var hasUntimedDose = false;
    for (final row in rows) {
      final at = row['taken_at'];
      final slot = row['scheduled_at'];
      if (at == null && slot is int && slot >= -8640000000000000 && slot < cutoff) {
        hasUntimedDose = true;
        continue;
      }
      if (at is! int || at < -8640000000000000 || at > 8640000000000000) {
        throw FormatException(slot != null
            ? 'A dose marked Taken has no readable answer time.'
            : 'A damaged as-needed log could not be read.');
      }
      times.add(DateTime.fromMillisecondsSinceEpoch(at));
    }
    return (times: times, hasUntimedDose: hasUntimedDose);
  }

  /// All logs of one as-needed medication, newest first. [since] limits the query
  /// to a window (e.g. the last 24h) without loading older history.
  Future<List<PrnLog>> prnLogsForMedication(int medicationId,
      {DateTime? since}) async {
    final db = await database;
    final rows = await db.query(
      'prn_logs',
      where: since == null
          ? 'medication_id = ?'
          : 'medication_id = ? AND taken_at >= ?',
      whereArgs: since == null
          ? [medicationId]
          : [medicationId, since.millisecondsSinceEpoch],
      orderBy: 'taken_at DESC',
    );
    return rows.map(PrnLog.fromRow).toList();
  }

  /// Every PRN log ever recorded, newest first -- for backups and the History page.
  Future<List<PrnLog>> allPrnLogs() async {
    final db = await database;
    final rows = await db.query('prn_logs', orderBy: 'taken_at DESC');
    return rows.map(PrnLog.fromRow).toList();
  }

  /// Medications (deleted included), all doses and all PRN logs from ONE call, so a
  /// backup snapshot is one consistent state: a PRN log written while the snapshot
  /// runs can never end up referencing a medication the same snapshot didn't read
  /// (which encode/decode would reject, failing the backup).
  /// Count the raw dose rows in that same read so backups can detect skipped rows.
  ///
  /// Not a transaction: that is several calls, and closing the app between two of them leaves
  /// the database locked until the process ends. This runs after every change, so that would
  /// happen sooner or later. (A restore, the one other writer it must not see half of, runs in
  /// the app too, and there this waits for it.)
  Future<({
    List<Medication> medications,
    List<Dose> doses,
    int doseRowCount,
    List<PrnLog> prnLogs,
  })> consistentSnapshot() async {
    final batch = (await database).batch()
      ..query('medications', orderBy: 'name COLLATE NOCASE')
      ..query('doses', orderBy: 'scheduled_at')
      ..query('prn_logs', orderBy: 'taken_at DESC');
    final [meds, doses, logs] = [
      for (final rows in await batch.apply()) (rows as List).cast<Map<String, Object?>>(),
    ];
    return (
      medications: meds.map(Medication.fromRow).toList(),
      doses: doses.map(Dose.fromRow).whereType<Dose>().toList(),
      doseRowCount: doses.length,
      prnLogs: logs.map(PrnLog.fromRow).toList(),
    );
  }

  /// Replaces all medications, doses and PRN logs with [meds], [doses] and
  /// [prnLogs], atomically: either the restore lands completely or the old data
  /// is left exactly as it was.
  ///
  /// Everything gets a fresh id (doses and PRN logs are re-pointed at their
  /// medication's new id). AUTOINCREMENT never reuses an id, so nothing restored
  /// can collide with a native alarm or an undrained alarm-screen outcome still
  /// keyed by an old dose id.
  ///
  /// One call to Android saves everything, including the old alarms to cancel and
  /// with [fromPickedFolder] the folder to switch to. Only temporary cleanup follows.
  Future<void> replaceAll(
    List<Medication> meds,
    List<Dose> doses,
    List<PrnLog> prnLogs, {
    bool fromPickedFolder = false,
  }) async {
    final db = await database;
    // The background sync uses the same connection but its own queue. If an explicit
    // transaction fails, it can read half a restore or save a Taken before our ROLLBACK.
    // Stage only in temporary tables. The last statement fires a trigger, so SQLite
    // commits or undoes ALL live changes before it can run anyone else's next call.
    void dropStaging(Batch batch) {
      // Dropping the request table also removes its trigger.
      for (final table in ['restore_request', 'restore_meds', 'restore_doses', 'restore_logs']) {
        batch.execute('DROP TABLE IF EXISTS temp.$table');
      }
    }

    final batch = db.batch();
    dropStaging(batch); // Android may have closed the app before the last cleanup.
    batch.execute('CREATE TABLE IF NOT EXISTS restore_cancellations (id INTEGER PRIMARY KEY)');
    const medFields = 'name, dosage, times_of_day, days_of_week, active, notes, deleted, '
        'as_needed, min_gap_minutes, max_per_24h, active_changed_at';
    const doseFields = 'scheduled_at, status, actioned_at, fired_at';
    batch.execute('CREATE TEMP TABLE restore_meds (id, $medFields)');
    batch.execute('CREATE TEMP TABLE restore_doses (medication_id, $doseFields)');
    batch.execute('CREATE TEMP TABLE restore_logs (medication_id, taken_at)');
    batch.execute('CREATE TEMP TABLE restore_request (base INTEGER)');

    // Number medicines from one in staging. Read the actual high-water mark only
    // when swapping, so even a medicine added meanwhile cannot have its id reused.
    final newIds = <int?, int>{};
    for (final (index, med) in meds.indexed) {
      newIds[med.id] = index + 1;
      batch.insert('restore_meds', med.copyWith(id: index + 1).toRow());
    }
    for (final d in doses) {
      final id = newIds[d.medicationId];
      if (id == null) continue;
      batch.insert('restore_doses', d.toRow()
        ..remove('id')
        ..['medication_id'] = id);
    }
    for (final log in prnLogs) {
      final id = newIds[log.medicationId];
      if (id == null) continue;
      batch.insert('restore_logs', log.toRow()
        ..remove('id')
        ..['medication_id'] = id);
    }

    // Remember raw pending ids (including unreadable rows and snoozes) and the
    // folder switch together with the replacement. Nothing is cancelled on failure.
    batch.execute('''
      CREATE TEMP TRIGGER apply_restore AFTER INSERT ON temp.restore_request BEGIN
        INSERT OR IGNORE INTO restore_cancellations SELECT id FROM doses WHERE status = 'pending';
        ${fromPickedFolder ? 'INSERT OR IGNORE INTO restore_cancellations VALUES ($_pickedFolder);' : ''}
        DELETE FROM prn_logs;
        DELETE FROM doses;
        DELETE FROM medications;
        INSERT INTO medications (id, $medFields)
          SELECT NEW.base + id, $medFields FROM restore_meds;
        INSERT OR IGNORE INTO doses (medication_id, $doseFields)
          SELECT NEW.base + medication_id, $doseFields FROM restore_doses ORDER BY rowid;
        INSERT INTO prn_logs (medication_id, taken_at)
          SELECT NEW.base + medication_id, taken_at FROM restore_logs;
      END
    ''');
    batch.execute('INSERT INTO temp.restore_request '
        "SELECT coalesce(max(seq), 0) FROM main.sqlite_sequence WHERE name = 'medications'");
    try {
      await batch.apply(noResult: true);
    } finally {
      // A cleanup error must neither hide a failed swap nor report a committed one as failed.
      try {
        final cleanup = db.batch();
        dropStaging(cleanup);
        await cleanup.apply(noResult: true);
      } catch (_) {
        // Temporary tables also disappear when the connection closes.
      }
    }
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

  /// Every pending dose of one medication, any time -- used to reconcile a
  /// medication that became as-needed: ALL its pending rows must go, not just
  /// the ones inside the current horizon window.
  Future<List<Dose>> pendingDosesForMedication(int medicationId) async {
    final db = await database;
    final rows = await db.query(
      'doses',
      where: 'medication_id = ? AND status = ?',
      whereArgs: [medicationId, DoseStatus.pending.name],
      orderBy: 'scheduled_at',
    );
    return rows.map(Dose.fromRow).whereType<Dose>().toList();
  }

  /// Doses still in the future, used to arm native alarms.
  Future<List<Dose>> upcomingPendingDoses(DateTime now, DateTime until) async =>
      (await pendingDoseRowsBetween(now, until))
          .map(Dose.fromRow)
          .whereType<Dose>()
          .toList();

  /// Raw pending dose rows in [from, to), ONE query. Callers that need BOTH the
  /// parsed doses and the unreadable rows' ids (orphan reconciliation) must derive
  /// them from this single result: two separate queries can straddle a concurrent
  /// restore's commit and disagree -- the id-only read would then return the
  /// restore's fresh ids and their alarms would be cancelled.
  Future<List<Map<String, Object?>>> pendingDoseRowsBetween(DateTime from, DateTime to) async {
    final db = await database;
    return db.query(
      'doses',
      where: 'scheduled_at >= ? AND scheduled_at < ? AND status = ?',
      whereArgs: [
        from.millisecondsSinceEpoch,
        to.millisecondsSinceEpoch,
        DoseStatus.pending.name,
      ],
      orderBy: 'scheduled_at',
    );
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
