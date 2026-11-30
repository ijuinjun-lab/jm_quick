// 主催者向けモニター(改修E)・名簿/報告書の出力(改修F)の画面。通信は差し替える(サーバーはEmulatorテスト)。
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jm_quick/confirmed/attendance_report_service.dart';
import 'package:jm_quick/confirmed/monitor_admin_page.dart';
import 'package:jm_quick/confirmed/monitor_page.dart';
import 'package:jm_quick/confirmed/monitor_service.dart';
import 'package:jm_quick/confirmed/reception_service.dart';
import 'package:jm_quick/confirmed/report_export_page.dart';

const _token = 'abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG';

Map<String, dynamic> _bucket(
  String label, {
  int applications = 3,
  int checked = 1,
  int actual = 2,
}) => {
  'label': label,
  'applications': applications,
  'checked': checked,
  'unchecked': applications - checked,
  'planned': 6,
  'actual': actual,
  'unknownActual': 0,
  'rate': applications == 0 ? null : checked * 100 / applications,
};

MonitorResponse _active({int checked = 1, bool stale = false}) =>
    MonitorResponse.fromJson({
      'status': 'active',
      'eventName': '架空イベント',
      'dateText': '2026年12月5日(土) 10:00〜16:00',
      'updatedAt': '2026-12-05T01:00:00.000Z',
      'stale': stale,
      'refreshSeconds': 30,
      'summary': {
        'total': _bucket('全体', checked: checked),
        'programs': [_bucket('ねこ')],
        'slots': [_bucket('ねこ ／ 10:30-11:10')],
        'attributes': [
          {
            'key': 'hebelResidence',
            'label': 'HEBEL属性',
            'categories': [_bucket('ヘーベルハウスにお住まい（メゾンオーナー含む）')],
          },
        ],
        'slotAttributes': [
          {
            'slotLabel': 'ねこ ／ 10:30-11:10',
            'attribute': 'hebelResidence',
            'categories': [_bucket('ヘーベルハウスにお住まい（メゾンオーナー含む）')],
          },
        ],
      },
    });

class _FakeSummary implements MonitorSummaryService {
  final responses = <FutureOr<MonitorResponse> Function()>[];
  int calls = 0;

  @override
  Future<MonitorResponse> summary(String token) async {
    calls++;
    final next = responses.length > 1
        ? responses.removeAt(0)
        : responses.single;
    return next();
  }
}

Future<void> _pumpMonitor(
  WidgetTester tester,
  _FakeSummary service,
  StreamController<bool> visibility, {
  String token = _token,
}) async {
  tester.view.physicalSize = const Size(1200, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: MonitorPage(
        token: token,
        service: service,
        visibilityChanges: visibility.stream,
      ),
    ),
  );
  await tester.pump();
}

void main() {
  group('閲覧画面', () {
    testWidgets('集計を表示し、30秒ごとに更新。非表示の間は取得しない。手動更新は10秒に1回まで', (tester) async {
      final service = _FakeSummary()..responses.add(() => _active());
      final visibility = StreamController<bool>();
      await _pumpMonitor(tester, service, visibility);
      expect(find.text('有効申込件数'), findsOneWidget);
      expect(find.text('3件'), findsWidgets);
      expect(find.text('HEBEL属性別'), findsOneWidget);
      expect(service.calls, 1);
      await tester.pump(const Duration(seconds: 29));
      expect(service.calls, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(service.calls, 2);
      visibility.add(false);
      await tester.pump();
      await tester.pump(const Duration(seconds: 90));
      expect(service.calls, 2, reason: '非表示の間は取得しない');
      visibility.add(true);
      await tester.pump();
      expect(service.calls, 3, reason: '表示に戻ったらすぐ取得');
      await tester.tap(find.byKey(const Key('monitor-refresh')));
      await tester.pump();
      expect(service.calls, 4);
      await tester.tap(find.byKey(const Key('monitor-refresh')));
      await tester.pump();
      expect(service.calls, 4, reason: '連打は10秒に1回まで');
      await tester.pumpWidget(const SizedBox());
      unawaited(visibility.close());
    });

    testWidgets('取得に失敗しても直前の値を残して警告し、自動で再試行する', (tester) async {
      var fail = false;
      final service = _FakeSummary()
        ..responses.add(
          () => fail
              ? Future<MonitorResponse>.error(receptionTransportFailure)
              : _active(checked: 2),
        );
      final visibility = StreamController<bool>();
      await _pumpMonitor(tester, service, visibility);
      fail = true;
      await tester.pump(const Duration(seconds: 31));
      expect(find.textContaining('更新できていません'), findsOneWidget);
      expect(find.text('2件'), findsWidgets, reason: '直前の値を残す');
      fail = false;
      await tester.pump(const Duration(seconds: 31));
      expect(find.textContaining('更新できていません'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      unawaited(visibility.close());
    });

    testWidgets('公開終了: イベント名・開催日・終了の案内だけを表示し、以後は取得しない', (tester) async {
      final service = _FakeSummary()
        ..responses.add(
          () => MonitorResponse.fromJson({
            'status': 'ended',
            'eventName': '架空イベント',
            'dateText': '2026年12月5日(土)',
          }),
        );
      final visibility = StreamController<bool>();
      await _pumpMonitor(tester, service, visibility);
      expect(find.text('このイベントは終了しました。'), findsOneWidget);
      expect(find.text('架空イベント'), findsOneWidget);
      expect(find.text('有効申込件数'), findsNothing);
      await tester.pump(const Duration(minutes: 5));
      visibility.add(true);
      await tester.pump();
      expect(service.calls, 1);
      await tester.pumpWidget(const SizedBox());
      unawaited(visibility.close());
    });

    testWidgets('期限切れ・無効なURLでは数値を消して止まる。形式が不正なtokenでは通信もしない', (tester) async {
      final service = _FakeSummary()..responses.add(() => _active());
      final visibility = StreamController<bool>();
      await _pumpMonitor(tester, service, visibility);
      service.responses
        ..clear()
        ..add(() => MonitorResponse.fromJson({'status': 'expired'}));
      await tester.pump(const Duration(seconds: 31));
      expect(find.text('閲覧期限が終了しました。'), findsOneWidget);
      expect(find.text('有効申込件数'), findsNothing);
      final calls = service.calls;
      await tester.pump(const Duration(minutes: 2));
      expect(service.calls, calls);
      await tester.pumpWidget(const SizedBox());

      final invalid = _FakeSummary()
        ..responses.add(() => throw const MonitorLinkInvalid());
      await _pumpMonitor(tester, invalid, StreamController<bool>());
      expect(find.textContaining('このURLは使用できません'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      final none = _FakeSummary()..responses.add(() => _active());
      await _pumpMonitor(
        tester,
        none,
        StreamController<bool>(),
        token: 'short',
      );
      expect(none.calls, 0);
      expect(find.textContaining('このURLは使用できません'), findsOneWidget);
      unawaited(visibility.close());
    });
  });

  group('管理画面', () {
    testWidgets('発行するとURLとQRを表示し、公開終了は確認の後に実行する', (tester) async {
      final service = _FakeAdmin();
      await tester.pumpWidget(
        MaterialApp(
          home: MonitorAdminPage(
            eventId: 'ev1',
            eventName: '架空イベント',
            service: service,
            baseUri: Uri.parse('https://app.example.invalid/console'),
            clock: () => DateTime.utc(2026, 12, 1, 1),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('monitor-issue')));
      await tester.pumpAndSettle();
      expect(
        find.text('https://app.example.invalid/m#$_token'),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('monitor-qr:https://app.example.invalid/m#$_token'),
        ),
        findsOneWidget,
      );
      expect(
        service.issuedUntil,
        DateTime.utc(2026, 12, 2, 14, 59),
        reason: '既定は明日の23:59(日本時間)',
      );
      await tester.ensureVisible(find.byKey(const Key('monitor-end')));
      await tester.tap(find.byKey(const Key('monitor-end')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('やめる'));
      await tester.pumpAndSettle();
      expect(service.ended, isFalse);
      await tester.ensureVisible(find.byKey(const Key('monitor-end')));
      await tester.tap(find.byKey(const Key('monitor-end')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('公開を終了する'),
        ),
      );
      await tester.pumpAndSettle();
      expect(service.ended, isTrue);
      expect(find.text('公開終了'), findsOneWidget);
      expect(find.byKey(const Key('monitor-end')), findsNothing);
    });
  });

  group('名簿・報告書の出力', () {
    testWidgets('①〜⑤を保存でき、件数を区別して表示する', (tester) async {
      final saved = <String>[];
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: ReportExportPage(
            eventId: 'ev1',
            eventName: '架空イベント',
            reportService: _FakeReport(),
            monitorService: _FakeAdmin(),
            save: (Uint8List bytes, String name) => saved.add(name),
            clock: () => DateTime.utc(2026, 12, 5, 9),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('有効申込件数 1件　実来場申込件数 1件　未来場申込件数 0件'), findsOneWidget);
      for (final key in [
        'roster-program',
        'roster-all',
        'roster-absent',
        'report-final',
        'report-organizer',
      ]) {
        await tester.tap(find.byKey(Key(key)));
        await tester.pumpAndSettle();
      }
      expect(saved, [
        '20261205_架空イベント_プログラム別実来場者名簿.xlsx',
        '20261205_架空イベント_全実来場者名簿.xlsx',
        '20261205_架空イベント_未来場者名簿.xlsx',
        '20261205_架空イベント_最終来場実績報告書.xlsx',
        '20261205_架空イベント_主催者向け実績報告書.xlsx',
      ]);
    });
  });
}

class _FakeAdmin implements MonitorAdminService {
  MonitorLink? link;
  DateTime? issuedUntil;
  bool ended = false;

  @override
  Future<MonitorLink?> status(String eventId) async => link;

  @override
  Future<MonitorLink?> issue(String eventId, DateTime expiresAt) async {
    issuedUntil = expiresAt;
    return link = MonitorLink(
      status: 'active',
      token: _token,
      expiresAt: expiresAt,
    );
  }

  @override
  Future<MonitorLink?> updateExpiry(String eventId, DateTime expiresAt) async =>
      link = MonitorLink(status: 'active', token: _token, expiresAt: expiresAt);

  @override
  Future<MonitorLink?> revoke(String eventId) async => link = null;

  @override
  Future<MonitorLink?> end(String eventId) async {
    ended = true;
    return link = MonitorLink(
      status: 'ended',
      token: _token,
      endedAt: DateTime.utc(2026, 12, 5, 8),
    );
  }

  @override
  Future<MonitorResponse> report(String eventId) async => _active();
}

class _FakeReport implements AttendanceReportService {
  @override
  Future<AttendanceReport> getReport(String eventId) async =>
      AttendanceReport.fromJson({
        'eventId': 'ev1',
        'eventName': '架空イベント',
        'programs': [
          {'programId': 'cat', 'name': 'ねこ'},
        ],
        'participants': [
          {
            'participantId': 'p1',
            'name': '架空 太郎',
            'kana': 'かくう たろう',
            'email': 'p1@example.invalid',
            'status': 'active',
            'batchCommitted': true,
            'sourceReference': 'R1',
            'programs': [
              {
                'programId': 'cat',
                'plannedCount': 2,
                'timeText': '10:30-11:10',
                'checkedIn': true,
                'attendedCount': 2,
                'checkedInAt': '2026-12-05T01:40:00.000Z',
              },
            ],
          },
          {
            'participantId': 't1',
            'name': '社内 テスト',
            'kana': 'しゃない',
            'email': 't1@example.invalid',
            'status': 'active',
            'batchCommitted': true,
            'programs': [
              {
                'programId': 'cat',
                'plannedCount': 1,
                'timeText': '10:30-11:10',
                'checkedIn': false,
              },
            ],
          },
        ],
        'testParticipantIds': ['t1'],
      });
}
