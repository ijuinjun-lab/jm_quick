// 名簿・実績報告書のExcel(改修F)。架空データだけで検証する。
// 環境変数 XLSX_OUT にフォルダを指定すると、生成したファイルを書き出す(Microsoft Excel本体での開封確認用)。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jm_quick/confirmed/attendance_report_service.dart';
import 'package:jm_quick/confirmed/monitor_report_xlsx.dart';
import 'package:jm_quick/confirmed/monitor_service.dart';
import 'package:jm_quick/confirmed/roster_xlsx.dart';
import 'package:jm_quick/confirmed/xlsx_workbook.dart';

AttendanceReportEntry _q(
  String id,
  String? time,
  int planned, {
  bool checkedIn = false,
  int? attended,
  bool revoked = false,
}) => AttendanceReportEntry.fromJson({
  'programId': id,
  'timeText': time,
  'plannedCount': planned,
  'checkedIn': checkedIn,
  'attendedCount': checkedIn ? attended : null,
  'checkedInAt': checkedIn ? '2026-11-29T01:40:00.000Z' : null,
  if (revoked) 'entitlementStatus': 'revoked',
});

AttendanceReportParticipant _p(
  String id,
  String name,
  String kana,
  List<AttendanceReportEntry> programs, {
  String status = 'active',
  String? hebel,
}) => AttendanceReportParticipant(
  participantId: id,
  name: name,
  kana: kana,
  email: '$id@example.invalid',
  status: status,
  programs: programs,
  sourceReference: 'R-$id',
  hebelLabel: hebel,
  batchCommitted: true,
);

final _report = AttendanceReport(
  eventId: 'ev',
  eventName: '架空イベント: テスト／記号*?',
  programs: const [
    AttendanceReportProgram(programId: 'cat', name: 'ねこ'),
    AttendanceReportProgram(programId: 'dog', name: 'いぬ'),
    AttendanceReportProgram(programId: 'talk', name: 'トーク[特別]'),
  ],
  participants: [
    _p('p1', '山田 花子', 'やまだ はなこ', [
      _q('cat', '10:30-11:10', 2, checkedIn: true, attended: 3),
      _q('talk', '13:00～14:00（開場12:00）', 2, checkedIn: true, attended: 2),
    ], hebel: 'ヘーベルハウス'),
    _p('p2', '安藤 一郎', 'あんどう いちろう', [
      _q('dog', '14:10-14:50', 3),
      _q('talk', '13:00～14:00（開場12:00）', 1),
    ], hebel: 'いいえ'),
    _p('p3', '佐藤 次郎', 'さとう じろう', [
      _q('dog', '14:10-14:50', 2, checkedIn: true, attended: 2, revoked: true),
    ]),
    _p('p4', '鈴木 三郎', 'すずき さぶろう', [
      _q('cat', '10:30-11:10', 1),
    ], status: 'cancelled'),
    _p('t1', '社内 テスト', 'しゃない てすと', [
      _q('cat', '10:30-11:10', 5, checkedIn: true, attended: 5),
    ]),
  ],
  testParticipantIds: const ['t1'],
);

Map<String, String> _files(List<int> bytes) {
  final archive = ZipDecoder().decodeBytes(bytes);
  return {
    for (final f in archive.files) f.name: utf8.decode(f.content as List<int>),
  };
}

List<String> _sheetNames(List<int> bytes) => RegExp(r'<sheet name="([^"]+)"')
    .allMatches(_files(bytes)['xl/workbook.xml']!)
    .map((m) => m.group(1)!)
    .toList();

void _write(String name, List<int> bytes) {
  final dir = Platform.environment['XLSX_OUT'];
  if (dir == null || dir.isEmpty) return;
  File('$dir/$name').writeAsBytesSync(bytes);
}

void main() {
  _reconcileWithConfirmed();
  group('シート名(Excelで修復警告が出ない名前)', () {
    test('半角・全角の : \\ / ? * [ ] を除き、31文字以内・重複なし・History不可', () {
      final used = <String>{};
      final names = [
        safeSheetName('ねこ 10:30-11:10', used),
        safeSheetName('ねこ 10：30－11：10', used),
        safeSheetName('a/b\\c?d*e[f]g／＼？＊［］', used),
        safeSheetName("'quoted'", used),
        safeSheetName('History', used),
        safeSheetName('あ' * 40, used),
        safeSheetName('あ' * 40, used),
        safeSheetName('ABC', used),
        safeSheetName('abc', used),
      ];
      for (final n in names) {
        expect(RegExp(r'[\\/?*\[\]:：＼／？＊［］]').hasMatch(n), isFalse, reason: n);
        expect(n.length <= 31, isTrue, reason: n);
        expect(n.startsWith("'") || n.endsWith("'"), isFalse, reason: n);
        expect(n.toLowerCase() == 'history', isFalse);
      }
      expect(
        names.map((n) => n.toLowerCase()).toSet().length,
        names.length,
        reason: '重複なし(大文字小文字を区別しない)',
      );
      expect(sheetTimeLabel('10:30-11:10'), '10時30分～11時10分');
      expect(rosterSortKey('ヤマダ　ハナコ', ''), 'やまだはなこ');
      expect(rosterSortKey('', '山田'), '山田');
    });
  });

  group('名簿(①②③)と報告書(④⑤)', () {
    final data = RosterData.from(_report);
    final now = DateTime.utc(2026, 11, 30, 3);

    test('対象: テスト参加者・無効・取消資格のみの申込者を除く。申込件数・実来場・未来場を区別する', () {
      expect(
        data.people.map((p) => p.participant.participantId),
        ['p2', 'p1'],
        reason: '五十音順(あんどう→やまだ)',
      );
      expect(data.attendees.map((p) => p.participant.participantId), ['p1']);
      expect(data.absentees.map((p) => p.participant.participantId), ['p2']);
      expect(data.excludedTests, 1);
      expect(data.excludedOther, 2);
      expect(data.attendees.single.attendedTotal, 5);
    });

    test('① プログラム別: 時間枠ごとにシートを分け、シート名に使えない記号を含まない', () {
      final bytes = buildProgramAttendeeRoster(data, now);
      _write('1_program_roster.xlsx', bytes);
      final names = _sheetNames(bytes);
      expect(names.first, '一覧');
      expect(names, contains('ねこ 10時30分～11時10分'));
      expect(names.any((n) => n.startsWith('トーク 特別')), isTrue);
      for (final n in names) {
        expect(RegExp(r'[\\/?*\[\]:：＼／？＊［］]').hasMatch(n), isFalse, reason: n);
      }
      final files = _files(bytes);
      final xml = files.values.join();
      expect(xml.contains('山田 花子'), isTrue);
      expect(xml.contains('社内 テスト'), isFalse, reason: 'テスト参加者を除く');
      expect(xml.contains('佐藤 次郎'), isFalse, reason: '取り消された資格の受付は含めない');
      expect(files['xl/workbook.xml']!.contains('_xlnm.Print_Titles'), isTrue);
      expect(files['xl/workbook.xml']!.contains('_xlnm.Print_Area'), isTrue);
    });

    test('② 全実来場者: 複数プログラムでも1申込者1行。③ 未来場者: どれも未受付の申込者だけ', () {
      final all = buildAllAttendeeRoster(data, now);
      _write('2_all_attendees.xlsx', all);
      final sheet = _files(all)['xl/worksheets/sheet1.xml']!;
      expect('山田 花子'.allMatches(sheet).length, 1);
      final absent = buildAbsenteeRoster(data, now);
      _write('3_absentees.xlsx', absent);
      final absentXml = _files(absent)['xl/worksheets/sheet1.xml']!;
      expect(absentXml.contains('安藤 一郎'), isTrue);
      expect(absentXml.contains('山田 花子'), isFalse);
    });

    test('④ 最終来場実績報告書と⑤ 主催者向け報告書には、氏名・メール・申込番号が入らない', () {
      final report = buildFinalAttendanceReport(data, now);
      _write('4_final_report.xlsx', report);
      final organizer = buildMonitorReportXlsx(
        eventName: _report.eventName,
        dateText: '2026年11月29日(日) 10:00〜17:00',
        updatedAt: now,
        summary: MonitorSummary.fromJson({
          'total': {
            'label': '全体',
            'applications': 2,
            'checked': 1,
            'unchecked': 1,
            'planned': 8,
            'actual': 5,
            'unknownActual': 0,
            'rate': 50,
          },
          'programs': [
            {
              'label': 'ねこ',
              'applications': 1,
              'checked': 1,
              'unchecked': 0,
              'planned': 2,
              'actual': 3,
              'unknownActual': 0,
              'rate': 100,
            },
          ],
          'slots': const [],
          'attributes': [
            {
              'key': 'hebelResidence',
              'label': 'HEBEL属性',
              'categories': [
                {
                  'label': 'ヘーベルハウスにお住まい（メゾンオーナー含む）',
                  'applications': 1,
                  'checked': 1,
                  'unchecked': 0,
                  'planned': 4,
                  'actual': 5,
                  'unknownActual': 0,
                  'rate': 100,
                },
              ],
            },
          ],
          'slotAttributes': const [],
        }),
      );
      _write('5_organizer_report.xlsx', organizer);
      for (final bytes in [report, organizer]) {
        final xml = _files(bytes).values.join();
        for (final personal in ['山田', '安藤', '@example.invalid', 'R-p1', 'p1']) {
          expect(xml.contains(personal), isFalse, reason: personal);
        }
      }
      expect(
        _files(report)['xl/worksheets/sheet1.xml']!.contains('<v>5</v>'),
        isTrue,
        reason: '実来場人数(延べ)5',
      );
    });
  });
}

// 確定データとの照合用(読み取り専用の取得済みデータだけを使う)。環境変数 REPORT_JSON と XLSX_OUT を指定したときだけ動く。
// 出力は個人情報を含むため、Git管理外のフォルダを指定すること。
void _reconcileWithConfirmed() {
  final input = Platform.environment['REPORT_JSON'];
  final out = Platform.environment['XLSX_OUT'];
  test(
    '確定データから①〜④を作る(照合用)',
    () {
      final report = AttendanceReport.fromJson(
        jsonDecode(File(input!).readAsStringSync()) as Map<String, dynamic>,
      );
      final data = RosterData.from(report);
      final now = DateTime.utc(2026, 11, 29, 8);
      File(
        '$out/new_1_program.xlsx',
      ).writeAsBytesSync(buildProgramAttendeeRoster(data, now));
      File(
        '$out/new_2_all.xlsx',
      ).writeAsBytesSync(buildAllAttendeeRoster(data, now));
      File(
        '$out/new_3_absent.xlsx',
      ).writeAsBytesSync(buildAbsenteeRoster(data, now));
      File(
        '$out/new_4_final.xlsx',
      ).writeAsBytesSync(buildFinalAttendanceReport(data, now));
      File('$out/new_ids.json').writeAsStringSync(
        jsonEncode({
          'attendees': [
            for (final p in data.attendees) p.participant.participantId,
          ],
          'absentees': [
            for (final p in data.absentees) p.participant.participantId,
          ],
          'attendedTotal': data.people.fold<int>(
            0,
            (n, p) => n + p.attendedTotal,
          ),
          'excludedTests': data.excludedTests,
          'excludedOther': data.excludedOther,
        }),
      );
    },
    skip: input == null || out == null
        ? 'REPORT_JSON・XLSX_OUTの指定がないため省略'
        : false,
  );
}
