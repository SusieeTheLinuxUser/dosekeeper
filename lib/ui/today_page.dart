import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../data/database.dart';
import '../models/medication.dart';
import '../services/alarm_bridge.dart';
import '../services/backup_service.dart';
import '../services/scheduler.dart';
import 'adherence_grid.dart';
import 'backup_page.dart';

class TodayPage extends StatefulWidget {
  const TodayPage({super.key, required this.scheduler, this.onUndo, this.now = DateTime.now});
  final DoseScheduler scheduler;

  /// After an Undo: its snackbar can also be tapped from the History tab.
  final VoidCallback? onUndo;

  /// The clock that decides which doses to show. A test sets it to just after midnight.
  final DateTime Function() now;

  @override
  State<TodayPage> createState() => TodayPageState();
}

class TodayPageState extends State<TodayPage> {
  final _db = DoseDatabase.instance;
  // Today's doses, and last evening's that can still be due: build() keeps the two apart.
  List<({Dose dose, Medication med})> _items = [];
  // Active as-needed medications with all their Taken times, for the
  // "As needed" section: the "Took one" buttons and their usage subtitles.
  List<({Medication med, PrnUsage usage})> _prn = [];
  // Shown too: a pause someone forgot about means no alarms and nothing else to notice.
  List<Medication> _paused = [];
  // Medications with a "Took one" tap still in flight. A second tap in that
  // window must not run its limit check against the stale log list (it could
  // log past a limit without the warning), so the button is disabled until
  // the in-flight log has landed.
  final Set<int> _prnBusy = {};
  final Map<int, Object> _answering = {};
  bool _loading = true;
  // Why the last refresh failed, or null if it worked (or hasn't run). A failed
  // load must not spin forever, and must not claim the doses are gone.
  String? _loadError;
  bool _exactOk = true;
  int _unarmed = 0;
  int _uncancelled = 0;
  bool _batteryOk = true;
  bool _notificationsOk = true;
  bool _fullScreenOk = true;
  bool _alarmChannelOk = true;
  bool _bootRearmOk = true;
  // Battery *level*, distinct from _batteryOk (the optimisation whitelist).
  bool _batteryLevelOk = true;
  bool _backupsOn = true;
  String? _backupError;
  Map<DateTime, ({int taken, int total})> _adherence = {};

  /// Re-renders the "last taken … ago · N in last 24h" subtitles every minute, so
  /// they don't go stale while the app stays open (the tap itself re-checks with
  /// fresh data; only the displayed summary ages).
  Timer? _minuteTicker;
  // The calendar day _items/_prn/_adherence were loaded for. A tick that crosses
  // midnight reloads instead of rebuilding with yesterday's date-bounded data.
  DateTime? _loadedDay;

  bool get _newDay {
    final now = widget.now();
    return _loadedDay != null && _loadedDay != DateTime(now.year, now.month, now.day);
  }

  @override
  void initState() {
    super.initState();
    _minuteTicker = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!mounted) return;
      if (_newDay) {
        // The page stayed open across midnight: the dose list, PRN section and
        // adherence grid were queried with the previous day's bounds.
        refresh();
      } else {
        setState(() {});
      }
    });
    refresh();
  }

  @override
  void dispose() {
    _minuteTicker?.cancel();
    super.dispose();
  }

  Future<void> refresh() async {
    // Yesterday's doses must not stand under today's date: a tap would answer them.
    if (mounted && _newDay) {
      setState(() {
        _loading = true;
        _items = []; // so they don't come back when this load fails
      });
    }
    try {
      await _load();
    } catch (e, st) {
      // A failed load says so instead of spinning forever (no previous data) or
      // failing silently (previous data kept). It makes no claim that reminders
      // are set: the refused-alarm count may be unknown. debugPrint keeps the
      // cause findable -- the error is otherwise swallowed here.
      debugPrint('Today refresh failed: $e\n$st');
      if (!mounted) return;
      setState(() {
        _loadError = _storageWarning(e) ?? "Couldn't load today's doses. Tap Retry to try again.";
        _loading = false;
      });
    }
  }

  String? _storageWarning(Object error) =>
      error is DatabaseException && error.getResultCode() == 13 // SQLITE_FULL
          ? 'Storage is full. Answers may be missing and alarms may still use the old times. '
              'Check what you already took. Free up space and tap Retry.'
          : null;

  Future<void> _load() async {
    // sync() arms the alarms first and only then rethrows a failed pre-step (e.g.
    // a persistently failing answer acknowledgement on a full disk). That throw
    // must not blank the dose list: the doses are in the database and the alarms
    // are armed. Record the failure for the warning card and load the list as
    // stored -- the same way MedicationsPage treats a failed post-save sync
    // ("Change saved, but alarms couldn't be updated").
    String? syncError;
    try {
      await widget.scheduler.sync(); // applies alarm-screen/notification answers first
    } catch (e, st) {
      debugPrint('Today sync failed: $e\n$st');
      syncError = _storageWarning(e) ??
          "Couldn't finish the alarm refresh. The list below is as stored. "
          'Tap Retry to try again.';
    }

    final now = widget.now();
    final start = DateTime(now.year, now.month, now.day);
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    // From 2 h before midnight: just after it, last evening's doses can still be due.
    final doses = await _db.dosesBetween(start.subtract(Dose.missedAfter), tomorrow);

    final exact = await AlarmBridge.canScheduleExact();
    final battery = await AlarmBridge.isIgnoringBatteryOptimizations();
    final notifications = await AlarmBridge.hasNotificationPermission();
    final fullScreen = await AlarmBridge.canUseFullScreenIntent();
    final alarmChannelBlocked = await AlarmBridge.isAlarmChannelBlocked();
    final bootRearmStale = await AlarmBridge.bootRearmStale();
    final batteryLow = await AlarmBridge.isBatteryLow();
    // After sync, so the backup includes anything just drained from the alarm
    // screen -- but only when sync succeeded: a failed drain means queued native
    // answers are not in the database yet, and replacing today's recovery file
    // with that snapshot could omit them (backUpQuietly's answersUndrained).
    final backup = await BackupService.instance
        .backUpQuietly(answersUndrained: syncError != null);
    final adherence = await _db.dailyAdherence(
      DateTime(now.year, now.month, now.day - 26 * 7),
      tomorrow,
    );
    // One medication read AFTER the backup await: the scheduled filter below and
    // the as-needed list must not disagree about a medication that changed while
    // the backup was running (both sections would render it in the same frame).
    // medications() already excludes deleted meds; activeOnly adds active = 1.
    final meds = {for (final m in await _db.medications()) m.id: m};
    // Include scheduled doses marked Taken before the switch. The section shows when
    // each was last taken and how many were taken in the last 24h.
    final prn = <({Medication med, PrnUsage usage})>[];
    String? logError;
    for (final m in meds.values) {
      if (!m.active || !m.asNeeded || m.id == null) continue;
      try {
        prn.add((med: m, usage: await _db.prnUsage(m, now)));
      } on FormatException catch (e) {
        // Keep scheduled doses visible, but never offer "Took one" with incomplete history.
        logError = '${e.message} Affected medications are hidden from Today.';
      }
    }

    if (!mounted) return;
    // Midnight passed during this load: these are yesterday's doses by now.
    if (DateUtils.dateOnly(widget.now()) != start) return _load();
    setState(() {
      _loadedDay = start;
      _items = [
        for (final d in doses)
          // As-needed meds have no schedule: even a leftover pending row (e.g.
          // a cancel that failed during conversion cleanup) must never render
          // as a scheduled/missed dose tile here.
          if (meds[d.medicationId] != null && !meds[d.medicationId]!.asNeeded)
            (dose: d, med: meds[d.medicationId]!),
      ];
      _prn = prn;
      _paused = [for (final m in meds.values) if (!m.active) m];
      _exactOk = exact;
      _unarmed = widget.scheduler.unarmedAlarms;
      _uncancelled = widget.scheduler.uncancelledOrphans;
      _batteryOk = battery;
      _notificationsOk = notifications;
      _fullScreenOk = fullScreen;
      _alarmChannelOk = !alarmChannelBlocked;
      _bootRearmOk = !bootRearmStale;
      _batteryLevelOk = !batteryLow;
      // A failed status read counts as "on": the failure itself is shown instead.
      _backupsOn = backup?.enabled ?? true;
      _backupError = BackupService.instance.lastError;
      _adherence = adherence;
      // Both failures must show: a damaged as-needed log AND a failed alarm
      // refresh hide different things (the PRN section vs. alarm-screen
      // answers), and one must not mask the other.
      final errors = [logError, syncError].whereType<String>().toList();
      _loadError = errors.isEmpty ? null : errors.join('\n');
      _loading = false;
    });
  }

  Future<void> _setStatus(Dose dose, DoseStatus status) async {
    // The old buttons can still be on screen after the save. A second tap would
    // replace the first tap's confirmation and Undo with a failed-save message.
    final id = dose.id;
    if (id == null || _answering.containsKey(id)) return;
    final token = _answering[id] = Object();
    try {
      await _answerAndRefresh(dose, status);
    } finally {
      // Undo may already have let a new answer start while this one refreshed.
      if (identical(_answering[id], token)) _answering.remove(id);
    }
  }

  Future<void> _answerAndRefresh(Dose dose, DoseStatus status) async {
    final taking = status == DoseStatus.taken;
    String? message;
    var marked = false;
    try {
      marked = await widget.scheduler.answerPending(dose.id!, status);
      if (!marked) {
        message = "Couldn't mark the dose. It changed. Check the updated list.";
      }
    } catch (e, st) {
      debugPrint('Marking the dose failed: $e\n$st');
      message = "Couldn't mark the dose. Try again.";
    }
    if (marked) {
      // The order decides what the user must be told: if only this fails, the
      // mark above has landed, so the dose IS taken/skipped -- only its alarm
      // is in doubt.
      try {
        await widget.scheduler.silence(dose.id!);
      } catch (e, st) {
        debugPrint('Cancelling the dose alarm failed: $e\n$st');
        message = taking
            ? 'Marked as taken, but its alarm may still ring.'
            : 'Marked as skipped, but its alarm may still ring.';
      }
    }
    if (mounted && (message != null || marked)) {
      // Skip sits right next to Taken, and both turn the dose's alarm off: a mis-tap
      // must be undoable, or an upcoming dose would silently never ring.
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text(message ?? (taking ? 'Marked as taken.' : 'Marked as skipped.')),
          // An action snackbar persists by default and would hide every later message.
          persist: false,
          duration: const Duration(seconds: 6),
          action: marked
              ? SnackBarAction(label: 'Undo', onPressed: () => _undoMark(dose, status))
              : null,
        ));
    }
    await refresh(); // the tile shows the state that is actually stored
  }

  /// Puts a dose marked on this screen back to pending; the refresh's sync re-arms
  /// its alarm if it is still upcoming. Says so when nothing was undone: an answer
  /// that landed since (the alarm screen, a second tap) is newer and stays.
  Future<void> _undoMark(Dose dose, DoseStatus from) async {
    final token = _answering[dose.id];
    String? message;
    var failed = false;
    try {
      if (!await widget.scheduler.undoMark(dose.id!, from)) {
        message = 'The dose was answered again since, so that answer stays.';
      } else if (identical(_answering[dose.id], token)) {
        _answering.remove(dose.id);
      }
    } catch (e, st) {
      debugPrint('Undoing the mark failed: $e\n$st');
      message = "Couldn't undo.";
      failed = true; // the tile shows no buttons for an answered dose: retry here
    }
    if (mounted && message != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(message),
        persist: false,
        duration: const Duration(seconds: 6),
        action: failed
            ? SnackBarAction(label: 'Retry', onPressed: () => _undoMark(dose, from))
            : null,
      ));
    }
    widget.onUndo?.call();
    await refresh();
  }

  /// Logs one dose of an as-needed medication now. If one of its optional limits
  /// would be exceeded, a warning dialog asks first -- it never blocks: "Log
  /// anyway" logs, Cancel doesn't. The limits are the user's own settings, not
  /// medical advice. A successful log gets a snackbar with Undo for a few seconds.
  Future<void> _takePrn(Medication med) async {
    final medId = med.id;
    if (medId == null || !_prnBusy.add(medId)) return; // a log for this med is in flight
    // Rebuild so the button disables while the log is in flight.
    if (mounted) setState(() {});
    int? logId;
    DateTime? at;
    try {
      final now = DateTime.now();
      // Re-read the medication AND its dose history rather than trusting the
      // tile's snapshot: a dose logged in this session counts too (even if the
      // reload after it hasn't finished), and the limits may have been edited
      // since the page loaded. The limit check must use the current settings and
      // see every stored dose -- so if the reads fail, do NOT fall back to the
      // stale data: say so and log nothing (fail closed).
      final Medication? currentMed;
      final PrnUsage? usage;
      try {
        // An alarm-screen answer may still be waiting after a failed sync.
        await widget.scheduler.applyPendingAlarmActions(requireAcknowledgement: false);
        currentMed = await _db.medication(medId);
        usage = currentMed == null ? null : await _db.prnUsage(currentMed, now);
      } catch (e, st) {
        debugPrint('Reading the as-needed medication/logs failed: $e\n$st');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("Couldn't log the dose. Try again.")),
          );
        }
        return;
      }
      if (!mounted) return;
      // The med may have changed since the page loaded (converted to scheduled,
      // deactivated, deleted): only an active, non-deleted as-needed med may be
      // logged. Refresh the stale tile instead of inserting a log.
      if (currentMed == null ||
          usage == null ||
          !currentMed.asNeeded ||
          !currentMed.active ||
          currentMed.deleted) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("Couldn't log the dose. Try again.")),
          );
          unawaited(refresh());
        }
        return;
      }
      final warning = PrnLimits.warningFor(currentMed, usage.times, now);
      if (warning != null) {
        final logAnyway = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('Safety limit'),
            content: Text('$warning Log anyway?'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Log anyway'),
              ),
            ],
          ),
        );
        if (logAnyway != true) return;
      }
      try {
        // The limit check ran with the first tap's `now`; the log itself must use
        // the time the user actually confirmed ("Log anyway"), which can be much
        // later if the dialog stayed open -- otherwise the log is backdated and
        // the next gap check warns too late by the same amount.
        final insertAt = DateTime.now();
        logId = await widget.scheduler.logAsNeeded(medId, at: insertAt);
        at = insertAt;
      } catch (e, st) {
        // A tap that silently does nothing reads as a logged dose, and this is a
        // medication log -- say plainly that it didn't happen.
        debugPrint('Logging the as-needed dose failed: $e\n$st');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("Couldn't log the dose. Try again.")),
          );
        }
        return;
      }
    } finally {
      // Release the busy guard as soon as the insert has landed (or failed), so a
      // slow refresh (it includes the automatic backup) can't keep the button
      // disabled or delay the confirmation.
      _prnBusy.remove(medId);
      if (mounted) setState(() {});
    }
    if (!mounted) return;
    // Confirmation + Undo right after the local insert succeeds -- not after the
    // refresh, which waits on the backup folder and can be slow. (logId/at are
    // set on every path that reaches here; the early returns above exit.)
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Logged ${med.name} at ${DateFormat('HH:mm').format(at)}'),
      duration: const Duration(seconds: 4),
      persist: false, // with an action it would persist and hide later messages
      action: SnackBarAction(
        label: 'Undo',
        onPressed: () => _undoPrnLog(logId!),
      ),
    ));
    // Refresh in the background: the subtitle then shows the stored state, but
    // the confirmation above must not wait on it (the refresh includes the
    // automatic backup, which can be slow).
    unawaited(refresh());
  }

  /// Removes a just-logged PRN dose. If the delete fails, the snackbar offers a
  /// Retry that runs the same deletion again -- the Undo action has been
  /// consumed by then, and without a retry the mistaken log would have no
  /// correction path left.
  Future<void> _undoPrnLog(int logId) async {
    try {
      await widget.scheduler.undoPrnLog(logId);
    } catch (e, st) {
      debugPrint('Undoing the as-needed log failed: $e\n$st');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          persist: false,
          duration: const Duration(seconds: 6),
          content: const Text("Couldn't undo. Try again."),
          action: SnackBarAction(
            label: 'Retry',
            onPressed: () => _undoPrnLog(logId),
          ),
        ));
      }
      return;
    }
    widget.onUndo?.call();
    await refresh();
  }

  Future<void> _openBackups() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => BackupPage(scheduler: widget.scheduler)),
    );
    await refresh();
  }

  /// Runs a warning card's Fix action, then refreshes either way. A failed fix
  /// attempt (an OEM build without the settings screen, a native error) must
  /// not skip the refresh or escape unhandled: the card stays, honestly
  /// showing the state is still wrong, and the refresh re-reads it in case
  /// the fix worked.
  Future<void> _fixThenRefresh(Future<void> Function() fix) async {
    try {
      await fix();
    } catch (e, st) {
      debugPrint('Fix action failed: $e\n$st');
    }
    await Future<void>.delayed(const Duration(seconds: 1));
    await refresh();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());

    final now = widget.now();
    final midnight = DateUtils.dateOnly(now);
    final today = [for (final i in _items) if (!i.dose.scheduledAt.isBefore(midnight)) i];
    // Last evening's doses get a place of their own: under today's date they would pass for
    // tonight's. Each stays for its 2 h, snoozed or not, then History has it. One answered
    // before midnight is done, but an answer given now must not make the row vanish at the tap.
    final lastEvening = [
      for (final i in _items)
        if (i.dose.scheduledAt.isBefore(midnight) &&
            !now.isAfter(i.dose.scheduledAt.add(Dose.missedAfter)) &&
            !(i.dose.actionedAt?.isBefore(midnight) ?? false))
          i,
    ];
    Widget tile(({Dose dose, Medication med}) item) => _DoseTile(
          key: ValueKey(item.dose.id), // or a tap could end on the row that moves into its place
          dose: item.dose,
          med: item.med,
          now: now,
          onTaken: () => _setStatus(item.dose, DoseStatus.taken),
          onSkip: () => _setStatus(item.dose, DoseStatus.skipped),
        );
    final warnings = <Widget>[
      // A refresh failed after doses were already loaded: keep them (the data is
      // still in state) and put the failure above them. With nothing loaded yet
      // the error is the body instead, further down.
      if (_loadError != null && _items.isNotEmpty)
        _Warning(
          text: _loadError!,
          actionLabel: 'Retry',
          onAction: refresh,
        ),
      if (!_notificationsOk)
        _Warning(
          text: 'Notifications are off. Alarms won\'t appear on the lockscreen '
              'and backup alarms may be silent.',
          actionLabel: 'Fix',
          onAction: () =>
              _fixThenRefresh(AlarmBridge.requestNotificationPermission),
        ),
      if (_notificationsOk && !_fullScreenOk)
        _Warning(
          text: 'Full-screen alarms are off. The alarm will ring but won\'t take '
              'over the lockscreen.',
          actionLabel: 'Fix',
          onAction: () =>
              _fixThenRefresh(AlarmBridge.openFullScreenIntentSettings),
        ),
      // The channel itself can be off or lowered even with permission granted and the
      // app-level full-screen switch on: the ringing notification (and the lockscreen
      // takeover riding on it) is then silently dropped, so say so while it can be fixed.
      if (!_alarmChannelOk)
        _Warning(
          text: 'The "Medication alarms" channel is off or too low. The alarm will '
              'ring but won\'t take over the lockscreen.',
          actionLabel: 'Fix',
          onAction: () =>
              _fixThenRefresh(AlarmBridge.openAlarmChannelSettings),
        ),
      // The phone restarted and Android never told the app (OEM "auto-launch" off), so
      // no alarm rang until the app was opened. Stays until a restart's re-arm runs.
      if (!_bootRearmOk)
        _Warning(
          text: 'DoseKeeper wasn\'t allowed to start after the last restart, so '
              'alarms were off until now. Allow it to auto-launch or run in the '
              'background.',
          actionLabel: 'Fix',
          onAction: () => _fixThenRefresh(AlarmBridge.openAppDetails),
        ),
      // A refused alarm never rings, and nothing else would say so until the dose is
      // already missed.
      if (_uncancelled > 0)
        _Warning(
          text: 'Some old alarms could not be cancelled and may still ring.',
          actionLabel: 'Retry',
          onAction: refresh,
        ),
      if (_unarmed > 0)
        _Warning(
          text: _unarmed == 1
              ? 'Android refused 1 alarm. That dose won\'t ring.'
              : 'Android refused $_unarmed alarms. Those doses won\'t ring.',
          actionLabel: 'Retry',
          onAction: refresh,
        ),
      if (!_exactOk)
        _Warning(
          text: 'Exact alarms are blocked. Alarms may not ring on time.',
          actionLabel: 'Fix',
          onAction: () => _fixThenRefresh(AlarmBridge.openExactAlarmSettings),
        ),
      if (!_batteryOk)
        _Warning(
          text: 'Battery optimisation is on. Android may kill alarms.',
          actionLabel: 'Fix',
          onAction: () =>
              _fixThenRefresh(AlarmBridge.requestIgnoreBatteryOptimizations),
        ),
      // Losing all data to one uninstall is how backups came to exist -- treat
      // "no backups" as a real risk, same as the alarm-path warnings above.
      if (!_backupsOn)
        _Warning(
          text: 'Backups are off. Reinstalling or resetting the phone would '
              'erase your medications and history.',
          actionLabel: 'Set up',
          onAction: _openBackups,
        ),
      if (_backupsOn && _backupError != null)
        _Warning(
          text: 'Automatic backup failed: $_backupError',
          actionLabel: 'Fix',
          onAction: _openBackups,
        ),
      if (!_batteryLevelOk)
        _Warning(
          text: 'Battery is low. Plug in your phone so alarms can keep ringing.',
          actionLabel: 'Settings',
          onAction: () => _fixThenRefresh(AlarmBridge.openBatterySettings),
        ),
    ];

    return RefreshIndicator(
      onRefresh: refresh,
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        children: [
          ...warnings,
          if (warnings.isNotEmpty) const SizedBox(height: 8),
          if (lastEvening.isNotEmpty) ...[
            Text(
              DateFormat("'Yesterday', d MMMM").format(lastEvening.first.dose.scheduledAt),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            ...lastEvening.map(tile),
            const SizedBox(height: 12),
          ],
          Text(
            DateFormat('EEEE, d MMMM').format(now),
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 16),
          AdherenceGrid(data: _adherence, today: midnight),
          const SizedBox(height: 20),
          if (_items.isEmpty && _loadError != null)
            Padding(
              padding: const EdgeInsets.only(top: 60),
              child: Column(
                children: [
                  Text(
                    _loadError!,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: refresh, child: const Text('Retry')),
                ],
              ),
            )
          else if (_items.isEmpty && _prn.isEmpty && _paused.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 60),
              child: Center(
                child: Text(
                  'Nothing scheduled today.\nAdd a medication to get started.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          else if (today.isEmpty)
            // Only as-needed or paused meds, or last evening's dose: the "Add a
            // medication" line would be wrong next to those.
            const Padding(
              padding: EdgeInsets.only(top: 60, bottom: 12),
              child: Center(
                child: Text(
                  'Nothing scheduled today.',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ...today.map(tile),
          for (final med in _paused)
            Card(
              margin: const EdgeInsets.only(bottom: 10),
              child: ListTile(
                leading: const Icon(Icons.pause_circle_outline, size: 30),
                title: Text(med.dosage.isEmpty ? med.name : '${med.name}  ·  ${med.dosage}'),
                subtitle: Text('${med.pausedLabel}. Resume it on the Medications tab.'),
              ),
            ),
          if (_prn.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text('As needed', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            for (final item in _prn)
              _PrnTile(
                med: item.med,
                usage: item.usage,
                now: now,
                busy: item.med.id != null && _prnBusy.contains(item.med.id!),
                onTookOne: () => _takePrn(item.med),
              ),
          ],
        ],
      ),
    );
  }
}

/// One as-needed medication on the Today screen: a "Took one" button and the
/// usage subtitle ("last taken 3h ago · 2 in last 24h").
class _PrnTile extends StatelessWidget {
  const _PrnTile({
    required this.med,
    required this.usage,
    required this.now,
    required this.busy,
    required this.onTookOne,
  });

  final Medication med;
  final PrnUsage usage;
  final DateTime now;
  final bool busy;
  final VoidCallback onTookOne;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: const Icon(Icons.medication_liquid, size: 30, semanticLabel: 'As needed'),
        title: Text(med.dosage.isEmpty ? med.name : '${med.name}  ·  ${med.dosage}'),
        subtitle: Text(PrnLimits.usageSummary(
          usage.times,
          now,
          hasUntimedDose: usage.hasUntimedDose,
        )),
        // Disabled while a log for this medication is in flight, so a fast
        // second tap can't run its limit check against the stale log list.
        trailing: FilledButton(
          onPressed: busy ? null : onTookOne,
          child: const Text('Took one'),
        ),
      ),
    );
  }
}

/// How a dose's status looks here and in the history. Here the word goes on the icon:
/// the status is otherwise only the icon's shape and colour, which TalkBack reads as
/// nothing. With it, the tile reads the medicine, the time and the status together.
(Color, IconData, String) doseLook(DoseStatus status) => switch (status) {
      DoseStatus.taken => (const Color(0xFF6EE7A8), Icons.check_circle, 'Taken'),
      DoseStatus.skipped => (Colors.grey, Icons.remove_circle_outline, 'Skipped'),
      DoseStatus.missed => (Colors.redAccent, Icons.error, 'Missed'),
      DoseStatus.pending => (Colors.blueGrey, Icons.schedule, 'Upcoming'),
    };

class _DoseTile extends StatelessWidget {
  const _DoseTile({
    super.key,
    required this.dose,
    required this.med,
    required this.now,
    required this.onTaken,
    required this.onSkip,
  });

  final Dose dose;
  final Medication med;
  final DateTime now;
  final VoidCallback onTaken;
  final VoidCallback onSkip;

  /// For a missed dose, distinguishes "the alarm never rang" (a real bug -- the OS
  /// never even delivered the broadcast) from "it rang and was ignored" (a human
  /// choice). Without firedAt these look identical, which is exactly the ambiguity
  /// that made it impossible to tell what happened the first time a dose was missed.
  static String _subtitle(DoseStatus status, String time, DateTime? firedAt) {
    if (status != DoseStatus.missed) return time;
    return firedAt == null ? '$time · missed (alarm may not have rung)' : '$time · missed';
  }

  @override
  Widget build(BuildContext context) {
    final status = dose.effectiveStatus(now);
    final yesterday = dose.scheduledAt.isBefore(DateUtils.dateOnly(now));
    final stillDue = yesterday && status == DoseStatus.pending; // the icon would say "Upcoming"
    final time = DateFormat(yesterday ? "'Yesterday' HH:mm" : 'HH:mm').format(dose.scheduledAt);

    final (color, icon, statusLabel) = doseLook(status);

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: Icon(icon, color: color, size: 30, semanticLabel: stillDue ? null : statusLabel),
        title: Text(
          med.dosage.isEmpty ? med.name : '${med.name}  ·  ${med.dosage}',
          style: TextStyle(
            decoration:
                status == DoseStatus.skipped ? TextDecoration.lineThrough : null,
          ),
        ),
        subtitle: Text(
          stillDue ? '$time · still due' : _subtitle(status, time, dose.firedAt),
          style: TextStyle(color: status == DoseStatus.missed ? color : null),
        ),
        trailing: status == DoseStatus.taken || status == DoseStatus.skipped
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Skip',
                    onPressed: onSkip,
                    icon: const Icon(Icons.close),
                  ),
                  FilledButton(onPressed: onTaken, child: const Text('Taken')),
                ],
              ),
      ),
    );
  }
}

class _Warning extends StatelessWidget {
  const _Warning({
    required this.text,
    required this.actionLabel,
    required this.onAction,
  });

  final String text;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) => Card(
        color: Colors.orange.withValues(alpha: 0.15),
        margin: const EdgeInsets.only(bottom: 8),
        child: ListTile(
          leading: const Icon(Icons.warning_amber, color: Colors.orange),
          title: Text(text, style: const TextStyle(fontSize: 13)),
          trailing: TextButton(onPressed: onAction, child: Text(actionLabel)),
        ),
      );
}
