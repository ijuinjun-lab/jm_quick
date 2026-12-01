// 実来場者名簿・未来場者名簿・最終来場実績報告書(改修F ①〜④)。最終実績(getConfirmedAttendanceReport)からブラウザ上で作る。
//
// ■ 参加資格・受付実績の正本は programAttendances(最終実績の応答はそれをそのまま返す)。
// ■ 対象: 有効(status=active)・取込確定済み・社内テスト参加者以外の申込者。取り消された参加資格は使わない。
//   受付の取消は programAttendances 上で未受付に戻っているため、受付済み(checkedIn)だけを来場として扱えば除外される。
// ■ 申込件数(申込者の数)・実来場人数(受付した実人数)・延べ人数(プログラムごとの人数の合計)を区別して表示する。
// ■ 個人情報を含む名簿(①②③)と、含まない報告書(④)は別のファイルにする。
// ■ 並び順は五十音(ふりがな→氏名→申込番号)。シート名は時刻のコロンを「時・分」に置き換え、Excelで使えない記号を除く。

import 'dart:typed_data';

import 'attendance_report_service.dart';
import 'xlsx_workbook.dart';

/// 名簿の対象となる申込者と、その有効な参加資格。
class RosterPerson {
  const RosterPerson(this.participant, this.qualifications);
  final AttendanceReportParticipant participant;
  final List<AttendanceReportEntry> qualifications;

  bool get attended => qualifications.any((q) => q.checkedIn);
  int get attendedTotal => qualifications
      .where((q) => q.checkedIn)
      .fold(0, (n, q) => n + (q.attendedCount ?? 0));
  int get plannedTotal =>
      qualifications.fold(0, (n, q) => n + (q.plannedCount ?? 0));
}

class RosterData {
  RosterData._(
    this.report,
    this.people,
    this.excludedTests,
    this.excludedOther,
  );

  /// 対象者を決める(テスト参加者・無効・取込未確定・有効な資格なしを除く)。
  factory RosterData.from(AttendanceReport report) {
    final tests = report.testParticipantIds.toSet();
    final people = <RosterPerson>[];
    var excludedTests = 0;
    var excludedOther = 0;
    for (final p in report.participants) {
      if (tests.contains(p.participantId)) {
        excludedTests += 1;
        continue;
      }
      final active = p.programs
          .where((q) => q.entitlementStatus != 'revoked')
          .toList();
      if (p.status != 'active' || p.batchCommitted == false || active.isEmpty) {
        excludedOther += 1;
        continue;
      }
      people.add(RosterPerson(p, active));
    }
    people.sort(_byKana);
    return RosterData._(report, people, excludedTests, excludedOther);
  }

  final AttendanceReport report;
  final List<RosterPerson> people;
  final int excludedTests;
  final int excludedOther;

  List<RosterPerson> get attendees => people.where((p) => p.attended).toList();
  List<RosterPerson> get absentees => people.where((p) => !p.attended).toList();
  String programName(String id) => report.programs
      .firstWhere(
        (p) => p.programId == id,
        orElse: () => AttendanceReportProgram(programId: id, name: id),
      )
      .name;
}

/// 五十音順の比較用の読み: 空白を除き、カタカナをひらがなにそろえる(ふりがなが無ければ氏名)。
String rosterSortKey(String kana, String name) {
  final source = (kana.isNotEmpty ? kana : name).replaceAll(
    RegExp(r'[\s　]'),
    '',
  );
  return String.fromCharCodes(
    source.runes.map((r) => r >= 0x30A1 && r <= 0x30F6 ? r - 0x60 : r),
  );
}

int _byKana(RosterPerson a, RosterPerson b) {
  final ka = rosterSortKey(a.participant.kana, a.participant.name);
  final kb = rosterSortKey(b.participant.kana, b.participant.name);
  final byKana = ka.compareTo(kb);
  if (byKana != 0) return byKana;
  final byName = a.participant.name.compareTo(b.participant.name);
  if (byName != 0) return byName;
  return a.participant.sourceReference.compareTo(b.participant.sourceReference);
}

/// 「10:30-11:10」→「10時30分～11時10分」(シート名にコロンを使わない)
String sheetTimeLabel(String text) => text
    .replaceAllMapped(
      RegExp(r'(\d{1,2})[:：](\d{2})'),
      (m) => '${m.group(1)}時${m.group(2)}分',
    )
    .replaceAll(RegExp(r'\s*[-~〜]\s*'), '～');

String _jst(DateTime at) {
  final t = at.toUtc().add(const Duration(hours: 9));
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}年${t.month}月${t.day}日 ${two(t.hour)}:${two(t.minute)}';
}

XlsxDateTime? _jstCell(DateTime? at) =>
    at == null ? null : XlsxDateTime(at.toUtc().add(const Duration(hours: 9)));

String rosterFileName(String kind, String eventName, DateTime now) {
  final t = now.toUtc().add(const Duration(hours: 9));
  String two(int n) => n.toString().padLeft(2, '0');
  final safe = eventName.replaceAll(RegExp(r'[\\/:*?"<>|：＼／？＊［］]'), '').trim();
  return '${t.year}${two(t.month)}${two(t.day)}_${safe.isEmpty ? 'イベント' : safe}_$kind.xlsx';
}

const _personColumns = <XlsxColumn>[
  (header: '氏名', width: 20),
  (header: 'ふりがな', width: 22),
  (header: '申込番号', width: 12),
  (header: 'メールアドレス', width: 34),
  (header: '参加者属性', width: 30),
  (header: '登録区分', width: 14),
];

List<Object?> _personCells(AttendanceReportParticipant p) => [
  p.name,
  p.kana,
  p.sourceReference,
  p.email,
  p.hebelLabel ?? '',
  p.registrationType == 'walkIn' ? '当日参加' : '事前登録',
];

List<String> _title(String name, RosterData data, DateTime now, String note) =>
    [
      '${data.report.eventName}　$name',
      '出力日時：${_jst(now)}（日本時間）　$note',
      '社内テスト参加者・取り消された参加資格は含みません。個人情報を含みます。取り扱いに注意してください。',
    ];

/// ① プログラム別実来場者名簿(プログラム・時間枠ごとにシートを分ける)
Uint8List buildProgramAttendeeRoster(RosterData data, DateTime now) {
  final groups =
      <
        String,
        ({
          String programId,
          String time,
          List<(RosterPerson, AttendanceReportEntry)> rows,
        })
      >{};
  final order = {
    for (var i = 0; i < data.report.programs.length; i++)
      data.report.programs[i].programId: i,
  };
  for (final person in data.people) {
    for (final q in person.qualifications.where((q) => q.checkedIn)) {
      final time = (q.timeText ?? '').trim();
      final key = '${order[q.programId] ?? 999}|${q.programId}|$time';
      groups
          .putIfAbsent(
            key,
            () => (programId: q.programId, time: time, rows: []),
          )
          .rows
          .add((person, q));
    }
  }
  final keys = groups.keys.toList()..sort((a, b) => a.compareTo(b));
  final sheets = <XlsxSheet>[
    XlsxSheet(
      name: '一覧',
      titleLines: _title('プログラム別実来場者名簿', data, now, ''),
      columns: const [
        (header: 'プログラム', width: 24),
        (header: '時間', width: 30),
        (header: '実来場申込件数', width: 15),
        (header: '実来場人数(延べ)', width: 16),
      ],
      rows: [
        for (final k in keys)
          [
            data.programName(groups[k]!.programId),
            groups[k]!.time,
            groups[k]!.rows.length,
            groups[k]!.rows.fold<int>(
              0,
              (n, r) => n + (r.$2.attendedCount ?? 0),
            ),
          ],
      ],
      table: false,
    ),
  ];
  for (final k in keys) {
    final g = groups[k]!;
    final label =
        '${data.programName(g.programId)}${g.time.isEmpty ? '' : ' ${sheetTimeLabel(g.time)}'}';
    sheets.add(
      XlsxSheet(
        name: label,
        titleLines: _title('プログラム別実来場者名簿', data, now, label),
        columns: [
          ..._personColumns,
          (header: '予定人数', width: 10),
          (header: '実来場人数', width: 11),
          (header: '受付時刻', width: 17),
        ],
        rows: [
          for (final (person, q) in g.rows)
            [
              ..._personCells(person.participant),
              q.plannedCount,
              q.attendedCount,
              _jstCell(q.checkedInAt),
            ],
        ],
        landscape: true,
      ),
    );
  }
  return buildXlsxWorkbook(sheets);
}

/// ② 全実来場者名簿(複数プログラムに参加した申込者も1行)
Uint8List buildAllAttendeeRoster(RosterData data, DateTime now) {
  final programs = data.report.programs;
  return buildXlsxWorkbook([
    XlsxSheet(
      name: '全実来場者',
      titleLines: _title(
        '全実来場者名簿',
        data,
        now,
        '実来場申込件数 ${data.attendees.length}件',
      ),
      columns: [
        ..._personColumns,
        for (final p in programs) (header: '${p.name} 実来場人数', width: 14),
        (header: '実来場人数 合計(延べ)', width: 14),
      ],
      rows: [
        for (final person in data.attendees)
          [
            ..._personCells(person.participant),
            for (final p in programs)
              () {
                final q = person.qualifications.where(
                  (q) => q.programId == p.programId && q.checkedIn,
                );
                return q.isEmpty ? null : q.first.attendedCount;
              }(),
            person.attendedTotal,
          ],
      ],
      landscape: true,
    ),
  ]);
}

/// ③ 未来場者名簿(有効な参加資格があり、どのプログラムも未受付の申込者)
Uint8List buildAbsenteeRoster(
  RosterData data,
  DateTime now,
) => buildXlsxWorkbook([
  XlsxSheet(
    name: '未来場者',
    titleLines: _title(
      '未来場者名簿',
      data,
      now,
      '未来場申込件数 ${data.absentees.length}件',
    ),
    columns: [
      ..._personColumns,
      (header: '参加予定(プログラム・時間・人数)', width: 60),
      (header: '予定人数 合計(延べ)', width: 14),
    ],
    rows: [
      for (final person in data.absentees)
        [
          ..._personCells(person.participant),
          person.qualifications
              .map(
                (q) =>
                    '${data.programName(q.programId)}${q.timeText == null ? '' : ' ${q.timeText}'} ${q.plannedCount ?? '-'}名',
              )
              .join(' ／ '),
          person.plannedTotal,
        ],
    ],
    landscape: true,
  ),
]);

/// ④ 最終来場実績報告書(個人情報なし。申込件数・実来場人数・延べ人数を区別した内部向けの記録)
Uint8List buildFinalAttendanceReport(RosterData data, DateTime now) {
  final title = [
    '${data.report.eventName}　最終来場実績報告書',
    '出力日時：${_jst(now)}（日本時間）',
    '個人情報は含みません。',
  ];
  final people = data.people;
  final attendees = data.attendees;
  int sum(Iterable<int> values) => values.fold(0, (a, b) => a + b);
  final rows = <List<Object?>>[
    ['有効申込件数', people.length, '件', '有効な参加資格を1つ以上持つ申込者(社内テスト参加者を除く)'],
    ['実来場申込件数', attendees.length, '件', 'いずれかのプログラムを受付済みの申込者'],
    ['未来場申込件数', people.length - attendees.length, '件', 'どのプログラムも未受付の申込者'],
    [
      '来場率',
      people.isEmpty
          ? null
          : (attendees.length * 1000 / people.length).round() / 10,
      '%',
      '実来場申込件数 ÷ 有効申込件数',
    ],
    [
      '参加予定人数(延べ)',
      sum(people.map((p) => p.plannedTotal)),
      '名',
      '同伴者を含む、プログラムごとの予定人数の合計',
    ],
    [
      '実来場人数(延べ)',
      sum(people.map((p) => p.attendedTotal)),
      '名',
      '受付した実人数の、プログラムごとの合計',
    ],
    ['除外した社内テスト参加者', data.excludedTests, '件', '集計に含めていない'],
    ['除外したその他の申込者', data.excludedOther, '件', '無効・取込未確定・有効な参加資格なし'],
  ];
  final advance = people.where((p) => p.participant.registrationType != 'walkIn').toList();
  final walkIn = people.where((p) => p.participant.registrationType == 'walkIn').toList();
  if (walkIn.isNotEmpty) {
    final checked = advance.where((p) => p.qualifications.any((q) => q.checkedIn)).length;
    rows.removeWhere((r) => r.first == '来場率');
    rows.insertAll(0,[
      ['事前参加確定申込件数',advance.length,'件','当日参加を除く'],
      ['事前参加予定人数',sum(advance.map((p) => p.plannedTotal)),'名','プログラム別延べ人数'],
      ['事前登録者の実来場申込件数',checked,'件','いずれか受付済み'],
      ['事前登録者の実来場人数',sum(advance.map((p) => p.attendedTotal)),'名','プログラム別延べ人数'],
      ['事前登録者の来場率',advance.isEmpty ? null : (checked*1000/advance.length).round()/10,'%','事前実来場申込件数 ÷ 事前参加確定申込件数'],
      ['当日参加申込件数',walkIn.length,'件','当日参加のみ'],
      ['当日参加者の実来場人数',sum(walkIn.map((p) => p.attendedTotal)),'名','プログラム別延べ人数'],
      ['全実来場申込件数',attendees.length,'件','事前登録＋当日参加'],
      ['全実来場人数',sum(people.map((p) => p.attendedTotal)),'名','プログラム別延べ人数'],
    ]);
  }
  final programRows = <List<Object?>>[];
  final slotRows = <List<Object?>>[];
  for (final program in data.report.programs) {
    final entries = [
      for (final p in people)
        for (final q in p.qualifications)
          if (q.programId == program.programId) q,
    ];
    if (entries.isEmpty) continue;
    programRows.add([
      program.name,
      entries.length,
      entries.where((q) => q.checkedIn).length,
      sum(entries.map((q) => q.plannedCount ?? 0)),
      sum(entries.where((q) => q.checkedIn).map((q) => q.attendedCount ?? 0)),
    ]);
    final times = {for (final q in entries) (q.timeText ?? '').trim()}.toList()
      ..sort();
    for (final time in times) {
      final slot = entries
          .where((q) => (q.timeText ?? '').trim() == time)
          .toList();
      slotRows.add([
        program.name,
        time,
        slot.length,
        slot.where((q) => q.checkedIn).length,
        sum(slot.map((q) => q.plannedCount ?? 0)),
        sum(slot.where((q) => q.checkedIn).map((q) => q.attendedCount ?? 0)),
      ]);
    }
  }
  final attributeRows = <List<Object?>>[];
  final labels = {
    for (final p in people) p.participant.hebelLabel ?? '属性未登録',
  }.toList()..sort();
  if (people.any((p) => p.participant.hebelLabel != null)) {
    for (final label in labels) {
      final group = people
          .where((p) => (p.participant.hebelLabel ?? '属性未登録') == label)
          .toList();
      attributeRows.add([
        label,
        group.length,
        group.where((p) => p.attended).length,
        sum(group.map((p) => p.plannedTotal)),
        sum(group.map((p) => p.attendedTotal)),
      ]);
    }
  }
  const countColumns = <XlsxColumn>[
    (header: '申込件数(資格)', width: 15),
    (header: '受付済み件数', width: 13),
    (header: '予定人数(延べ)', width: 14),
    (header: '実来場人数(延べ)', width: 15),
  ];
  return buildXlsxWorkbook([
    XlsxSheet(
      name: '来場実績',
      titleLines: title,
      columns: const [
        (header: '項目', width: 26),
        (header: '値', width: 10),
        (header: '単位', width: 6),
        (header: '定義', width: 60),
      ],
      rows: rows,
      table: false,
    ),
    XlsxSheet(
      name: 'プログラム別',
      titleLines: title,
      columns: [(header: 'プログラム', width: 26), ...countColumns],
      rows: programRows,
    ),
    XlsxSheet(
      name: '時間枠別',
      titleLines: title,
      columns: [
        (header: 'プログラム', width: 24),
        (header: '時間', width: 30),
        ...countColumns,
      ],
      rows: slotRows,
      landscape: true,
    ),
    if (attributeRows.isNotEmpty)
      XlsxSheet(
        name: '参加者属性別',
        titleLines: title,
        columns: const [
          (header: '参加者属性', width: 40),
          (header: '申込件数', width: 10),
          (header: '実来場申込件数', width: 15),
          (header: '予定人数(延べ)', width: 14),
          (header: '実来場人数(延べ)', width: 15),
        ],
        rows: attributeRows,
      ),
  ]);
}
