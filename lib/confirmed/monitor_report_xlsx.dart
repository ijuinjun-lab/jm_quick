// 主催者向け実績報告書(個人情報を含まない集計だけのExcel。改修E・F⑤)。
// モニター画面(閲覧URL)と管理画面の両方から同じ関数で作る(集計はサーバーの monitor_aggregate.js の結果)。

import 'dart:typed_data';

import 'monitor_service.dart';
import 'xlsx_workbook.dart';

String _jst(DateTime at) {
  final t = at.toUtc().add(const Duration(hours: 9));
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}年${t.month}月${t.day}日 ${two(t.hour)}:${two(t.minute)}';
}

const _bucketColumns = <XlsxColumn>[
  (header: '区分', width: 44),
  (header: '申込件数', width: 11),
  (header: '予定人数(延べ)', width: 14),
  (header: '実来場人数(延べ)', width: 15),
  (header: '人数未記録の受付(件)', width: 18),
  (header: '受付済み件数', width: 13),
  (header: '未受付件数', width: 12),
  (header: '受付率(%)', width: 11),
];

List<Object?> _bucketRow(MonitorBucket b) => [
  b.label,
  b.applications,
  b.planned,
  b.actual,
  b.unknownActual,
  b.checked,
  b.unchecked,
  b.rate,
];

String monitorReportFileName(String eventName, DateTime? at) {
  final t = (at ?? DateTime.now()).toUtc().add(const Duration(hours: 9));
  String two(int n) => n.toString().padLeft(2, '0');
  final safe = eventName.replaceAll(RegExp(r'[\\/:*?"<>|：＼／？＊［］]'), '').trim();
  return '${t.year}${two(t.month)}${two(t.day)}_${safe.isEmpty ? 'イベント' : safe}_主催者向け実績報告書.xlsx';
}

Uint8List buildMonitorReportXlsx({
  required String eventName,
  required String dateText,
  required DateTime? updatedAt,
  required MonitorSummary summary,
}) {
  final title = <String>[
    '$eventName　主催者向け実績報告書',
    if (dateText.isNotEmpty) '開催日時：$dateText',
    '集計日時：${updatedAt == null ? '-' : _jst(updatedAt)}（日本時間）',
  ];
  final t = summary.total;
  final notes = <List<Object?>>[
    for (final m in registrationMetrics(summary)) [m.$1,m.$2,'人数はプログラム別延べ人数。来場率の分母は事前参加確定申込件数'],
    ['有効申込件数', t.applications, '申込者単位（取消された参加資格・社内テスト参加者を除く）'],
    ['参加予定人数（延べ）', t.planned, '同伴者を含む、プログラム別の予定人数の合計'],
    [
      '実来場人数（延べ）',
      t.actual,
      '受付した実人数の合計${t.unknownActual > 0 ? '（人数未記録の受付 ${t.unknownActual}件を含まない）' : ''}',
    ],
    ['受付済み件数', t.checked, 'いずれかのプログラムを受付済みの申込者'],
    ['未受付件数', t.unchecked, 'どのプログラムも未受付の申込者'],
    if (summary.walkIn == null) ['受付率（%）', t.rate, '受付済み件数 ÷ 有効申込件数'],
  ];
  return buildXlsxWorkbook([
    XlsxSheet(
      name: '概要',
      titleLines: title,
      columns: const [
        (header: '項目', width: 22),
        (header: '値', width: 12),
        (header: '説明', width: 70),
      ],
      rows: notes,
      table: false,
    ),
    XlsxSheet(
      name: 'プログラム別',
      titleLines: title,
      columns: _bucketColumns,
      rows: summary.programs.map(_bucketRow).toList(),
      landscape: true,
    ),
    XlsxSheet(
      name: '時間枠別',
      titleLines: title,
      columns: _bucketColumns,
      rows: summary.slots.map(_bucketRow).toList(),
      landscape: true,
    ),
    for (final a in summary.attributes) ...[
      XlsxSheet(
        name: '${a.label}別',
        titleLines: title,
        columns: _bucketColumns,
        rows: a.categories.map(_bucketRow).toList(),
        landscape: true,
      ),
      XlsxSheet(
        name: '時間枠別 ${a.label}',
        titleLines: title,
        columns: const [
          (header: '時間枠', width: 40),
          (header: '区分', width: 40),
          (header: '申込件数', width: 11),
          (header: '予定人数(延べ)', width: 14),
          (header: '実来場人数(延べ)', width: 15),
          (header: '受付済み件数', width: 13),
        ],
        rows: [
          for (final s in summary.slotAttributes.where(
            (s) => s.attribute == a.key,
          ))
            for (final c in s.categories)
              [
                s.slotLabel,
                c.label,
                c.applications,
                c.planned,
                c.actual,
                c.checked,
              ],
        ],
        landscape: true,
      ),
    ],
  ]);
}
