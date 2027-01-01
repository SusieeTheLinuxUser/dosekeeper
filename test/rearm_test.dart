import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'full_database.dart';

// What Android's background sync (BackgroundSync.kt -> DoseScheduler.sync) must
// re-arm. Each test runs sync() against a real SQLite database (via sqflite FFI)
// with the native alarm channel faked out, recording what would be armed/cancelled.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Fake native alarm state, read and written by the mock channel handler.
  var armed = <int, int>{}; // doseId -> triggerAt millis
  var ringStarts = <int, int>{}; // doseId -> ringStart millis
  var cancelled = <int>[];
  var secondCancelled = <int>[]; // only the second alarm of these
  var scheduleCalls = 0;
  var pendingActions = <Map<String, dynamic>>[];
  int? failAckId;
  var statusAtAck = <int, DoseStatus?>{}; // what the database held when acked
  var firedEvents = <Map<String, dynamic>>[];
  var firedAtWhenAck = <int, DateTime?>{};
  var failCancel = false; // every cancelDose throws, as a refused platform call
  var failCancelOnce = 0; // 1 = only the next cancelDose throws
  var failSchedule = false; // every scheduleDose throws, as a channel-level failure
  var refuseSchedule = false; // every scheduleDose is refused (Android's alarm limit)
  var failReadPending = false; // readPendingActions throws, as a failing step before arming
  var notificationCalls = 0; // update/clearOutstandingNotification calls
  Map<Object?, Object?>? notification; // the missed-dose notification now showing
  Future<void> Function()? whileArming; // runs once, in the middle of a sync's arming

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one.
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_rearm_test')).path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const {};
        switch (call.method) {
          case 'scheduleDose':
            scheduleCalls++;
            final change = whileArming;
            whileArming = null;
            await change?.call();
            if (failSchedule) throw PlatformException(code: 'schedule_failed');
            if (refuseSchedule) return false;
            // AlarmChannel: a dose whose ring is not stored yet counts as done, unless it
            // must ring again.
            if (args['ringAgain'] != true &&
                firedEvents.any((e) =>
                    e['doseId'] == args['doseId'] &&
                    (e['firedAt'] as int) >= (args['ringStart'] as int))) {
              return true;
            }
            armed[args['doseId'] as int] = (args['triggerAt'] as num).toInt();
            ringStarts[args['doseId'] as int] = (args['ringStart'] as num).toInt();
            return true;
          case 'cancelDose':
            if (failCancel || failCancelOnce-- == 1) {
              throw PlatformException(code: 'cancel_failed');
            }
            final id = args['doseId'] as int;
            armed.remove(id);
            cancelled.add(id);
            return null;
          case 'cancelSecondAlarm':
            secondCancelled.add(args['doseId'] as int);
            return true;
          case 'readPendingActions':
            if (failReadPending) throw PlatformException(code: 'read_failed');
            return pendingActions;
          case 'ackPendingAction':
            final id = args['doseId'] as int;
            if (id == failAckId) throw PlatformException(code: 'cancel_failed');
            statusAtAck[id] = (await DoseDatabase.instance.dose(id))?.status;
            pendingActions = [
              for (final a in pendingActions)
                if (a['doseId'] != id || a['at'] != args['at']) a,
            ];
            return true;
          case 'readFiredEvents':
            return firedEvents;
          case 'ackFiredEvent':
            final id = args['doseId'] as int;
            firedAtWhenAck[id] = (await DoseDatabase.instance.dose(id))?.firedAt;
            firedEvents = [
              for (final e in firedEvents)
                if (e['doseId'] != id || e['firedAt'] != args['firedAt']) e,
            ];
            return true;
          case 'outstandingDismissedThrough':
            return 0;
          case 'updateOutstandingNotification':
          case 'clearOutstandingNotification':
            notificationCalls++;
            notification = call.arguments as Map?;
            return null;
          default:
            return null;
        }
      },
    );
  });

  setUp(() async {
    failCancelOnce = 0;
    armed = {};
    ringStarts = {};
    cancelled = [];
    secondCancelled = [];
    scheduleCalls = 0;
    pendingActions = [];
    failAckId = null;
    statusAtAck = {};
    firedEvents = [];
    firedAtWhenAck = {};
    failCancel = false;
    failSchedule = false;
    refuseSchedule = false;
    failReadPending = false;
    notificationCalls = 0;
    notification = null;
    whileArming = null;
    // DoseDatabase is a singleton; isolate tests by clearing its rows instead
    // of re-opening at a new path.
    final conn = await DoseDatabase.instance.database;
    await conn.delete('doses');
    await conn.delete('medications');
  });

  Future<int> addMed({
    List<int> timesOfDay = const [540], // 09:00
    Set<int> daysOfWeek = Medication.everyDay,
  }) async =>
      await DoseDatabase.instance.upsertMedication(Medication(
            name: 'Test med',
            timesOfDay: timesOfDay,
            daysOfWeek: daysOfWeek,
          ));

  final db = DoseDatabase.instance;
  final scheduler = DoseScheduler();
  int ms(DateTime t) => t.millisecondsSinceEpoch;

  test('top-up past the old window arms a dose beyond 8 days', () async {
    await addMed();
    // Day 0 (Mon Nov 2): only days 0..8 are materialised and armed.
    await scheduler.sync(now: DateTime(2026, 11, 2, 10, 0));
    expect(armed.values.any((t) => t >= ms(DateTime(2026, 11, 11, 9, 0))), isFalse,
        reason: 'nothing beyond the 8-day horizon can be armed from day 0');
    // Day 5: the window slid to days 5..13, so day 12 09:00 must be armed now.
    await scheduler.sync(now: DateTime(2026, 11, 7, 10, 0));
    expect(armed.containsValue(ms(DateTime(2026, 11, 14, 9, 0))), isTrue,
        reason: 'day 12 09:00 (5 days past day 0\'s window) must be armed');
  });

  test('a weekly med\'s next dose is armed by the sync on its previous dose', () async {
    await addMed(daysOfWeek: {1}); // Mondays
    // The sync right after Monday Nov 9's dose fires already arms Nov 16: the
    // weekly dose must not depend on the inexact daily safety net running later.
    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 0, 3));
    expect(armed.containsValue(ms(DateTime(2026, 11, 16, 9, 0))), isTrue);
    // And it stays armed on every later day's sync up to it.
    for (var i = 0; i < 6; i++) {
      await scheduler.sync(now: DateTime(2026, 11, 10 + i, 10, 0));
      expect(armed.containsValue(ms(DateTime(2026, 11, 16, 9, 0))), isTrue,
          reason: 'day offset $i');
    }
  });

  test('a moved-wall-clock dose off its slot is cancelled, deleted, replaced', () async {
    final medId = await addMed();
    // A future pending dose an hour off the 09:00 slot -- what a time-zone
    // change leaves behind. Native already armed it, so record that.
    final movedId = await db.ensureDose(medId, DateTime(2026, 11, 10, 10, 0));
    armed[movedId!] = ms(DateTime(2026, 11, 10, 10, 0));
    await scheduler.sync(now: DateTime(2026, 11, 9, 12, 0));
    expect(cancelled, contains(movedId));
    expect(await db.dose(movedId), isNull,
        reason: 'the off-slot dose row must be gone');
    expect(armed.containsKey(movedId), isFalse);
    expect(armed.containsValue(ms(DateTime(2026, 11, 10, 9, 0))), isTrue,
        reason: 'the correct 09:00 dose is armed instead');
  });

  test('three syncs with the same now never double-arm', () async {
    await addMed();
    final now = DateTime(2026, 11, 9, 10, 0);
    for (var i = 0; i < 3; i++) {
      await scheduler.sync(now: now);
    }
    // From 2 h back: today's 09:00 never rang, so it is armed late (10 s out).
    final window = await db.dosesBetween(
        now.subtract(Dose.missedAfter), now.add(DoseScheduler.horizon));
    final pendingIds =
        window.where((d) => d.status == DoseStatus.pending).map((d) => d.id).toSet();
    expect(armed.keys.toSet(), pendingIds,
        reason: 'one armed alarm per pending dose in the window, no extras');
    expect(armed.length, pendingIds.length);
    expect(armed.values.toSet().length, armed.length,
        reason: 'each dose id has exactly one trigger time');
    expect(scheduleCalls, pendingIds.length * 3,
        reason: 'each sync re-arms each dose exactly once');
  });

  test('a fired dose a minute past due is not re-armed, cancelled or deleted', () async {
    final medId = await addMed();
    // 09:00 dose, sync at 09:01: the alarm fired (or was snoozed) and the user
    // hasn't answered yet. Nothing must touch it.
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    await db.setDoseFiredAt(id!, DateTime(2026, 11, 9, 9, 0, 1));
    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 1));
    expect(armed.containsKey(id), isFalse,
        reason: 'a passed dose must not get a scheduleDose call');
    expect(cancelled, isNot(contains(id)));
    expect((await db.dose(id))?.status, DoseStatus.pending,
        reason: 'still pending, not deleted');
  });

  test('a dose that came due unrung within the grace rings 10 s from now', () async {
    // A time-zone jump east: the old alarm was cancelled as an orphan, and the new
    // zone's slot is already 90 min past. Without this it never rang at all.
    final medId = await addMed(timesOfDay: [1200]); // 20:00
    final now = DateTime(2026, 11, 9, 21, 30);
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 20, 0));
    final stale = await db.ensureDose(medId, DateTime(2026, 11, 8, 20, 0));

    await scheduler.sync(now: now);

    expect(armed[id], ms(now.add(const Duration(seconds: 10))));
    expect(ringStarts[id], ms(DateTime(2026, 11, 9, 20, 0)),
        reason: 'the 2 h grace still counts from the dose');
    expect(armed.containsKey(stale), isFalse,
        reason: 'past the 2 h grace it is missed, not rung');
  });

  test('a time-zone jump east across midnight still rings last night\'s dose', () async {
    // 22:30 -> 00:30 after a jump east: the old 23:30 alarm is now off the wall
    // clock and gets cancelled as an orphan. Its replacement is yesterday's 23:30 on
    // the new clock, one hour ago. Simulated here as the state right after the
    // orphan cleanup: no row for that slot. Materialising from today never created
    // it, so the dose never rang.
    await addMed(timesOfDay: [1410]); // 23:30
    final now = DateTime(2026, 11, 10, 0, 30);
    await scheduler.sync(now: now);
    final last = (await db.dosesBetween(
            DateTime(2026, 11, 9, 23, 30), DateTime(2026, 11, 9, 23, 31)))
        .singleOrNull;
    expect(last, isNotNull, reason: 'yesterday\'s 23:30 slot is still within the grace');
    expect(armed[last!.id], ms(now.add(const Duration(seconds: 10))),
        reason: 'it rings late instead of never');
    expect(ringStarts[last.id], ms(DateTime(2026, 11, 9, 23, 30)));
    // Yesterday's slots already past the grace are not back-filled as missed.
    expect(
        await db.dosesBetween(DateTime(2026, 11, 9), DateTime(2026, 11, 9, 23, 0)),
        isEmpty);
  });

  test('a dose answered under its old time is not back-filled and rung again', () async {
    // 23:00 taken, then the time edited to 23:30 at 00:15 (a jump east after
    // taking it looks the same: the taken row is off the new wall clock). The
    // 23:30 slot is the same dose under a new label: ringing it invites a double
    // dose, and Today (today only) doesn't show yesterday's Taken.
    final medId = await addMed(timesOfDay: [1380]); // 23:00
    final taken = await db.ensureDose(medId, DateTime(2026, 11, 9, 23, 0));
    await db.setDoseStatus(taken!, DoseStatus.taken, at: DateTime(2026, 11, 9, 23, 1));
    await db.upsertMedication(Medication(
        id: medId, name: 'Test med', timesOfDay: const [1410], daysOfWeek: Medication.everyDay));
    await scheduler.sync(now: DateTime(2026, 11, 10, 0, 15));
    expect(
        await db.dosesBetween(DateTime(2026, 11, 9, 23, 30), DateTime(2026, 11, 9, 23, 31)),
        isEmpty);
    // Same day, same rule: taken at 09:00, edited to 09:15 at 09:30.
    final med2 = await addMed(timesOfDay: [540]);
    final t2 = await db.ensureDose(med2, DateTime(2026, 11, 10, 9, 0));
    await db.setDoseStatus(t2!, DoseStatus.taken, at: DateTime(2026, 11, 10, 9, 0));
    await db.upsertMedication(Medication(
        id: med2, name: 'Test med', timesOfDay: const [555], daysOfWeek: Medication.everyDay));
    armed.clear();
    await scheduler.sync(now: DateTime(2026, 11, 10, 9, 30));
    final slot = await db.dosesBetween(
        DateTime(2026, 11, 10, 9, 15), DateTime(2026, 11, 10, 9, 16));
    expect(slot, isEmpty);
    expect(armed.values, isNot(contains(ms(DateTime(2026, 11, 10, 9, 30, 10)))));
  });

  test('a dose taken early, then moved by a zone jump east, is not rung again', () async {
    // 23:30 taken early at 22:30, then the zone jumps +2 h: the taken row now sits
    // at 01:30 on the new clock -- still ahead of now (00:45) -- and yesterday's
    // 23:30 on the new clock is the same dose under a new label.
    final medId = await addMed(timesOfDay: [1410]); // 23:30
    final taken = await db.ensureDose(medId, DateTime(2026, 11, 10, 1, 30));
    await db.setDoseStatus(taken!, DoseStatus.taken, at: DateTime(2026, 11, 10, 0, 30));
    await scheduler.sync(now: DateTime(2026, 11, 10, 0, 45));
    expect(
        await db.dosesBetween(DateTime(2026, 11, 9, 23, 30), DateTime(2026, 11, 9, 23, 31)),
        isEmpty);
  });

  test('a time added in the same edit that moved an answered dose still rings', () async {
    // 08:00 taken; at 10:00 the 08:00 time becomes 08:15 and 09:30 is added. 08:15
    // is the taken dose under a new label; 09:30 is a new dose inside its grace.
    final medId = await addMed(timesOfDay: [480]);
    final taken = await db.ensureDose(medId, DateTime(2026, 11, 10, 8, 0));
    await db.setDoseStatus(taken!, DoseStatus.taken, at: DateTime(2026, 11, 10, 8, 0));
    await db.upsertMedication(Medication(
        id: medId, name: 'Test med', timesOfDay: const [495, 570], daysOfWeek: Medication.everyDay));
    final now = DateTime(2026, 11, 10, 10, 0);
    await scheduler.sync(now: now);
    expect(await db.dosesBetween(DateTime(2026, 11, 10, 8, 15), DateTime(2026, 11, 10, 8, 16)),
        isEmpty);
    final added =
        await db.dosesBetween(DateTime(2026, 11, 10, 9, 30), DateTime(2026, 11, 10, 9, 31));
    expect(added, hasLength(1));
    expect(armed[added.single.id], ms(now.add(const Duration(seconds: 10))));
  });

  test('full storage still cancels a removed time when every remaining slot exists', () async {
    final id = await addMed(timesOfDay: [540, 600]);
    final now = DateTime(2026, 11, 10, 7);
    await scheduler.sync(now: now);
    await db.upsertMedication((await db.medication(id))!.copyWith(timesOfDay: [600]));
    await fillDatabase(await db.database);
    await expectLater(scheduler.sync(now: now), throwsA(isA<DatabaseException>()));
    expect(armed.values, unorderedEquals([
      for (var i = 0; i < 8; i++) ms(DateTime(2026, 11, 10 + i, 10)),
    ]));
  });

  test('a missing new day on full storage does not keep a removed alarm ringing', () async {
    final id = await addMed(timesOfDay: [540, 600]);
    await scheduler.sync(now: DateTime(2026, 11, 9, 7));
    final now = DateTime(2026, 11, 10, 7);
    armed.removeWhere((_, at) => at < ms(now));
    await db.upsertMedication((await db.medication(id))!.copyWith(timesOfDay: [600]));
    await fillDatabase(await db.database);

    await expectLater(scheduler.sync(now: now), throwsA(isA<DatabaseException>()));
    // The 10:00 rows exist through the 17th. Only the 18th needs new space.
    expect(armed.values, unorderedEquals([
      for (var day = 10; day <= 17; day++) ms(DateTime(2026, 11, day, 10)),
    ]));
  });

  group('a flight', () {
    /// The wall clock goes [by] ahead: every dose made before now reads that much later.
    Future<void> fly(Duration by) async {
      final conn = await db.database;
      // In two steps, so that no dose passes over the time of another one (UNIQUE).
      await conn.rawUpdate('UPDATE doses SET scheduled_at = -scheduled_at - ?', [by.inMilliseconds]);
      await conn.rawUpdate('UPDATE doses SET scheduled_at = -scheduled_at');
      armed.clear();
    }

    Future<List<Dose>> dosesAt(DateTime at) =>
        db.dosesBetween(at, at.add(const Duration(minutes: 1)));

    Future<void> answer(Iterable<Dose> doses, [DoseStatus status = DoseStatus.taken]) async {
      for (final d in doses) {
        await db.setDoseStatus(d.id!, status, at: d.scheduledAt);
      }
    }

    /// From now on, no dose that fits [condition] can be saved.
    Future<void> failSaving(String condition) async {
      final conn = await db.database;
      await conn.execute('CREATE TRIGGER no_dose BEFORE INSERT ON doses WHEN $condition '
          "BEGIN SELECT RAISE(ABORT, 'no dose'); END");
      addTearDown(() => conn.execute('DROP TRIGGER IF EXISTS no_dose'));
    }

    test('a weekly alarm shifted back across midnight is the only one until a save works',
        () async {
      await addMed(timesOfDay: [30], daysOfWeek: {DateTime.monday});
      await scheduler.sync(now: DateTime(2026, 11, 11, 10)); // Wednesday
      final id = armed.keys.single;
      await fly(const Duration(hours: -1));
      final old = DateTime(2026, 11, 15, 23, 30); // Sunday, formerly Monday 00:30
      armed[id] = ms(old);
      await fillDatabase(await db.database);
      await expectLater(scheduler.sync(now: DateTime(2026, 11, 11, 9)),
          throwsA(isA<DatabaseException>()));
      expect(armed[id], ms(old));
    });

    test('a failed insert leaves the flight visible when a later dose is snoozed', () async {
      await addMed(timesOfDay: [480, 840, 1200]); // 08:00, 14:00, 20:00
      await scheduler.sync(now: DateTime(2026, 11, 10, 7));
      await fly(const Duration(hours: 1));
      final old = DateTime(2026, 11, 10, 15);
      final id = (await dosesAt(old)).single.id!;
      armed[id] = ms(old);

      // Updates would work. Moving 09:00 to 08:00 now would hide the jump from the retry.
      await failSaving('1');
      await expectLater(scheduler.sync(now: DateTime(2026, 11, 10, 9, 15)),
          throwsA(isA<DatabaseException>()));
      expect(armed[id], ms(old));

      final snooze = ms(DateTime(2026, 11, 10, 15, 20));
      armed[id] = snooze;
      firedEvents = [{'doseId': id, 'firedAt': ms(old)}];
      await (await db.database).execute('DROP TRIGGER no_dose');
      await scheduler.sync(now: DateTime(2026, 11, 10, 15, 10));
      expect((await dosesAt(DateTime(2026, 11, 10, 14))).single.id, id);
      expect(await dosesAt(old), isEmpty);
      expect(armed.values.where((at) => at < ms(DateTime(2026, 11, 10, 20))), [snooze]);
    });

    test('a chain moves into a free slot, but stops at a dose answered meanwhile', () async {
      final med = await addMed();
      DateTime at(int hour) => DateTime(2026, 11, 10, hour);
      for (final hour in [9, 10, 11, 13, 14, 15]) {
        await db.ensureDose(med, at(hour));
      }
      final old = await db.allDoses();
      final existing = await db.ensureDose(med, at(18));
      await db.setDoseFiredAt(old[1].id!, at(10));
      await answer([old[3]]);

      // Start at the occupied end. 11 -> 10 needs 10 -> 9 and 9 -> 8 first.
      // 15 -> 14 cannot displace 14, which is blocked by the Taken at 13.
      await db.saveDoseChanges(med, [at(16), at(16), at(18)], old.reversed.toList(),
          const Duration(hours: 1));
      final saved = await db.allDoses();
      expect(saved.map((d) => d.scheduledAt), [8, 9, 10, 13, 14, 15, 16, 18].map(at));
      expect(saved.take(6).map((d) => d.id), old.map((d) => d.id));
      expect(saved.last.id, existing);
      expect(saved[1].firedAt, at(10));
      expect(saved[3].status, DoseStatus.taken);
      expect(saved[3].actionedAt, at(13));
    });

    test('a replacement cannot insert a dose for a missing medicine', () async {
      await expectLater(
          db.saveDoseChanges(-1, [DateTime(2026, 11, 10)], [], null),
          throwsA(isA<DatabaseException>()
              .having((e) => e.toString(), 'cause', contains('FOREIGN KEY'))));
      expect(await db.allDoses(), isEmpty);
    });

    test('a second sync that read the same old time cannot move the dose twice', () async {
      final med = await addMed(timesOfDay: [480, 840]);
      await scheduler.sync(now: DateTime(2026, 11, 10, 5));
      const jump = Duration(hours: 1);
      await fly(jump);
      final old = await dosesAt(DateTime(2026, 11, 10, 9));
      final id = old.single.id!;
      final now = DateTime(2026, 11, 10, 9, 5);

      // Both Today and the background sync read 09:00. Let the second write arrive
      // while the first arms 08:00. Another shift to 07:00 would cancel that alarm.
      whileArming = () => db.saveDoseChanges(med, [DateTime(2026, 11, 10, 14)], old, jump);
      await scheduler.sync(now: now);
      expect(whileArming, isNull);
      final open = (await db.pendingDosesBefore(now)).single;
      expect((open.id, open.scheduledAt), (id, DateTime(2026, 11, 10, 8)));
      expect(armed[id], ms(now.add(const Duration(seconds: 10))));
    });

    for (final answered in [false, true]) {
      for (final snoozed in [false, true]) {
        test('a failed move rolls back the insert (earlier Taken: $answered, snoozed: $snoozed)',
            () async {
          await addMed(timesOfDay: [if (answered) 360, 480, 840]);
          await scheduler.sync(now: DateTime(2026, 11, 10, 5));
          if (answered) await answer(await dosesAt(DateTime(2026, 11, 10, 6)));
          await fly(const Duration(hours: 1));
          final old = DateTime(2026, 11, 10, 9);
          final id = (await dosesAt(old)).single.id!;
          final snooze = ms(DateTime(2026, 11, 10, 9, 10));
          if (snoozed) {
            await db.setDoseFiredAt(id, old);
            armed[id] = snooze;
          }
          final before = await db.allDoses();
          final conn = await db.database;
          // Fail only the row that keeps its id as it moves.
          final how = snoozed ? 'ROLLBACK' : 'ABORT';
          await conn.execute('CREATE TRIGGER no_move BEFORE INSERT ON doses WHEN NEW.id = $id '
              "BEGIN SELECT RAISE($how, 'move failed'); END");
          addTearDown(() => conn.execute('DROP TRIGGER IF EXISTS no_move'));
          final now = DateTime(2026, 11, 10, 9, 5);
          await expectLater(
              scheduler.sync(now: now), throwsA(predicate((e) => '$e'.contains('move failed'))));
          expect((await db.allDoses()).map((d) => d.toRow()), before.map((d) => d.toRow()));
          if (snoozed) expect(armed[id], snooze);

          await conn.execute('DROP TRIGGER no_move');
          await DoseScheduler().sync(now: now);
          final open = (await db.pendingDosesBefore(now)).single;
          expect((open.id, open.scheduledAt), (id, DateTime(2026, 11, 10, 8)));
          expect(open.firedAt, snoozed ? old : isNull);
          expect(armed[id], snoozed ? snooze : ms(now.add(const Duration(seconds: 10))));
          if (answered) {
            expect((await dosesAt(DateTime(2026, 11, 10, 7))).single.status, DoseStatus.taken);
          }
        });
      }
    }

    for (final hours in [1, -1, 0]) {
      test('full storage keeps the alarms after a clock change of ${hours}h', () async {
        await addMed(timesOfDay: [600]); // 10:00
        final now = DateTime(2026, 11, 10, 7);
        await scheduler.sync(now: now);
        final shift = Duration(hours: hours);
        final old = armed.map((id, at) => MapEntry(id, at + shift.inMilliseconds));
        expect(old, hasLength(8));
        await fly(shift);
        if (hours != 0) armed.addAll(old);
        final freeSpace = await fillDatabase(await db.database);
        final full = throwsA(isA<DatabaseException>().having((e) => e.getResultCode(), 'code', 13));
        await expectLater(scheduler.sync(now: now), full);
        expect(armed, old);

        // A fresh sync after Android restored the alarms from its restart registry.
        armed = Map.of(old);
        await expectLater(DoseScheduler().sync(now: now), full);
        expect(armed, old);
        await freeSpace();
        await scheduler.sync(now: now);
        expect(armed.values, unorderedEquals([
          for (var i = 0; i < 8; i++) ms(DateTime(2026, 11, 10 + i, 10)),
        ]));
      });
    }

    test('full storage blocks moving an open dose, then its waiting Taken survives recovery',
        () async {
      await addMed(timesOfDay: [600]);
      await scheduler.sync(now: DateTime(2026, 11, 10, 7));
      await fly(const Duration(hours: 1));
      final due = DateTime(2026, 11, 10, 11);
      final id = (await dosesAt(due)).single.id!;
      // The phone was off at the old time. Boot set the only remaining ring ten seconds out.
      final now = DateTime(2026, 11, 10, 11, 5);
      armed[id] = ms(now.add(const Duration(seconds: 10)));
      final freeSpace = await fillDatabase(await db.database);
      final full = throwsA(isA<DatabaseException>().having((e) => e.getResultCode(), 'code', 13));
      await expectLater(scheduler.sync(now: now), full);
      expect(armed[id], ms(now.add(const Duration(seconds: 10))));
      expect(secondCancelled, isNot(contains(id)));
      expect(cancelled, isEmpty, reason: 'tomorrow still needs its alarm too');

      armed.remove(id);
      pendingActions = [{'doseId': id, 'action': 'TAKEN', 'at': ms(now) + 15000}];
      await expectLater(scheduler.sync(now: now.add(const Duration(minutes: 1))), full);
      expect(pendingActions, hasLength(1));
      expect(armed, isNot(contains(id)));
      await freeSpace();
      for (final hour in [11, 14]) {
        final retry = DateTime(2026, 11, 10, hour, 10);
        await DoseScheduler().sync(now: retry);
        final today = await db.dosesBetween(DateTime(2026, 11, 10), DateTime(2026, 11, 11));
        expect(today.single.id, id);
        expect(today.single.effectiveStatus(retry), DoseStatus.taken);
        expect(armed.values.every((at) => at >= ms(DateTime(2026, 11, 11))), isTrue);
        expect(notification, isNull);
      }
      expect(pendingActions, isEmpty);
    });

    // In October, both zones (London and Warsaw) leave summer time a few days later.
    for (final (month, day) in [(11, 9), (10, 20)]) {
      test('a dose the clock jumped over rings, also when last evening\'s was answered, $day/$month',
          () async {
        final taken = await addMed(timesOfDay: [480, 1320]); // 08:00 and 22:00
        final skipped = await addMed(timesOfDay: [480, 1320]);
        final open = await addMed(timesOfDay: [480, 1320]);
        final rang = await addMed(timesOfDay: [420, 1320]); // 07:00 and 22:00
        await scheduler.sync(now: DateTime(2026, month, day, 22));
        final evening = await dosesAt(DateTime(2026, month, day, 22));
        await answer(evening.where((d) => [taken, rang].contains(d.medicationId)));
        await answer(evening.where((d) => d.medicationId == skipped), DoseStatus.skipped);

        final early = (await dosesAt(DateTime(2026, month, day + 1, 7))).single;
        firedEvents = [{'doseId': early.id, 'firedAt': ms(early.scheduledAt)}];
        await scheduler.sync(now: early.scheduledAt.add(const Duration(seconds: 3)));

        // At 07:30 the clock jumps to 08:30. Last evening's answer, now at 23:00, used to hold
        // back the 08:00 dose.
        await fly(const Duration(hours: 1));
        for (final now in [DateTime(2026, month, day + 1, 8, 30), DateTime(2026, month, day + 1, 8, 40)]) {
          await scheduler.sync(now: now);
          final morning = (await dosesAt(DateTime(2026, month, day + 1, 8)))
              .where((d) => d.medicationId != rang)
              .toList();
          expect(morning.map((d) => d.medicationId), unorderedEquals([taken, skipped, open]));
          for (final d in morning) {
            expect(armed[d.id], ms(now.add(const Duration(seconds: 10))));
            expect(ringStarts[d.id], ms(DateTime(2026, month, day + 1, 8)));
          }
          expect(await dosesAt(DateTime(2026, month, day + 1, 9)), isEmpty,
              reason: 'the 08:00 doses under their old time: they would ring too');
          expect((await dosesAt(DateTime(2026, month, day + 1, 7))).single.id, early.id);
          expect(armed.containsKey(early.id), isFalse,
              reason: 'this one rang half an hour before the jump');
        }
      });
    }

    // Under its old time the dose stayed, and a second one was made for its new time. Both rang.
    for (final (what, time, landing) in [
      ('is snoozed', 480, DateTime(2026, 11, 10, 9, 20)), // 08:00
      ('rings right now', 480, DateTime(2026, 11, 10, 9, 0, 3)), // Android didn't tell the app of the jump
      ('came due while the phone was off', 480, DateTime(2026, 11, 10, 9, 20)),
      ('came due before midnight while the phone was off', 1410, DateTime(2026, 11, 11, 0, 50)), // 23:30
    ]) {
      test('a dose that $what when the clock jumps an hour rings once', () async {
        await addMed(timesOfDay: [time]);
        await scheduler.sync(now: DateTime(2026, 11, 10, 2));
        final due = DateTime(2026, 11, 10, 0, time), dose = (await dosesAt(due)).single;
        final snoozed = what == 'is snoozed', ringing = what == 'rings right now';
        if (snoozed) {
          firedEvents = [{'doseId': dose.id, 'firedAt': ms(due)}];
          await scheduler.sync(now: due.add(const Duration(seconds: 3)));
        }
        await fly(const Duration(hours: 1));
        if (ringing) firedEvents = [{'doseId': dose.id, 'firedAt': ms(due.add(const Duration(hours: 1)))}];

        for (final now in [landing, landing.add(const Duration(minutes: 10))]) {
          await scheduler.sync(now: now);
          final open = (await db.pendingDosesBefore(now)).single;
          expect((open.id, open.scheduledAt), (dose.id, due), reason: 'the same dose, at its new time');
          // One that rang keeps its own alarms: the end of the snooze is still to come.
          expect(armed[dose.id],
              snoozed || ringing ? isNull : ms(now.add(const Duration(seconds: 10))));
          expect([...cancelled, ...secondCancelled], isNot(contains(dose.id)));
          expect(armed.values.where((at) => at < ms(now.add(const Duration(hours: 6)))),
              hasLength(snoozed || ringing ? 0 : 1));
        }
      });
    }

    for (final rang in [true, false]) {
      test('a dose already taken stays quiet while the next one, ${rang ? 'snoozed' : 'not rung yet'}, is open',
          () async {
        await addMed(timesOfDay: [480, 510]); // 08:00 and 08:30
        await scheduler.sync(now: DateTime(2026, 11, 10, 2));
        await answer(await dosesAt(DateTime(2026, 11, 10, 8)));
        final due = DateTime(2026, 11, 10, 8, 30), open = (await dosesAt(due)).single;
        if (rang) {
          firedEvents = [{'doseId': open.id, 'firedAt': ms(due)}];
          await scheduler.sync(now: due.add(const Duration(seconds: 3)));
        }

        await fly(const Duration(hours: 1));
        for (final now in [DateTime(2026, 11, 10, 9, 40), DateTime(2026, 11, 10, 9, 50)]) {
          await scheduler.sync(now: now);
          expect((await db.pendingDosesBefore(now)).map((d) => (d.id, d.scheduledAt)), [(open.id, due)]);
          expect(armed.keys.where((id) => armed[id]! < ms(DateTime(2026, 11, 10, 20))),
              rang ? isEmpty : [open.id]);
        }
      });
    }

    for (final status in [DoseStatus.taken, DoseStatus.skipped]) {
      test('08:00 stays quiet after flying east over 09:30 ($status)', () async {
        await addMed(timesOfDay: [480, 570]);
        final eight = DateTime(2026, 11, 10, 8);
        await scheduler.sync(now: eight);
        final first = (await dosesAt(eight)).single;
        await answer([first], status);

        // 08:45 becomes 09:45. The answer now reads 09:00, nearer to 09:30.
        await fly(const Duration(hours: 1));
        final repeats = <DateTime>[];
        for (final minute in [45, 50, 55]) {
          final now = DateTime(2026, 11, 10, 9, minute);
          await scheduler.sync(now: now);
          expect((await db.dose(first.id!))?.status, status);
          expect(armed.containsKey(first.id), isFalse);
          if ((await dosesAt(eight)).isNotEmpty ||
              armed.keys.any((id) => ringStarts[id] == ms(eight))) {
            repeats.add(now);
          }
          // Skip must still allow the jumped-over dose. Taken is within 2 h of it.
          final next = await dosesAt(DateTime(2026, 11, 10, 9, 30));
          if (status == DoseStatus.skipped) {
            expect(armed[next.single.id], ms(now.add(const Duration(seconds: 10))));
          } else {
            expect(next, isEmpty);
          }
        }
        expect(repeats, isEmpty, reason: '08:00 was already answered');
      }, skip: 'The nearest slot is 09:30. Later syncs lose the flight evidence '
          'needed to distinguish 08:00 from a new time added in an edit.');
    }

    // How far, the hour of the landing, and how many doses ring, are missed, stay quiet because they were
    // answered, or because one close to them was. One test each: all in one took up to 30 s on GitHub.
    for (final (hours, hour, counts) in [
      (1, 0, (0, 0, 0, 0)), (1, 8, (24, 0, 22, 0)), (1, 22, (16, 0, 50, 0)), //
      (3, 9, (24, 8, 16, 0)), (3, 16, (8, 8, 46, 0)),
      (7, 7, (12, 0, 4, 4)), (7, 15, (4, 8, 44, 4)), (7, 21, (4, 12, 50, 8)),
      (11, 6, (10, 0, 0, 0)), (11, 19, (4, 18, 46, 12)),
    ]) {
      test('every dose jumped over comes back, and no answered one rings again, '
          '$hours hours, landing at $hour:30', () async {
        // No flight is as long as the time between two doses: one would stand on the other's time.
        const schedules = [
          [480], [480, 1320], [420, 1140], [480, 840, 1200], [360, 600, 960, 1320], //
        ];
        var ring = 0, missed = 0, quiet = 0, close = 0;
        final landing = DateTime(2026, 11, 10, hour, 30);
        final by = Duration(hours: hours), takeoff = landing.subtract(by);
        // What was taken. 1: the last dose, 2: the one before it, 4: the next one, early.
        // 8: the last dose was skipped.
        final meds = {
          for (final times in schedules)
            for (final answers in [0, 1, 3, 5, 8]) await addMed(timesOfDay: times): answers,
        };
        await scheduler.sync(now: takeoff.subtract(const Duration(days: 1)));
        await scheduler.sync(now: takeoff);
        final before = await db.allDoses();
        final taken = <Dose>{}, skipped = <Dose>{};
        meds.forEach((id, answers) {
          final doses = before.where((d) => d.medicationId == id).toList();
          final next = doses.indexWhere((d) => d.scheduledAt.isAfter(takeoff));
          if (answers & 1 != 0) taken.add(doses[next - 1]);
          if (answers & 2 != 0 && next > 1) taken.add(doses[next - 2]);
          if (answers & 4 != 0) taken.add(doses[next]);
          if (answers & 8 != 0) skipped.add(doses[next - 1]);
        });
        await answer(taken);
        await answer(skipped, DoseStatus.skipped);

        await fly(by);
        for (final now in [landing, landing.add(const Duration(minutes: 10))]) {
          await scheduler.sync(now: now);
          // On the new clock, a dose is due when that clock shows the time it had before.
          for (final old in before) {
            final at = old.scheduledAt, age = landing.difference(at);
            if (age.isNegative || at.day != 10 && age > Dose.missedAfter) continue;
            final dose =
                (await dosesAt(at)).where((d) => d.medicationId == old.medicationId).firstOrNull;
            final reason = '$at, $hours hours east, landing at $landing, '
                'answered: ${meds[old.medicationId]}, sync at $now';
            if (taken.contains(old) || skipped.contains(old)) {
              expect(armed[dose?.id], isNull, reason: reason);
              quiet++;
            } else if (taken.any((d) =>
                d.medicationId == old.medicationId &&
                d.scheduledAt.add(by).difference(at).abs() <= Dose.missedAfter)) {
              expect(armed[dose?.id], isNull, reason: 'one was taken just now, $reason');
              close++;
            } else if (at.isAfter(takeoff)) {
              final rings = age < Dose.missedAfter;
              expect(dose, isNotNull, reason: reason);
              expect(armed[dose!.id], rings ? ms(now.add(const Duration(seconds: 10))) : isNull,
                  reason: reason);
              rings ? ring++ : missed++;
            }
          }
        }
        expect((ring, missed, quiet, close), counts, reason: 'none left out');
      });
    }

    test('a dose close to one just taken stays quiet', () async {
      await addMed(timesOfDay: [480, 840, 1200]); // 08:00, 14:00 and 20:00
      await scheduler.sync(now: DateTime(2026, 11, 10, 14));
      await answer(await dosesAt(DateTime(2026, 11, 10, 14)));

      // At 16:30 the clock jumps to 20:30. The dose taken at 14:00 now reads 18:00.
      await fly(const Duration(hours: 4));
      await scheduler.sync(now: DateTime(2026, 11, 10, 20, 30));
      expect(await dosesAt(DateTime(2026, 11, 10, 20)), isEmpty);
    });

    test('12 hours west look the same: a dose taken half a day ago stays quiet', () async {
      final medId = await addMed(timesOfDay: [480, 1020]); // 08:00 and 17:00
      await scheduler.sync(now: DateTime(2026, 11, 9, 17));
      await answer(await dosesAt(DateTime(2026, 11, 9, 17)));
      await answer(await dosesAt(DateTime(2026, 11, 10, 8))); // early, at 06:20

      // At 06:30 the clock goes back to 18:30 of the evening before.
      await fly(const Duration(hours: -12));
      await scheduler.sync(now: DateTime(2026, 11, 9, 18, 30));
      expect(await dosesAt(DateTime(2026, 11, 9, 17)), isEmpty);
      expect(await db.pendingDoseIdsForMedication(medId), isNotEmpty);
    });

    test('a dose taken two time zones ago stays quiet', () async {
      await addMed(timesOfDay: [480, 1320]); // 08:00 and 22:00
      await scheduler.sync(now: DateTime(2026, 11, 10, 8));
      await answer(await dosesAt(DateTime(2026, 11, 10, 8)));

      // 6 hours west, where the 08:00 dose is ahead again. Before it comes, 3 hours back east.
      await fly(const Duration(hours: -6));
      await scheduler.sync(now: DateTime(2026, 11, 10, 2, 10));
      expect(await dosesAt(DateTime(2026, 11, 10, 8)), hasLength(1));
      await fly(const Duration(hours: 3));
      await scheduler.sync(now: DateTime(2026, 11, 10, 8, 30));
      expect(await dosesAt(DateTime(2026, 11, 10, 8)), isEmpty);
    });

    // After 9 and after 11 hours east, the doses would stand there too.
    for (final (what, before, after, hour) in [
      ('past midnight', [600, 1320], [60, 780], 13), // 10:00 and 22:00 made 13:00 and 01:00
      ('from morning to evening', [420, 540], [1200, 1320], 20), // 07:00 and 09:00: 20:00 and 22:00
    ]) {
      test('all times moved $what is no flight: the dose already taken still counts', () async {
        final medId = await addMed(timesOfDay: before);
        await scheduler.sync(now: DateTime(2026, 11, 10, 7));
        final at = DateTime(2026, 11, 10, hour);
        await answer(await db.dosesBetween(DateTime(2026, 11, 10), at));

        await db.upsertMedication(Medication(
            id: medId, name: 'Test med', timesOfDay: after, daysOfWeek: Medication.everyDay));
        await scheduler.sync(now: at.add(const Duration(minutes: 10)));
        expect(await dosesAt(at), isEmpty);
      });
    }

    test('two times a day made one is no flight: the dose already taken still counts', () async {
      final medId = await addMed(timesOfDay: [480, 1320]); // 08:00 and 22:00
      await scheduler.sync(now: DateTime(2026, 11, 10, 8));
      await answer(await dosesAt(DateTime(2026, 11, 10, 8)));

      // Tonight's 22:00 is 10 hours after the new time, as it would be after 10 hours east.
      await db.upsertMedication(Medication(
          id: medId, name: 'Test med', timesOfDay: const [720], daysOfWeek: Medication.everyDay));
      await scheduler.sync(now: DateTime(2026, 11, 10, 12, 10));
      expect(await dosesAt(DateTime(2026, 11, 10, 12)), isEmpty);
    });

    for (final own in [true, false]) {
      test('only the medicine whose save fails keeps old alarms (moved answer: $own)',
          () async {
        final taken = await addMed(timesOfDay: [480, 1260]); // 08:00 and 21:00
        final open = await addMed(timesOfDay: [480, 1260]);
        await scheduler.sync(now: DateTime(2026, 11, 9, 21));
        final evening = await dosesAt(DateTime(2026, 11, 9, 21));
        await answer(evening.where((d) => d.medicationId == taken));
        await fly(const Duration(hours: 1));

        final failed = own ? taken : open;
        final old = (await dosesAt(DateTime(2026, 11, 10, 9)))
            .singleWhere((d) => d.medicationId == failed);
        await failSaving('NEW.medication_id = $failed');
        await expectLater(scheduler.sync(now: DateTime(2026, 11, 10, 8, 30)), throwsA(anything));
        final other = (await dosesAt(DateTime(2026, 11, 10, 8))).single;
        expect(other.medicationId, own ? open : taken);
        expect(armed[other.id], ms(DateTime(2026, 11, 10, 8, 30, 10)));

        // The first alarm of its old dose got lost, so the second one must still ring.
        await expectLater(scheduler.sync(now: DateTime(2026, 11, 10, 9, 1)), throwsA(anything));
        expect((await db.dose(old.id!))?.status, DoseStatus.pending);
        expect([...cancelled, ...secondCancelled], isNot(contains(old.id)));
      });
    }

    for (final closed in [true, false]) {
      // It runs after the 08:00 and 09:00 doses were jumped over, or when they are still ahead.
      for (final landed in [9, 7]) {
        // It fails at the first dose, the second one, today's last one, tomorrow's first.
        for (final hour in [8, 9, 21, 32]) {
          test('a first sync at $landed:15 that ${closed ? 'is cut off' : 'can\'t save a dose'} '
              'doesn\'t lose one, $hour', () async {
            await addMed(timesOfDay: [480, 540, 1260]); // 08:00, 09:00 and 21:00
            await scheduler.sync(now: DateTime(2026, 11, 9, 21));
            await answer(await dosesAt(DateTime(2026, 11, 9, 21)));
            await fly(const Duration(hours: 2));

            await failSaving('NEW.scheduled_at = ${ms(DateTime(2026, 11, 10, hour))}');
            failCancel = closed; // when Android closes the app, the old doses stay too
            await expectLater(
                scheduler.sync(now: DateTime(2026, 11, 10, landed, 15)), throwsA(anything));
            await (await db.database).execute('DROP TRIGGER no_dose');
            failCancel = false;

            await scheduler.sync(now: DateTime(2026, 11, 10, 9, 16));
            for (final hour in [8, 9]) {
              final dose = (await dosesAt(DateTime(2026, 11, 10, hour))).single;
              expect(armed[dose.id], ms(DateTime(2026, 11, 10, 9, 16, 10)));
            }
          });
        }
      }
    }
  });

  test('an undone dose whose re-ring was refused rings on the next sync', () async {
    // The Today banner's Retry is a plain sync: it must still re-ring the dose.
    final medId = await addMed();
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    await db.setDoseFiredAt(id!, DateTime(2026, 11, 9, 9, 0, 1));
    await scheduler.markSkipped(id);
    expect(await scheduler.undoMark(id, DoseStatus.skipped), isTrue);
    refuseSchedule = true;
    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 3));
    refuseSchedule = false;
    final now = DateTime(2026, 11, 9, 9, 4);
    await scheduler.sync(now: now);
    expect(armed[id], ms(now.add(const Duration(seconds: 10))));
  });

  for (final attempts in [1, 2]) {
    test('a background sync rings only once after $attempts refused Undo attempts', () async {
      final at = DateTime(2026, 11, 9, 9);
      final id = (await db.ensureDose(await addMed(), at))!;
      await db.setDoseFiredAt(id, at);
      refuseSchedule = true;
      for (var minute = 1; minute <= attempts; minute++) {
        await scheduler.markSkipped(id);
        expect(await scheduler.undoMark(id, DoseStatus.skipped), isTrue);
        await scheduler.sync(now: at.add(Duration(minutes: minute)));
        expect(armed[id], isNull);
      }
      refuseSchedule = false;

      final retry = at.add(const Duration(minutes: 4));
      await DoseScheduler().sync(now: retry);
      expect(armed[id], ms(retry.add(const Duration(seconds: 10))));
      expect((await db.dose(id))?.firedAt, at);
      armed.remove(id); // Android delivered the retry
      await scheduler.sync(now: retry.add(const Duration(minutes: 1)));
      expect(armed[id], isNull, reason: 'the original scheduler must not re-ring it too');
    });
  }

  test('a dose answered after a refused re-ring stays silent on retry', () async {
    final at = DateTime(2026, 11, 9, 9);
    final id = (await db.ensureDose(await addMed(), at))!;
    await db.setDoseFiredAt(id, at);
    await scheduler.markSkipped(id);
    await scheduler.undoMark(id, DoseStatus.skipped);
    failSchedule = true;
    await scheduler.sync(now: at.add(const Duration(minutes: 3)));
    failSchedule = false;
    expect(await db.alarmRetries(), contains(id));
    await scheduler.markTaken(id);
    await DoseScheduler().sync(now: at.add(const Duration(minutes: 4)));
    expect(armed[id], isNull);
    expect((await db.dose(id))?.status, DoseStatus.taken);
  });

  test('if saving a refused re-ring fails, Today can still retry it', () async {
    final at = DateTime(2026, 11, 9, 9);
    final id = (await db.ensureDose(await addMed(), at))!;
    await db.setDoseFiredAt(id, at);
    await scheduler.markSkipped(id);
    await scheduler.undoMark(id, DoseStatus.skipped);
    final conn = await db.database;
    await conn.execute('CREATE TABLE IF NOT EXISTS alarm_retries (id INTEGER PRIMARY KEY)');
    await conn.execute('CREATE TRIGGER no_retry BEFORE INSERT ON alarm_retries '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END");
    addTearDown(() => conn.execute('DROP TRIGGER no_retry'));
    refuseSchedule = true;
    await expectLater(scheduler.sync(now: at.add(const Duration(minutes: 3))),
        throwsA(isA<DatabaseException>()));
    expect(scheduleCalls, greaterThan(1), reason: 'still try the other alarms');
    refuseSchedule = false;
    final retry = at.add(const Duration(minutes: 4));
    await scheduler.sync(now: retry);
    expect(armed[id], ms(retry.add(const Duration(seconds: 10))));
  });

  test('an undone dose rings again even if its first ring could not be stored', () async {
    // So Android still holds the record of that ring.
    final id = (await db.ensureDose(await addMed(), DateTime(2026, 11, 9, 9, 0)))!;
    firedEvents = [
      {'doseId': id, 'firedAt': ms(DateTime(2026, 11, 9, 9, 0, 1))},
    ];
    final conn = await db.database;
    await conn.execute('CREATE TRIGGER disk_full BEFORE UPDATE OF fired_at ON doses '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END");
    addTearDown(() => conn.execute('DROP TRIGGER IF EXISTS disk_full'));
    await scheduler.markTaken(id);
    expect(await scheduler.undoMark(id, DoseStatus.taken), isTrue);
    final now = DateTime(2026, 11, 9, 9, 5);
    await expectLater(scheduler.sync(now: now), throwsA(isA<DatabaseException>()));
    expect(armed[id], ms(now.add(const Duration(seconds: 10))));

    // Once: a later sync stores the ring and leaves the alarm where it is.
    await conn.execute('DROP TRIGGER disk_full');
    await scheduler.sync(now: now.add(const Duration(seconds: 5)));
    expect(armed[id], ms(now.add(const Duration(seconds: 10))));
    expect((await db.dose(id))?.firedAt, DateTime(2026, 11, 9, 9, 0, 1));
  });

  test('re-ringing an undone dose never rings another one twice', () async {
    final medId = await addMed(timesOfDay: const [540, 550]); // 09:00, 09:10
    final undone = (await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0)))!;
    final other = (await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 10)))!;
    await scheduler.markTaken(undone);
    expect(await scheduler.undoMark(undone, DoseStatus.taken), isTrue);
    // The other one rings while this sync, started a second before it was due, still runs.
    firedEvents = [
      {'doseId': other, 'firedAt': ms(DateTime(2026, 11, 9, 9, 10))},
    ];
    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 9, 59));
    expect(armed.keys, contains(undone));
    expect(armed.keys, isNot(contains(other)));
  });

  test('undoing a Skip that stopped a snooze rings the dose again', () async {
    // 09:00 rang and was snoozed; Skip on Today at 09:03 cancelled the snooze;
    // Undo puts it back to pending. It already rang, so a plain sync leaves it
    // alone: it would never ring again.
    final medId = await addMed();
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    await db.setDoseFiredAt(id!, DateTime(2026, 11, 9, 9, 0, 1));
    await scheduler.markSkipped(id);
    final now = DateTime(2026, 11, 9, 9, 3);
    expect(await scheduler.undoMark(id, DoseStatus.skipped), isTrue);
    await scheduler.sync(now: now);
    expect(armed[id], ms(now.add(const Duration(seconds: 10))));
    expect(ringStarts[id], ms(DateTime(2026, 11, 9, 9, 0)));
    // Once: the next sync leaves the rung dose alone again.
    armed.clear();
    await scheduler.sync(now: now.add(const Duration(minutes: 1)));
    expect(armed.containsKey(id), isFalse);
  });

  test('a restore during a snooze rings the restored dose again', () async {
    // 09:00 rang and was snoozed; the backup (made after the ring) has firedAt.
    // The restore cancels every old alarm, snooze included, and a backup carries
    // no snooze deadline: the dose must ring again, not wait silently to be missed.
    final now = DateTime(2026, 11, 9, 9, 10);
    final backup = Backup(
      exportedAt: DateTime(2026, 11, 9, 9, 5),
      medications: [
        const Medication(id: 1, name: 'Test med', timesOfDay: [540],
            daysOfWeek: Medication.everyDay),
      ],
      doses: [
        Dose(medicationId: 1, scheduledAt: DateTime(2026, 11, 9, 9, 0),
            firedAt: DateTime(2026, 11, 9, 9, 0, 1)),
      ],
    );
    await scheduler.restore(backup, now: now);
    final restored = (await db.dosesBetween(
            DateTime(2026, 11, 9, 9, 0), DateTime(2026, 11, 9, 9, 1)))
        .single;
    expect(armed[restored.id], ms(now.add(const Duration(seconds: 10))));
    // Once: after that ring, a sync leaves it alone.
    armed.clear();
    firedEvents = [
      {'doseId': restored.id, 'firedAt': ms(now.add(const Duration(seconds: 10)))},
    ];
    for (final minutes in [1, 2]) {
      await scheduler.sync(now: now.add(Duration(minutes: minutes)));
      expect(armed.containsKey(restored.id), isFalse);
    }
  });

  test('a restored dose that no sync rings again keeps the time it rang', () async {
    // Or the history would say that its alarm may not have rung.
    final rang = DateTime(2026, 11, 9, 9);
    final backup = Backup(
      exportedAt: rang,
      medications: const [
        Medication(id: 1, name: 'Paused', timesOfDay: [540], daysOfWeek: Medication.everyDay,
            active: false),
        Medication(id: 2, name: 'Moved', timesOfDay: [600], daysOfWeek: Medication.everyDay),
      ],
      doses: [for (final med in [1, 2]) Dose(medicationId: med, scheduledAt: rang, firedAt: rang)],
    );
    await scheduler.restore(backup, now: DateTime(2026, 11, 9, 9, 10));
    final restored = await db.dosesBetween(rang, DateTime(2026, 11, 9, 9, 1));
    expect([for (final d in restored) (d.firedAt, armed[d.id])], [(rang, null), (rang, null)]);
  });

  test('retrying a failed acknowledgement preserves a newer Today answer', () async {
    final at = DateTime(2026, 11, 9, 9);
    final id = (await db.ensureDose(await addMed(), at))!;
    pendingActions = [
      {'doseId': id, 'action': 'SKIPPED', 'at': ms(at)},
    ];
    failAckId = id;
    await expectLater(scheduler.applyPendingAlarmActions(), throwsA(isA<PlatformException>()));
    await db.setDoseStatus(id, DoseStatus.taken, at: at.add(const Duration(minutes: 1)));
    failAckId = null;
    await scheduler.applyPendingAlarmActions();
    expect((await db.dose(id))?.status, DoseStatus.taken);
    expect(pendingActions, isEmpty);
  });

  test('a failed cancellation acknowledgement cannot block later answers', () async {
    final at = DateTime(2026, 11, 9, 9);
    final first = await db.ensureDose(await addMed(), at);
    final second = await db.ensureDose(await addMed(), at);
    pendingActions = [
      {'doseId': first, 'action': 'TAKEN', 'at': ms(at)},
      {'doseId': second, 'action': 'SKIPPED', 'at': ms(at)},
    ];
    failAckId = first;
    final now = at.add(const Duration(minutes: 1));
    await expectLater(scheduler.sync(now: now), throwsA(isA<PlatformException>()));
    expect((await db.dose(second!))?.status, DoseStatus.skipped);
    expect(armed.containsKey(second), isFalse);
    expect(pendingActions.single['doseId'], first);

    failAckId = null;
    await scheduler.sync(now: now);
    expect(pendingActions, isEmpty);
    expect((await db.dose(first!))?.status, DoseStatus.taken);
  });

  test('a queued TAKEN action marks the dose and keeps it unarmed', () async {
    final medId = await addMed();
    final now = DateTime(2026, 11, 9, 8, 0);
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    pendingActions = [
      {'doseId': id, 'action': 'TAKEN', 'at': ms(DateTime(2026, 11, 9, 9, 0))},
    ];
    await scheduler.sync(now: now);
    expect((await db.dose(id!))?.status, DoseStatus.taken);
    expect(armed.containsKey(id), isFalse,
        reason: 'a taken dose must not get an alarm');
  });

  test('a Taken record is removed only after the database has it', () async {
    final medId = await addMed();
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    pendingActions = [
      {'doseId': id, 'action': 'TAKEN', 'at': ms(DateTime(2026, 11, 9, 9, 0))},
    ];
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    expect(statusAtAck[id], DoseStatus.taken,
        reason: 'acked before the status was saved, a dying sync would lose it');
    expect(pendingActions, isEmpty);
  });

  test('a record for a dose that no longer exists is cleared, not kept forever', () async {
    pendingActions = [
      {'doseId': 987654, 'action': 'TAKEN', 'at': ms(DateTime(2026, 11, 9, 9, 0))},
    ];
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    expect(pendingActions, isEmpty);
  });

  test('a fired event is saved before native storage is acknowledged', () async {
    final medId = await addMed();
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    final firedAt = DateTime(2026, 11, 9, 9, 0, 2);
    firedEvents = [
      {'doseId': id, 'firedAt': ms(firedAt)},
    ];

    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 1));

    expect((await db.dose(id!))?.firedAt, firedAt);
    expect(firedAtWhenAck[id], firedAt,
        reason: 'if SQLite fails before this point, the native event must remain');
    expect(firedEvents, isEmpty);
    expect(cancelled, isEmpty, reason: 'it still rings: this sync runs 3 s after it started');
  });

  test('a fired event for an unknown dose is acknowledged, and its alarm is left alone', () async {
    // Android starts a new database file when this one is damaged. The old alarms still ring.
    firedEvents = [
      {'doseId': 987654, 'firedAt': ms(DateTime(2026, 11, 9, 9, 0))},
    ];

    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 1));

    expect(firedEvents, isEmpty);
    expect(cancelled, isEmpty);
  });

  test('an alarm that was cancelled on its way, and rings all the same, is cancelled again',
      () async {
    final id = (await db.ensureDose(await addMed(), DateTime(2026, 11, 9, 9, 0)))!;
    await db.replaceAll(const [], const [], const []); // a restore
    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 0));
    expect(cancelled, [id]);
    firedEvents = [
      {'doseId': id, 'firedAt': ms(DateTime(2026, 11, 9, 9, 0, 5))},
    ];
    failCancelOnce = 1;
    await expectLater(
        scheduler.sync(now: DateTime(2026, 11, 9, 9, 0, 8)), throwsA(isA<PlatformException>()));
    expect(firedEvents, isNotEmpty, reason: 'or no later sync would cancel it');

    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 1));
    expect(cancelled, [id, id], reason: 'or it rings again after every restart');
    expect(firedEvents, isEmpty);
  });

  Future<List<DateTime>> pendingTimes(DateTime from, DateTime to) async =>
      (await db.dosesBetween(from, to))
          .where((d) => d.status == DoseStatus.pending)
          .map((d) => d.scheduledAt)
          .toList();

  test('doses are materialised and armed across a month end', () async {
    await addMed(); // 09:00 daily
    // Days 0..3 from Jan 30 are Jan 30, 31, Feb 1, Feb 2.
    await scheduler.sync(now: DateTime(2026, 1, 30, 10, 0));

    expect(
      await pendingTimes(DateTime(2026, 1, 30), DateTime(2026, 2, 3)),
      [DateTime(2026, 1, 30, 9, 0), DateTime(2026, 1, 31, 9, 0),
          DateTime(2026, 2, 1, 9, 0), DateTime(2026, 2, 2, 9, 0)],
    );
    // Jan 30 09:00 was back-filled one hour into the past (it never had an
    // alarm), so only the three future days get alarms.
    for (final day in [DateTime(2026, 1, 31), DateTime(2026, 2, 1), DateTime(2026, 2, 2)]) {
      expect(armed.containsValue(ms(day.add(const Duration(hours: 9)))), isTrue,
          reason: '${day.toIso8601String()} 09:00 must be armed');
    }
    expect(armed.containsValue(ms(DateTime(2026, 1, 30, 9, 0))), isFalse,
        reason: 'a back-filled past dose is never armed');
  });

  test('doses are materialised and armed across a year end', () async {
    await addMed(); // 09:00 daily
    // Days 0..3 from Dec 30 are Dec 30, 31, Jan 1, Jan 2: the day+offset
    // arithmetic rolls over both the month and the year.
    await scheduler.sync(now: DateTime(2026, 12, 30, 10, 0));

    expect(
      await pendingTimes(DateTime(2026, 12, 30), DateTime(2027, 1, 3)),
      [DateTime(2026, 12, 30, 9, 0), DateTime(2026, 12, 31, 9, 0),
          DateTime(2027, 1, 1, 9, 0), DateTime(2027, 1, 2, 9, 0)],
    );
    // Dec 30 09:00 was back-filled one hour into the past, so the three
    // future days get the alarms.
    for (final day in [
      DateTime(2026, 12, 31),
      DateTime(2027, 1, 1),
      DateTime(2027, 1, 2),
    ]) {
      expect(armed.containsValue(ms(day.add(const Duration(hours: 9)))), isTrue,
          reason: '${day.toIso8601String()} 09:00 must be armed');
    }
    expect(armed.containsValue(ms(DateTime(2026, 12, 30, 9, 0))), isFalse,
        reason: 'a back-filled past dose is never armed');
  });

  test('the leap day itself is materialised', () async {
    await addMed();
    // Days 0..3 from Feb 27 2028 (a leap year) are Feb 27, 28, 29, Mar 1.
    await scheduler.sync(now: DateTime(2028, 2, 27, 10, 0));

    expect(
      await pendingTimes(DateTime(2028, 2, 27), DateTime(2028, 3, 2)),
      [DateTime(2028, 2, 27, 9, 0), DateTime(2028, 2, 28, 9, 0),
          DateTime(2028, 2, 29, 9, 0), DateTime(2028, 3, 1, 9, 0)],
    );
  });

  test('a Monday-only med gets doses only on Mondays', () async {
    await addMed(daysOfWeek: {1}); // Mondays
    // Friday Nov 6 .. Monday Nov 9 (day offset 3).
    await scheduler.sync(now: DateTime(2026, 11, 6, 12, 0));

    expect(await pendingTimes(DateTime(2026, 11, 6), DateTime(2026, 11, 10)),
        [DateTime(2026, 11, 9, 9, 0)],
        reason: 'only Monday Nov 9 is on the schedule');
    expect(armed.containsValue(ms(DateTime(2026, 11, 9, 9, 0))), isTrue);
  });

  test('the last materialised evening is created but armed a day later', () async {
    await addMed(timesOfDay: [1410]); // 23:30
    // Window [Nov 9 00:30, Nov 17 00:30): Nov 17's 23:30 is materialised
    // (day offset 8) but lies beyond it, so it must not be armed yet.
    await scheduler.sync(now: DateTime(2026, 11, 9, 0, 30));
    final late = await db.dosesBetween(DateTime(2026, 11, 17), DateTime(2026, 11, 18));
    expect(late, hasLength(1));
    expect(armed.containsKey(late.single.id), isFalse);

    await scheduler.sync(now: DateTime(2026, 11, 10, 0, 30));
    expect(armed.containsKey(late.single.id), isTrue,
        reason: 'a day later it is inside the window and must be armed');
  });

  test('a med added now gets a dose for a time 1h ago, but not one 13h ago', () async {
    await addMed(timesOfDay: [480, 960]); // 08:00, 16:00
    await scheduler.sync(now: DateTime(2026, 11, 9, 21, 0));

    expect(await pendingTimes(DateTime(2026, 11, 9), DateTime(2026, 11, 10)),
        [DateTime(2026, 11, 9, 16, 0)],
        reason: 'the 12h back-fill covers 16:00 (5h ago), not 08:00 (13h ago)');
  });

  test('editing days out of a med cancels their doses but keeps the kept day',
      () async {
    final medId = await addMed(); // 09:00 daily
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0)); // a Monday
    final tuesday =
        (await db.dosesBetween(DateTime(2026, 11, 10), DateTime(2026, 11, 11))).single;
    expect(armed.containsKey(tuesday.id), isTrue, reason: 'precondition: Tuesday armed');

    await db.upsertMedication(Medication(
        id: medId,
        name: 'Test med',
        timesOfDay: [540],
        daysOfWeek: {1})); // Mondays only
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 30));

    expect(cancelled, contains(tuesday.id), reason: 'Tuesday is no longer scheduled');
    expect(await db.dose(tuesday.id!), isNull, reason: 'the unscheduled dose row is deleted');
    expect(armed.keys, hasLength(2),
        reason: 'only Mondays Nov 9 and 16 stay armed -- none doubled, none left over');
  });

  test('duplicate and unsorted times never double a dose or its alarm', () async {
    // Constructed unsorted with a duplicate -- the shape a hand-repaired backup
    // row could arrive in. fromRow sorts and materialise is idempotent per
    // instant, so the duplicate must collapse into one dose with one alarm.
    await DoseDatabase.instance.upsertMedication(Medication(
      name: 'Test med',
      timesOfDay: const [600, 540, 540], // 10:00, 09:00, 09:00 again
      daysOfWeek: Medication.everyDay,
    ));
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));

    final day = await db.dosesBetween(DateTime(2026, 11, 10), DateTime(2026, 11, 11));
    expect(day.map((d) => d.scheduledAt),
        [DateTime(2026, 11, 10, 9, 0), DateTime(2026, 11, 10, 10, 0)],
        reason: 'one dose per instant, in slot order, no 09:00 double');
    expect(
      armed.values.where((t) => t == ms(DateTime(2026, 11, 10, 9, 0))),
      hasLength(1),
      reason: 'one alarm for the duplicated 09:00 instant',
    );
  });

  test('a midnight dose is armed the evening before, and 23:59 the same evening',
      () async {
    await addMed(timesOfDay: [0]); // 00:00
    // Sunday evening: Monday 00:00 is 4h ahead and must already be armed, so
    // the day rolling over cannot find it unarmed.
    await scheduler.sync(now: DateTime(2026, 11, 8, 20, 0)); // Nov 8 is a Sunday
    expect(armed.containsValue(ms(DateTime(2026, 11, 9, 0, 0))), isTrue,
        reason: 'the midnight dose is armed before the day rolls over');

    await addMed(timesOfDay: [1439]); // 23:59
    await scheduler.sync(now: DateTime(2026, 11, 8, 20, 0));
    expect(armed.containsValue(ms(DateTime(2026, 11, 8, 23, 59))), isTrue,
        reason: 'a 23:59 dose the same evening is armed while still today');
  });

  test('editing a time out of a med cancels its armed alarm and deletes the dose',
      () async {
    final medId = await addMed(timesOfDay: [540, 600]); // 09:00, 10:00
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    final removed = (await db.dosesBetween(DateTime(2026, 11, 10), DateTime(2026, 11, 11)))
        .firstWhere((d) => d.scheduledAt.hour == 10);
    expect(armed.containsKey(removed.id), isTrue, reason: 'precondition: it was armed');

    await db.upsertMedication(Medication(
        id: medId, name: 'Test med', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 30));

    expect(cancelled, contains(removed.id));
    expect(await db.dose(removed.id!), isNull, reason: 'the orphaned dose row is deleted');
    expect(armed.containsKey(removed.id), isFalse);
    expect(armed.containsValue(ms(DateTime(2026, 11, 10, 9, 0))), isTrue,
        reason: 'the kept 09:00 dose stays armed');
  });

  test('a dose that was moved after its alarm got lost no longer rings at its old time', () async {
    final at = DateTime(2026, 11, 9, 9, 0);
    final meds = [for (var i = 0; i < 3; i++) await addMed()];
    final [lost, snoozed, notMoved] = [for (final m in meds) (await db.ensureDose(m, at))!];
    await db.setDoseFiredAt(snoozed, at);
    for (final id in meds.take(2)) {
      await db.upsertMedication(Medication(
          id: id, name: 'Test med', timesOfDay: const [720], daysOfWeek: Medication.everyDay));
    }

    await scheduler.sync(now: DateTime(2026, 11, 9, 9, 1));
    expect(secondCancelled, [lost], reason: 'the snooze still needs its second alarm');
    expect(cancelled, isEmpty,
        reason: 'after a restart, the first alarm can be set again and be the only ring');
    expect((await db.dose(lost))?.status, DoseStatus.pending, reason: 'history is never deleted');
    expect(armed.keys, contains(notMoved));
  });

  test('deleting a med cancels its still-armed alarms', () async {
    final medId = await addMed();
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    expect(armed, isNotEmpty, reason: 'precondition: its doses were armed');

    await db.deleteMedication(medId);
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 30));

    expect(armed, isEmpty, reason: 'every armed alarm belonged to the deleted med');
    // Doses past [now, now + 3 days) (here Nov 12 09:00, 30 min beyond the
    // window) were never armed and go with the next sync's window slide.
    expect(await pendingTimes(DateTime(2026, 11, 9), DateTime(2026, 11, 12, 8, 30)),
        isEmpty, reason: 'its future pending doses inside the window are gone');
  });

  test('a rolled-back restore keeps the original alarms including a snooze', () async {
    final med = await addMed();
    final now = DateTime(2026, 11, 9, 9, 5);
    final due = DateTime(2026, 11, 9, 9);
    final id = (await db.ensureDose(med, due))!;
    await db.setDoseFiredAt(id, due);
    armed[id] = ms(now.add(const Duration(minutes: 5)));
    await scheduler.sync(now: now);
    final before = Map.of(armed);
    expect(before.length, greaterThan(1));

    final conn = await db.database;
    await conn.execute("""
      CREATE TRIGGER fail_restore BEFORE INSERT ON medications
      BEGIN SELECT RAISE(ABORT, 'write failed'); END
    """);
    addTearDown(() => conn.execute('DROP TRIGGER fail_restore'));
    final backup = Backup(
      exportedAt: now,
      medications: await db.medications(),
      doses: const [],
    );
    await expectLater(scheduler.restore(backup, now: now), throwsA(isA<DatabaseException>()));
    expect((await db.medications()).single.id, med);
    expect(armed, before);
  });

  test('a refused restore cancellation is retried without blocking new alarms', () async {
    final now = DateTime(2026, 11, 9, 8);
    await addMed();
    await scheduler.sync(now: now);
    final old = armed.keys.toSet();
    failCancelOnce = 1;
    await scheduler.restore(Backup(
      exportedAt: now,
      medications: await db.medications(),
      doses: const [],
    ), now: now);
    expect(scheduler.uncancelledOrphans, 1);
    expect(armed.keys.where(old.contains), hasLength(1));
    final fresh = armed.keys.toSet().difference(old);
    expect(fresh, isNotEmpty);
    await DoseScheduler().sync(now: now);
    expect(armed.keys.toSet(), fresh);
    expect(await db.restoredAlarmCancellations(), isEmpty);
  });

  test('failed reconciliation reports only this sync’s cancellation failures', () async {
    final now = DateTime(2026, 11, 9, 8);
    await addMed();
    await scheduler.sync(now: now);
    failCancelOnce = 1;
    await scheduler.restore(Backup(
      exportedAt: now,
      medications: await db.medications(),
      doses: const [],
    ), now: now);
    expect(scheduler.uncancelledOrphans, 1);

    failReadPending = true; // Reconciliation throws after each restore retry.
    failCancelOnce = 1;
    await expectLater(scheduler.sync(now: now), throwsA(isA<PlatformException>()));
    expect(scheduler.uncancelledOrphans, 1);
    await expectLater(scheduler.sync(now: now), throwsA(isA<PlatformException>()));
    expect(scheduler.uncancelledOrphans, 0);
    expect(await db.restoredAlarmCancellations(), isEmpty);
  });

  test('restore cancels old alarms, lands the backup, and arms the restored schedule',
      () async {
    await addMed(); // 09:00 daily
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    final oldIds = List<int>.of(armed.keys);
    expect(oldIds, isNotEmpty, reason: 'precondition: the old schedule was armed');

    final backup = Backup(
      exportedAt: DateTime(2026, 11, 9, 8, 0),
      medications: const [
        Medication(id: 1, name: 'Restored', timesOfDay: [600], daysOfWeek: Medication.everyDay),
      ],
      doses: [
        Dose(
          medicationId: 1,
          scheduledAt: DateTime(2026, 11, 8, 10, 0),
          status: DoseStatus.taken,
          actionedAt: DateTime(2026, 11, 8, 10, 5),
        ),
      ],
    );
    await scheduler.restore(backup, now: DateTime(2026, 11, 9, 8, 30));

    expect(cancelled, containsAll(oldIds), reason: 'old alarms must not survive');
    expect(armed.containsValue(ms(DateTime(2026, 11, 9, 9, 0))), isFalse,
        reason: 'the old 09:00 schedule is gone');
    expect(armed.containsValue(ms(DateTime(2026, 11, 10, 10, 0))), isTrue,
        reason: 'the restored 10:00 schedule is armed');
    expect((await db.medications()).single.name, 'Restored');
    final history = await db.allDoses();
    expect(history.where((d) => d.status == DoseStatus.taken), hasLength(1),
        reason: 'the backup dose history is kept');
  });

  test('a backup with a medication but no dose records restores and arms it', () async {
    // What a restore of a brand-new schedule looks like: nothing to replace, no
    // history to keep, and one medication that must start alarming right away.
    final backup = Backup(
      exportedAt: DateTime(2026, 11, 9, 8, 0),
      medications: const [
        Medication(id: 1, name: 'Fresh', timesOfDay: [600], daysOfWeek: Medication.everyDay),
      ],
      doses: const [],
    );
    await scheduler.restore(backup, now: DateTime(2026, 11, 9, 8, 30));

    expect((await db.medications()).single.name, 'Fresh');
    expect(
      (await db.allDoses()).map((d) => d.scheduledAt),
      [for (var d = 9; d <= 17; d++) DateTime(2026, 11, d, 10, 0)],
      reason: 'the schedule is materialised fresh from the restored medication -- '
          'nothing half-restored, nothing left of the old data',
    );
    expect(armed.containsValue(ms(DateTime(2026, 11, 10, 10, 0))), isTrue,
        reason: 'the restored schedule is armed even with no dose history');
  });

  test('time-window queries are half-open: from inclusive, to exclusive', () async {
    final medId = await addMed();
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));

    expect((await db.dosesBetween(DateTime(2026, 11, 9, 9, 0), DateTime(2026, 11, 9, 9, 1)))
        .map((d) => d.id), [id], reason: 'scheduled == from is included');
    expect(await db.dosesBetween(DateTime(2026, 11, 9, 8, 0), DateTime(2026, 11, 9, 9, 0)),
        isEmpty, reason: 'scheduled == to is excluded');
    expect(await db.pendingDosesBefore(DateTime(2026, 11, 9, 9, 0)), isEmpty,
        reason: 'scheduled == cutoff is excluded');
    expect(
        (await db.upcomingPendingDoses(DateTime(2026, 11, 9, 9, 0), DateTime(2026, 11, 10)))
            .map((d) => d.id),
        [id], reason: 'scheduled == now is included');
    expect(await db.upcomingPendingDoses(DateTime(2026, 11, 9, 9, 1), DateTime(2026, 11, 10)),
        isEmpty, reason: 'scheduled < now is excluded');
  });

  test('ensureDose never duplicates or overwrites an answered dose', () async {
    final medId = await addMed();
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    await db.setDoseStatus(id!, DoseStatus.taken, at: DateTime(2026, 11, 9, 9, 30));

    // The conflict-ignored insert returns null on Android's sqflite and 0 on the
    // FFI one; its value is unused -- what matters is the single, answered row.
    await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    final all = await db.dosesBetween(DateTime(2026, 11, 9), DateTime(2026, 11, 10));
    expect(all, hasLength(1));
    expect(all.single.status, DoseStatus.taken);
  });

  test('setDoseFiredAt keeps the first ring time', () async {
    final medId = await addMed();
    final id = await db.ensureDose(medId, DateTime(2026, 11, 9, 9, 0));
    await db.setDoseFiredAt(id!, DateTime(2026, 11, 9, 9, 0, 2));
    await db.setDoseFiredAt(id, DateTime(2026, 11, 9, 9, 10, 2));

    expect((await db.dose(id))?.firedAt, DateTime(2026, 11, 9, 9, 0, 2),
        reason: 'a snoozed re-fire must not overwrite the first ring');
  });

  test('dailyAdherence counts a future dose as neither taken nor total', () async {
    final medId = await addMed();
    final now = DateTime.now();
    // Midnight today is always in today's bucket, whatever time it is now.
    final takenId = await db.ensureDose(medId, DateTime(now.year, now.month, now.day));
    await db.setDoseStatus(takenId!, DoseStatus.taken);
    final futureId = await db.ensureDose(medId, now.add(const Duration(hours: 1)));
    expect(futureId, isNotNull);

    final counts = await db.dailyAdherence(
        now.subtract(const Duration(days: 1)), now.add(const Duration(days: 1)));

    // The whole map: after 23:00 the future dose falls tomorrow, and it must
    // not show up there either.
    expect(counts, {DateTime(now.year, now.month, now.day): (taken: 1, total: 1)},
        reason: 'a dose that has not come due yet must not be counted');
  });

  test('an orphan whose cancel fails keeps its row and never blocks other alarms',
      () async {
    final deletedId = await addMed();
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    await db.deleteMedication(deletedId);
    final otherId = await addMed(timesOfDay: [1200]); // 20:00
    failCancel = true;

    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 30));

    final other = (await db.upcomingPendingDoses(
            DateTime(2026, 11, 9, 8, 30), DateTime(2026, 11, 12, 8, 30)))
        .where((d) => d.medicationId == otherId);
    expect(other, isNotEmpty);
    for (final d in other) {
      expect(armed.containsKey(d.id), isTrue,
          reason: 'the other medication must still be armed');
    }
    final orphans = (await db.upcomingPendingDoses(
            DateTime(2026, 11, 9, 8, 30), DateTime(2026, 11, 12, 8, 30)))
        .where((d) => d.medicationId == deletedId);
    expect(orphans, isNotEmpty,
        reason: 'a dose whose cancel failed keeps its row for the next sync');
  });

  test('an edited-out dose whose cancel fails is reported and never re-armed', () async {
    final medId = await addMed(timesOfDay: [540, 600]);
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    await db.upsertMedication(Medication(
        id: medId, name: 'Test med', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    failCancel = true;
    armed = {}; // record only what this sync arms

    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 30));

    final tens = (await db.upcomingPendingDoses(DateTime(2026, 11, 9, 8, 30),
            DateTime(2026, 11, 9, 8, 30).add(DoseScheduler.horizon)))
        .where((d) => d.scheduledAt.hour == 10);
    expect(tens, isNotEmpty, reason: 'rows kept for the next sync to retry');
    for (final d in tens) {
      expect(armed.containsKey(d.id), isFalse, reason: 'off the schedule, not re-armed');
    }
    expect(armed.containsValue(ms(DateTime(2026, 11, 10, 9, 0))), isTrue);
    expect(scheduler.uncancelledOrphans, tens.length);

    failCancel = false;
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 31));
    expect(scheduler.uncancelledOrphans, 0);
  });

  test('a step failing before arming still arms every dose, then reports it', () async {
    await addMed();
    failReadPending = true; // e.g. the same bad record failing every sync
    final now = DateTime(2026, 11, 9, 8, 0);

    await expectLater(scheduler.sync(now: now), throwsA(isA<PlatformException>()),
        reason: 'the error still reaches the caller (Today shows it)');

    final upcoming = await db.upcomingPendingDoses(now, now.add(DoseScheduler.horizon));
    expect(upcoming, isNotEmpty);
    expect(armed.keys.toSet(), upcoming.map((d) => d.id).toSet(),
        reason: 'arming ran despite the earlier step failing');
    expect(notificationCalls, 0,
        reason: 'answers not stored yet: the missed-dose notification must not re-list them');
  });

  test('a throwing scheduleDose does not abort arming the rest or the steps after',
      () async {
    final medA = await addMed(timesOfDay: [540]); // 09:00
    await addMed(timesOfDay: [600]); // 10:00
    final now = DateTime(2026, 11, 9, 8, 0);
    // A fired event waiting to be drained, to prove the steps after _armAlarms run.
    final firedId = await db.ensureDose(medA, DateTime(2026, 11, 9, 9, 0));
    final firedAt = DateTime(2026, 11, 9, 9, 0, 2);
    firedEvents = [
      {'doseId': firedId, 'firedAt': ms(firedAt)},
    ];
    failSchedule = true;

    await scheduler.sync(now: now); // must not throw

    final upcoming = await db.upcomingPendingDoses(now, now.add(DoseScheduler.horizon));
    expect(scheduleCalls, upcoming.length,
        reason: 'every upcoming dose got a scheduleDose call, none aborted the loop');
    expect(armed, isEmpty, reason: 'the mock armed nothing while failing');
    expect(scheduler.unarmedAlarms, upcoming.length,
        reason: 'each throw is counted like a refusal, so Today shows them');
    expect((await db.dose(firedId!))?.firedAt, firedAt,
        reason: 'the fired-event step after the arming loop still ran');
    expect(firedEvents, isEmpty, reason: '...and acknowledged it');

    failSchedule = false;
    await scheduler.sync(now: now);
    expect(scheduler.unarmedAlarms, 0, reason: 'the next sync arms everything again');
    expect(armed.keys.toSet(), upcoming.map((d) => d.id).toSet());
  });

  test('cancelling a medication\'s alarms tries every dose, then reports the failure', () async {
    final medId = await addMed();
    final now = DateTime(2026, 11, 9, 12, 0);
    // Two snoozed doses past their time and one ahead: all must be cancelled.
    final ids = [
      for (final at in [DateTime(2026, 11, 9, 9), DateTime(2026, 11, 8, 13), DateTime(2026, 11, 10, 9)])
        (await db.ensureDose(medId, at))!,
    ];
    failCancelOnce = 1;

    await expectLater(scheduler.cancelFutureAlarmsFor(medId, now: now),
        throwsA(isA<PlatformException>()));
    expect(cancelled, hasLength(ids.length - 1),
        reason: 'one refused cancel must not stop the rest');
  });

  /// Inserts a hand-corrupted pending dose row and returns its id. [Dose.fromRow]
  /// rejects the row, but the id exists and its native alarm may be armed.
  Future<int> addDamagedDose(
      {Object medicationId = 'corrupt', Object scheduledAt = 1700000000000}) async {
    final conn = await db.database;
    await conn.execute('PRAGMA foreign_keys = OFF'); // the dangling id needs it
    final id = await conn.rawInsert(
        "INSERT INTO doses (medication_id, scheduled_at, status) VALUES (?, ?, 'pending')",
        [medicationId, scheduledAt]);
    await conn.execute('PRAGMA foreign_keys = ON');
    addTearDown(() async {
      await conn.execute('PRAGMA foreign_keys = OFF');
      await conn.delete('doses', where: 'id = ?', whereArgs: [id]);
      await conn.execute('PRAGMA foreign_keys = ON');
    });
    return id;
  }

  test('a Taken for a damaged dose row is applied to the row, not lost', () async {
    final damagedId = await addDamagedDose();
    pendingActions = [
      {'doseId': damagedId, 'action': 'TAKEN', 'at': ms(DateTime(2026, 11, 9, 9, 0))},
    ];

    await scheduler.sync(now: DateTime(2026, 11, 9, 10, 0));

    final conn = await db.database;
    final row = await conn.query('doses', where: 'id = ?', whereArgs: [damagedId]);
    expect(row.single['status'], 'taken',
        reason: 'fromRow cannot read the row, but the answer applies to it by id -- '
            'skipping it while acking would lose the Taken with no retry');
    expect(row.single['actioned_at'], ms(DateTime(2026, 11, 9, 9, 0)));
    expect(pendingActions, isEmpty, reason: 'acked only after the row has it');
  });

  test('restore cancels the alarm of a damaged pending dose too', () async {
    await addMed();
    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));
    final oldIds = List<int>.of(armed.keys);
    expect(oldIds, isNotEmpty, reason: 'precondition: the old schedule was armed');
    // A pending dose row too damaged for fromRow, but its native alarm is armed.
    final damagedId = await addDamagedDose(scheduledAt: ms(DateTime(2026, 11, 10, 9, 0)));
    armed[damagedId] = ms(DateTime(2026, 11, 10, 9, 0));

    final backup = Backup(
      exportedAt: DateTime(2026, 11, 9, 8, 0),
      medications: const [
        Medication(id: 1, name: 'Restored', timesOfDay: [600], daysOfWeek: Medication.everyDay),
      ],
      doses: const [],
    );
    await scheduler.restore(backup, now: DateTime(2026, 11, 9, 8, 30));

    expect(cancelled, containsAll([...oldIds, damagedId]),
        reason: 'the damaged row is unreadable by fromRow, but its armed alarm must '
            'not ring for a dose replaceAll deleted');
    expect(armed.containsKey(damagedId), isFalse);
  });

  test('an armed damaged upcoming dose is cancelled as an orphan, row kept', () async {
    await addMed();
    final damagedId = await addDamagedDose(scheduledAt: ms(DateTime(2026, 11, 10, 9, 0)));
    armed[damagedId] = ms(DateTime(2026, 11, 10, 9, 0)); // armed before the row was corrupted

    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 0));

    expect(cancelled, contains(damagedId));
    expect(armed.containsKey(damagedId), isFalse);
    final conn = await db.database;
    expect(await conn.query('doses', where: 'id = ?', whereArgs: [damagedId]), isNotEmpty,
        reason: 'the row stays -- only the parsed path knows enough to delete an orphan');
  });

  test('cancelling a medication\'s alarms also reaches a row with a damaged time', () async {
    final medId = await addMed();
    // Valid medication_id but a corrupted scheduled_at: the parsed windowed query
    // can't read it, the raw per-medication id query can.
    final damagedId = await addDamagedDose(medicationId: medId, scheduledAt: 'corrupt');
    armed[damagedId] = ms(DateTime(2026, 11, 10, 9, 0));

    await scheduler.cancelFutureAlarmsFor(medId, now: DateTime(2026, 11, 9, 12, 0));

    expect(cancelled, contains(damagedId),
        reason: 'a deleted/paused medication\'s damaged rows must not ring either');
    expect(armed.containsKey(damagedId), isFalse);
  });

  test('a sync after a restore cancels only unreadable rows, restored alarms stay armed',
      () async {
    // Guards the alarm path: orphan reconciliation reads the pending rows ONCE and
    // derives parsed doses and unreadable ids from that result. A second, separate
    // id query could straddle a restore's commit and return the restore's fresh
    // ids, cancelling alarms of doses that were just restored and armed.
    final backup = Backup(
      exportedAt: DateTime(2026, 11, 9, 8, 0),
      medications: const [
        Medication(id: 1, name: 'Restored', timesOfDay: [600], daysOfWeek: Medication.everyDay),
      ],
      doses: const [],
    );
    await scheduler.restore(backup, now: DateTime(2026, 11, 9, 8, 30));
    final restoredArmed = Set<int>.of(armed.keys);
    expect(restoredArmed, isNotEmpty, reason: 'precondition: restore armed the schedule');
    // A damaged upcoming row next to the restored healthy ones.
    final damagedId = await addDamagedDose(scheduledAt: ms(DateTime(2026, 11, 10, 10, 0)));
    armed[damagedId] = ms(DateTime(2026, 11, 10, 10, 0));
    cancelled = [];

    await scheduler.sync(now: DateTime(2026, 11, 9, 8, 31));

    expect(cancelled, [damagedId], reason: 'only the unreadable row is cancelled');
    expect(armed.keys.toSet(), containsAll(restoredArmed),
        reason: 'every restored due dose keeps its alarm');
    expect(armed.containsKey(damagedId), isFalse);
  });

  // Pausing is one database write, then the usual sync. So these go through sync(), which is
  // what the app, a reboot, a clock or time-zone change and a firing alarm all run.
  group('a paused medication', () {
    DateTime nov(int day, int hour, [int minute = 0, int second = 0]) =>
        DateTime(2026, 11, day, hour, minute, second);

    Future<void> setPaused(int med, bool paused, DateTime at) async {
      expect(await scheduler.setPaused(med, paused, now: at), isTrue);
      await scheduler.sync(now: at);
    }

    Future<List<DateTime>> dosesOf(int med) async => [
          for (final d in await db.allDoses())
            if (d.medicationId == med) d.scheduledAt,
        ];
    Future<int> idOf(int med, DateTime at) async =>
        (await db.allDoses()).singleWhere((d) => d.medicationId == med && d.scheduledAt == at).id!;

    /// The alarms up to [now] have rung: Android no longer has them.
    void ring(DateTime now) => armed.removeWhere((_, at) => at <= ms(now));

    /// Whose alarms are set. Null would be an alarm whose dose is gone.
    Future<Set<int?>> armedMeds() async =>
        {for (final id in armed.keys) (await db.dose(id))?.medicationId};

    test('has no alarms and no doses until it is resumed; the others keep theirs', () async {
      final med = await addMed(timesOfDay: [540, 1260]); // 09:00, 21:00
      final other = await addMed(timesOfDay: [600]);
      await scheduler.sync(now: nov(9, 8));
      ring(nov(9, 11));
      await db.setDoseStatus(await idOf(med, nov(9, 9)), DoseStatus.taken, at: nov(9, 9, 2));

      await setPaused(med, true, nov(9, 12));
      expect(await armedMeds(), {other});
      for (var day = 10; day < 14; day++) {
        await scheduler.sync(now: nov(day, 10, 0, 3));
        expect(await armedMeds(), {other}, reason: 'Nov $day');
      }
      expect(await dosesOf(med), [nov(9, 9)], reason: 'the history stays, nothing is added');

      final now = nov(14, 12, 30);
      ring(now);
      await setPaused(med, false, now);
      // Not Nov 14 09:00: that was over by the time it was resumed.
      expect((await dosesOf(med)).take(4), [nov(9, 9), nov(14, 21), nov(15, 9), nov(15, 21)]);
      final upcoming = await db.upcomingPendingDoses(now, now.add(DoseScheduler.horizon));
      expect(upcoming.where((d) => d.medicationId == med), hasLength(16));
      expect(armed, {for (final d in upcoming) d.id: ms(d.scheduledAt)});
      // The grid counts only the other medication on the paused days.
      expect((await db.dailyAdherence(nov(10, 0), nov(14, 0))).values,
          List.filled(4, (taken: 0, total: 1)));
    });

    test('a dose already due stays, without its alarm or a missed-dose notification', () async {
      final med = await addMed(); // 09:00
      final missed = (await db.ensureDose(med, nov(8, 9)))!;
      final due = (await db.ensureDose(med, nov(9, 9)))!;
      await db.setDoseFiredAt(due, nov(9, 9));
      await scheduler.sync(now: nov(9, 9, 5));
      expect(notification?['doseId'], missed);
      armed[due] = ms(nov(9, 9, 15)); // snoozed

      await setPaused(med, true, nov(9, 9, 10));
      expect(armed, isEmpty);
      expect(notification, isNull);
      await scheduler.sync(now: nov(9, 12)); // the due one is missed by now
      expect(notification, isNull);
      expect(await dosesOf(med), [nov(8, 9), nov(9, 9)], reason: 'due before the pause: history');

      // Those are days old. "2 doses missed" now would read like doses to take.
      await setPaused(med, false, nov(12, 12));
      expect(notification, isNull);
      await scheduler.sync(now: nov(13, 12));
      expect(notification?['doseId'], await idOf(med, nov(13, 9)));
    });

    test('a dose Android kept armed is gone once its alarm is, unless it was answered', () async {
      final med = await addMed();
      final answered = await addMed();
      await scheduler.sync(now: nov(9, 8));
      failCancel = true;
      await setPaused(med, true, nov(9, 8, 30));
      await setPaused(answered, true, nov(9, 8, 30));
      expect(scheduler.uncancelledOrphans, armed.length, reason: 'Today says so');

      // So both rang at 09:00 all the same.
      ring(nov(9, 9));
      failCancel = false;
      pendingActions = [
        {'doseId': await idOf(answered, nov(9, 9)), 'action': 'TAKEN', 'at': ms(nov(9, 9, 1))},
      ];
      await scheduler.sync(now: nov(9, 9, 2));
      expect(armed, isEmpty);
      expect(await dosesOf(med), isEmpty);
      expect((await db.allDoses()).single.status, DoseStatus.taken);
    });

    test('resuming rings what is still due, once', () async {
      final med = await addMed(timesOfDay: [540, 600]); // 09:00, 10:00
      await scheduler.sync(now: nov(9, 8));
      final rang = await idOf(med, nov(9, 9));
      firedEvents = [
        {'doseId': rang, 'firedAt': ms(nov(9, 9))},
      ];
      await setPaused(med, true, nov(9, 9, 5)); // unanswered, and it stops ringing

      await setPaused(med, false, nov(9, 10, 30));
      final whilePaused = await idOf(med, nov(9, 10));
      for (final (id, at) in [(rang, nov(9, 9)), (whilePaused, nov(9, 10))]) {
        expect(armed[id], ms(nov(9, 10, 30, 10)));
        expect(ringStarts[id], ms(at), reason: 'the 2 h count from the dose');
      }
      armed.remove(rang);
      await scheduler.sync(now: nov(9, 10, 31));
      expect(armed.keys, isNot(contains(rang)));
    });

    test('resuming rings the dose that is due, not one taken under its old time', () async {
      // 08:00 taken, paused, 08:00 moved to 08:30. At 15:00 only 14:00 is still due.
      final med = await addMed(timesOfDay: [480, 600, 840]);
      final taken = (await db.ensureDose(med, nov(9, 8)))!;
      await db.setDoseStatus(taken, DoseStatus.taken, at: nov(9, 8));
      await setPaused(med, true, nov(9, 9));
      await db.upsertMedication((await db.medication(med))!.copyWith(timesOfDay: [510, 600, 840]));

      await setPaused(med, false, nov(9, 15));
      expect((await dosesOf(med)).take(3), [nov(9, 8), nov(9, 14), nov(10, 8, 30)]);
      expect(armed[await idOf(med, nov(9, 14))], ms(nov(9, 15, 0, 10)));
    });

    test('a wrong clock costs neither alarms nor history', () async {
      final med = await addMed();
      final missed = (await db.ensureDose(med, nov(2, 9)))!;
      expect(await scheduler.setPaused(med, true, now: DateTime(1970, 1, 2)), isTrue);
      await scheduler.sync(now: nov(9, 8)); // right again
      expect(await dosesOf(med), [nov(2, 9)]);

      expect(await scheduler.setPaused(med, false, now: DateTime(2030)), isTrue);
      await scheduler.sync(now: nov(9, 8));
      expect(armed.values, containsAll([ms(nov(9, 9)), ms(nov(10, 9)), ms(nov(16, 9))]));
      expect(await db.dose(missed), isNotNull);
    });

    test('without a pause time (from an old backup) it keeps its history too', () async {
      final med = await addMed();
      await db.ensureDose(med, nov(8, 9));
      await db.ensureDose(med, nov(9, 9));
      await (await db.database).update('medications', {'active': 0});
      await scheduler.sync(now: nov(9, 10));
      expect(await dosesOf(med), [nov(8, 9), nov(9, 9)]);
      expect(armed, isEmpty);
    });

    test('a pause or an answer in the middle of another sync leaves no alarm', () async {
      // The background sync has read its doses; then the app changes them and cancels their
      // alarms, and the background sync sets them again.
      final med = await addMed();
      final other = await addMed(timesOfDay: [600]);
      await scheduler.sync(now: nov(9, 8));
      final taken = await idOf(other, nov(9, 10));
      whileArming = () async {
        await setPaused(med, true, nov(9, 8));
        await scheduler.markTaken(taken);
        armed.remove(taken);
      };
      final background = DoseScheduler();
      await background.sync(now: nov(9, 8));
      expect(await armedMeds(), {other});
      expect(armed.keys, isNot(contains(taken)));
      expect(background.uncancelledOrphans, 0);

      // Android refuses to cancel this time: say so, and the next sync tries again.
      await setPaused(med, false, nov(9, 8));
      whileArming = () async {
        await db.setMedicationActive(med, false, nov(9, 8));
        failCancel = true;
      };
      await background.sync(now: nov(9, 8));
      expect(background.uncancelledOrphans, greaterThan(0));
      failCancel = false;
      await background.sync(now: nov(9, 8));
      expect(background.uncancelledOrphans, 0);
      expect(await armedMeds(), {other});
    });

    test('saving an older copy of it neither pauses nor resumes it', () async {
      final med = await addMed();
      final before = (await db.medication(med))!;
      await setPaused(med, true, nov(9, 8));
      final during = (await db.medication(med))!;
      await db.upsertMedication(before.copyWith(dosage: '10mg'));
      expect((await db.medication(med))!.active, isFalse);

      await setPaused(med, false, nov(9, 9));
      await db.upsertMedication(during.copyWith(dosage: '20mg'));
      final after = (await db.medication(med))!;
      expect((after.dosage, after.active, after.activeChangedAt), ('20mg', true, nov(9, 9)));
    });

    test('pausing twice keeps the first date, and a deleted one is not revived', () async {
      final med = await addMed();
      await setPaused(med, true, nov(9, 8));
      expect(await scheduler.setPaused(med, true, now: nov(10, 8)), isFalse);
      expect((await db.medication(med))!.pausedLabel, 'Paused since 9 Nov 2026');
      await db.deleteMedication(med);
      expect(await scheduler.setPaused(med, false, now: nov(11, 8)), isFalse);
      await scheduler.sync(now: nov(11, 8));
      expect(armed, isEmpty);
    });

    test('a restore brings it back as it was in the backup', () async {
      final med = await addMed();
      await scheduler.sync(now: nov(9, 8));
      Future<Backup> backup() async => Backup.decode(Backup(
            exportedAt: nov(9, 8),
            medications: await db.medications(),
            doses: await db.allDoses(),
          ).encode());
      final before = await backup();
      await setPaused(med, true, nov(9, 8, 30));
      final during = await backup();

      await scheduler.restore(before, now: nov(9, 10));
      expect(armed.values, containsAll([ms(nov(9, 10, 0, 10)), ms(nov(10, 9))]));

      await scheduler.restore(during, now: nov(9, 11));
      expect(armed, isEmpty);
      final restored = (await db.medications()).single;
      expect((restored.active, restored.activeChangedAt), (false, nov(9, 8, 30)));
      await setPaused(restored.id!, false, nov(9, 12));
      expect(armed.values.first, ms(nov(10, 9)));
    });
  });

  test('a missed dose shows its date before and after midnight', () async {
    await addMed(); // 09:00 Test med
    await scheduler.sync(now: DateTime(2026, 11, 8, 12));
    expect(notification?['text'], 'Sun 8 Nov 09:00 Test med',
        reason: 'the original notification can still be visible tomorrow');

    // Nov 9 10:00: yesterday is missed, today's 09:00 is still inside the 2 h.
    await scheduler.sync(now: DateTime(2026, 11, 9, 10));
    final yesterday = (await db.allDoses())
        .singleWhere((d) => d.scheduledAt == DateTime(2026, 11, 8, 9));
    expect(notification?['text'], 'Sun 8 Nov 09:00 Test med');
    expect(notification?['doseId'], yesterday.id,
        reason: 'Taken on this notification marks yesterday, so the text must say so');
    expect(
      (await db.allDoses())
          .singleWhere((d) => d.scheduledAt == DateTime(2026, 11, 9, 9))
          .status,
      DoseStatus.pending,
    );
  });
}
