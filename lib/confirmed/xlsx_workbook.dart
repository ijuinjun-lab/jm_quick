// 複数シートのExcel(.xlsx)を書き出す(名簿・実績報告書。改修F)。既存の1シート用 xlsx_writer.dart は変更しない。
//
// ■ シート名: Excelで使えない記号(半角・全角の : \ / ? * [ ])を除き、先頭・末尾の「'」を除き、31文字以内にし、
//   大文字小文字を区別せずに重複しない名前にする(重複は「(2)」等を付ける)。「History」は使わない。
//   2026-11-29 の名簿でシート名に全角コロンを使い、Excelの修復警告が出たことへの対策(全角も除く)。
// ■ 各シート: 表題行(任意) → 列名(太字・罫線・薄い背景) → 明細。列名の行を固定し、オートフィルターを付ける。
//   印刷: 印刷範囲・列名の行を各ページに繰り返す・横幅を1ページに収める・用紙の向き。
// ■ 値: String(文字列。数字だけ・「=」で始まる文字列も数式にしない) / int / double / XlsxDateTime / null。
// ■ ブラウザ上で作る(サーバー・Storageに保存しない)。

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'xlsx_writer.dart' show XlsxColumn, XlsxDateTime;

export 'xlsx_writer.dart' show XlsxColumn, XlsxDateTime, xlsxMimeType;

class XlsxSheet {
  const XlsxSheet({
    required this.name,
    required this.columns,
    required this.rows,
    this.titleLines = const [],
    this.landscape = false,
    this.table = true,
  });

  final String name;
  final List<XlsxColumn> columns;
  final List<List<Object?>> rows;

  /// 列名の上に置く表題(1行に1つ。例: 「プログラム別実来場者名簿」「出力日時 …」)。
  final List<String> titleLines;
  final bool landscape;

  /// 明細表として扱う(列名の固定・オートフィルター)。報告書の説明シートなどはfalse。
  final bool table;
}

const _forbiddenSheetChars = r'[\\/?*\[\]:：＼／？＊［］]';

/// Excelで問題なく使えるシート名にする(テスト用に公開)。[used]は小文字で記録した使用済みの名前。
String safeSheetName(String name, Set<String> used) {
  var cleaned = name
      .replaceAll(RegExp(_forbiddenSheetChars), ' ')
      .replaceAll(RegExp(r'[\u0000-\u001f]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  while (cleaned.startsWith("'")) {
    cleaned = cleaned.substring(1);
  }
  while (cleaned.endsWith("'")) {
    cleaned = cleaned.substring(0, cleaned.length - 1);
  }
  cleaned = cleaned.trim();
  if (cleaned.isEmpty || cleaned.toLowerCase() == 'history') cleaned = 'Sheet';
  String cut(String value, int max) {
    final runes = value.runes.toList();
    // Excelの上限は31文字(UTF-16の単位)。サロゲートペアを途中で切らない。
    final buffer = StringBuffer();
    for (final rune in runes) {
      final next = String.fromCharCode(rune);
      if (buffer.length + next.length > max) break;
      buffer.write(next);
    }
    return buffer.toString().trim();
  }

  var candidate = cut(cleaned, 31);
  var n = 2;
  while (used.contains(candidate.toLowerCase())) {
    final suffix = '($n)';
    candidate = '${cut(cleaned, 31 - suffix.length)}$suffix';
    n += 1;
  }
  used.add(candidate.toLowerCase());
  return candidate;
}

Uint8List buildXlsxWorkbook(List<XlsxSheet> sheets) {
  if (sheets.isEmpty) throw ArgumentError('sheets must not be empty');
  final archive = Archive();
  void add(String name, String xml) {
    final bytes = utf8.encode(xml);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  final used = <String>{};
  final names = [for (final s in sheets) safeSheetName(s.name, used)];
  final layouts = <_Layout>[];
  for (var i = 0; i < sheets.length; i++) {
    final s = sheets[i];
    final headerRow =
        s.titleLines.length + (s.titleLines.isEmpty ? 1 : 2); // 表題の後に1行空ける
    final lastColumn = _columnName(s.columns.isEmpty ? 1 : s.columns.length);
    final lastRow = headerRow + s.rows.length;
    layouts.add(_Layout(headerRow, lastColumn, lastRow));
    add('xl/worksheets/sheet${i + 1}.xml', _sheet(s, layouts[i]));
  }
  add('[Content_Types].xml', _contentTypes(sheets.length));
  add('_rels/.rels', _rootRels);
  add('xl/workbook.xml', _workbook(sheets, names, layouts));
  add('xl/_rels/workbook.xml.rels', _workbookRels(sheets.length));
  add('xl/styles.xml', _styles);
  add('docProps/app.xml', _appProps(names));
  add('docProps/core.xml', _coreProps);
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

class _Layout {
  const _Layout(this.headerRow, this.lastColumn, this.lastRow);
  final int headerRow;
  final String lastColumn;
  final int lastRow;
}

String _columnName(int number) {
  var n = number;
  final buffer = StringBuffer();
  while (n > 0) {
    final rem = (n - 1) % 26;
    buffer.write(String.fromCharCode(65 + rem));
    n = (n - 1) ~/ 26;
  }
  return buffer.toString().split('').reversed.join();
}

String _xmlText(String value) {
  final buffer = StringBuffer();
  for (final rune in value.runes) {
    final allowed =
        rune == 0x9 ||
        rune == 0xA ||
        rune == 0xD ||
        (rune >= 0x20 && rune <= 0xD7FF) ||
        (rune >= 0xE000 && rune <= 0xFFFD) ||
        (rune >= 0x10000 && rune <= 0x10FFFF);
    if (allowed) buffer.writeCharCode(rune);
  }
  final escaped = buffer.toString().replaceAllMapped(
    RegExp(r'_(x[0-9A-Fa-f]{4}_)'),
    (m) => '_x005F_${m.group(1)}',
  );
  return _xmlEscape(escaped);
}

String _xmlEscape(String value) => const HtmlEscape(
  HtmlEscapeMode.element,
).convert(value).replaceAll('"', '&quot;');

double _serial(DateTime wallClock) {
  final utc = DateTime.utc(
    wallClock.year,
    wallClock.month,
    wallClock.day,
    wallClock.hour,
    wallClock.minute,
    wallClock.second,
  );
  return utc.difference(DateTime.utc(1899, 12, 30)).inSeconds / 86400;
}

// cellXfs: 0=標準 / 1=列名(太字・罫線・背景) / 2=日付時刻 / 3=表題(太字・大きめ) / 4=明細(罫線) / 5=日付時刻(罫線)
const _styleHeader = 1;
const _styleTitle = 3;
const _styleBody = 4;
const _styleBodyDateTime = 5;

String _cell(
  String ref,
  Object? value, {
  required int style,
}) => switch (value) {
  null => '<c r="$ref" s="$style"/>',
  final String text when text.isEmpty => '<c r="$ref" s="$style"/>',
  final String text =>
    '<c r="$ref" t="inlineStr" s="$style"><is><t xml:space="preserve">${_xmlText(text)}</t></is></c>',
  final int n => '<c r="$ref" s="$style"><v>$n</v></c>',
  final double d when d.isFinite => '<c r="$ref" s="$style"><v>$d</v></c>',
  final XlsxDateTime dt =>
    '<c r="$ref" s="$_styleBodyDateTime"><v>${_serial(dt.wallClock)}</v></c>',
  _ => throw ArgumentError('unsupported xlsx cell value: ${value.runtimeType}'),
};

String _sheet(XlsxSheet s, _Layout l) {
  final b = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write(
      '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
      'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">',
    )
    ..write('<sheetPr><pageSetUpPr fitToPage="1"/></sheetPr>')
    ..write('<dimension ref="A1:${l.lastColumn}${l.lastRow}"/>');
  if (s.table) {
    final top = 'A${l.headerRow + 1}';
    b.write(
      '<sheetViews><sheetView workbookViewId="0">'
      '<pane ySplit="${l.headerRow}" topLeftCell="$top" activePane="bottomLeft" state="frozen"/>'
      '<selection pane="bottomLeft" activeCell="$top" sqref="$top"/>'
      '</sheetView></sheetViews>',
    );
  } else {
    b.write('<sheetViews><sheetView workbookViewId="0"/></sheetViews>');
  }
  b.write('<sheetFormatPr defaultRowHeight="15"/>');
  if (s.columns.isNotEmpty) {
    b.write('<cols>');
    for (var i = 0; i < s.columns.length; i++) {
      b.write(
        '<col min="${i + 1}" max="${i + 1}" width="${s.columns[i].width}" customWidth="1"/>',
      );
    }
    b.write('</cols>');
  }
  b.write('<sheetData>');
  for (var t = 0; t < s.titleLines.length; t++) {
    b.write(
      '<row r="${t + 1}">${_cell('A${t + 1}', s.titleLines[t], style: t == 0 ? _styleTitle : 0)}</row>',
    );
  }
  b.write('<row r="${l.headerRow}">');
  for (var i = 0; i < s.columns.length; i++) {
    b.write(
      _cell(
        '${_columnName(i + 1)}${l.headerRow}',
        s.columns[i].header,
        style: _styleHeader,
      ),
    );
  }
  b.write('</row>');
  for (var r = 0; r < s.rows.length; r++) {
    final rowNumber = l.headerRow + 1 + r;
    b.write('<row r="$rowNumber">');
    final row = s.rows[r];
    for (var c = 0; c < s.columns.length; c++) {
      b.write(
        _cell(
          '${_columnName(c + 1)}$rowNumber',
          c < row.length ? row[c] : null,
          style: _styleBody,
        ),
      );
    }
    b.write('</row>');
  }
  b.write('</sheetData>');
  if (s.table) {
    b.write('<autoFilter ref="A${l.headerRow}:${l.lastColumn}${l.lastRow}"/>');
  }
  b.write('<printOptions horizontalCentered="1"/>');
  b.write(
    '<pageMargins left="0.4" right="0.4" top="0.6" bottom="0.6" header="0.3" footer="0.3"/>',
  );
  b.write(
    '<pageSetup paperSize="9" orientation="${s.landscape ? 'landscape' : 'portrait'}" fitToWidth="1" fitToHeight="0"/>',
  );
  b.write(
    '<headerFooter><oddFooter>&amp;P / &amp;N</oddFooter></headerFooter>',
  );
  b.write('</worksheet>');
  return b.toString();
}

String _workbook(
  List<XlsxSheet> sheets,
  List<String> names,
  List<_Layout> layouts,
) {
  final b = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write(
      '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
      'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">',
    )
    ..write('<bookViews><workbookView activeTab="0"/></bookViews><sheets>');
  for (var i = 0; i < names.length; i++) {
    b.write(
      '<sheet name="${_xmlEscape(names[i])}" sheetId="${i + 1}" r:id="rId${i + 1}"/>',
    );
  }
  b.write('</sheets><definedNames>');
  for (var i = 0; i < names.length; i++) {
    final quoted = _xmlEscape("'${names[i].replaceAll("'", "''")}'");
    final l = layouts[i];
    if (sheets[i].table) {
      b.write(
        '<definedName name="_xlnm._FilterDatabase" localSheetId="$i" hidden="1">'
        '$quoted!\$A\$${l.headerRow}:\$${l.lastColumn}\$${l.lastRow}</definedName>',
      );
    }
    b.write(
      '<definedName name="_xlnm.Print_Area" localSheetId="$i">$quoted!\$A\$1:\$${l.lastColumn}\$${l.lastRow}</definedName>',
    );
    if (sheets[i].table) {
      b.write(
        '<definedName name="_xlnm.Print_Titles" localSheetId="$i">$quoted!\$${l.headerRow}:\$${l.headerRow}</definedName>',
      );
    }
  }
  b.write('</definedNames></workbook>');
  return b.toString();
}

String _contentTypes(int count) {
  final b = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write(
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
    )
    ..write(
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>',
    )
    ..write('<Default Extension="xml" ContentType="application/xml"/>')
    ..write(
      '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>',
    );
  for (var i = 1; i <= count; i++) {
    b.write(
      '<Override PartName="/xl/worksheets/sheet$i.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>',
    );
  }
  b
    ..write(
      '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>',
    )
    ..write(
      '<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>',
    )
    ..write(
      '<Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>',
    )
    ..write('</Types>');
  return b.toString();
}

const _rootRels =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
    '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>'
    '<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>'
    '</Relationships>';

String _workbookRels(int count) {
  final b = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write(
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">',
    );
  for (var i = 1; i <= count; i++) {
    b.write(
      '<Relationship Id="rId$i" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet$i.xml"/>',
    );
  }
  b
    ..write(
      '<Relationship Id="rId${count + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>',
    )
    ..write('</Relationships>');
  return b.toString();
}

String _appProps(List<String> names) =>
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" '
    'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">'
    '<Application>JM QUICK</Application>'
    '<HeadingPairs><vt:vector size="2" baseType="variant"><vt:variant><vt:lpstr>Worksheets</vt:lpstr></vt:variant>'
    '<vt:variant><vt:i4>${names.length}</vt:i4></vt:variant></vt:vector></HeadingPairs>'
    '<TitlesOfParts><vt:vector size="${names.length}" baseType="lpstr">'
    '${names.map((n) => '<vt:lpstr>${_xmlEscape(n)}</vt:lpstr>').join()}'
    '</vt:vector></TitlesOfParts></Properties>';

const _coreProps =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
    'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" '
    'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><dc:creator>JM QUICK</dc:creator></cp:coreProperties>';

const _styles =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
    '<numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy/mm/dd hh:mm"/></numFmts>'
    '<fonts count="3"><font><sz val="11"/><name val="Yu Gothic"/><family val="3"/><charset val="128"/></font>'
    '<font><b/><sz val="11"/><name val="Yu Gothic"/><family val="3"/><charset val="128"/></font>'
    '<font><b/><sz val="14"/><name val="Yu Gothic"/><family val="3"/><charset val="128"/></font></fonts>'
    '<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>'
    '<fill><patternFill patternType="solid"><fgColor rgb="FFE8EEF4"/><bgColor indexed="64"/></patternFill></fill></fills>'
    '<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border>'
    '<border><left style="thin"><color rgb="FFB7C2CC"/></left><right style="thin"><color rgb="FFB7C2CC"/></right>'
    '<top style="thin"><color rgb="FFB7C2CC"/></top><bottom style="thin"><color rgb="FFB7C2CC"/></bottom><diagonal/></border></borders>'
    '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
    '<cellXfs count="6"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
    '<xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment vertical="center" wrapText="1"/></xf>'
    '<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
    '<xf numFmtId="0" fontId="2" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyBorder="1" applyAlignment="1"><alignment vertical="center" wrapText="1"/></xf>'
    '<xf numFmtId="164" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyBorder="1"/></cellXfs>'
    '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
    '</styleSheet>';
