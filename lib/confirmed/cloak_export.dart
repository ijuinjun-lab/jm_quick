// クロークの実績(Excel・CSV)。純粋関数(通信しない)。ブラウザ上で作り、サーバーには保存しない。
// 参加者は氏名と申込番号だけを載せる(メールアドレスは載せない)。日時は日本時間。

import 'dart:convert';
import 'dart:typed_data';

import 'package:csv/csv.dart';

import '../services/participant_csv_export_service.dart'
    show neutralizeSpreadsheetFormula;
import 'cloak_service.dart';
import 'xlsx_workbook.dart';

const _itemColumns = <XlsxColumn>[
  (header: '管理番号', width: 12),
  (header: '状態', width: 10),
  (header: '種別', width: 16),
  (header: '公演', width: 18),
  (header: '氏名', width: 20),
  (header: '申込番号', width: 22),
  (header: '預かり日時', width: 18),
  (header: '返却日時', width: 18),
  (header: '備考', width: 34),
];

String _note(CloakItem i) => [
  if (i.depositFromLedger) '預かり：紙台帳から入力',
  if (i.returnFromLedger) '返却：紙台帳から入力',
  if (i.stubLost) '半券紛失',
  if (i.replacedBy != null) '番号を ${i.replacedBy} へ訂正',
].join('、');

List<Object?> _itemRow(
  CloakItem i,
  CloakSettings s,
  Object? Function(DateTime?) t,
) => [
  i.tagNumber,
  i.status.label,
  i.itemTypeName,
  s.programName(i.programId),
  i.participantName.isEmpty ? '(参加者の記録なし)' : i.participantName,
  i.sourceReference,
  t(i.depositedAt),
  t(i.returnedAt),
  _note(i),
];

Object? _excelTime(DateTime? at) =>
    at == null ? null : XlsxDateTime(at.toUtc().add(const Duration(hours: 9)));

String _change(
  CloakHistoryEntry e,
  CloakSettings s,
  Map<String, String> names,
) {
  final a = e.before, b = e.after;
  if (a == null || b == null) return '';
  String person(String id) => names[id] ?? '(一覧にない参加者)';
  return [
    if (a.status != b.status) '状態：${a.status.label}→${b.status.label}',
    if (a.participantId != b.participantId)
      '参加者：${person(a.participantId)}→${person(b.participantId)}',
    if (a.itemTypeName != b.itemTypeName)
      '種別：${a.itemTypeName}→${b.itemTypeName}',
    if (a.programId != b.programId)
      '公演：${s.programName(a.programId)}→${s.programName(b.programId)}',
  ].join('、');
}

Uint8List buildCloakXlsx({
  required CloakSettings settings,
  required CloakBoard board,
  required List<CloakHistoryEntry> history,
  required DateTime exportedAt,
}) {
  final names = {
    for (final i in board.items)
      if (i.participantName.isNotEmpty) i.participantId: i.participantName,
  };
  final titles = [
    settings.eventName,
    '出力日時 ${cloakTime(exportedAt, withYear: true)}',
  ];
  int count(CloakStatus status, String? programId) => board.items
      .where((i) => i.status == status && i.programId == programId)
      .length;
  final programs = <(String?, String)>[
    for (final p in settings.programs) (p.programId, p.name),
    if (board.items.any((i) => settings.programName(i.programId).isEmpty))
      (null, '公演の指定なし'),
  ];
  return buildXlsxWorkbook([
    XlsxSheet(
      name: '集計',
      titleLines: ['クローク 実績', ...titles],
      columns: const [
        (header: '公演', width: 24),
        (header: '預かり総数', width: 14),
        (header: '返却済み', width: 14),
        (header: '未返却', width: 14),
        (header: '取消', width: 14),
      ],
      rows: [
        for (final (id, name) in programs)
          [
            name,
            count(CloakStatus.stored, id) + count(CloakStatus.returned, id),
            count(CloakStatus.returned, id),
            count(CloakStatus.stored, id),
            count(CloakStatus.cancelled, id),
          ],
        ['合計', board.total, board.returned, board.stored, board.cancelled],
      ],
    ),
    XlsxSheet(
      name: '預かり一覧',
      titleLines: ['クローク 預かり一覧', ...titles],
      landscape: true,
      columns: _itemColumns,
      rows: [for (final i in board.items) _itemRow(i, settings, _excelTime)],
    ),
    XlsxSheet(
      name: '操作履歴',
      titleLines: ['クローク 操作履歴', ...titles],
      landscape: true,
      columns: const [
        (header: '記録日時', width: 18),
        (header: '実際の日時', width: 18),
        (header: '管理番号', width: 12),
        (header: '操作', width: 22),
        (header: '担当者', width: 30),
        (header: '理由', width: 34),
        (header: '変更内容', width: 40),
        (header: '備考', width: 24),
      ],
      rows: [
        for (final e in history)
          [
            _excelTime(e.changedAt),
            _excelTime(e.occurredAt),
            e.tagNumber,
            e.action,
            e.actor,
            e.reason,
            _change(e, settings, names),
            [
              if (e.fromLedger) '紙台帳',
              if (e.manualTag) '番号を手入力',
              if (e.overCapacity) '上限超過を確認して登録',
            ].join('、'),
          ],
      ],
    ),
  ]);
}

/// 預かり一覧のCSV(UTF-8 BOM付き・CRLF)。数式として評価される先頭文字は無害化する。
Uint8List buildCloakCsv({
  required CloakSettings settings,
  required CloakBoard board,
}) {
  final rows = <List<Object?>>[
    [for (final c in _itemColumns) c.header],
    for (final i in board.items)
      [
        for (final v in _itemRow(
          i,
          settings,
          (at) => cloakTime(at, withYear: true),
        ))
          neutralizeSpreadsheetFormula('${v ?? ''}'),
      ],
  ];
  final text = const ListToCsvConverter(eol: '\r\n').convert(rows);
  return Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode('$text\r\n')]);
}
