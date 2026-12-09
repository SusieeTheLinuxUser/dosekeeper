import 'package:flutter/services.dart';

import '../data/database.dart';
import 'backup_bridge.dart';
import 'backup_format.dart';

/// Automatic daily backups to a folder the user picked.
///
/// Runs whenever the Today screen refreshes -- app open, resume, and after every
/// change -- rather than on a background timer. That is enough to never miss data:
/// the database only ever changes while the app's Dart side is running (alarm-screen
/// taps wait natively until the next open, and are drained into the database before
/// this runs), so a backup taken at each of those moments is always current. Each run
/// rewrites that day's file, so there is one file per day and earlier days' files are
/// untouched snapshots.
class BackupService {
  BackupService._();
  static final BackupService instance = BackupService._();

  /// Daily files kept; older ones are deleted. Two weeks of history to fall back on.
  static const keepDays = 14;

  final _db = DoseDatabase.instance;

  /// Why the last automatic backup failed, or null if it worked (or hasn't run).
  /// Shown on the Today screen: a backup that quietly stopped working is worse than
  /// none, for the same reason an alarm that quietly doesn't ring is.
  String? lastError;

  /// One consistent read of everything (see [DoseDatabase.consistentSnapshot]):
  /// a PRN log saved while the snapshot runs must not reference a medication
  /// this snapshot missed -- encode/decode would reject the file and the backup
  /// would fail.
  Future<Backup> snapshot({DateTime? now}) async {
    final snap = await _db.consistentSnapshot();
    return Backup(
      exportedAt: now ?? DateTime.now(),
      medications: snap.medications,
      doses: snap.doses,
      prnLogs: snap.prnLogs,
    );
  }

  /// Writes today's backup file and prunes old ones. Returns the folder status
  /// afterwards; does nothing if no folder is chosen.
  ///
  /// Never writes an empty database: right after a reinstall the app is empty, and
  /// pointing it back at the old backup folder must not overwrite today's real backup
  /// with nothing before the user has had the chance to restore it.
  Future<BackupFolderStatus> backUp({DateTime? now}) {
    // One at a time: the Today screen and the backup page can both trigger one, and
    // two concurrent writes to the same file could interleave into a corrupt backup.
    final run = _running.then((_) => _backUp(now: now));
    _running = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<void> _running = Future.value();

  Future<BackupFolderStatus> _backUp({DateTime? now}) async {
    final status = await BackupBridge.status();
    if (!status.enabled) return status;

    final at = now ?? DateTime.now();
    // ONE read transaction for medications and dose rows: a restore committing
    // between two separate reads could mix restored medications with the old doses,
    // and that mixed snapshot must not overwrite today's backup. The parsed doses and
    // the raw row count also come from the same read, so a background sync inserting
    // a valid dose mid-backup can't make the count larger and falsely report damage.
    final data = await _db.readSnapshot();

    // A damaged dose row (fromRow skips what it can't parse) would be silently omitted
    // from the snapshot: no encode/decode error, just a backup that lacks a stored dose.
    // That breaks the "a backup never misses data" contract, so refuse to replace
    // today's file and say so, like an unrestorable row below. Checked before the
    // empty-snapshot return too: with no medications and only damaged dose rows the
    // snapshot looks empty, but those rows are still stored doses a backup must not
    // drop. Display and scheduling queries keep skipping the damaged row.
    if (data.doses.length < data.doseRowCount) {
      lastError = '${data.doseRowCount - data.doses.length} damaged dose row(s) could not be '
          "backed up. Today's backup file was left unchanged. The rows stay in the "
          'database, but are left out of backups and app lists.';
      throw FormatException(lastError!);
    }

    final snap = Backup(
      exportedAt: at,
      medications: data.medications,
      doses: data.doses,
    );
    if (snap.isEmpty) return status;

    // A written backup must restore. A hand-edited row can read back with no
    // usable times or days (Medication.fromRow skips what it can't parse), and
    // restore rejects that file whole -- so check before overwriting today's
    // file, and say what's wrong instead. encode() is inside the check too: a
    // time outside 00:00..23:59 can't be written faithfully and throws there.
    final String encoded;
    try {
      encoded = snap.encode();
      Backup.decode(encoded);
    } on FormatException catch (e) {
      lastError = "a medication can't be restored from a backup (${e.message}). "
          'Open it, fix its times and days, and save it.';
      throw FormatException(lastError!);
    }

    try {
      await BackupBridge.write(Backup.fileNameFor(at), encoded);
      lastError = null;
    } on PlatformException catch (e) {
      lastError = e.message ?? e.code;
      rethrow;
    }

    // Pruning is housekeeping: if it fails, today's backup still exists.
    try {
      for (final name in Backup.toPrune(await BackupBridge.list(), keep: keepDays)) {
        await BackupBridge.delete(name);
      }
    } on PlatformException {
      // Leaves an extra old file behind; harmless.
    }
    return BackupBridge.status();
  }

  /// [backUp] for the automatic path: failures are recorded in [lastError] for the
  /// Today screen instead of thrown, so a broken backup never breaks the alarms'
  /// refresh.
  Future<BackupFolderStatus?> backUpQuietly() async {
    try {
      return await backUp();
    } on PlatformException catch (e) {
      lastError = e.message ?? e.code;
      return null;
    } on FormatException {
      return null; // lastError already says what is wrong
    }
  }
}
