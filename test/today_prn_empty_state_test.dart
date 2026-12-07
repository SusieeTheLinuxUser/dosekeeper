import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// With only as-needed medications and no scheduled doses, Today must not say
/// "Add a medication to get started." right above the As needed section --
/// "Nothing scheduled today." alone is the accurate empty state.
/// (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_empty_state'));
  setUp(prnHarnessSetUp);

  testWidgets('only PRN meds: empty state is accurate, not "add a medication"',
      (tester) async {
    await prnRun(tester, () => addPrnMed());

    await pumpTodayUntil(tester, find.text('As needed'));

    expect(find.textContaining('Nothing scheduled today'), findsOneWidget);
    expect(find.textContaining('Add a medication to get started'), findsNothing,
        reason: 'the user already has a medication -- the As needed section is right below');
    expect(find.text('Took one'), findsOneWidget);
  });
}
