import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jm_quick/confirmed/walk_in_page.dart';
import 'package:jm_quick/confirmed/walk_in_storage.dart';
import 'package:jm_quick/confirmed/participant_search_service.dart';
import 'package:jm_quick/confirmed/attendance_report_service.dart';
import 'package:jm_quick/confirmed/roster_xlsx.dart';
import 'package:jm_quick/confirmed/monitor_service.dart';
import 'package:jm_quick/confirmed/monitor_report_xlsx.dart';
import 'confirmed_auth_test.dart' show FakeAuthClient;

void main() {
  for (final width in [390.0, 768.0, 1280.0]) {
    testWidgets('メール空欄、選択分のみ受付、通信失敗後も同一操作を復元する $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final auth = FakeAuthClient(signedIn: true);
      clearWalkIn('jm-walkin-${auth.currentEmail}-walkin-test');
      final calls = <Map<String, dynamic>>[];
      var failOnce = true;
      final service = CallableParticipantSearchService(
        authClient: auth,
        httpClient: MockClient((req) async {
          final data = Map<String, dynamic>.from(jsonDecode(req.body)['data']);
          if (req.url.path.endsWith('getConfirmedWalkInOptions')) {
            return http.Response(
              jsonEncode({
                'result': {
                  'programs': [
                    {
                      'programId': 'a',
                      'name': '午前',
                      'slots': ['10:00-11:00'],
                    },
                    {
                      'programId': 'b',
                      'name': '午後',
                      'slots': ['13:00-14:00'],
                    },
                  ],
                  'hebelResidence': false,
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          calls.add(data);
          if (data['confirmation'] == null) {
            return http.Response(
              jsonEncode({
                'result': {
                  'needsConfirmation': true,
                  'confirmation': 'review',
                  'candidates': [],
                  'warnings': [],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (failOnce) {
            failOnce = false;
            throw Exception('response lost');
          }
          return http.Response(
            jsonEncode({
              'result': {
                'participantId': 'walkin-test',
                'sourceReference': 'DAY-test',
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      Widget page() => MaterialApp(
        home: WalkInPage(eventId: 'walkin-test', service: service),
      );
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextFormField, '氏名'), '架空 花子');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'ふりがな'),
        'かくう はなこ',
      );
      await tester.tap(find.text('午前'));
      await tester.pump();
      await tester.tap(find.text('今受付する'));
      await tester.pump();
      await tester.ensureVisible(find.text('午後'));
      await tester.tap(find.text('午後'));
      await tester.pump();
      await tester.scrollUntilVisible(
        find.text('登録内容を確認'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('登録内容を確認'));
      await tester.pumpAndSettle();
      expect(calls.single['email'], '');
      expect(calls.single['qualifications'][0]['checkIn'], true);
      expect(calls.single['qualifications'][1]['checkIn'], false);
      await tester.scrollUntilVisible(
        find.text('確認して登録・選択分を受付'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('確認して登録・選択分を受付'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('確認して登録・選択分を受付'));
      await tester.pumpAndSettle();
      expect(calls.length, 2);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('同じ登録の結果を確認・再試行'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('同じ登録の結果を確認・再試行'));
      await tester.pumpAndSettle();
      expect(calls.length, 3);
      expect(calls[1], calls[2]);
      expect(readWalkIn('jm-walkin-${auth.currentEmail}-walkin-test'), isNull);
    });
  }
  test('メールなし当日参加者は名簿に載り、最終・主催者Excelで事前分母を分離', () {
    final report = AttendanceReport.fromJson({
      'eventId': 'ev',
      'eventName': '架空イベント',
      'programs': [
        {'programId': 'a', 'name': '午前'},
      ],
      'participants': [
        {
          'participantId': 'advance',
          'name': '事前 架空',
          'kana': 'じぜん',
          'email': 'advance@example.invalid',
          'status': 'active',
          'programs': [
            {
              'programId': 'a',
              'plannedCount': 4,
              'checkedIn': true,
              'attendedCount': 3,
            },
          ],
        },
        {
          'participantId': 'day',
          'name': '当日 架空',
          'kana': 'とうじつ',
          'email': '',
          'status': 'active',
          'registrationType': 'walkIn',
          'sourceReference': 'DAY-test',
          'programs': [
            {
              'programId': 'a',
              'plannedCount': 2,
              'checkedIn': true,
              'attendedCount': 2,
            },
          ],
        },
      ],
    });
    final data = RosterData.from(report);
    expect(data.attendees.length, 2);
    expect(data.people.where((p) => p.participant.email.isEmpty).length, 1);
    String xml(List<int> bytes) => ZipDecoder()
        .decodeBytes(bytes)
        .files
        .where((f) => f.name.startsWith('xl/worksheets/'))
        .map((f) => utf8.decode(f.content as List<int>))
        .join();
    for (final bytes in [
      buildAllAttendeeRoster(data, DateTime.utc(2026, 12, 1)),
      buildProgramAttendeeRoster(data, DateTime.utc(2026, 12, 1)),
    ]) {
      expect(xml(bytes), contains('当日 架空'));
      expect(xml(bytes), contains('DAY-test'));
      expect(xml(bytes), contains('当日参加'));
    }
    final finalXml = xml(
      buildFinalAttendanceReport(data, DateTime.utc(2026, 12, 1)),
    );
    expect(finalXml, contains('事前参加確定申込件数'));
    expect(finalXml, contains('当日参加者の実来場人数'));
    expect(finalXml, contains('全実来場人数'));
    final summary = MonitorSummary.fromJson({
      'total': {'applications': 2, 'checked': 2, 'actual': 5},
      'advance': {
        'applications': 1,
        'checked': 1,
        'planned': 4,
        'actual': 3,
        'rate': 100,
      },
      'walkIn': {'applications': 1, 'checked': 1, 'actual': 2},
    });
    expect(registrationMetrics(summary).first.$2, 1);
    expect(
      xml(
        buildMonitorReportXlsx(
          eventName: '架空',
          dateText: '',
          updatedAt: null,
          summary: summary,
        ),
      ),
      contains('事前登録者の来場率'),
    );
  });
}
