import 'package:dosekeeper/data/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'migration_from_v4_test.dart' show plantV4, rowsOf;

/// Dev builds can be swapped back and forth on a phone. An older build that opens this file only
/// lowers its version, so the next upgrade finds its columns and tables already there. Here the
/// version is 1, so every step runs again.
void main() {
  test('a database that an older build has opened since still opens, pause included', () async {
    final before = await plantV4(paused: true);
    final conn = await DoseDatabase.instance.database; // threw "duplicate column name"
    expect(await conn.getVersion(), 5);
    expect(await rowsOf(conn), before);
    expect((await DoseDatabase.instance.medication(1))!.active, isFalse);
  });
}
