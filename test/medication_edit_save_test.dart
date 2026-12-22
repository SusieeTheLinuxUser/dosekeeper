import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/ui/medication_edit_page.dart';

/// A save that throws (e.g. sqflite: disk full) must keep the editor open with
/// everything the user typed, say that nothing was saved, and leave Save
/// usable again -- never close the page as if the medication was saved.
///
/// Own file on purpose: it drops the medications table, which must never be
/// visible to the other widget tests.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_edit_save_test')).path);
  });

  Future<void> openEditor(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push<bool>(
                  MaterialPageRoute(
                      builder: (_) => const MedicationEditPage()),
                ),
                child: const Text('open editor'),
              ),
            ),
          )),
    ));
    await tester.tap(find.text('open editor'));
    await tester.pumpAndSettle();
  }

  Future<void> addNineOClock(WidgetTester tester) async {
    await tester.tap(find.text('Add time'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
  }

  testWidgets('a failed save keeps the editor open, says so, and can be retried',
      (tester) async {
    // Real sqflite failure: the medications table is gone (corruption, a
    // botched migration -- the same shape as a full disk).
    await tester.runAsync(() async {
      final db = await DoseDatabase.instance.database;
      await db.execute('DROP TABLE medications');
    });
    await openEditor(tester);
    await tester.enterText(find.byType(TextFormField).first, 'Sertraline');
    await addNineOClock(tester);

    await tester.tap(find.byIcon(Icons.check));
    // The save fails on the real event loop; alternate real turns and
    // fake-clock pumps until the error renders.
    for (var i = 0;
        i < 400 &&
            find.textContaining("Couldn't save").evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.text("Couldn't save. Nothing was changed. Try again."),
        findsOneWidget,
        reason: 'a failed save must say so instead of doing nothing');
    expect(find.text('Name'), findsOneWidget,
        reason: 'the editor must stay open');
    expect(
      tester.widget<TextFormField>(
          find.byType(TextFormField).first).controller!.text,
      'Sertraline',
      reason: 'everything the user entered must still be there');
    expect(find.byIcon(Icons.check), findsOneWidget);
    expect(
      tester.widget<IconButton>(find.ancestor(
              of: find.byIcon(Icons.check),
              matching: find.byType(IconButton)))
          .onPressed,
      isNotNull,
      reason: 'Save must be usable again after the failure');
    expect(find.text('open editor'), findsNothing,
        reason: 'a failed save must never close the editor');

    // Table back: tapping Save again must go through and close the editor.
    await tester.runAsync(() async {
      final db = await DoseDatabase.instance.database;
      await db.execute('''
        CREATE TABLE medications (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          dosage TEXT NOT NULL DEFAULT '',
          times_of_day TEXT NOT NULL,
          days_of_week TEXT NOT NULL,
          active INTEGER NOT NULL DEFAULT 1,
          notes TEXT NOT NULL DEFAULT '',
          deleted INTEGER NOT NULL DEFAULT 0,
          as_needed INTEGER NOT NULL DEFAULT 0,
          min_gap_minutes INTEGER,
          max_per_24h INTEGER,
          active_changed_at INTEGER
        )
      ''');
    });
    await tester.tap(find.byIcon(Icons.check));
    for (var i = 0;
        i < 400 && find.text('open editor').evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.text('open editor'), findsOneWidget,
        reason: 'a retry that works must close the editor like a normal save');
    final saved = await tester.runAsync(
        () => DoseDatabase.instance.medications());
    expect(saved!.map((m) => m.name), ['Sertraline'],
        reason: 'the retry really wrote the medication');
  });
}
