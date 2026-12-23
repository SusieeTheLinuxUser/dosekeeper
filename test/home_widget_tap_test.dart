import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/main.dart';

import 'prn_widget_harness.dart';

/// A tap on the home-screen widget while the app is open on another tab (MainActivity.kt
/// sends openToday). Own file: Today does a full refresh here (see prn_widget_harness.dart).
void main() {
  setUpAll(() => prnHarnessSetUpAll('home_widget_tap_test'));
  setUp(prnHarnessSetUp);

  testWidgets('a tap on the home-screen widget goes back to Today', (tester) async {
    int tab() => tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;
    Future<void> tapWidget() async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'dev.susiee.dosekeeper/alarms',
          const StandardMethodCodec().encodeMethodCall(const MethodCall('openToday')),
          (_) {});
      await tester.pump();
    }

    await tester.pumpWidget(const DoseKeeperApp());
    for (var i = 0; i < 400 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.tap(find.text('Medications'));
    await tester.pump();
    expect(tab(), 1);
    await tapWidget();
    expect(tab(), 0);

    // A page open on top stays: it can hold unsaved edits or a running restore.
    await tester.tap(find.byTooltip('Info'));
    await tester.pumpAndSettle();
    await tapWidget();
    await tester.pumpAndSettle();
    expect(find.text('Info'), findsOneWidget);
  });
}
