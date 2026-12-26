import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../data/database.dart';
import 'backup_bridge.dart';
import 'backup_format.dart';

/// Automatic daily backups to a folder the user picked.
///
/// Runs whenever the Today screen refreshes -- app open, resume, and after every
/// change -- rather than on a background timer. Alarm-screen taps are drained into the
/// database before this runs, so the file is current at each of those moments. A sync
/// with the app closed changes the database too (a Taken, say) but writes no backup:
/// that reaches the file when the app is next opened. Each run rewrites that day's
/// file, so there is one file per day and earlier days' files are untouched snapshots.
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
    // A damaged dose row (fromRow skips what it can't parse) would be silently omitted
    // from the snapshot: no encode/decode error, just a backup that lacks a stored dose.
    // That breaks the "a backup never misses data" contract, so refuse to replace
    // today's file and say so, like an unrestorable row below. Checked before the
    // empty-snapshot return too: with no medications and only damaged dose rows the
    // snapshot looks empty, but those rows are still stored doses a backup must not
    // drop. Display and scheduling queries keep skipping the damaged row.
    if (snap.medications.any((m) =>
        m.scheduleUnreadable || m.limitsUnreadable || m.flagsUnreadable)) {
      lastError = "a medication row could not be read faithfully. "
          "Today's backup file was left unchanged. Open the medicine, check its "
          'schedule, pause and limits, and save it.';
      throw FormatException(lastError!);
    }
    if (snap.doses.length < snap.doseRowCount) {
      lastError = '${snap.doseRowCount - snap.doses.length} damaged dose row(s) could not be '
          "backed up. Today's backup file was left unchanged. The rows stay in the "
          'database, but are left out of backups and app lists.';
      throw FormatException(lastError!);
    }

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

  /// Switches to the folder the user picked and restored from, if a restore left that to do.
  /// Until then the old folder is still set, and a backup would put the restored data over
  /// today's file there: the last copy of what was on this phone. So it comes before every
  /// backup, and not in the page that restores: Android can close that one at any moment.
  ///
  /// Whoever asks meanwhile waits for the same switch. A second one could reach Android after the
  /// user has picked yet another folder, and switch to that before they said "restore" or "keep".
  Future<void> confirmRestoredFolder() =>
      _confirming ??= _confirmRestoredFolder().whenComplete(() => _confirming = null);

  Future<void>? _confirming;

  Future<void> _confirmRestoredFolder() async {
    if (!await _db.restoredFolderWaits()) return;
    await BackupBridge.confirmFolder();
    await _db.restoredFolderConfirmed();
  }

  Future<BackupFolderStatus> _backUp({DateTime? now}) async {
    await confirmRestoredFolder();
    final status = await BackupBridge.status();
    if (!status.enabled) return status;

    final at = now ?? DateTime.now();
    final snap = await snapshot(now: at);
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
    // A restore went through since the first line: this may be its data, but the folder is still
    // the old one. The restore makes its own backup, or the next start does.
    if (await _db.restoredFolderWaits()) return status;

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
  /// refresh. Every failure type is caught, not just the expected two: a sqflite
  /// error from the snapshot transaction (full disk) or an unexpected channel
  /// error escaping into the Today load would replace the whole dose list with
  /// "Couldn't load today's doses", while the doses are fine and the alarms armed.
  ///
  /// [answersUndrained] is set by the caller when its sync() failed before the
  /// native alarm-screen answers were drained into the database: a snapshot taken
  /// now could omit them, so today's recovery file must NOT be replaced (the
  /// guarantee at the top of this class -- taps are drained before every export --
  /// would break, and a restore from the file could not recover answers that exist
  /// only on this phone). The skip is recorded in [lastError]; the folder status is
  /// still returned so the caller renders it correctly.
  Future<BackupFolderStatus?> backUpQuietly({bool answersUndrained = false}) async {
    if (answersUndrained) {
      lastError = "today's backup file was left unchanged: the alarm refresh failed "
          'before queued alarm-screen answers were imported, and a snapshot taken '
          'now could omit them. It runs again on the next refresh.';
      try {
        await confirmRestoredFolder();
        return await BackupBridge.status();
      } on PlatformException catch (e) {
        lastError = e.message ?? e.code;
        return null;
      } catch (e, st) {
        debugPrint('backup status failed: $e\n$st');
        lastError = '$e';
        return null;
      }
    }
    try {
      return await backUp();
    } on PlatformException catch (e) {
      lastError = e.message ?? e.code;
      return null;
    } on FormatException catch (e) {
      lastError = e.message;
      return null;
    } catch (e, st) {
      debugPrint('Automatic backup failed: $e\n$st');
      lastError = '$e';
      return null;
    }
  }
}
