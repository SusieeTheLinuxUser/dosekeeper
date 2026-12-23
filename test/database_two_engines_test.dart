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
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.tekartik.sqflite'), (call) async {
      calls.add(call);
      return switch (call.method) {
        'getDatabasesPath' => '/databases',
        // What Android answers while the other one is in the middle of an upgrade or a restore.
        'openDatabase' => {'id': 1, 'recovered': true, 'recoveredInTransaction': true},
        'query' => {
            'columns': ['user_version'],
            'rows': [
              [5]
            ],
          },
        'batch' => List.filled(((call.arguments as Map)['operations'] as List).length, {
            'result': {'columns': <Object>[], 'rows': <Object>[]},
          }),
        _ => null,
      };
    });
    databaseFactory = databaseFactorySqflitePlugin;
    int rollbacks() => calls.where((c) => '${c.arguments}'.contains('ROLLBACK')).length;

    await openDatabase('any.db', version: 5);
    expect(rollbacks(), 1, reason: 'what sqflite does by itself in a debug build');
    calls.clear();
    await DoseDatabase.instance.database;
    expect(rollbacks(), 0, reason: 'would leave that upgrade or restore half done');

    calls.clear();
    await DoseDatabase.instance.consistentSnapshot();
    await DoseDatabase.instance.activeDosesFrom(DateTime(2026));
    expect([for (final c in calls) c.method], ['batch', 'batch'],
        reason: 'closing the app between BEGIN and COMMIT would lock the database');
  });
}
