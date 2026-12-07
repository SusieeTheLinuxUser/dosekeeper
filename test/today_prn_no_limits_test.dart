import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// With no limits configured on the as-needed medication, "Took one" logs
/// immediately: no dialog appears.
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_no_limits'));
  setUp(prnHarnessSetUp);

  testWidgets('no limits configured logs immediately, no dialog', (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed());

    await pumpTodayUntil(tester, find.text('Took one'));
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining('Logged Pain relief at'));

    expect(find.text('Log anyway'), findsNothing,
        reason: 'with no limits set there is nothing to warn about');
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(prnId)), hasLength(1));
  });
}
