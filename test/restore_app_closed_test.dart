import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/backup_service.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/import.dart';

/// Android can close the app at any moment of a restore, and the restore still goes through. These
/// tests do that, start the app again, and then look at what rings and where the backup goes.
///
/// There is one phone: its database, alarms and folders stay when the app is closed. The app's calls
/// to it are counted. The one it is closed at is still carried out, but the app never hears the
/// answer, and no call after it gets through.
final _sqlite = databaseFactoryFfiNoIsolate as SqfliteInvokeHandler;

var _calls = 0;
int? _closeAt;
Future<void>? Function(int call)? _meanwhile;
int? _replacedAt; // the call that replaced the data
bool _closeOnDoseInsert = false;
int? _takeOnFailure;
int? _updatedOnFailure;
Future<void> Function()? _afterMedicineRead;
Future<void> Function()? _beforeMedicineRead;
Future<void> Function(int id)? _beforeCancel;
int? _refuseAlarm;

Future<Object?> _android(Future<Object?> Function() carryOut, {bool database = false}) async {
  void checkOpen() {
    if (_calls == _closeAt) throw SqfliteDatabaseException('the app is closed', null);
  }

  checkOpen();
  _calls++;
  final other = _meanwhile?.call(_calls);
  if (!database) await other; // one call to the database at a time: there it comes right after
  final answer = await carryOut();
  checkOpen();
  return answer;
}

late DateTime _clock;
late Map<int, ({String dose, DateTime at})> _alarms;
late Map<int, DateTime> _fired; // as the alarm receiver wrote it down
late Map<String, int> _rings;
late Map<String, Map<String, String>> _folders;
late String _folder;
String? _picked;

Future<Object?> _channel(MethodCall call) => _android(() async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      final id = args['doseId'] as int?;
      DateTime time(String key) => DateTime.fromMillisecondsSinceEpoch(args[key] as int);
      switch (call.method) {
        case 'scheduleDose':
          if (id == _refuseAlarm) return false;
          final due = time('ringStart');
          if (args['ringAgain'] == true || !_fired.containsKey(id) || due.isAfter(_clock)) {
            _alarms[id!] = (dose: '${args['medName']} ${due.hour}:${due.minute}', at: time('triggerAt'));
          }
          return true;
        case 'cancelDose':
          await _beforeCancel?.call(id!);
          _alarms.remove(id);
          return true;
        case 'readPendingActions':
          return const <Object?>[];
        case 'readFiredEvents':
          return [
            for (final e in _fired.entries)
              {'doseId': e.key, 'firedAt': e.value.millisecondsSinceEpoch},
          ];
        case 'ackFiredEvent':
          return _fired.remove(id) != null;
        case 'outstandingDismissedThrough':
          return 0;
        case 'backupStatus':
          return {'folderName': _folder};
        case 'listBackups':
          return [..._folders[_folder]!.keys];
        case 'writeBackup':
          _folders[_folder]![args['name'] as String] = args['content'] as String;
          return true;
        case 'confirmBackupFolder':
          _folder = _picked ?? _folder;
          _picked = null;
          return true;
        default:
          return null;
      }
    });

final _db = DoseDatabase.instance;

DateTime _at(int hour, [int minute = 0, int second = 0]) =>
    DateTime(2026, 11, 9, hour, minute, second); // a Monday

const _mondays = {DateTime.monday};
final _backup = Backup(
  exportedAt: _at(8, 20),
  medications: const [
    Medication(
        id: 1, name: 'New', timesOfDay: [360, 420, 450, 480, 490, 540], daysOfWeek: _mondays),
  ],
  doses: [
    Dose(medicationId: 1, scheduledAt: _at(6), firedAt: _at(6)), // missed
    Dose(
        medicationId: 1,
        scheduledAt: _at(7),
        firedAt: _at(7),
        status: DoseStatus.taken,
        actionedAt: _at(7, 1)),
    Dose(
        medicationId: 1,
        scheduledAt: _at(7, 30),
        firedAt: _at(7, 30),
        status: DoseStatus.skipped,
        actionedAt: _at(7, 31)),
    Dose(medicationId: 1, scheduledAt: _at(8), firedAt: _at(8)), // rang, and was snoozed
    Dose(medicationId: 1, scheduledAt: _at(8, 10)), // the phone was off
    Dose(medicationId: 1, scheduledAt: _at(9)),
  ],
);
late String _oldFile;

/// 8:30. The phone has another medicine, whose 8:00 dose is snoozed until 8:40, and backs up to
/// the folder "old". The user has just picked "new", where the backup above is.
Future<void> _setUpPhone() async {
  _closeAt = null;
  _meanwhile = null;
  _clock = _at(8, 30);
  _alarms = {};
  _fired = {};
  _rings = {};
  _folders = {
    'old': {},
    'new': {'yesterday': _backup.encode()},
  };
  _folder = 'old';
  _picked = 'new';
  final conn = await _db.database;
  await conn.execute('PRAGMA synchronous = OFF'); // faster, and no phone dies here
  for (final table in ['prn_logs', 'doses', 'medications', 'restore_cancellations']) {
    final made = await conn.query('sqlite_master', where: 'name = ?', whereArgs: [table]);
    if (made.isNotEmpty) await conn.delete(table);
  }
  final med = await _db.upsertMedication(
      const Medication(name: 'Old', timesOfDay: [480, 540], daysOfWeek: _mondays));
  final snoozed = (await _db.ensureDose(med, _at(8)))!;
  await _db.setDoseFiredAt(snoozed, _at(8));
  await _openApp();
  _alarms[snoozed] = (dose: 'Old 8:0', at: _at(8, 40));
  _oldFile = _folders['old']!.values.single;
}

/// As the backup page does it.
Future<void> _restore() async {
  final scheduler = DoseScheduler();
  await scheduler.restore(_backup, now: _clock, fromPickedFolder: true);
  await BackupService.instance
      .backUpQuietly(answersUndrained: scheduler.lastRestoreSyncError != null);
}

/// As Today does it when the app opens.
Future<void> _openApp() async {
  var failed = false;
  try {
    await DoseScheduler().sync(now: _clock);
  } catch (_) {
    failed = true;
  }
  await BackupService.instance.backUpQuietly(answersUndrained: failed);
}

/// Runs [program], and closes it at call [closeAt] unless it is done by then.
Future<void> _run(Future<void> Function() program, {int? closeAt}) async {
  _calls = 0;
  _closeAt = closeAt;
  try {
    await program();
  } on Exception catch (_) {
    if (closeAt == null) rethrow;
  }
  _closeAt = null;
}

/// Until then the alarms ring as they come due. Each time a sync runs, also with the app closed.
Future<void> _wait(DateTime until) async {
  for (;;) {
    final due = _alarms.values.map((a) => a.at).where((at) => !at.isAfter(until)).toList()..sort();
    if (due.isEmpty) break;
    _clock = due.first;
    for (final id in [..._alarms.keys]) {
      if (_alarms[id]!.at.isAfter(_clock)) continue;
      _rings.update(_alarms.remove(id)!.dose, (n) => n + 1, ifAbsent: () => 1);
      _fired.putIfAbsent(id, () => _clock);
    }
    _clock = _clock.add(const Duration(seconds: 3));
    await DoseScheduler().sync(now: _clock);
  }
  _clock = until;
}

String _medicineIn(String file) => Backup.decode(file).medications.single.name;

/// The rest of the morning, with the app opened now and then.
Future<void> _checkTheRest(String when, {required bool restored}) async {
  for (final next in [_at(8, 35), _at(9, 20), _at(11, 30)]) {
    await _wait(next);
    await _openApp();
  }
  expect((await _db.medications()).single.name, restored ? 'New' : 'Old', reason: when);
  if (restored) {
    expect(_rings, {'New 8:0': 1, 'New 8:10': 1, 'New 9:0': 1}, reason: when);
    expect(_folder, 'new', reason: when);
    expect(_folders['old']!.values, [_oldFile], reason: '$when: the last copy of the old data');
    expect(_folders['new']!.values.map(_medicineIn), ['New', 'New'], reason: when);
  } else {
    expect(_rings, containsPair('Old 9:0', 1), reason: when);
    expect(_folder, 'old', reason: when);
    expect(_folders['old']!.values.map(_medicineIn), ['Old'], reason: when);
    expect(_folders['new'], hasLength(1), reason: when);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const slow = Timeout(Duration(minutes: 5));

  setUpAll(() async {
    debugPrint = (_, {wrapWidth}) {}; // each closed app logs its errors, and that is hundreds
    databaseFactory = buildDatabaseFactory(
        invokeMethod: (method, [arguments]) => _android(database: true, () async {
              if ('$arguments'.contains('INSERT OR IGNORE INTO restore_cancellations')) {
                _replacedAt = _calls;
              }
              if (_closeOnDoseInsert && '$arguments'.contains('INTO doses')) {
                _closeAt = _calls;
              }
              try {
                if (method == 'query' && '$arguments'.contains('FROM medications WHERE deleted = 0')) {
                  final edit = _beforeMedicineRead;
                  _beforeMedicineRead = null;
                  await edit?.call();
                }
                final result = await _sqlite.invokeMethod<Object?>(method, arguments);
                if (method == 'query' && '$arguments'.contains('FROM medications WHERE deleted = 0')) {
                  final replace = _afterMedicineRead;
                  _afterMedicineRead = null;
                  await replace?.call();
                }
                return result;
              } catch (_) {
                // The other engine has its own queue. Its Taken reaches the shared connection
                // right after the failed call, before this engine can send anything else.
                final id = _takeOnFailure;
                if (id != null) {
                  _takeOnFailure = null;
                  _updatedOnFailure = await _sqlite.invokeMethod<int>('update', {
                    'id': (arguments as Map)['id'],
                    'sql': "UPDATE doses SET status = 'taken', actioned_at = ? "
                        "WHERE id = ? AND status = 'pending'",
                    'arguments': [_clock.millisecondsSinceEpoch, id],
                  });
                }
                rethrow;
              }
            }));
    await databaseFactory
        .setDatabasesPath((await Directory.systemTemp.createTemp('dosekeeper_restore_closed')).path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('dev.susiee.dosekeeper/alarms'), _channel);
  });
  setUp(_setUpPhone);

  for (final table in ['restore_cancellations', 'medications']) {
    test('a restore out of space inserting into $table keeps Taken and the old alarms', () async {
      final conn = await _db.database;
      final before = await _db.allDoses();
      final alarms = Map.of(_alarms);
      final id = before.first.id!;
      // Fail before or after deleting the old rows. Only this write needs more
      // space. The other engine can still update a dose if it can see it.
      await conn.execute('CREATE TABLE IF NOT EXISTS restore_cancellations (id INTEGER PRIMARY KEY)');
      await conn.execute('CREATE TABLE padding (data BLOB)');
      await conn.execute('CREATE TRIGGER full_restore BEFORE INSERT ON $table '
          'BEGIN INSERT INTO padding VALUES (zeroblob(1048576)); END');
      final limit = (await conn.rawQuery('PRAGMA max_page_count')).single.values.single;
      final pages = (await conn.rawQuery('PRAGMA page_count')).single.values.single;
      await conn.rawQuery('PRAGMA max_page_count = $pages');
      _takeOnFailure = id;
      try {
        await expectLater(_restore(),
            throwsA(isA<DatabaseException>().having((e) => e.getResultCode(), 'code', 13)));
        expect(_takeOnFailure, isNull, reason: 'the concurrent update ran');
      } finally {
        _takeOnFailure = null;
        await conn.rawQuery('PRAGMA max_page_count = $limit');
        await conn.execute('DROP TRIGGER full_restore');
        await conn.execute('DROP TABLE padding');
      }

      expect(_alarms, alarms, reason: 'including the original snooze deadline');
      expect(_folder, 'old');
      expect(_folders['old']!.values, [_oldFile]);
      expect(await _db.restoredFolderWaits(), isFalse);
      expect(await _db.restoredAlarmCancellations(), isEmpty);
      expect((await _db.medications()).single.name, 'Old');
      expect((await _db.allDoses()).map((d) => d.id), before.map((d) => d.id));
      expect(_updatedOnFailure, 1, reason: 'the old dose must be visible to the other engine');
      final answered = (await _db.dose(id))!;
      expect(answered.status, DoseStatus.taken);
      expect(answered.actionedAt, _clock);
      expect(answered.firedAt, _at(8));
    });
  }

  test('a refresh reading the old medicines cannot cancel newly restored alarms', () async {
    // Give the other writer its own queue so it can finish before this read returns to Dart.
    final other = await databaseFactoryFfiNoIsolate.openDatabase((await _db.database).path,
        options: OpenDatabaseOptions(singleInstance: false));
    late int restored;
    _afterMedicineRead = () async {
      // The restore committed and armed the new dose while the old refresh was suspended.
      await other.delete('doses');
      await other.delete('medications');
      final med = await other.insert('medications', _backup.medications.single.toRow()..remove('id'));
      restored = await other.insert('doses', Dose(medicationId: med, scheduledAt: _at(9)).toRow());
      _alarms = {restored: (dose: 'New 9:0', at: _at(9))};
    };
    try {
      await DoseScheduler().sync(now: _clock);
      expect(_afterMedicineRead, isNull, reason: 'the replacement ran');
    } finally {
      _afterMedicineRead = null;
      await other.close();
    }
    expect(_alarms[restored]?.at, _at(9));
    expect((await _db.dose(restored))?.status, DoseStatus.pending);
  });

  for (final timing in ['before cancellation', 'during cancellation', 'on refusal', 'on close']) {
    test('an older refresh keeps a dose moved $timing', () async {
      final refused = timing == 'on refusal';
      final closed = timing == 'on close';
      // The refresh starts just before 09:00. An edit changes 09:00 to 08:00,
      // then a second refresh sees the now overdue dose and moves it in place.
      final med = (await _db.medications()).single.copyWith(timesOfDay: [540]);
      await _db.upsertMedication(med);
      await (await _db.database).delete('doses');
      final id = (await _db.ensureDose(med.id!, _at(9)))!;
      _alarms = {id: (dose: 'Old 9:0', at: _at(9))};
      final other = await databaseFactoryFfiNoIsolate.openDatabase((await _db.database).path,
          options: OpenDatabaseOptions(singleInstance: false));
      var moved = false;
      Future<void> move() async {
        expect(await other.update('doses', {
          'scheduled_at': _at(8).millisecondsSinceEpoch,
          if (refused || closed) 'fired_at': _at(9).millisecondsSinceEpoch,
        }, where: 'id = ?', whereArgs: [id]), 1);
        _alarms[id] = (dose: 'Old 8:0', at: _at(9, 0, 11));
        moved = true;
      }

      _beforeMedicineRead = () async {
        await other.update('medications', {'times_of_day': '480'});
        if (timing == 'before cancellation') await move();
      };
      _beforeCancel = (cancelled) async {
        if (cancelled != id || moved) return;
        await move();
        if (closed) _closeAt = _calls; // Android cancels it, then Dart stops.
      };
      try {
        if (refused) _refuseAlarm = id;
        final scheduler = DoseScheduler();
        final sync = scheduler.sync(now: _at(8, 59, 59));
        if (closed) {
          await expectLater(sync, throwsA(predicate((e) => '$e'.contains('the app is closed'))));
        } else {
          await sync;
          if (refused) expect(scheduler.unarmedAlarms, 1);
        }
      } finally {
        _closeAt = null;
        _refuseAlarm = null;
        _beforeMedicineRead = null;
        _beforeCancel = null;
        await other.close();
      }
      expect(moved, isTrue);
      expect((await _db.dose(id))?.scheduledAt, _at(8));
      if (refused || closed) {
        expect(_alarms[id], isNull);
        await DoseScheduler().sync(now: _at(9, 1));
        expect((await _db.dose(id))?.firedAt, _at(9));
        expect(_alarms[id]?.at, _at(9, 1, 10));
        await DoseScheduler().sync(now: _at(9, 2));
        expect(_alarms[id]?.at, _at(9, 1, 10), reason: 'retry only once');
      }
      expect(_alarms[id]?.dose, 'Old 8:0');
    });
  }

  test('a failed retry save leaves the alarm alone during a concurrent edit', () async {
    final conn = await _db.database;
    final med = (await _db.medications()).single;
    final id = (await _db.dosesBetween(_at(9), _at(10))).single.id!;
    final alarm = _alarms[id];
    expect(alarm, isNotNull);
    await conn.execute('CREATE TABLE IF NOT EXISTS alarm_retries (id INTEGER PRIMARY KEY)');
    await conn.execute('CREATE TRIGGER no_retry BEFORE INSERT ON alarm_retries '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END");
    final other = await databaseFactoryFfiNoIsolate.openDatabase(conn.path,
        options: OpenDatabaseOptions(singleInstance: false));
    _beforeMedicineRead = () async {
      await other.update('medications', {'times_of_day': '480,510'},
          where: 'id = ?', whereArgs: [med.id]);
    };
    final scheduler = DoseScheduler();
    try {
      await scheduler.sync(now: _clock);
      expect(scheduler.uncancelledOrphans, greaterThan(0));
      expect(_alarms[id], alarm);
      expect((await _db.dose(id))?.status, DoseStatus.pending);
    } finally {
      _beforeMedicineRead = null;
      await other.close();
      await conn.execute('DROP TRIGGER no_retry');
    }
  });

  test('a failed save on a full disk cannot undo the other engine’s Taken', () async {
    final conn = await _db.database;
    final doses = await _db.dosesBetween(_at(8), _at(10));
    final limit = (await conn.rawQuery('PRAGMA max_page_count')).single.values.single;
    final pages = (await conn.rawQuery('PRAGMA page_count')).single.values.single;
    await conn.rawQuery('PRAGMA max_page_count = $pages');
    _takeOnFailure = doses.first.id!;
    try {
      await expectLater(
          _db.saveDoseChanges(doses.last.medicationId, [for (var i = 0; i < 1000; i++) _at(12, i)],
              [doses.last], const Duration(hours: 2)),
          throwsA(isA<DatabaseException>().having((e) => e.getResultCode(), 'code', 13)));
    } finally {
      _takeOnFailure = null;
      await conn.rawQuery('PRAGMA max_page_count = $limit');
    }
    expect(_updatedOnFailure, 1);
    expect((await _db.dose(doses.first.id!))!.status, DoseStatus.taken);
    expect((await _db.dose(doses.last.id!))!.scheduledAt, _at(9));
    expect(await _db.dosesBetween(_at(12), _at(36)), isEmpty);
  });

  for (final answered in [false, true]) {
    test('closing after the flight insert leaves one snoozed dose (earlier Taken: $answered)',
        () async {
      // The clock moved an hour east. The 08:00 dose now reads 09:00.
      final med = (await _db.medications()).single;
      await (await _db.database).delete('doses');
      await _db.upsertMedication(med.copyWith(timesOfDay: [if (answered) 360, 480, 840]));
      if (answered) {
        final taken = (await _db.ensureDose(med.id!, _at(7)))!;
        await _db.setDoseStatus(taken, DoseStatus.taken, at: _at(7));
      }
      final id = (await _db.ensureDose(med.id!, _at(9)))!;
      await _db.setDoseFiredAt(id, _at(9));
      await _db.ensureDose(med.id!, _at(15));
      _clock = _at(9, 5);
      _alarms = {id: (dose: 'Old 8:0', at: _at(9, 10))};

      // Android completes the call containing the insert. No later call can move the dose.
      _closeOnDoseInsert = true;
      try {
        await expectLater(DoseScheduler().sync(now: _clock),
            throwsA(predicate((e) => '$e'.contains('the app is closed'))));
      } finally {
        _closeOnDoseInsert = false;
        _closeAt = null;
      }
      await DoseScheduler().sync(now: _clock);
      final open = (await _db.pendingDosesBefore(_clock)).single;
      expect((open.id, open.scheduledAt, open.firedAt), (id, _at(8), _at(9)));
      expect(_alarms[id]?.at, _at(9, 10));
      await _wait(_at(9, 15));
      expect(_rings, {'Old 8:0': 1});
    });
  }

  test('a restore that nothing closes', () async {
    await _run(_restore);
    await _checkTheRest('left alone', restored: true);
    expect({for (final d in await _db.dosesBetween(_at(0), _at(8, 5))) d.scheduledAt: d.firedAt}, {
      for (final rang in [_at(6), _at(7), _at(7, 30)]) rang: rang,
      _at(8): _at(8, 30, 10),
    });
  });

  for (final (what, next) in [
    ('opened again at once', () => _wait(_at(8, 30, 5))),
    ('opened again after its alarms rang', () => _wait(_at(8, 31))),
    ('opened again after a sync without it', () => DoseScheduler().sync(now: _clock)),
    ('force-stopped, and opened again', () async => _alarms.clear()),
  ]) {
    test('the app is closed at any call of a restore, and $what', () async {
      await _run(_restore);
      final all = _calls;
      expect(all, greaterThan(_replacedAt! + 30), reason: 'or not much is tried here');
      for (var last = 1; last <= all; last++) {
        await _setUpPhone();
        await _run(_restore, closeAt: last);
        await next();
        await _openApp();
        await _checkTheRest('closed at call $last of $all', restored: last >= _replacedAt!);
      }
    }, timeout: slow);
  }

  test('it is closed again at any call of the next start', () async {
    await _run(_restore);
    await _setUpPhone();
    await _run(_restore, closeAt: _replacedAt);
    await _run(_openApp);
    final all = _calls;
    expect(all, greaterThan(30), reason: 'or not much is tried here');
    for (var last = 1; last <= all; last++) {
      await _setUpPhone();
      await _run(_restore, closeAt: _replacedAt);
      await _run(_openApp, closeAt: last);
      await _wait(_at(8, 31));
      await _openApp();
      await _checkTheRest('closed again at call $last of $all', restored: true);
    }
  }, timeout: slow);

  test('a dose that is answered before it rings, or missed by then, stays quiet', () async {
    await _run(_restore);
    await _setUpPhone();
    await _run(_restore, closeAt: _replacedAt);
    await _openApp();
    final scheduler = DoseScheduler();
    for (final d in await _db.dosesBetween(_at(8), _at(8, 5))) {
      await scheduler.markTaken(d.id!);
      await scheduler.silence(d.id!);
    }
    await _wait(_at(8, 45));
    expect(_rings, {'New 8:10': 1});

    await _setUpPhone();
    await _run(_restore, closeAt: _replacedAt);
    _alarms.clear();
    _clock = _at(10, 5);
    await _openApp();
    await _wait(_at(13));
    expect(_rings, {'New 8:10': 1, 'New 9:0': 1});
  });

  test('the folder is switched to even if nothing can be backed up yet', () async {
    await _db.replaceAll(_backup.medications, _backup.doses, []); // from a file: no folder picked
    expect(await _db.restoredFolderWaits(), isFalse);
    await _db.replaceAll(_backup.medications, _backup.doses, [], fromPickedFolder: true);
    await BackupService.instance.backUpQuietly(answersUndrained: true); // the sync failed
    expect(_folder, 'new');
    expect(_folders['new'], hasLength(1));
    expect(_folders['old']!.values, [_oldFile]);
  });

  test('another folder is picked while a backup makes the switch', () async {
    await _run(_restore);
    await _setUpPhone();
    await _run(_restore, closeAt: _replacedAt);
    await _run(_openApp);
    final all = _calls;
    for (var during = 1; during <= all; during++) {
      await _setUpPhone();
      await _run(_restore, closeAt: _replacedAt);
      Future<void>? pick;
      _meanwhile = (call) {
        if (call != during) return null;
        _meanwhile = null;
        pick = BackupService.instance.confirmRestoredFolder().then((_) => _picked = 'unanswered');
        return pumpEventQueue(); // it gets as far as it can before this call reaches Android
      };
      await _run(_openApp);
      await pick;
      expect((_folder, _picked), ('new', 'unanswered'), reason: 'at call $during of $all');
    }
  }, timeout: slow);

  test('a backup that already runs when the restore goes through', () async {
    // Today starts one whenever the app comes back to the screen, from the folder picker too.
    await _run(_openApp);
    final all = _calls;
    for (var during = 1; during <= all; during++) {
      await _setUpPhone();
      Future<void>? restore;
      _meanwhile = (call) {
        if (call != during) return null;
        _meanwhile = null;
        return restore = _db.replaceAll(_backup.medications, _backup.doses, [], fromPickedFolder: true);
      };
      await _run(_openApp);
      await restore;
      final when = 'the restore came at call $during of $all';
      expect(_folders['new']!.values.map(_medicineIn), everyElement('New'), reason: when);
      await _openApp();
      expect((_folder, _folders['new']!.length), ('new', 2), reason: when);
      expect(_folders['old']!.values.map(_medicineIn), ['Old'], reason: when);
    }
  }, timeout: slow);
}
