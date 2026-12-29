import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/import.dart';

import 'migration_from_v4_test.dart' show plantV4, rowsOf;

/// Android can end the app's Dart program at any moment: a new system font during the first
/// start is enough. But sqflite's Android side lives on, and the next program gets the same database
/// connection, just as the last one left it.
///
/// So the programs here are isolates that can be ended halfway, and they share this one Android
/// side. Like the real one, it makes everybody else wait while a transaction is open.
final _android = databaseFactoryFfiNoIsolate as SqfliteInvokeHandler;

typedef _Program = Future<Object?> Function();

Future<Object?> _open() async => {
      ...await rowsOf(await DoseDatabase.instance.database),
      'tables': {
        for (final made in await (await DoseDatabase.instance.database)
            .query('sqlite_master', where: "name <> 'restore_cancellations'"))
          made['name']: made['sql'],
      },
      'old alarms': await DoseDatabase.instance.restoredAlarmCancellations(),
      'folder to switch to': await DoseDatabase.instance.restoredFolderWaits(),
    };

Future<void> _restore() async => DoseDatabase.instance.replaceAll(
      const [
        Medication(id: 7, name: 'Deltamine', timesOfDay: [600], daysOfWeek: Medication.everyDay),
        Medication(id: 9, name: 'Epsilol', timesOfDay: [], daysOfWeek: {}, asNeeded: true),
      ],
      [
        for (var day = 1; day <= 3; day++)
          Dose(medicationId: 7, scheduledAt: DateTime(2026, 11, day, 10)),
      ],
      [PrnLog(medicationId: 9, takenAt: DateTime(2026, 11, 2, 15))],
      fromPickedFolder: true,
    );

Future<void> _failingRestore() => _restore().catchError((_) {});

Future<void> _forgetOldAlarms() async => DoseDatabase.instance
    .acknowledgeCancellations(await DoseDatabase.instance.restoredAlarmCancellations());

Future<void> _start((SendPort, String, _Program) args) async {
  final (android, dir, program) = args;
  databaseFactory = buildDatabaseFactory(invokeMethod: (method, [arguments]) async {
    final answer = ReceivePort();
    android.send((answer.sendPort, method, arguments));
    final (result, error) = await answer.first as (Object?, String?);
    return error == null ? result : throw SqfliteDatabaseException(error, null);
  });
  await databaseFactory.setDatabasesPath(dir);
  Isolate.exit(android, (null, '', await program()));
}

const _ended = 'ended before it was done';

/// Whether a failed batch has left its transaction open. Android tells the next program so when it
/// opens the database. The stand-in used here doesn't, see [_run].
var _leftOpen = false;

/// Runs [program] on the database in [dir] and returns its result. If [goOn] says no to one of
/// its calls (1 is the first), the program ends there. Android still carries out that call.
///
/// With [statements], the phone dies in the program's first batch, after that many statements.
Future<Object?> _run(_Program program, String dir,
    {Future<bool> Function(int call)? goOn, int? statements}) async {
  final port = ReceivePort();
  final isolate =
      await Isolate.spawn(_start, (port.sendPort, dir, program), onError: port.sendPort);
  try {
    var call = 0;
    await for (final message in port.timeout(const Duration(seconds: 10))) {
      if (message is List) throw StateError('$message');
      final (answer, method, arguments) = message as (SendPort?, String, Object?);
      if (answer == null) return arguments; // what the program returned
      var goesOn = await goOn?.call(++call) ?? true;
      final operations = method == 'batch' ? (arguments as Map)['operations'] as List : const [];
      if (statements != null && statements < operations.length) {
        operations.length = statements;
        goesOn = false;
      }
      if (!goesOn) isolate.kill(priority: Isolate.immediate);
      final carriedOut = _android.invokeMethod<Object?>(method, arguments).then((result) {
        if ('$arguments'.contains('ROLLBACK')) _leftOpen = false;
        answer.send((
          method == 'openDatabase' ? {...result as Map, 'recoveredInTransaction': _leftOpen} : result,
          null
        ));
      }, onError: (Object e) {
        // BEGIN in a trigger body does not open a transaction.
        if (operations.any((o) => o['sql'].toString().trimLeft().startsWith('BEGIN'))) {
          _leftOpen = true;
        }
        answer.send((null, '$e'));
      });
      if (!goesOn) {
        await carriedOut;
        return _ended;
      }
    }
    throw StateError('the port closed');
  } finally {
    isolate.kill(priority: Isolate.immediate);
    port.close();
  }
}

/// A folder with a copy of the database in [from], or with none.
Future<String> _folder([String? from]) async {
  final dir = await Directory.systemTemp.createTemp('dosekeeper_closed');
  addTearDown(() => dir.delete(recursive: true));
  if (from != null) {
    await File(p.join(from, 'dosekeeper.db')).copy(p.join(dir.path, 'dosekeeper.db'));
  }
  return dir.path;
}

/// Ends [program] at its first call, then at its second, and so on, always on a fresh copy of
/// the database in [from]. The next program must get in, and find all of its work or nothing.
Future<void> _endAtEveryCall(_Program program, [String? from]) async {
  final before = await _run(_open, await _folder(from));
  final done = await _folder(from);
  await _run(program, done);
  final after = await _run(_open, done);

  final stuck = <int>[];
  for (var last = 1, ended = true; ended; last++) {
    final dir = await _folder(from);
    ended = await _run(program, dir, goOn: (call) async => call < last) == _ended;
    try {
      expect(await _run(_open, dir), anyOf(equals(before), equals(after)), reason: 'call $last');
    } on TimeoutException {
      stuck.add(last);
    }
  }
  expect(stuck, isEmpty, reason: 'ended at these calls, it locks the next program out');
}

/// Lets the phone die in the first start on a copy of the database in [from], after one statement,
/// after two, and so on. The next start must finish the job.
Future<void> _dieAtEveryStatement([String? from]) async {
  final done = await _run(_open, await _folder(from));
  var statements = 0;
  for (var died = true; died; statements++) {
    final dir = await _folder(from);
    died = await _run(_open, dir, statements: statements) == _ended;
    expect(await _run(_open, dir), done, reason: 'after $statements statements');
  }
  expect(statements, greaterThan(6), reason: 'or nothing was cut short here');
}

void main() {
  const slow = Timeout(Duration(minutes: 5)); // only when it fails: every lockout is waited for

  test('closing the app in its first start', () => _endAtEveryCall(_open), timeout: slow);

  test('closing it in an upgrade', () async {
    await plantV4();
    await _endAtEveryCall(_open, await getDatabasesPath());
  }, timeout: slow);

  test('a phone that dies in the first start, or in an upgrade', () async {
    await _dieAtEveryStatement();
    await plantV4();
    await _dieAtEveryStatement(await getDatabasesPath());
  }, timeout: slow);

  test('closing it in a restore, or in the cleanup after one', () async {
    await plantV4();
    final dir = await getDatabasesPath();
    await _endAtEveryCall(_restore, dir);
    await _run(_restore, dir);
    await _endAtEveryCall(_forgetOldAlarms, dir);
  }, timeout: slow);

  test('a restore that fails halfway leaves the old data', () async {
    for (final how in ['ABORT', 'ROLLBACK']) { // SQLite may undo it all by itself, or not
      await plantV4();
      final dir = await getDatabasesPath();
      databaseFactory = databaseFactoryFfiNoIsolate;
      await (await openDatabase(p.join(dir, 'dosekeeper.db'))).execute(
          "CREATE TRIGGER full BEFORE INSERT ON prn_logs BEGIN SELECT RAISE($how, 'disk full'); END");
      final before = await _run(_open, dir);
      await expectLater(_run(_restore, dir), throwsA(predicate((e) => '$e'.contains('disk full'))));
      expect(await _run(_open, dir), before, reason: how);

      // And if the app closes before it can undo it.
      for (var last = 1, ended = true; ended; last++) {
        ended = await _run(_failingRestore, dir, goOn: (call) async => call < last) == _ended;
        expect(await _run(_open, dir), before, reason: '$how, closed at call $last');
      }
    }
  });

  test('the background sync can open it at any moment while the app does', () async {
    await plantV4();
    for (final from in [null, await getDatabasesPath()]) {
      final expected = await _run(_open, await _folder(from));
      for (var at = 1, reached = true; reached; at++) {
        reached = false;
        final dir = await _folder(from);
        final app = await _run(_open, dir, goOn: (call) async {
          if (call != at) return true;
          reached = true;
          expect(await _run(_open, dir), expected, reason: 'the sync, at call $at of the app');
          return true;
        });
        expect(app, expected, reason: 'the app, after the sync came in at its call $at');
      }
    }
  }, timeout: slow);
}
