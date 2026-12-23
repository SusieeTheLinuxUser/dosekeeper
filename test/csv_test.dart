import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/services/csv.dart';

/// The text of the history export. What it contains is tested in history_page_test.dart.
void main() {
  /// The file without its byte order mark, which utf8.decode drops.
  String text(List<List<String>> rows, [String locale = 'en_US']) =>
      utf8.decode(csvFile(rows, locale));

  test('starts with a byte order mark and keeps special letters', () {
    expect(csvFile([], 'en_US'), [0xEF, 0xBB, 0xBF]);
    expect(text([['Zażółć gęślą jaźń', 'ÄÖÜß']]), 'Zażółć gęślą jaźń,ÄÖÜß\r\n');
  });

  test('quotes separators of any kind, quotes and line breaks, and nothing else', () {
    expect(
      text([
        ['a,b', 'a;b', 'a\tb', 'a"b', 'a\nb', 'a\rb'],
        ["plain name's 50 mg", ''],
      ]),
      '"a,b","a;b","a\tb","a""b","a\nb","a\rb"\r\n'
      "plain name's 50 mg,\r\n",
    );
  });

  test('the separator is the one Excel expects where the phone is from', () {
    for (final locale in ['pl_PL', 'de_DE', 'fr', 'en_ZA', 'de_CH']) {
      expect(text([['a', 'b']], locale), 'a;b\r\n', reason: locale);
    }
    for (final locale in ['en_US', 'en_GB', 'zh_Hans_CN', 'ar_EG', 'xx_YY', '']) {
      expect(text([['a', 'b']], locale), 'a,b\r\n', reason: locale);
    }
  });

  test('typed text that a spreadsheet would run or turn into a date is marked as text', () {
    for (final typed in [
      '=1+1', '+D3', '-5 med', '@home', ' =1+1', '\t=1+1', // formulas
      '1/2', '2.5', '2,5', '1-0-1', '10 - 20', '1:30', '2 x 1', '2X1', // dates, times, numbers
    ]) {
      expect(csvText(typed), "'$typed");
    }
  });

  test('other typed text stays as it is', () {
    for (final typed in ['', '50', '50mg', '1/2 tablet', '2 x 50 mg', 'B12', 'D-Fluor', '5 mg/ml']) {
      expect(csvText(typed), typed);
    }
  });
}
