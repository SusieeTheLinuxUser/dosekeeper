import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../models/medication.dart';
import '../services/backup_bridge.dart';
import '../services/backup_format.dart';
import '../services/backup_service.dart';
import '../services/scheduler.dart';

/// Choose the backup folder, back up now, or restore from a backup file.
class BackupPage extends StatefulWidget {
  const BackupPage({super.key, required this.scheduler});
  final DoseScheduler scheduler;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  final _service = BackupService.instance;
  BackupFolderStatus? _status;
  // null = the last read failed: unknown must not look like "off".
  bool? _googleBackup;
  bool _busy = false;
  // Back waits for this: with the page gone, nobody would see how the restore ended.
  bool _restoring = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    var status = const BackupFolderStatus();
    try {
      status = await BackupBridge.status();
    } on PlatformException catch (e) {
      // status() is io-wrapped natively, so a picked folder the provider can no
      // longer read (deleted, unmounted) throws backup_io. Leaving _status null
      // would spin forever -- exactly when the user needs this page to fix
      // backups. Render as "off": every button stays reachable and reports its
      // own failure through _run.
      debugPrint('backupStatus failed: ${e.message ?? e.code}');
    }
    bool? googleBackup;
    try {
      googleBackup = await BackupBridge.googleBackupEnabled();
    } on PlatformException catch (e) {
      // The second unguarded await would leave _status null and the page on a
      // spinner forever -- and leave _busy stuck after any _run, whose finally
      // awaits _load. Stay unknown (null), not off: an "off" switch would tell
      // the user Android stopped copying their data when it may not have.
      debugPrint('googleBackupEnabled failed: ${e.message ?? e.code}');
    }
    if (mounted) {
      setState(() {
        _status = status;
        _googleBackup = googleBackup;
      });
    }
  }

  /// Runs [work] with the buttons disabled, reporting any failure instead of
  /// swallowing it.
  Future<void> _run(Future<void> Function() work) async {
    setState(() => _busy = true);
    try {
      await work();
    } on PlatformException catch (e) {
      _toast('Failed: ${e.message ?? e.code}');
    } on FormatException catch (e) {
      _toast(e.message);
    } catch (e, st) {
      // A failure that is neither of the above -- a sqflite error during a
      // restore's write, say -- used to escape unhandled: no toast, and the
      // page sat there as if the tap had been lost. debugPrint keeps the
      // cause findable; the specific branches keep their native messages.
      debugPrint('Backup action failed: $e\n$st');
      _toast('Failed. Try again.');
    } finally {
      await _load();
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _chooseFolder() => _run(() async {
        // The folder of an earlier restore may still wait to be switched to. Picked now, this
        // one would take its place, and be switched to before the user has answered.
        await _service.confirmRestoredFolder();
        // The picked folder stays *pending* until an explicit confirm, so any exit
        // without an answer (backed out, page closed, error -- the pick itself
        // included) leaves the old folder active and automatic backups untouched.
        // The finally discards it.
        var confirmed = false;
        try {
          final name = await BackupBridge.pickFolder();
          if (name == null) return; // backed out of the picker
          // Picking a folder that already holds backups is what someone does after a
          // reinstall. Offer the restore *before* the first backup can overwrite
          // today's file with whatever is on the phone now.
          final existing =
              Backup.newestFirst(await BackupBridge.list(pending: true));
          // Asked until answered: cancelling the restore's own confirmation comes back
          // here instead of counting as "keep".
          var skippedUnreadable = false;
          var answeredKeep = false;
          while (existing.isNotEmpty) {
            if (!mounted) return; // nobody to ask: don't write over what is there
            final restore = await _askRestoreFromFolder(existing.first);
            if (restore == null) {
              return; // Cancel: finally discards the pending folder
            }
            if (restore != true) {
              answeredKeep = true; // an explicit "keep this phone's data" answer
              break;
            }
            // One damaged or unreadable file must not abort the whole pick: the
            // finally below would discard the pending folder, and the user could
            // not even reach "keep this phone's data" from this attempt. Say why
            // and offer the next-oldest file instead. (A failed _restore below
            // still aborts on purpose: then no automatic backup may overwrite
            // the file being restored.)
            final Backup backup;
            try {
              backup = Backup.decode(
                  await BackupBridge.read(existing.first, pending: true));
            } catch (e) {
              _toast("Couldn't read ${existing.first}: $e");
              existing.removeAt(0);
              skippedUnreadable = true;
              continue;
            }
            // Confirmed once the data is replaced but before the restore's own backup:
            // that backup lands in this folder, the old folder's file for today keeps
            // the pre-restore data, and a failed restore leaves this folder unconfirmed
            // so no automatic backup can overwrite the file being restored.
            final result = await _restore(backup, fromPickedFolder: true);
            if (result == null) return; // Failed. Discard the pick without asking again.
            confirmed = result;
            if (confirmed) return;
          }
          // Candidates ran out after unreadable files and the user never answered
          // "keep": a Restore answer must not silently become a Keep that confirms
          // the folder and overwrites today's file there with this phone's data.
          // Require an explicit Keep confirmation; if the page is gone, return so
          // the finally discards the pending folder and nothing in it is touched.
          if (skippedUnreadable && !answeredKeep) {
            if (!mounted) return;
            if (await _askKeepAfterUnreadable() != true) return;
          }
          await BackupBridge.confirmFolder();
          confirmed = true;
          // Drain alarm-screen and notification answers first: a backup that
          // still lists a dose as pending would restore the wrong record.
          // A failed acknowledgement leaves the native answer for retry; the
          // file only needs the answers that are already stored.
          try {
            await widget.scheduler
                .applyPendingAlarmActions(requireAcknowledgement: false);
          } catch (e, st) {
            debugPrint('Storing answers before the first folder backup failed: $e\n$st');
            _toast("Backups will be saved to $name, but today's file was left "
                'unchanged: the latest answers could not be stored.');
            return;
          }
          await _service.backUp();
          _toast('Backups will be saved to $name');
        } finally {
          if (!confirmed) await BackupBridge.discardFolder();
        }
      });

  Future<bool?> _askRestoreFromFolder(String newest) => showDialog<bool>(
        context: context,
        // Dismissing must not fall through to the overwrite branch: one of the two
        // buttons has to be the answer.
        barrierDismissible: false,
        // The system Back button would otherwise return null, the same as "keep".
        builder: (ctx) => PopScope(
          canPop: false,
          child: AlertDialog(
          scrollable: true,
          title: const Text('This folder has backups'),
          content: Text(
            'The newest is from ${Backup.dayOf(newest)}.\n\n'
            'Restore it? Or keep what is on this phone now, and back that up from '
            'here on (this replaces today\'s backup file, if there is one).',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Keep this phone\'s data'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Restore'),
            ),
          ],
          ),
        ),
      );

  /// After every offered backup proved unreadable, only an explicit "Keep"
  /// may confirm the picked folder and start backing up into it (which replaces
  /// today's file there). Cancel -- or dismissing -- leaves the pending folder
  /// to be discarded by the caller's finally.
  Future<bool?> _askKeepAfterUnreadable() => showDialog<bool>(
        context: context,
        // Dismissing must not fall through to the overwrite branch.
        barrierDismissible: false,
        builder: (ctx) => PopScope(
          canPop: false,
          child: AlertDialog(
            scrollable: true,
            title: const Text('No readable backups'),
            content: const Text(
              'None of the backup files in this folder could be read.\n\n'
              "Keep what is on this phone now, and back that up from here on "
              "(this replaces today's backup file, if there is one)?",
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text("Keep this phone's data"),
              ),
            ],
          ),
        ),
      );

  Future<void> _backUpNow() => _run(() async {
        // Same drain as Today: a Taken on the missed-dose notification is still
        // only native until it is stored. Arming can fail afterwards; the file
        // only needs the answers.
        try {
          await widget.scheduler
              .applyPendingAlarmActions(requireAcknowledgement: false);
        } catch (e, st) {
          debugPrint('Storing answers before Back up now failed: $e\n$st');
          _toast("Today's backup was left unchanged: the latest answers "
              'could not be stored.');
          return;
        }
        final before = await _service.snapshot();
        if (before.isEmpty) {
          _toast('Nothing to back up yet');
          return;
        }
        final status = await _service.backUp();
        if (!status.enabled) {
          _toast('Backups are off. Choose a folder.');
          return;
        }
        _toast('Backed up');
      });

  Future<void> _restoreFromFile() => _run(() async {
        final raw = await BackupBridge.pickFile();
        if (raw == null) return; // backed out
        await _restore(Backup.decode(raw));
      });

  /// Confirms, then replaces everything. Always confirmed: a restore overwrites every
  /// medication and all history currently on the phone. True once restored,
  /// false on Cancel, null if the replacement failed and the pick must stop.
  Future<bool?> _restore(Backup backup, {bool fromPickedFolder = false}) async {
    final taken = backup.doses.where((d) => d.status == DoseStatus.taken).length;
    if (!mounted) return false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Replace everything with this backup?'),
        content: Text(
          'Backup from ${DateFormat('d MMM yyyy, HH:mm').format(backup.exportedAt)}:\n'
          '${backup.medications.length} medication(s), '
          '${backup.doses.length} dose record(s), $taken taken, '
          '${backup.prnLogs.length} as-needed log(s).\n\n'
          'All medications and history currently on this phone will be replaced.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Restore'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return false;

    setState(() => _restoring = true);
    try {
      await widget.scheduler.restore(backup, fromPickedFolder: fromPickedFolder);
    } on DatabaseException catch (e) {
      if (e.getResultCode() != 13) rethrow; // SQLITE_FULL
      _toast('Storage is full. Restore stopped. Your data and alarms were kept. '
          'Free up space and try again.');
      return null;
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
    // restore() continues past a refused alarm per dose (so one failure can't leave the
    // rest unarmed), so say so here instead of claiming the alarms were re-armed.
    final refused = widget.scheduler.unarmedAlarms;
    final oldAlarms = widget.scheduler.uncancelledOrphans;
    // A sync failure after the replacement committed (a full disk in materialise or
    // _armAlarms) means that run did not arm everything: never claim "Alarms re-armed"
    // then -- say the alarms couldn't be fully updated and where to retry.
    final syncFailed = widget.scheduler.lastRestoreSyncError != null;
    await _service.backUpQuietly(answersUndrained: syncFailed); // confirms a picked folder first
    // Any post-replacement sync failure (arming pass, materialise, OR the
    // cancellation-queue read/cancels) means this restore did not fully update
    // the alarms -- and old alarms of the replaced schedule may still be armed.
    // A failed queue READ counts no refusals, so uncancelledOrphans stays 0 even
    // when every old alarm is still set: say "old alarms may still ring" ALWAYS
    // here, and keep only the refused-alarm count optional. That toast wins over
    // the refusal-only ones below.
    if (syncFailed) {
      final extra = refused > 0 ? '; Android refused $refused new alarm(s)' : '';
      _toast('Restored ${backup.medications.length} medication(s), but alarms couldn\'t be '
          'fully updated (old alarms may still ring$extra). Open Today and tap Retry.');
      return true;
    }
    if (oldAlarms > 0) {
      final extra = refused > 0 ? ' Android refused $refused new alarm(s).' : '';
      _toast('Restored, but old alarms may still ring.$extra Refresh Today to retry.');
      return true;
    }
    _toast(refused == 0
        ? 'Restored ${backup.medications.length} medication(s). Alarms re-armed.'
        : 'Restored ${backup.medications.length} medication(s), but Android refused '
            '$refused alarm${refused == 1 ? '' : 's'} — those doses won\'t ring. '
            'Retry from the warning on the Today screen.');
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final last = status?.lastBackupAt;
    return PopScope(
      canPop: !_restoring,
      child: Scaffold(
      appBar: AppBar(title: const Text('Backup & restore')),
      body: status == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: ListTile(
                    leading: Icon(
                      status.enabled ? Icons.cloud_done_outlined : Icons.cloud_off,
                      color: status.enabled ? const Color(0xFF6EE7A8) : Colors.orange,
                    ),
                    title: Text(status.enabled
                        ? 'Backing up to "${status.folderName}"'
                        : 'Backups are off'),
                    subtitle: Text(last == null
                        ? 'No backup yet'
                        : 'Last backup ${DateFormat('d MMM, HH:mm').format(last)}'),
                  ),
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: _busy ? null : _chooseFolder,
                  icon: const Icon(Icons.folder_open),
                  label: Text(status.enabled ? 'Change folder' : 'Choose backup folder'),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _busy || !status.enabled ? null : _backUpNow,
                  icon: const Icon(Icons.backup_outlined),
                  label: const Text('Back up now'),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _restoreFromFile,
                  icon: const Icon(Icons.restore),
                  label: const Text('Restore from a backup file'),
                ),
                const SizedBox(height: 16),
                if (_googleBackup == null)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Android\'s Google backup'),
                    subtitle: const Text('Couldn\'t read this setting.'),
                    trailing: TextButton(
                      onPressed: _busy ? null : _load,
                      child: const Text('Retry'),
                    ),
                  )
                else
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Android\'s Google backup'),
                  subtitle: const Text(
                    'Optional, and separate from the folder above. Lets Android copy '
                    'your medications and history to your Google account. Google '
                    'backup must also be on in your phone\'s settings, and Android '
                    'decides when it runs. Turning this off stops new copies, and '
                    'also Android\'s phone-to-phone transfer; it can\'t delete a copy '
                    'Google already has.',
                  ),
                  value: _googleBackup!,
                  onChanged: (on) async {
                    try {
                      await BackupBridge.setGoogleBackupEnabled(on);
                    } catch (e, st) {
                      // The switch keeps its stored value: a save that
                      // failed must not read as saved (debugPrint keeps the
                      // cause findable).
                      debugPrint(
                          'Saving the Google-backup switch failed: $e\n$st');
                      _toast('Failed. Try again.');
                      return;
                    }
                    if (mounted) setState(() => _googleBackup = on);
                  },
                ),
                const SizedBox(height: 16),
                Text(
                  'DoseKeeper saves one backup file per day in the folder you choose, '
                  'updated every time the app opens or you change something. The last '
                  '${BackupService.keepDays} days are kept.\n\n'
                  'Pick a folder like Documents, not one inside the app: it survives '
                  'uninstalling DoseKeeper, and you can copy it to a computer. After a '
                  'reinstall, choose the same folder again to restore.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
      ),
    );
  }
}
