import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../data/database.dart';
import '../models/medication.dart';
import 'alarm_bridge.dart';
import 'backup_format.dart';

/// Turns medication schedules into concrete doses, and arms native alarms for them.
///
/// Doses are materialised into the database rather than computed on the fly so that
/// history, "taken" marks and the activity grid all have something stable to point at.
class DoseScheduler {
  final _db = DoseDatabase.instance;

  /// How far ahead to materialise doses and arm alarms. Android tolerates a few dozen
  /// pending alarms comfortably; this keeps us well inside that.
  ///
  /// Must stay longer than any gap between syncs. Besides every app open, sync also
  /// runs natively (BackgroundSync.kt) every time an alarm fires, on every clock or
  /// time-zone change, on reboot, and from a daily safety-net alarm, so alarms stay
  /// armed even if the app is never opened.
  ///
  /// Over a week, so a once-weekly med's next dose is armed by the fire of the one
  /// before it -- not left to the inexact daily safety net (OEM alarm helpers can
  /// defer or drop those). 5 meds x 3 times x 9 days is ~135 alarms, plus a second one
  /// for each dose of the next 2 days. Far under Android's 500 per app.
  static const horizon = Duration(days: 8);

  /// [minutes] past midnight on [day], by the wall clock. Built from date parts, never
  /// by adding a Duration: across a DST change 24 hours (or 480 minutes) from midnight
  /// is an hour off, and a dose an hour off its slot is deleted as an orphan.
  static DateTime slot(DateTime day, int minutes) =>
      DateTime(day.year, day.month, day.day, 0, minutes);

  /// Upcoming doses whose alarm Android refused on the last [sync]. They won't ring,
  /// so the Today screen says so. The next sync tries them again.
  int unarmedAlarms = 0;

  /// Doses no longer on any schedule whose alarm Android refused to cancel in the
  /// last sync(). They may still ring; the next sync retries them.
  int uncancelledOrphans = 0;

  /// Regenerates upcoming doses and re-arms alarms. Safe to call repeatedly --
  /// dose creation is idempotent on (medication, scheduled_at).
  /// [now] and [classifyAt] are test seams: production passes neither and both
  /// clock reads are live. Tests pass a fake [now] for the selection window and
  /// optionally a later [classifyAt] to simulate a sync that stalled past a dose's
  /// 2 h grace.
  Future<void> sync({DateTime? now, DateTime? classifyAt}) async {
    try {
      await _sync(now, classifyAt);
    } finally {
      // After a failed step too: the change this sync is for is saved all the same.
      await _updateWidget(now ?? DateTime.now());
    }
  }

  Future<void> _sync(DateTime? now, DateTime? classifyAt) async {
    final start = now ?? DateTime.now();
    // A step before _armAlarms that throws (e.g. a full disk failing a write) would
    // otherwise stop every sync before re-arming -- and a pending action replays the
    // same failure each time. So each is caught and logged, arming still runs, and the
    // first error is rethrown right after arming, so the Today screen still shows it.
    // The fired-event and notification steps don't run then (as before): with an
    // answer not yet stored, the notification would re-list an answered dose.
    Object? firstError;
    StackTrace? firstStack;
    Future<void> step(String name, Future<void> Function() run) async {
      try {
        await run();
      } catch (e, st) {
        debugPrint('sync: $name failed: $e\n$st');
        firstError ??= e;
        firstStack ??= st;
      }
    }

    // Cancel replaced alarms before spending time materialising the new schedule.
    var failedCancellations = 0;
    void recordFailure() {
      failedCancellations++;
    }
    await step('cancelling pre-restore alarms', () => _cancelReplacedAlarms(recordFailure));
    await step('applying alarm-screen answers', applyPendingAlarmActions);
    var meds = await _db.medications(activeOnly: true);

    // Medications whose new doses couldn't be saved after a flight, say. Their old ones stay and
    // still ring, and the next sync needs them to see how far the clock jumped.
    final unsaved = <int>{};
    await step('materialising doses', () => _materialiseDoses(meds, start, unsaved, step));
    final cancelledSlots = <int, DateTime>{};
    await step('reconciling orphans',
        () => _reconcileOrphanedDoses(start, recordFailure,
            initialMeds: {for (final med in meds) med.id: med},
            cancelledSlots: cancelledSlots,
            unsaved: unsaved,
            injectedNow: now,
            classifyAt: classifyAt));
    uncancelledOrphans = failedCancellations;
    // A concurrent edit may have moved a dose while its old alarm was being
    // cancelled. Its new time belongs to the edited schedule.
    if (cancelledSlots.isNotEmpty || failedCancellations > 0) {
      await step('refreshing edited schedules', () async {
        meds = await _db.medications(activeOnly: true);
      });
    }
    // A snooze can outlast the 2 h arming window or still be waiting for its
    // fired event to reach SQLite. Only Android knows which ones are live.
    await step('reading snoozes', () async {
      for (final id in await AlarmBridge.snoozedDoseIds()) {
        await step('refreshing a snooze label', () async {
          final dose = await _db.dose(id);
          if (dose == null || dose.status != DoseStatus.pending) return;
          final med = await _db.medication(dose.medicationId);
          if (med == null || med.deleted || !med.active || med.asNeeded) return;
          await AlarmBridge.refreshSnooze(id, med.name, med.dosage);
        });
      }
    });
    await _armAlarms(meds, start, cancelledSlots, step);
    if (firstError != null) Error.throwWithStackTrace(firstError!, firstStack!);
    await _applyFiredAlarmEvents();
    await _updateOutstandingNotification(start);
  }

  /// [sync] after a change that is already saved: logs instead of throwing. False when
  /// an alarm may be missing or may still ring, so the caller must say so. A refused
  /// alarm (Android said no, e.g. its per-app limit) never rings: the update is
  /// incomplete even though sync returned.
  Future<bool> syncAfterChange() async {
    try {
      await sync();
      return unarmedAlarms == 0 && uncancelledOrphans == 0;
    } catch (e, st) {
      debugPrint('Sync after a saved change failed: $e\n$st');
      return false;
    }
  }

  /// Cancels and deletes pending doses that no longer match any medication's
  /// *current* schedule -- e.g. a time that was removed from a medication after doses
  /// for it were already materialised. Without this, editing a medication's schedule
  /// down to fewer times/days leaves the old doses (and their real, armed alarms)
  /// behind forever: still pending, no longer visible anywhere in the editor since
  /// they don't belong to any time the medication currently lists, but still ringing
  /// on schedule regardless. Checked against *all* medications, not just active ones,
  /// so a dose isn't wrongly treated as an orphan just because its medication was
  /// fetched in a different query.
  ///
  /// Future pending doses are reconciled as before. For a medication that became
  /// as-needed, ALL its FUTURE pending rows go too (also beyond the horizon
  /// window) -- it has no schedule anymore. Its OVERDUE rows are history and are
  /// NEVER deleted: only rows still inside the 2 h grace (not yet "missed") are
  /// reconciled away, and for older ones at most a still-armed snooze alarm (within
  /// the last day, the same window cancelFutureAlarmsFor uses) is cancelled; the
  /// row itself stays exactly as it was -- missed stays missed, and the adherence
  /// grid keeps showing it. Today's dose list and the missed-dose notification
  /// already skip PRN meds, so leftover rows can't surface there. Actioned
  /// (taken/skipped) rows are never touched anywhere.
  ///
  /// A paused medication covers no slot either, so its upcoming doses go the same way. Its
  /// past ones only go when they came due during the pause (its first sync failed, say):
  /// one that was due before stays, as history, and just loses its alarm.
  Future<void> _reconcileOrphanedDoses(DateTime now, void Function() recordFailure,
      {required Map<int?, Medication> initialMeds,
      required Map<int, DateTime> cancelledSlots,
      required Set<int> unsaved,
      DateTime? injectedNow,
      DateTime? classifyAt}) async {
    // Read the doses first. A restore gives every medicine and dose a fresh id.
    // With an older medicine list, every restored alarm would look like an orphan.
    final rows = await _db.pendingDoseRowsBetween(now, now.add(horizon));
    final overdue = await _db.pendingDosesBefore(now);
    final allMeds = {for (final m in await _db.medications()) m.id: m};
    // Classify with a clock read taken AFTER the medication snapshot above: a dose
    // that crosses its 2 h grace boundary during this sync (e.g. the app stalled
    // mid-sync for hours) must not be treated as in-grace and deleted. Production
    // passes no injected clock, so the live read is used; tests pass a fake `now`
    // and keep theirs (or an explicit `classifyAt` to simulate the stall).
    final effectiveClassifyAt = classifyAt ?? injectedNow ?? DateTime.now();
    // An as-needed row already missed at classifyAt is history: never deleted, at
    // most a still-armed recent snooze alarm is cancelled. The check applies to
    // rows from EVERY query below at the same clock read, so a stall cannot turn a
    // missed row into a deletion candidate.
    bool missedPrnHistory(Dose d) =>
        d.id != null &&
        allMeds[d.medicationId]?.asNeeded == true &&
        d.effectiveStatus(effectiveClassifyAt) == DoseStatus.missed;

    Future<void> cancelRecentSnooze(Dose d,
        [Future<void> Function(int) cancel = AlarmBridge.cancelDose]) async {
      if (d.scheduledAt.isAfter(now.subtract(const Duration(days: 1)))) {
        try {
          await cancel(d.id!);
        } on PlatformException catch (e) {
          debugPrint('Cancelling the alarm of past dose ${d.id} failed: $e');
          recordFailure();
        }
      }
    }

    final pendingById = <int, Dose>{};
    // ONE read of the upcoming pending rows: a concurrent restore committing between
    // two separate queries could make the id-only read return the restore's FRESH
    // ids, whose alarms this loop would then cancel -- a restored due dose left
    // without an alarm. Derive both the parsed doses and the unreadable rows' ids
    // from the same result.
    final unreadableIds = <int>[];
    for (final row in rows) {
      final dose = Dose.fromRow(row);
      if (dose == null) {
        final id = row['id'];
        if (id is int) unreadableIds.add(id);
      } else if (dose.id != null) {
        if (missedPrnHistory(dose)) {
          await cancelRecentSnooze(dose);
        } else {
          pendingById[dose.id!] = dose;
        }
      }
    }
    // Damaged rows (fromRow rejects them) are invisible to the loop below, but their
    // alarms may still be armed: cancel those like any orphan. The rows stay -- only
    // the parsed path knows enough to delete a dose.
    for (final id in unreadableIds) {
      try {
        await AlarmBridge.cancelDose(id);
      } on PlatformException catch (e) {
        debugPrint('Cancelling unreadable dose $id failed: $e');
        recordFailure();
      }
    }
    // A medication that became as-needed must lose all its FUTURE pending rows,
    // not just the ones inside the horizon window: doses materialised for a
    // later day can sit beyond now+horizon.
    for (final m in allMeds.values) {
      if (m.asNeeded && m.id != null) {
        for (final d in await _db.pendingDosesForMedication(m.id!)) {
          if (d.id == null || d.scheduledAt.isBefore(now)) continue;
          if (missedPrnHistory(d)) {
            await cancelRecentSnooze(d);
          } else {
            pendingById[d.id!] = d;
          }
        }
      }
    }
    // Overdue pending rows of as-needed meds: inside the 2 h grace they are not
    // history yet, so reconcile them away; past it, the row is a real missed dose
    // and must survive -- cancel only a recent snooze alarm, never delete.
    for (final d in overdue) {
      if (d.id == null) continue;
      final med = allMeds[d.medicationId];
      if (med != null && !med.active && !med.asNeeded) {
        // Doses are made at most 9 days ahead, so one due later than that after the pause
        // was not left over from it: the phone's clock was wrong then. That one is history.
        if (med.dueInPause(d.scheduledAt) &&
            d.scheduledAt.isBefore(med.activeChangedAt!.add(horizon + const Duration(days: 1)))) {
          pendingById[d.id!] = d;
        } else {
          await cancelRecentSnooze(d);
        }
      } else if (missedPrnHistory(d)) {
        await cancelRecentSnooze(d);
      } else if (med?.asNeeded == true) {
        pendingById[d.id!] = d;
      } else if (d.firedAt == null &&
          !unsaved.contains(d.medicationId) &&
          !(med?.coversSlot(d.scheduledAt) ?? false)) {
        // Its alarm got lost, and then the dose was moved (or the time zone changed): the second
        // one would still ring at the old time. Only that one goes: after a flight with the phone
        // off, the restart has set the first one again, and that can be the only ring this dose gets.
        await cancelRecentSnooze(d, AlarmBridge.cancelSecondAlarm);
      }
    }
    final pending = pendingById.values.toList();
    // Stop native input for every orphan FIRST: cancelDose drops the dose from any
    // open alarm screen, so once all cancels below are done no new answer can be
    // produced for these doses. One orphan whose cancel fails must not stop the
    // rest of sync: every later sync would hit it again before _armAlarms, and no
    // other medication would get an alarm. Its row stays, so the next sync
    // retries; until then it may ring (the safe side).
    for (final dose in pending) {
      final med = allMeds[dose.medicationId];
      if (dose.id == null || unsaved.contains(dose.medicationId)) continue;
      if (med == null || !med.coversSlot(dose.scheduledAt)) {
        // A schedule edited since materialisation can still move this very id
        // while Android cancels it. If the app dies there, the next sync needs
        // to arm the moved dose even if its old alarm had already fired.
        if (med != null &&
            med.active &&
            !med.asNeeded &&
            (initialMeds[dose.medicationId]?.coversSlot(dose.scheduledAt) ?? false)) {
          try {
            await _db.rememberAlarmRetry(dose.id!, beforeCancelling: dose.scheduledAt);
          } catch (e) {
            debugPrint('Keeping alarm ${dose.id} because its retry could not be saved: $e');
            recordFailure();
            continue;
          }
        }
        // A move keeps the id and any snooze. Leave its alarm alone.
        final current = await _db.dose(dose.id!);
        if (current == null ||
            current.status != DoseStatus.pending ||
            current.scheduledAt != dose.scheduledAt) {
          continue;
        }
        try {
          await AlarmBridge.cancelDose(dose.id!);
        } on PlatformException catch (e) {
          debugPrint('Cancelling orphaned dose ${dose.id} failed: $e');
          recordFailure();
          continue;
        }
        cancelledSlots[dose.id!] = dose.scheduledAt;
      }
    }
    // Only now drain answers: one that committed before its cancel (after the drain
    // at the top of sync()) is applied here, so the dose is no longer pending and
    // the pending-only delete below leaves its history alone.
    await applyPendingAlarmActions();
    for (final slot in cancelledSlots.entries) {
      await _db.deleteDoseIfPending(slot.key, slot.value);
    }
  }

  /// Records when each alarm actually fired, independent of what the user did about
  /// it. This is what lets a missed dose be attributed correctly afterwards: "the
  /// alarm never rang" (a real bug, worth fixing) versus "it rang and was ignored"
  /// (a human choice, not a bug) -- instead of the two looking identical in history.
  Future<void> _applyFiredAlarmEvents() async {
    final events = await AlarmBridge.readFiredEvents();
    for (final event in events) {
      await _db.setDoseFiredAt(event.doseId, event.firedAt);
      // It rang before its cancel (the app was closed in between), or in doubt after it. It would
      // again after every restart: no sync knows a dose that is gone.
      if (await _db.doseWasDeleted(event.doseId)) await AlarmBridge.cancelDose(event.doseId);
      await AlarmBridge.ackFiredEvent(event);
    }
  }

  /// The missed-dose notification gets Taken/Skip buttons only when it covers exactly
  /// one dose: marking several at once from a notification is too easy to get wrong
  /// for medication, so then the tap just opens the app.
  static int? singleActionableDoseId(List<Dose> missed) =>
      missed.length == 1 ? missed.single.id : null;

  /// Doses to notify about: missed now, and not yet missed when the user last swiped
  /// the notification away. Those already were, so that swipe discarded them -- and a
  /// dose missed since then still gets its own notification.
  static List<Dose> undiscardedMissed(
    Iterable<Dose> pending,
    DateTime now,
    DateTime dismissedThrough,
  ) =>
      pending
          .where((d) =>
              d.effectiveStatus(now) == DoseStatus.missed &&
              d.effectiveStatus(dismissedThrough) != DoseStatus.missed)
          .toList();

  /// Doses that rang (or should have) and were never acted on shouldn't just vanish
  /// once the alarm stops -- keep a notification up for them until they're marked taken
  /// or skipped, or the user swipes it away.
  Future<void> _updateOutstandingNotification(DateTime now) async {
    // Deleted meds are left out: their missed doses stay in the history, but the
    // Today screen hides them, so a notification about them could never be cleared.
    // As-needed meds are left out too: they have no schedule, so nothing of theirs
    // can be missed (their pending rows are reconciled away on every sync).
    // And paused ones, plus what a resumed one had already missed by then: "1 dose missed"
    // just as its alarms come back would read like a dose to take now.
    final meds = {for (final m in await _db.medications()) m.id: m};
    final overdue = undiscardedMissed(
      (await _db.pendingDosesBefore(now))
          .where((d) => switch (meds[d.medicationId]) {
                final med? => med.active &&
                    !med.asNeeded &&
                    !med.overAtResume(d.scheduledAt, now),
                null => false,
              })
          .toList(),
      now,
      await AlarmBridge.outstandingDismissedThrough(),
    );

    if (overdue.isEmpty) {
      await AlarmBridge.clearOutstandingNotification();
      return;
    }

    // One line per dose, with its time: two missed doses of the same medicine
    // used to collapse to one name, and Taken on a single-dose notification
    // did not say which time it marked. A dose from another day also names
    // that day: yesterday's 09:00 otherwise looks like today's, and Taken
    // would mark the older dose while today's stays unanswered.
    final names = [
      for (final d in overdue)
        if (meds[d.medicationId] case final med?)
          '${_doseLabel(d.scheduledAt, now)} ${med.name}',
    ].join(', ');
    await AlarmBridge.updateOutstandingNotification(
      title: overdue.length == 1 ? '1 dose missed' : '${overdue.length} doses missed',
      text: names,
      shownAt: now,
      doseId: singleActionableDoseId(overdue),
    );
  }

  /// Hands the home-screen widget its doses: it never opens the database itself. Never
  /// throws, a widget must not fail a sync. If the doses can't be read it gets none and says
  /// it isn't up to date, which beats showing old ones.
  Future<void> _updateWidget(DateTime now) async {
    bool answered(Dose d) => d.status == DoseStatus.taken || d.status == DoseStatus.skipped;
    List<Map<String, Object>>? doses;
    try {
      // From yesterday on: a dose from before midnight can still be due, or snoozed.
      final read = await _db.activeDosesFrom(DateTime(now.year, now.month, now.day - 1));
      final meds = {for (final m in read.medications) m.id: m};
      doses = [
        for (final d in read.doses)
          // What Today lists. Not a coming dose off the schedule: that is an orphan, there
          // until its alarm can be cancelled.
          if (meds[d.medicationId] case final med?
              when !med.asNeeded &&
                  (answered(d) || !d.scheduledAt.isAfter(now) || med.coversSlot(d.scheduledAt)))
            {
              'id': d.id!,
              'at': d.scheduledAt.millisecondsSinceEpoch,
              'name': med.name,
              'dosage': med.dosage,
              'done': answered(d),
            },
      ];
    } catch (e, st) {
      debugPrint('Reading the doses for the widget failed: $e\n$st');
    }
    try {
      await AlarmBridge.updateWidget(now, doses);
    } catch (e, st) {
      debugPrint('Updating the widget failed: $e\n$st');
    }
  }

  Future<void> _materialiseDoses(List<Medication> meds, DateTime now, Set<int> unsaved,
      Future<void> Function(String, Future<void> Function()) step) async {
    // From yesterday, for slots still inside the 2 h missed grace: a time-zone jump
    // east across midnight (22:30 -> 00:30) turns last night's 23:30 alarm into an
    // orphan, and its replacement is yesterday's 23:30 on the new clock, an hour ago.
    // Starting at today never created it, so that dose silently never rang. Older
    // yesterday slots would only appear as missed, so they are left alone.
    //
    // An answered (Taken/Skipped) dose off its medication's current schedule is the
    // same dose under its old time: taken, then the time edited or the zone jumped
    // east -- possibly taken early, so its row may still be ahead of now. A fresh
    // past slot for it would ring a dose already taken (a double dose), so each such
    // answer withholds the one back-filled past slot nearest to it. Any other past
    // slot (a time added in the same edit) is still created and rings in its grace.
    //
    // The nearest can be the wrong one, so a dose the clock jumped over is created anyway.
    // Last evening's 22:00 is taken, and a flight an hour east goes from 07:30 to 08:30: that
    // evening is too old to be back-filled, so its answer withheld the 08:00 dose instead.
    //
    // A dose that came due before a flight east and is still open is moved to its new time. With
    // a new one beside it, both rang: the end of its snooze came after the other was taken.
    const backFill = Duration(hours: 12);
    final moved = <int, List<DateTime>>{};
    final late = <int, List<Dose>>{}; // open, and off the schedule
    final rows = <int, List<Dose>>{};
    for (final d in await _db.dosesBetween(now.subtract(backFill), now.add(horizon * 2))) {
      (rows[d.medicationId] ??= []).add(d);
      final answered = d.status == DoseStatus.taken || d.status == DoseStatus.skipped;
      if (!d.scheduledAt.isBefore(answered ? now.add(backFill) : now)) continue;
      final med = meds.where((m) => m.id == d.medicationId).firstOrNull;
      if (med != null && !med.asNeeded && !med.coversSlot(d.scheduledAt)) {
        if (answered) {
          (moved[d.medicationId] ??= []).add(d.scheduledAt);
        } else {
          (late[d.medicationId] ??= []).add(d);
        }
      }
    }
    // A slot already missed at a resume came due while paused, so it is not created. Decided
    // only then, no earlier: it can be the slot that a [moved] answer withholds below, and
    // without it a dose that really is due would be withheld instead.
    Future<void> create(Medication med, DateTime at) async {
      if (!med.overAtResume(at, now)) await _db.ensureDose(med.id!, at);
    }

    final slotsOf = <Medication, List<DateTime>>{};
    final inOrder = <(Medication, DateTime)>[];
    for (var dayOffset = -1; dayOffset <= horizon.inDays; dayOffset++) {
      final day = DateTime(now.year, now.month, now.day + dayOffset);
      for (final med in meds) {
        // An as-needed medication is never materialised as scheduled doses: it
        // has no times, so nothing to create -- and nothing that could be missed
        // or armed as an alarm.
        if (med.id == null || med.asNeeded || !med.occursOn(day)) continue;
        for (final minutes in med.timesOfDay) {
          final at = slot(day, minutes);
          // Don't create doses for times that already passed before the med existed.
          if (at.isBefore(now.subtract(const Duration(hours: 12)))) continue;
          if (dayOffset < 0 && at.isBefore(now.subtract(Dose.missedAfter))) continue;
          (slotsOf[med] ??= []).add(at);
          inOrder.add((med, at));
        }
      }
    }
    final jumps = {
      for (final med in slotsOf.keys)
        if (moved.containsKey(med.id) || late.containsKey(med.id))
          med.id: flightEast(med, rows[med.id]!, now),
    };
    // The [late] doses to move: those that would get a second one at their new time.
    List<Dose> toMove(Medication med) => [
          if (jumps[med.id] case final jump?)
            for (final d in late[med.id] ?? const <Dose>[])
              if (slotsOf[med]!.contains(d.scheduledAt.subtract(jump)) &&
                  !med.overAtResume(d.scheduledAt.subtract(jump), now))
                d,
        ];
    // Even without a recent answer, a flight in either direction can leave every alarm off
    // schedule. Keep them until their replacements are saved. A simple removal with all the
    // remaining slots already present needs no replacement, so still cancel the removed time.
    unsaved.addAll(moved.keys);
    for (final MapEntry(key: med, value: slots) in slotsOf.entries) {
      final old = rows[med.id];
      if (old == null ||
          !old.any((d) => d.status == DoseStatus.pending && !med.coversSlot(d.scheduledAt))) {
        continue;
      }
      final existing = {for (final d in old) d.scheduledAt};
      // Another day at the end of the window isn't a replacement. But if *all* slots
      // lie beyond the last stored day, a flight west may have shifted the only alarm
      // across midnight (Monday 00:30 now reads Sunday 23:30). Keep it in doubt.
      final end = _day(old.last.scheduledAt, 1);
      if (!slots.first.isBefore(end) ||
          slots.any((at) => at.isBefore(end) && !existing.contains(at) && !med.overAtResume(at, now))) {
        unsaved.add(med.id!);
      }
    }
    for (final (med, at) in inOrder) {
      if (!unsaved.contains(med.id)) await step('saving a dose', () => create(med, at));
    }
    // After the others: a single dose can still fit when one of these statements doesn't.
    for (final MapEntry(key: med, value: all) in slotsOf.entries) {
      if (!unsaved.contains(med.id)) continue;
      final jump = jumps[med.id];
      final open = toMove(med);
      if (!moved.containsKey(med.id)) {
        await step('replacing doses', () async {
          // Leave each slot free so the move keeps the dose's id and any snooze.
          final reserved = {for (final d in open) d.scheduledAt.subtract(jump!)};
          final times = all.where((at) => !reserved.contains(at) && !med.overAtResume(at, now));
          await _db.saveDoseChanges(med.id!, times, open, jump);
          unsaved.remove(med.id);
        });
        continue;
      }
      final slots = all.where((at) => at.isBefore(now)).toList();
      final jumped = jumpedOver(med, slots, rows[med.id]!, now);
      final made = {
        for (final d in rows[med.id]!) d.scheduledAt,
        for (final d in open) d.scheduledAt.subtract(jump!),
      };
      for (final old in moved[med.id]!) {
        DateTime nearest(DateTime a, DateTime b) =>
            a.difference(old).abs() <= b.difference(old).abs() ? a : b;
        if (slots.isEmpty) break;
        final slot = slots.reduce(nearest);
        slots.remove(slot);
        // That one can be another dose: 08:00 is taken and 08:30 still open, then an hour east. The
        // answer, now at 09:00, withheld the 08:30 one, and 08:00 rang again. Its own is earlier.
        final own = slots.where((at) => at.isBefore(old) && !made.contains(at));
        if (made.contains(slot) && own.isNotEmpty) slots.remove(own.reduce(nearest));
      }
      slots.removeWhere(made.contains);
      final coming = all.where((at) => !at.isBefore(now));
      // In one go: once a new one is among the [rows], they no longer show how far the clock
      // jumped. Android can close the app halfway, and the next sync has to see it too.
      await step('replacing doses after an answer', () async {
        final times = {...slots, ...jumped, ...coming}.where((at) => !med.overAtResume(at, now));
        await _db.saveDoseChanges(med.id!, times, open, jump);
        unsaved.remove(med.id);
      });
    }
  }

  static DateTime _day(DateTime of, int offset) => DateTime(of.year, of.month, of.day + offset);

  /// How far the clock jumped ahead on a flight east since [rows] were made: all doses of [med]
  /// from 12 hours ago on. Null if they don't show it clearly.
  ///
  /// Doses are made for whole days, so the last row is the last dose of its day and shows how
  /// far the clock jumped. All rows must then be the schedule moved by that much, with none
  /// missing.
  static Duration? flightEast(Medication med, List<Dose> rows, DateTime now) {
    final first = rows.first.scheduledAt, last = rows.last.scheduledAt;
    final jump = [
      for (final offset in [-1, 0, 1])
        last.difference(slot(_day(last, offset), med.timesOfDay.last)),
    ].reduce((a, b) => a.abs() <= b.abs() ? a : b);
    // From Asia to America the clock goes back 13 hours or more, which looks like 11 hours
    // ahead or less. But then the phone would come from a zone further behind than UTC-10,
    // where hardly anyone lives.
    if (jump <= Duration.zero || now.timeZoneOffset - jump < const Duration(hours: -10)) return null;
    final expected = [
      for (var d = _day(first, -1); !d.isAfter(last); d = _day(d, 1))
        if (med.occursOn(d))
          for (final minutes in med.timesOfDay) slot(d, minutes).add(jump),
    ].where((at) => !at.isBefore(first) && !at.isAfter(last)).toList();
    return listEquals(expected, [for (final d in rows) d.scheduledAt]) ? jump : null;
  }

  /// Those of [slots] that the clock jumped over on a flight east: past by now, but under
  /// their old time still ahead and not answered. [rows] as in [flightEast]. If something else
  /// explains them as well, a dose already taken can look like one jumped over. So then none.
  static List<DateTime> jumpedOver(
      Medication med, List<DateTime> slots, List<Dose> rows, DateTime now) {
    final jump = flightEast(med, rows, now);
    // All times moved from morning to evening look like a flight too: 07:00 and 09:00 made 20:00
    // and 22:00. But then even a day's first dose would read the next day.
    if (jump == null || med.timesOfDay.first + jump.inMinutes >= 24 * 60) return const [];
    // All times changed to later ones, the last one to after midnight, look the same too: 10:00
    // and 22:00 made 13:00 and 01:00. Then the 10:00 dose already taken is the 13:00 one.
    final last = rows.last.scheduledAt;
    final later = slot(_day(last, 1), med.timesOfDay.first).difference(last);
    bool answered(DateTime at) => rows.any((d) =>
        d.status != DoseStatus.pending && later <= jump && d.scheduledAt.add(later) == at ||
        // After 7 hours east, a dose taken at 14:00 reads 21:00. It counts for the 20:00 one
        // too, or that would ring right after it.
        d.status == DoseStatus.taken && d.scheduledAt.difference(at).abs() <= Dose.missedAfter);
    return [
      for (final d in rows)
        if (d.status == DoseStatus.pending && d.scheduledAt.isAfter(now))
          d.scheduledAt.subtract(jump),
    ].where((at) => slots.contains(at) && !answered(at)).toList();
  }

  Future<void> _armAlarms(List<Medication> meds, DateTime now, Map<int, DateTime> cancelledSlots,
      Future<void> Function(String, Future<void> Function()) step) async {
    final byId = {for (final m in meds) m.id: m};
    // Each background run starts with a new scheduler. Only retry ids that
    // still appear in the pending, scheduled doses below.
    final retries = <int>{};
    await step('reading alarm retries', () async {
      retries.addAll(await _db.alarmRetries());
    });
    // Late too: pending doses that came due within the missed grace and never rang
    // (fired_at unset) -- e.g. a time-zone jump east cancels the old alarm as an
    // orphan and re-creates the slot already in the past, or a med added minutes
    // after its time. They ring 10 s from now; ringStart keeps the 2 h grace counting
    // from the dose. A dose that fired but isn't stored yet is caught natively
    // (FiredAlarmEvents.hasFired in AlarmChannel).
    final late = await _db.upcomingPendingDoses(now.subtract(Dose.missedAfter), now);
    final upcoming = await _db.upcomingPendingDoses(now, now.add(horizon));
    final armed = <int>{};
    var failed = 0;
    for (final dose in [...late, ...upcoming]) {
      final med = byId[dose.medicationId];
      // An orphan whose cancel failed keeps its row for the next sync; it is
      // not part of the schedule, so it must not be armed again.
      if (med == null || dose.id == null || !med.coversSlot(dose.scheduledAt)) continue;
      // The move won the race with deletion, but cancellation may have stopped
      // a ring or snooze. Like Undo, this pending dose needs its alarm back.
      final cancelledAt = cancelledSlots[dose.id];
      if (cancelledAt != null && cancelledAt != dose.scheduledAt) _ringAgain.add(dose.id!);
      final retry = retries.contains(dose.id);
      // Another Undo can put an already queued dose back in memory. Keep just
      // the disk copy so a background retry clears it for both schedulers.
      if (retry) _ringAgain.remove(dose.id);
      final ringAgain = retry || _ringAgain.contains(dose.id);
      if (dose.scheduledAt.isBefore(now) && dose.firedAt != null && !ringAgain) continue;
      // One channel-level failure must not abort the loop: every later dose would
      // stay unarmed, and the fired-event and notification steps after this loop
      // would never run. Count it like a refusal and keep going, the way the
      // orphan loop above does.
      try {
        final ok = await AlarmBridge.scheduleDose(
          doseId: dose.id!,
          triggerAt: dose.scheduledAt.isBefore(now)
              ? now.add(const Duration(seconds: 10))
              : dose.scheduledAt,
          ringStart: dose.scheduledAt,
          ringAgain: ringAgain,
          medName: med.name,
          dosage: med.dosage,
        );
        if (ok) {
          armed.add(dose.id!);
          _ringAgain.remove(dose.id);
          if (retry) await step('clearing an alarm retry', () => _db.forgetAlarmRetry(dose.id!));
          continue;
        }
      } on PlatformException catch (e) {
        debugPrint('Arming dose ${dose.id} failed: $e');
      }
      failed++;
      if (ringAgain && !retry) {
        // Transfer the retry to SQLite so another engine can finish it once.
        // If storage fails, keep the in-memory retry and still arm the rest.
        await step('saving a refused alarm', () async {
          await _db.rememberAlarmRetry(dose.id!);
          _ringAgain.remove(dose.id);
        });
      }
    }
    unarmedAlarms = failed;

    // Answered, paused, edited or deleted while this loop ran: that change cancelled the
    // alarm, and the loop may have set it again right after. Nothing would ever cancel it
    // then (the dose is answered or gone), so look once more.
    final current = {for (final m in await _db.medications(activeOnly: true)) m.id: m};
    final due = {
      for (final d in await _db.upcomingPendingDoses(
          now.subtract(Dose.missedAfter), now.add(horizon)))
        if (current[d.medicationId]?.coversSlot(d.scheduledAt) ?? false) d.id,
    };
    for (final id in armed.difference(due)) {
      try {
        await AlarmBridge.cancelDose(id);
      } on PlatformException catch (e) {
        debugPrint('Cancelling dose $id, changed while arming, failed: $e');
        uncancelledOrphans++;
      }
    }
  }

  /// Applies outcomes the native alarm screen (or a missed-notification Taken/Skip
  /// button) recorded while Dart wasn't running.
  ///
  /// [requireAcknowledgement] stays true for sync, restore and History: a failed
  /// ack must still fail that caller. Back up now passes false: once every answer
  /// is in the database the file can be written, and a failed ack leaves the
  /// native record for the next drain.
  Future<void> applyPendingAlarmActions({bool requireAcknowledgement = true}) async {
    final pending = await AlarmBridge.readPendingActions();
    PlatformException? firstFailure;
    StackTrace? firstStack;
    for (final action in pending) {
      // Row existence WITHOUT parsing: Dose.fromRow returns null for a damaged row,
      // but the answer still applies to it (setDoseStatus updates by id) -- keying
      // this on the parsed dose() would skip the update yet still ack below, losing
      // a Taken/Skip with no retry. Genuinely missing ids are still acked.
      if (await _db.doseRowExists(action.doseId)) {
        if (action.isTaken) {
          await _db.setDoseStatus(action.doseId, DoseStatus.taken, at: action.at);
        } else if (action.isSkipped) {
          await _db.setDoseStatus(action.doseId, DoseStatus.skipped, at: action.at);
        }
        // SNOOZE re-arms itself natively; the dose stays pending on purpose.
      }
      // The widget reads this answer from where it waits, and the next line deletes it there.
      await _updateWidget(DateTime.now());
      try {
        await AlarmBridge.ackPendingAction(action); // only after the database write
      } on PlatformException catch (e, stack) {
        // Android retains the failed answer for retry. Save the others before
        // arming runs, but still warn Today and stop restore before replacement.
        if (!requireAcknowledgement) {
          debugPrint('Acknowledging a stored alarm answer failed: $e\n$stack');
          continue;
        }
        firstFailure ??= e;
        firstStack ??= stack;
      }
    }
    if (firstFailure != null) Error.throwWithStackTrace(firstFailure, firstStack!);
  }

  Future<void> _cancelReplacedAlarms(void Function() recordFailure) async {
    final cancelled = <int>[];
    for (final id in await _db.restoredAlarmCancellations()) {
      try {
        await AlarmBridge.cancelDose(id);
        cancelled.add(id);
      } on PlatformException catch (e) {
        debugPrint('Cancelling pre-restore alarm $id failed: $e');
        recordFailure();
      }
    }
    await _db.acknowledgeCancellations(cancelled);
  }

  /// Set when the sync() at the end of [restore] failed AFTER the replacement had
  /// already committed: the data is restored, but that run did not necessarily arm
  /// every alarm (a DB failure in _materialiseDoses or _armAlarms aborts arming
  /// before [unarmedAlarms] is updated, and doses never created are never counted).
  /// The backup page reads this once, right after restore(), to toast honestly
  /// instead of "Alarms re-armed". Cleared at the start of every restore.
  String? lastRestoreSyncError;

  /// Replaces every medication and all history with [backup]'s, then re-arms alarms
  /// for the restored schedule.
  ///
  /// Order matters. First, land anything the native side recorded against the
  /// *current* dose ids (alarm-screen taps, fired times) -- after the swap those ids
  /// mean nothing. Only after the swap commits may sync cancel the old alarms.
  ///
  /// A restore cancels every old alarm, snoozes and rings included, and a backup has
  /// no snooze deadlines. So a restored dose still pending inside its 2 h grace rings
  /// again (10 s later) even if it already rang: a dose snoozed at restore time would
  /// otherwise never ring again. So it is saved as one that has not rung yet. Android can
  /// close the app right after the replacement, and then any later sync still rings it, once.
  ///
  /// [fromPickedFolder]: the backup is in a folder the user has just picked. That one is the
  /// backup folder from now on, see BackupService.confirmRestoredFolder.
  Future<void> restore(Backup backup, {DateTime? now, bool fromPickedFolder = false}) async {
    lastRestoreSyncError = null;
    await applyPendingAlarmActions();
    await _applyFiredAlarmEvents();
    final at = now ?? DateTime.now();
    final meds = {for (final m in backup.medications) m.id: m};
    await _db.replaceAll(
      backup.medications,
      [
        for (final d in backup.doses)
          // One that no sync rings (its medicine is paused, say) keeps the time it rang.
          d.effectiveStatus(at) == DoseStatus.pending &&
                  (meds[d.medicationId]?.coversSlot(d.scheduledAt) ?? false)
              ? Dose(medicationId: d.medicationId, scheduledAt: d.scheduledAt)
              : d,
      ],
      backup.prnLogs,
      fromPickedFolder: fromPickedFolder,
    );
    // The replacement is committed by now, and sync() arms the restored alarms
    // before it rethrows a failed pre-step (a refused answer acknowledgement).
    // A failure here must not make the caller report the restore as failed --
    // the data IS restored; a backup page would otherwise toast "Failed" and
    // skip confirming the new backup folder. But it must not claim "Alarms
    // re-armed" either: a failure inside _materialiseDoses/_armAlarms aborts
    // arming entirely. So record it in [lastRestoreSyncError] for the caller;
    // the failing step stays queued (answers are retried, refused cancels are
    // counted) and the next refresh's sync reports it again on Today.
    try {
      await sync(now: now);
    } catch (e, st) {
      debugPrint('sync after restore failed: $e\n$st');
      lastRestoreSyncError = '$e';
    }
  }

  /// Today can only answer a pending dose. History can also correct an answer.
  Future<bool> answerPending(int doseId, DoseStatus status) =>
      _db.setDoseStatus(doseId, status, onlyIfPending: true);

  /// History corrections. [observed] is the answer on screen when the user
  /// chose. The write lands only while that answer is still stored, so a Retry
  /// cannot overwrite a Taken that arrived meanwhile, and a clock that moved
  /// backward cannot block a fresh correction.
  Future<bool> markTaken(int doseId, {DateTime? at, Dose? observed}) =>
      _db.setDoseStatus(doseId, DoseStatus.taken,
          at: at,
          ifStatus: observed?.status,
          ifActionedAt: observed?.actionedAt,
          matchObserved: observed != null);

  Future<bool> markSkipped(int doseId, {DateTime? at, Dose? observed}) =>
      _db.setDoseStatus(doseId, DoseStatus.skipped,
          at: at,
          ifStatus: observed?.status,
          ifActionedAt: observed?.actionedAt,
          matchObserved: observed != null);

  /// Turns off the alarm of a dose that was just answered, which no sync does, then tells the
  /// widget. The caller's sync tells it too, but the app can be gone before that ends (swiped
  /// away, say), and the widget must not go on asking for a dose that was taken.
  Future<void> silence(int doseId) async {
    try {
      await AlarmBridge.cancelDose(doseId);
    } finally {
      await _updateWidget(DateTime.now());
    }
  }

  /// Undoes a Taken/Skip ([from] is what it set): Today's Undo, or a correction in the
  /// history. Back to pending only while nothing newer has answered the dose; the
  /// caller's refresh then re-arms it through sync -- rung or not: the mark cancelled any
  /// snooze, and a dose inside its grace must ring again (once), or it would never ring.
  /// False when the dose was answered since.
  Future<bool> undoMark(int doseId, DoseStatus from) async {
    final undone = await _db.revertDoseToPending(doseId, from: from);
    if (undone) {
      _ringAgain.add(doseId);
      await _updateWidget(DateTime.now()); // at once, like [silence]
    }
    return undone;
  }

  /// Pauses or resumes a medication. The caller's sync then turns its alarms off or on.
  /// False when nothing changed: it already was, or it has been deleted.
  ///
  /// Pausing cancels a snooze or a ring too, so a dose still inside its 2 h grace when the
  /// medication is resumed rings again, like after an undo.
  Future<bool> setPaused(int medicationId, bool paused, {DateTime? now}) async {
    final unanswered = await _db.pendingDoseIdsForMedication(medicationId);
    final changed = await _db.setMedicationActive(medicationId, !paused, now ?? DateTime.now());
    if (changed && !paused) _ringAgain.addAll(unanswered);
    return changed;
  }

  /// Late doses the next sync re-rings even though they already rang ([undoMark],
  /// [setPaused], or moved during cancellation), kept until armed or queued on disk.
  /// An id past its grace is just ignored.
  final _ringAgain = <int>{};

  /// Logs one dose of an as-needed medication at [at] (the exact time). Returns
  /// the new log row's id so the caller can offer undo. No alarm is involved:
  /// a PRN dose is a record, not a scheduled occurrence.
  Future<int> logAsNeeded(int medicationId, {DateTime? at}) =>
      _db.insertPrnLog(medicationId, at ?? DateTime.now());

  /// Undoes a [logAsNeeded] (Today snackbar) or deletes a wrong entry (History).
  Future<void> undoPrnLog(int logId) => _db.deletePrnLog(logId);

  /// Cancels alarms for a medication's pending doses (when it's deleted).
  /// All pending rows of the medication, any scheduled time: a snoozed dose keeps
  /// its passed time while its alarm is still armed, so a window starting "now" (or
  /// a day back) can miss it -- and the parsed query would miss a damaged row too.
  Future<void> cancelFutureAlarmsFor(int medicationId, {DateTime? now}) async {
    // One refused cancel must not leave the rest armed: try every dose, then
    // report the first failure.
    PlatformException? failure;
    for (final id in await _db.pendingDoseIdsForMedication(medicationId)) {
      try {
        await AlarmBridge.cancelDose(id);
      } on PlatformException catch (e) {
        failure ??= e;
      }
    }
    if (failure != null) throw failure;
  }

  static String _hhmm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// Always include the day because the notification can stay up past midnight.
  /// English abbreviations stay fixed so the notification text does not depend
  /// on the phone's locale.
  static String _doseLabel(DateTime t, DateTime now) {
    final time = _hhmm(t);
    const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    final day = '${weekdays[t.weekday - 1]} ${t.day} ${months[t.month - 1]}';
    return t.year == now.year ? '$day $time' : '$day ${t.year} $time';
  }
}
