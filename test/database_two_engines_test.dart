import 'package:dosekeeper/data/database.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

/// The app and the background sync are two Dart programs in one process, and sqflite's
/// Android side gives both the same connection. That side is faked here: the database the
/// other tests use has no such sharing.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('neither can break or lock the database for the other', () async {
    final calls = <String>[];
    Future<void>? save;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.tekartik.sqflite'), (call) async {
      final arguments = call.arguments;
      calls.add(arguments is Map && arguments['sql'] == 'ROLLBACK' ? 'ROLLBACK' : call.method);
      if (call.method == 'batch' && '$arguments'.contains('INSERT INTO temp.restore_request')) {
        final operations = (arguments as Map)['operations'] as List;
        expect(operations.map((op) => op['sql'].toString().trimLeft()),
            isNot(contains(startsWith('BEGIN'))));
        // While the restore runs, the app itself has something to save. Then the restore fails.
        // Only the app's own calls are ordered here: the two programs don't share a lock.
        await Future<void>.delayed(Duration.zero);
        save = DoseDatabase.instance.acknowledgeCancellations([1]);
        await Future<void>.delayed(Duration.zero);
        throw PlatformException(code: 'sqlite_error', message: 'disk full');
      }
      return switch (call.method) {
        'getDatabasesPath' => '/databases',
        // What Android answers after a failed restore whose app closed before it could undo it.
        'openDatabase' => {'id': 1, 'recovered': true, 'recoveredInTransaction': true},
        'query' => {
            'columns': ['user_version', 'seq'],
            'rows': [
              [5, 5]
            ],
          },
        'batch' => List.filled((arguments as Map)['operations'].length as int, {
            'result': {'columns': <Object>[], 'rows': <Object>[]},
          }),
        _ => null,
      };
    });
    databaseFactory = databaseFactorySqflitePlugin;

    await DoseDatabase.instance.database;
    expect(calls, contains('ROLLBACK'),
        reason: 'or all that is saved from here on is lost when the process ends');

    calls.clear();
    await DoseDatabase.instance.consistentSnapshot();
    await DoseDatabase.instance.activeDosesFrom(DateTime(2026));
    expect(calls, ['batch', 'batch'],
        reason: 'closing the app between BEGIN and COMMIT would lock the database');

    calls.clear();
    await expectLater(DoseDatabase.instance.replaceAll([], [], []), throwsA(anything));
    await save;
    expect(save, isNotNull);
    expect(calls, ['batch', 'batch', 'batch'],
        reason: 'restore, concurrent save and temporary cleanup need no separate rollback');
  });
}
