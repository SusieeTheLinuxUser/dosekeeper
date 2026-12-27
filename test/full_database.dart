import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Make SQLite itself return SQLITE_FULL (13) on dose writes, without filling the disk.
Future<Future<void> Function()> fillDatabase(Database db) async {
  final limit = (await db.rawQuery('PRAGMA max_page_count')).single.values.single;
  await db.execute('CREATE TABLE padding (data BLOB)');
  for (final op in ['INSERT', 'UPDATE', 'DELETE']) {
    await db.execute('CREATE TRIGGER full_$op BEFORE $op ON doses '
        'BEGIN INSERT INTO padding VALUES (zeroblob(1048576)); END');
  }
  final pages = (await db.rawQuery('PRAGMA page_count')).single.values.single;
  await db.rawQuery('PRAGMA max_page_count = $pages');
  Future<void> freeSpace() async {
    await db.rawQuery('PRAGMA max_page_count = $limit');
    for (final op in ['INSERT', 'UPDATE', 'DELETE']) {
      await db.execute('DROP TRIGGER IF EXISTS full_$op');
    }
    await db.execute('DROP TABLE IF EXISTS padding');
  }

  addTearDown(freeSpace);
  return freeSpace;
}
