import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/ui/medication_edit_page.dart';

/// The editor's "As needed (PRN)" toggle: with it on, the times/days sections
/// disappear, the limits fields appear, and saving stores an as-needed
/// medication with empty times/days and the chosen limits. Off (default), the
/// schedule sections stay and saving behaves as before.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_edit_prn_test')).path);
  });

  setUp(() async {
    final conn = await DoseDatabase.instance.database;
    await conn.delete('prn_logs');
    await conn.delete('doses');
    await conn.delete('medications');
  });

  Future<void> openEditor(WidgetTester tester, {Medication? existing}) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push<bool>(
                  MaterialPageRoute(
                      builder: (_) => MedicationEditPage(existing: existing)),
                ),
                child: const Text('open editor'),
              ),
            ),
          )),
    ));
    await tester.tap(find.text('open editor'));
    await tester.pumpAndSettle();
  }

  /// Database calls inside a testWidgets body must run on the real event loop.
  Future<T> run<T>(WidgetTester tester, Future<T> Function() f) async =>
      await tester.runAsync(f) as T;

  /// Waits for the editor to close (a successful save pops it) or the given
  /// text to appear, alternating real async turns with fake-clock pumps.
  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pump();
  }

  /// Finds one of the as-needed limit fields by its label (the editor always
  /// has name/dosage/notes fields too, so positions are not stable).
  Finder limitField(WidgetTester tester, String labelPart) => find.ancestor(
        of: find.textContaining(labelPart),
        matching: find.byType(TextFormField),
      );

  testWidgets('toggling As needed hides the schedule and saves an as-needed med with limits',
      (tester) async {
    await openEditor(tester);
    expect(find.text('Times of day'), findsOneWidget);

    await tester.tap(find.text('As needed (PRN)'));
    await tester.pump();
    expect(find.text('Times of day'), findsNothing,
        reason: 'an as-needed med has no times section');
    expect(find.text('Days'), findsNothing, reason: 'nor a days section');
    expect(find.text('Minimum hours between doses (optional)'), findsOneWidget);
    expect(find.text('Maximum doses per 24h (optional)'), findsOneWidget);

    await tester.enterText(find.byType(TextFormField).first, 'Pain relief');
    await tester.enterText(limitField(tester, 'Minimum hours'), '4');
    await tester.enterText(limitField(tester, 'Maximum doses'), '3');
    await tester.tap(find.byIcon(Icons.check));
    await waitFor(tester, find.text('open editor'));
    expect(find.text('open editor'), findsOneWidget,
        reason: 'a successful save closes the editor');

    final meds = await run(tester, () => DoseDatabase.instance.medications());
    expect(meds, hasLength(1));
    final med = meds.single;
    expect(med.name, 'Pain relief');
    expect(med.asNeeded, isTrue);
    expect(med.timesOfDay, isEmpty,
        reason: 'an as-needed med stores no times, so nothing can be materialised');
    expect(med.daysOfWeek, isEmpty);
    expect(med.minGapMinutes, 240);
    expect(med.maxDosesPer24h, 3);
  });

  testWidgets('an invalid limit refuses to save, empty limits mean no limit', (tester) async {
    await openEditor(tester);
    await tester.tap(find.text('As needed (PRN)'));
    await tester.pump();
    await tester.enterText(find.byType(TextFormField).first, 'Pain relief');
    await tester.enterText(limitField(tester, 'Minimum hours'), 'not-a-number');
    await tester.tap(find.byIcon(Icons.check));
    await tester.pump();

    expect(find.textContaining('Minimum gap must be'), findsOneWidget,
        reason: 'a limit that does not parse must not be saved silently');
    expect(await run(tester, () => DoseDatabase.instance.medications()), isEmpty);

    // Fix it to empty (= no limit) and save: both limits stay null.
    await tester.enterText(limitField(tester, 'Minimum hours'), '');
    await tester.tap(find.byIcon(Icons.check));
    await waitFor(tester, find.text('open editor'));
    final med = (await run(tester, () => DoseDatabase.instance.medications())).single;
    expect(med.asNeeded, isTrue);
    expect(med.minGapMinutes, isNull);
    expect(med.maxDosesPer24h, isNull);
  });

  testWidgets('clearing the limit fields on an existing PRN med saves no limit',
      (tester) async {
    final id = await run(
        tester,
        () => DoseDatabase.instance.upsertMedication(Medication(
              name: 'Pain relief',
              timesOfDay: [],
              daysOfWeek: {},
              asNeeded: true,
              minGapMinutes: 240,
              maxDosesPer24h: 3,
            )));
    await openEditor(
        tester,
        existing:
            (await run(tester, () => DoseDatabase.instance.medications())).single);
    // The fields arrive prefilled; clear both.
    await tester.enterText(limitField(tester, 'Minimum hours'), '');
    await tester.enterText(limitField(tester, 'Maximum doses'), '');
    await tester.tap(find.byIcon(Icons.check));
    await waitFor(tester, find.text('open editor'));

    final med = (await run(tester, () => DoseDatabase.instance.medications()))
        .singleWhere((m) => m.id == id);
    expect(med.minGapMinutes, isNull,
        reason: 'clearing the field must clear the stored limit, not keep it');
    expect(med.maxDosesPer24h, isNull);
  });

  testWidgets('a comma decimal separator is accepted (1,5h = 90 minutes)', (tester) async {
    await openEditor(tester);
    await tester.tap(find.text('As needed (PRN)'));
    await tester.pump();
    await tester.enterText(find.byType(TextFormField).first, 'Pain relief');
    await tester.enterText(limitField(tester, 'Minimum hours'), '1,5');
    await tester.tap(find.byIcon(Icons.check));
    await waitFor(tester, find.text('open editor'));

    final med = (await run(tester, () => DoseDatabase.instance.medications())).single;
    expect(med.minGapMinutes, 90,
        reason: 'a comma-decimal locale keyboard types 1,5 for 1.5 hours');
  });

  testWidgets('a minimum gap that rounds to zero minutes is rejected', (tester) async {
    await openEditor(tester);
    await tester.tap(find.text('As needed (PRN)'));
    await tester.pump();
    await tester.enterText(find.byType(TextFormField).first, 'Pain relief');
    // 0.001h passes the 0..168 range check but rounds to 0 minutes.
    await tester.enterText(limitField(tester, 'Minimum hours'), '0.001');
    await tester.tap(find.byIcon(Icons.check));
    await tester.pump();

    expect(find.textContaining('at least 1 minute'), findsOneWidget);
    expect(await run(tester, () => DoseDatabase.instance.medications()), isEmpty,
        reason: 'a zero-minute limit must not be stored');
  });

  testWidgets('a NaN minimum gap is rejected with a message, nothing saved',
      (tester) async {
    await openEditor(tester);
    await tester.tap(find.text('As needed (PRN)'));
    await tester.pump();
    await tester.enterText(find.byType(TextFormField).first, 'Pain relief');
    // double.tryParse('NaN') is NaN, which fails both range comparisons -- it
    // must be rejected before (NaN * 60).round() throws.
    await tester.enterText(limitField(tester, 'Minimum hours'), 'NaN');
    await tester.tap(find.byIcon(Icons.check));
    await tester.pump();

    expect(find.textContaining('Minimum gap must be'), findsOneWidget);
    expect(await run(tester, () => DoseDatabase.instance.medications()), isEmpty,
        reason: 'an invalid limit must not be saved');
  });

  testWidgets('editing a scheduled med to as-needed clears its schedule', (tester) async {
    final id = await run(tester, () => DoseDatabase.instance.upsertMedication(const Medication(
      name: 'Was scheduled',
      timesOfDay: [540],
      daysOfWeek: Medication.everyDay,
    )));
    await openEditor(
        tester,
        existing:
            (await run(tester, () => DoseDatabase.instance.medications())).single);
    expect(find.text('Times of day'), findsOneWidget);
    expect(find.byType(InputChip), findsOneWidget);

    await tester.tap(find.text('As needed (PRN)'));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.check));
    await waitFor(tester, find.text('open editor'));

    final med = (await run(tester, () => DoseDatabase.instance.medications())).single;
    expect(med.id, id);
    expect(med.asNeeded, isTrue);
    expect(med.timesOfDay, isEmpty);
    expect(med.daysOfWeek, isEmpty);
  });
}
