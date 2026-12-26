import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:intl/intl.dart';

import '../data/database.dart';
import '../models/medication.dart';
import '../services/backup_bridge.dart';
import '../services/csv.dart';
import '../services/scheduler.dart';
import 'medications_page.dart' show MedicationsPageState;
import 'today_page.dart' show doseLook;

/// One line of the history: a scheduled [dose] or a logged as-needed one ([log]).
typedef _Entry = ({DateTime at, Medication med, Dose? dose, PrnLog? log});

/// Past doses by day, newest first: taken, skipped, missed and as-needed. A wrong
/// answer can be changed here, and a logged as-needed dose deleted.
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, required this.scheduler, this.onChanged});
  final DoseScheduler scheduler;
  final VoidCallback? onChanged;

  @override
  State<HistoryPage> createState() => HistoryPageState();
}

class HistoryPageState extends State<HistoryPage> {
  final _db = DoseDatabase.instance;
  // ponytail: the whole history in memory (a few thousand rows a year). Load it by
  // month if that ever gets slow.
  List<_Entry> _entries = [];
  int? _medId; // the filter; null shows every medication
  bool _loading = true;
  // Why the last load failed, or null. A failed load must not look like an empty
  // history -- that reads as the data being gone when it is only unread.
  String? _loadError;
  // Shown above the list: what could not be stored or read this time.
  List<String> _warnings = [];
  // A change still being saved or passed on to the alarms: the next one has to wait, or the
  // first could put its own answer or alarm back over it.
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    final warnings = <String>[];
    try {
      // Today's sync may still be busy storing an answer given on the alarm screen:
      // without this, a dose just taken could read as missed here.
      await widget.scheduler.applyPendingAlarmActions();
    } catch (e, st) {
      debugPrint('History: storing alarm answers failed: $e\n$st');
      warnings.add("An answer from the alarm screen couldn't be saved yet, so a dose below may "
          'be listed wrong. Pull down to try again.');
    }
    try {
      await _load(warnings);
    } catch (e, st) {
      debugPrint('History refresh failed: $e\n$st');
      if (!mounted) return;
      setState(() {
        _loadError = "Couldn't load your history. Tap Retry to try again.";
        _loading = false;
      });
    }
  }

  Future<void> _load(List<String> warnings) async {
    final now = DateTime.now();
    // Deleted medications too: their history is kept.
    final meds = {
      for (final m in await _db.medications(includeDeleted: true)) m.id: m,
    };
    var logs = const <PrnLog>[];
    try {
      logs = await _db.allPrnLogs();
    } on FormatException catch (e) {
      // One damaged row must not hide the scheduled doses too.
      warnings.add('${e.message} As-needed doses are left out below.');
    }
    final entries = <_Entry>[
      for (final d in await _db.allDoses())
        // Unanswered and still due is not history yet: Today shows those.
        if (meds[d.medicationId] case final med?
            when d.effectiveStatus(now) != DoseStatus.pending)
          (at: d.scheduledAt, med: med, dose: d, log: null),
      for (final l in logs)
        if (meds[l.medicationId] case final med?)
          (at: l.takenAt, med: med, dose: null, log: l),
    ]..sort((a, b) {
        final newest = b.at.compareTo(a.at);
        return newest != 0 ? newest : a.med.name.compareTo(b.med.name);
      });
    if (!mounted) return;
    setState(() {
      _entries = entries;
      _warnings = warnings;
      _loadError = null;
      _loading = false;
      // A restore gives new ids, and deleting the last entry hides the medicine.
      // Keep the old id and the filter comes back by itself when it has an entry again.
      if (_medId != null && !entries.any((e) => e.med.id == _medId)) {
        _medId = null;
      }
    });
  }

  Future<void> _change(Dose dose, DoseStatus to) {
    final answered = to == DoseStatus.taken || to == DoseStatus.skipped;
    // Captured once: a Retry must still match the answer that was on screen,
    // not the clock. A newer Taken that landed meanwhile then stays, and a
    // phone clock that moved backward can still correct the dose.
    final now = DateTime.now();
    final previous = dose.actionedAt;
    // Stored times are whole milliseconds. A correction in the same millisecond,
    // or after the clock moved back, must still be strictly later, or a late
    // native answer with the old time can overwrite it (the write allows equals).
    final at = previous != null &&
            now.millisecondsSinceEpoch <= previous.millisecondsSinceEpoch
        ? DateTime.fromMillisecondsSinceEpoch(previous.millisecondsSinceEpoch + 1)
        : now;
    return _save(
      () => switch (to) {
        DoseStatus.taken =>
          widget.scheduler.markTaken(dose.id!, at: at, observed: dose),
        DoseStatus.skipped =>
          widget.scheduler.markSkipped(dose.id!, at: at, observed: dose),
        // Back to unanswered: missed again, or still due and then re-armed by the sync.
        _ => widget.scheduler.undoMark(dose.id!, dose.status),
      },
      silence: answered ? dose.id : null,
      reopened: to == DoseStatus.pending ? dose.id : null,
    );
  }

  Future<void> _deleteLog(_Entry e) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Delete ${e.med.name}, ${DateFormat('d MMM HH:mm').format(e.at)}?'),
        content: const Text(
          'It will no longer count towards any limits you set for this medication. '
          "This can't be undone.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _save(() async {
        await widget.scheduler.undoPrnLog(e.log!.id!);
        return true;
      });
    }
  }

  /// Writes one correction, then brings the alarms, this list and Today in line with it.
  /// [silence] is a dose that is answered now: past its 2 h grace it is listed as missed
  /// here while a snooze can still be armed for it, and that must not ring any more.
  /// [reopened] is one put back to unanswered while still due: it leaves this list.
  /// Retry runs it all again, but without [write] once that is stored: a newer answer may
  /// have come in since.
  Future<void> _save(Future<bool> Function() write, {int? silence, int? reopened}) async {
    if (_saving || !mounted) return;
    setState(() => _saving = true);
    // The Retry of an earlier change must not put that one back over this one.
    ScaffoldMessenger.of(context).clearSnackBars();
    try {
      await _saveAndSync(write, silence: silence, reopened: reopened);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveAndSync(Future<bool> Function() write,
      {int? silence, int? reopened}) async {
    void say(String text, {Future<bool> Function()? retry}) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(text),
        persist: false,
        duration: const Duration(seconds: 6),
        action: retry == null
            ? null
            : SnackBarAction(
                label: 'Retry',
                onPressed: () => _save(retry, silence: silence, reopened: reopened),
              ),
      ));
    }

    final bool stored;
    try {
      stored = await write();
    } catch (e, st) {
      debugPrint('Saving a history change failed: $e\n$st');
      say("Couldn't save the change.", retry: write);
      return;
    }
    if (!stored) {
      // A newer answer won, or the row is gone. Say so first: a refresh rebuilds
      // the list, and the message must not wait on that.
      say('The dose was answered again since, so that answer stays.');
      await refresh();
      return;
    }
    var alarmsUpdated = true;
    if (silence != null) {
      try {
        // On a Retry it may be unanswered again, with its alarm back on.
        if ((await _db.dose(silence))?.status != DoseStatus.pending) {
          await widget.scheduler.silence(silence);
        }
      } catch (e, st) {
        debugPrint('Cancelling the dose alarm failed: $e\n$st');
        alarmsUpdated = false;
      }
    }
    await refresh();
    alarmsUpdated = await widget.scheduler.syncAfterChange() && alarmsUpdated;
    widget.onChanged?.call();
    if (!alarmsUpdated) {
      say("Change saved, but alarms couldn't be updated.", retry: () async => true);
    } else if (reopened != null && !_entries.any((e) => e.dose?.id == reopened)) {
      // Still listed would mean a newer answer stayed, and no alarm is on.
      say('Not taken yet. Its alarm is on again.');
    }
  }

  /// What the filter lets through: the entries of [medId], or all of them if it is null.
  List<_Entry> _shown(int? medId) => [
        for (final e in _entries)
          if (medId == null || e.med.id == medId) e,
      ];

  /// Saves the list as a CSV file, where the user wants it. [medId] is what the filter is set
  /// to, and [which] says so in words.
  Future<void> _export(int? medId, String which) async {
    final confirmed = await MedicationsPageState.confirm(
      context,
      'Export this list?',
      [
        'Saves this list ($which) as a CSV file: a table you can open in a spreadsheet app or '
            'give to your doctor.',
        'Anyone who opens the file can read your medication names.',
        "It is not a backup: DoseKeeper can't restore from it.",
        if (_warnings.isNotEmpty)
          'Some doses may be missing or wrong. The note above the list says why.',
      ].join('\n\n'),
      'Save as…',
    );
    if (!confirmed || !mounted) return;
    final now = DateTime.now();
    final day = DateFormat('yyyy-MM-dd');
    final time = DateFormat('HH:mm');
    String result;
    try {
      final saved = await BackupBridge.saveCsv(
        'dosekeeper-history-${day.format(now)}.csv',
        csvFile([
          // "Current": the app doesn't keep the dosage a medication had back then.
          ['Date', 'Time', 'Medication', 'Current dosage', 'Type', 'Status', 'Marked at'],
          // Not the list from before the dialog: an alarm may have been answered since.
          for (final e in _shown(medId))
            [
              day.format(e.at),
              time.format(e.at),
              csvText(_medName(e.med)),
              csvText(e.med.dosage),
              e.dose == null ? 'As needed' : 'Scheduled',
              doseLook(e.dose?.effectiveStatus(now) ?? DoseStatus.taken).$3,
              if (e.dose?.actionedAt case final at?) '${day.format(at)} ${time.format(at)}' else '',
            ],
        ], await BackupBridge.csvSeparator()),
      );
      if (!saved) return; // backed out of Android's dialog
      result = 'File saved.';
    } catch (e, st) {
      debugPrint('Exporting the history failed: $e\n$st');
      result = "Couldn't save the file. If one is there, don't use it. "
          '(${e is PlatformException ? e.message : e})';
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result), duration: const Duration(seconds: 6)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_loadError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_loadError!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(onPressed: refresh, child: const Text('Retry')),
          ],
        ),
      );
    }

    // Only medications with history, so a filter never shows an empty page. If the
    // chosen one is gone (a restore gives new ids), fall back to all.
    final meds = {for (final e in _entries) e.med.id: e.med}.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final medId = meds.any((m) => m.id == _medId) ? _medId : null;
    final shown = _shown(medId);

    return Column(
      children: [
        for (final warning in _warnings)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(warning, style: const TextStyle(color: Colors.orange)),
          ),
        if (meds.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: DropdownButton<int?>(
              isExpanded: true,
              itemHeight: null, // room for two lines of large text
              value: medId,
              items: [
                const DropdownMenuItem(child: Text('All medications')),
                for (final m in meds)
                  DropdownMenuItem(
                    value: m.id,
                    child: Text(_name(m), maxLines: 2, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (id) => setState(() => _medId = id),
            ),
          ),
        if (shown.isNotEmpty)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              // The default gets smaller with large text, down to the edge of the screen.
              style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 16)),
              onPressed: _saving
                  ? null
                  : () => _export(
                      medId, medId == null ? 'all medications' : 'only ${_name(shown[0].med)}'),
              icon: const Icon(Icons.download),
              label: const Text('Export'),
            ),
          ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: refresh,
            child: ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: shown.isEmpty ? 1 : shown.length,
              itemBuilder: (context, i) {
                if (shown.isEmpty) {
                  return const Padding(
                    padding: EdgeInsets.only(top: 60),
                    child: Text('No past doses yet', textAlign: TextAlign.center),
                  );
                }
                final e = shown[i];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (i == 0 || !DateUtils.isSameDay(shown[i - 1].at, e.at))
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
                        child: Semantics(
                          header: true,
                          child: Text(
                            DateFormat('EEEE, d MMMM yyyy').format(e.at),
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                      ),
                    _tile(e),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  static String _medName(Medication m) => m.deleted ? '${m.name} (deleted)' : m.name;

  static String _name(Medication m) => [
        _medName(m),
        if (m.dosage.isNotEmpty) m.dosage,
      ].join('  ·  ');

  Widget _tile(_Entry e) {
    final time = DateFormat('HH:mm').format(e.at);
    final dose = e.dose;
    if (dose == null) {
      return Card(
        child: ListTile(
          leading: const Icon(Icons.medication_liquid, size: 30),
          title: Text(_name(e.med)),
          subtitle: Text('$time · taken as needed'),
          trailing: IconButton(
            tooltip: 'Delete this entry',
            icon: const Icon(Icons.delete_outline),
            onPressed: _saving ? null : () => _deleteLog(e),
          ),
        ),
      );
    }

    final now = DateTime.now();
    final status = dose.effectiveStatus(now);
    final (color, icon, label) = doseLook(status);
    final at = dose.actionedAt;
    // "marked", not "taken at": a dose corrected days later wasn't taken then.
    final marked = at == null
        ? ''
        : ', marked ${DateFormat(DateUtils.isSameDay(at, e.at) ? 'HH:mm' : 'd MMM HH:mm').format(at)}';
    final unrung = status == DoseStatus.missed && dose.firedAt == null
        ? ' (alarm may not have rung)'
        : '';
    // What this dose is without an answer: missed, or still due.
    final unanswered = Dose(medicationId: dose.medicationId, scheduledAt: dose.scheduledAt)
        .effectiveStatus(now);
    return Card(
      child: ListTile(
        leading: Icon(icon, color: color, size: 30),
        title: Text(_name(e.med)),
        subtitle: Text('$time · $label$marked$unrung'),
        trailing: PopupMenuButton<void>(
          tooltip: 'Change this entry',
          enabled: !_saving,
          icon: const Icon(Icons.edit_outlined),
          itemBuilder: (_) => [
            for (final to in [
              DoseStatus.taken,
              DoseStatus.skipped,
              // Missed: not for a dose from the pause it is in now, the next sync would delete
              // the entry. Still due: only while the medication has an alarm for it.
              if (unanswered == DoseStatus.missed
                  ? !e.med.dueInPause(dose.scheduledAt)
                  : e.med.coversSlot(dose.scheduledAt))
                unanswered,
            ])
              if (to != status)
                PopupMenuItem(
                  // Not the button's onSelected: that belongs to whichever dose is in this
                  // place by now. An alarm answered while the menu is open moves the list.
                  onTap: () => _change(dose, to),
                  child: Text(to == DoseStatus.pending
                      ? 'Not taken yet'
                      : 'Change to ${doseLook(to).$3.toLowerCase()}'),
                ),
          ],
        ),
      ),
    );
  }
}
