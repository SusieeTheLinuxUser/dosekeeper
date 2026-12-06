import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/ui/info_page.dart';

/// Info-page taps that fail natively must not fail silently: the source link,
/// the snooze length choice and the volume-ramp switch all await an
/// AlarmBridge call and used to let a throw escape unhandled -- the menu or
/// switch just closed and nothing said the save didn't happen.
void main() {
  late String throwOn;
  setUp(() {
    throwOn = '';
  });

  void mockAlarms(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        if (call.method == throwOn) {
          throw PlatformException(code: 'simulated', message: 'boom');
        }
        return switch (call.method) {
          'appVersion' => '1.2.3-debug',
          'getSnoozeMinutes' => 10,
          'getVolumeRamp' => false,
          'openUrl' => true,
          'setSnoozeMinutes' => 15,
          'setVolumeRamp' => true,
          _ => null,
        };
      },
    );
  }

  Future<void> pumpPage(WidgetTester tester) async {
    mockAlarms(tester);
    await tester.pumpWidget(const MaterialApp(home: InfoPage()));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('a source link that fails to open says so', (tester) async {
    throwOn = 'openUrl';
    await pumpPage(tester);

    await tester.tap(find.text('Source code'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(find.text("Couldn't open the link. Try again."), findsOneWidget,
        reason: 'the link did not open, so the tap must not look lost');
    expect(tester.takeException(), isNull,
        reason: 'the failed open must not escape as an unhandled error');
  });

  testWidgets('a snooze length that fails to save says so and keeps the value',
      (tester) async {
    throwOn = 'setSnoozeMinutes';
    await pumpPage(tester);

    await tester.tap(find.text('10 min'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('15 min').last);
    await tester.pumpAndSettle();

    expect(find.text("Couldn't save the snooze length. Try again."),
        findsOneWidget,
        reason: 'the choice did not save, so the tap must not look lost');
    expect(find.text('10 min'), findsOneWidget,
        reason: 'the saved value is unchanged, so it must be shown again');
    expect(tester.takeException(), isNull,
        reason: 'the failed save must not escape as an unhandled error');
  });

  testWidgets('a volume ramp that fails to save says so and stays off',
      (tester) async {
    throwOn = 'setVolumeRamp';
    await pumpPage(tester);

    await tester.tap(find.byType(SwitchListTile));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text("Couldn't save the setting. Try again."), findsOneWidget,
        reason: 'the toggle did not save, so the tap must not look lost');
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse,
        reason: 'the switch keeps its stored value: nothing was saved');
    expect(tester.takeException(), isNull,
        reason: 'the failed save must not escape as an unhandled error');
  });
}
