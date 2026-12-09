import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// The max-doses-per-24h limit: with the max already reached inside the window,
/// "Took one" warns (still only a warning, with a "Log anyway" way through), and a
/// dose older than 24h does not count toward the limit.
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_24h'));
  setUp(prnHarnessSetUp);

  testWidgets('a 24h limit warns when the max is already reached', (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed(maxPer24h: 2));
    final now = DateTime.now();
    await tester.runAsync(() async {
      await prnDb.insertPrnLog(prnId, now.subtract(const Duration(hours: 2)));
      await prnDb.insertPrnLog(prnId, now.subtract(const Duration(hours: 5)));
      // One older than 24h: must not count toward the limit.
      await prnDb.insertPrnLog(prnId, now.subtract(const Duration(hours: 30)));
    });

    await pumpTodayUntil(tester, find.text('Took one'));
    expect(find.textContaining('2 in last 24h'), findsOneWidget);

    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(
        tester, find.textContaining('2 in the last 24h, the limit is 2.'));
    expect(find.text('Log anyway'), findsOneWidget,
        reason: 'the limit is a warning with a way through, never a block');
  });
}
