import 'dart:convert';
import 'dart:typed_data';

import 'package:intl/intl.dart';

/// [rows] as a CSV file that LibreOffice, Excel and Google Sheets open as a table.
///
/// It starts with a byte order mark: without one, Excel shows ż and ü as garbage. Excel also
/// splits only at the separator of the computer's region: a semicolon where 2.5 is written 2,5,
/// and in Switzerland, a comma elsewhere. [locale] is the phone's, the best guess there is. The
/// others take both.
Uint8List csvFile(List<List<String>> rows, String locale) {
  final known = Intl.verifiedLocale(locale, NumberFormat.localeExists, onFailure: (_) => 'en');
  final decimalComma = NumberFormat.decimalPattern(known).format(0.5).contains(',');
  final separator = decimalComma || locale.endsWith('_CH') ? ';' : ',';
  final lines = rows.map((row) => '${row.map(_quoted).join(separator)}\r\n');
  return utf8.encode('\uFEFF${lines.join()}');
}

/// Every separator, not just ours: LibreOffice splits at comma, semicolon and tab all at once.
String _quoted(String cell) =>
    cell.contains(RegExp('[,;\t"\r\n]')) ? '"${cell.replaceAll('"', '""')}"' : cell;

/// What the user typed, with an apostrophe in front (the usual mark for text) if a spreadsheet
/// would run it as a formula, like +D3, or turn it into a date, like a dosage of 1/2.
String csvText(String typed) =>
    typed.contains(RegExp(r'^\s*([=+\-@]|\d+(\s*[.,/:xX\-]\s*\d+)+\s*$)')) ? "'$typed" : typed;
