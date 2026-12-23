import 'dart:convert';
import 'dart:typed_data';

/// [rows] as a CSV file that LibreOffice, Excel and Google Sheets open as a table.
///
/// It starts with a byte order mark: without one, Excel shows ż and ü as garbage. The
/// [separator] matters to Excel only, see BackupStore.csvSeparator.
Uint8List csvFile(List<List<String>> rows, String separator) {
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
