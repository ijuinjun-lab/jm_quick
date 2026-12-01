// 一斉メールの対象選択・形式(改修G)と予約送信(改修H)の画面。通信は差し替える(サーバーはEmulatorテスト)。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jm_quick/confirmed/broadcast_options.dart';
import 'package:jm_quick/confirmed/broadcast_page.dart';
import 'package:jm_quick/confirmed/test_mail_page.dart';

import 'app_check_fake.dart';
import 'confirmed_auth_test.dart' show FakeAuthClient;

const _recipient = {
  'participantId': 'p1',
  'name': '架空参加者',
  'email': 'p1@example.invalid',
  'programs': [
    {
      'programId': 'cat',
      'name': 'ねこ',
      'timeText': '10:30-11:10',
      'plannedCount': 1,
    },
  ],
};

class _Server {
  final requests = <String, List<Map>>{};
  List schedules = [];
  http.Client client() => MockClient((req) async {
    final data = jsonDecode(req.body)['data'] as Map;
    requests.putIfAbsent(req.url.path, () => []).add(data);
    final result = switch (req.url.path) {
      '/getConfirmedBroadcastSettings' => {
        'recipients': [_recipient],
        'history': [],
        'audienceOptions': {
          'programs': [
            {'programId': 'cat', 'name': 'ねこ', 'count': 1},
          ],
          'slots': [
            {
              'programId': 'cat',
              'name': 'ねこ',
              'timeText': '10:30-11:10',
              'count': 1,
            },
          ],
          'attributes': {
            'hebelResidence': {'hebelHaus': 1},
          },
        },
        'senders': {
          'supported': true,
          'defaultFrom': 'noreply@jmcom.co.jp',
          'allowedFrom': ['noreply@jmcom.co.jp', 'event@jmcom.co.jp'],
        },
      },
      '/listConfirmedBroadcastSchedules' => {'schedules': schedules},
      '/listConfirmedBroadcastTargets' => {
        'recipients': [_recipient],
        'targetCount': 1,
        'testExcludedCount': 2,
        'audienceExcludedCount': 0,
        'confirmation': 'targets',
      },
      '/previewConfirmedBroadcastMail' => {
        'recipients': [_recipient],
        'targetCount': 1,
        'confirmation': 'reviewed',
        'html': '<html><head></head><body style="margin:0">案内</body></html>',
        'text': '案内',
        'qrPngBase64': '',
      },
      '/createConfirmedBroadcastSchedule' ||
      '/updateConfirmedBroadcastSchedule' ||
      '/cancelConfirmedBroadcastSchedule' ||
      '/sendConfirmedBroadcastScheduleNow' => {
        'scheduleId': 'sch-1',
        'status': 'scheduled',
      },
      _ => throw StateError('unexpected ${req.url.path}'),
    };
    return http.Response(
      jsonEncode({'result': result}),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
}

Future<void> _pump(WidgetTester tester, _Server server) async {
  tester.view.physicalSize = const Size(1280, 3200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: BroadcastPage(
        eventId: 'ev1',
        service: TestMailService(
          auth: FakeAuthClient(signedIn: true),
          appCheck: FakeAppCheck(),
          client: server.client(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('日本時間の変換と表示', () {
    final utc = fromJst(
      DateTime(2026, 12, 25),
      const TimeOfDay(hour: 9, minute: 30),
    );
    expect(utc, DateTime.utc(2026, 12, 25, 0, 30));
    expect(jstLabel(utc), '2026/12/25(金) 09:30');
  });

  testWidgets('条件を選ぶとサーバーで対象者を数え直し、原稿に条件・形式・送信元が入る。テキスト形式ではQRを選べない', (
    tester,
  ) async {
    final server = _Server();
    await _pump(tester, server);
    expect(find.textContaining('社内テスト参加者2申込を除く'), findsOneWidget);
    await tester.tap(find.text('実来場者のみ'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('broadcastProgram-cat')));
    await tester.pumpAndSettle();
    final last =
        server.requests['/listConfirmedBroadcastTargets']!.last['draft'] as Map;
    expect(last['audience'], {
      'kind': 'attended',
      'programIds': ['cat'],
    });
    await tester.tap(find.text('テキストメール'));
    await tester.pumpAndSettle();
    final qrTile = tester.widget<CheckboxListTile>(
      find.widgetWithText(CheckboxListTile, '既存QR・Web参加証リンクを表示'),
    );
    expect(qrTile.value, isFalse);
    expect(qrTile.onChanged, isNull);
    await tester.enterText(
      find.byKey(const Key('broadcastSenderName')),
      '架空の主催者',
    );
    await tester.enterText(
      find.byKey(const Key('broadcastReplyTo')),
      'reply@example.invalid',
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '件名');
    await tester.enterText(find.byType(TextField).at(1), '本文');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('一斉送信へ進む'));
    await tester.tap(find.text('一斉送信へ進む'));
    await tester.pumpAndSettle();
    final draft =
        server.requests['/previewConfirmedBroadcastMail']!.last['draft'] as Map;
    expect(draft['format'], 'text');
    expect(draft['includeQr'], false);
    expect(draft['sender'], {
      'senderName': '架空の主催者',
      'replyTo': 'reply@example.invalid',
    });
  });

  testWidgets('予約: 内容を確認して日時を選ぶと、日本時間で表示し、確定すると予約APIへ送る(今すぐの送信はしない)', (
    tester,
  ) async {
    final server = _Server();
    await _pump(tester, server);
    await tester.enterText(find.byType(TextField).at(0), 'お礼');
    await tester.enterText(find.byType(TextField).at(1), '本文');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('一斉送信へ進む'));
    await tester.tap(find.text('一斉送信へ進む'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('宛先全員・件数・件名・本文を確認しました'));
    await tester.pumpAndSettle();
    final submit = find.byKey(const Key('broadcastScheduleSubmit'));
    await tester.ensureVisible(submit);
    expect(
      tester.widget<FilledButton>(submit).onPressed,
      isNull,
      reason: '日時を選ぶまで予約できない',
    );
    await tester.tap(find.byKey(const Key('broadcastScheduleDate')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('broadcastScheduleTime')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('broadcastScheduleLabel')), findsOneWidget);
    await tester.tap(find.text('送信時点の参加資格・条件で対象者を決める'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    await tester.tap(find.text('確認して続行'));
    await tester.pumpAndSettle();
    final created =
        server.requests['/createConfirmedBroadcastSchedule']!.single;
    expect(created['targetMode'], 'atSend');
    expect(created['confirmation'], 'reviewed');
    expect(created['recipientsConfirmed'], true);
    expect(DateTime.parse(created['sendAt'] as String).isUtc, isTrue);
    expect(
      server.requests.containsKey('/startConfirmedBroadcastDelivery'),
      isFalse,
    );
  });

  testWidgets('予約一覧: 状態を日本時間で表示し、取消・今すぐ送信は確認の後で行う。開始済みの予約は変更・取消できない', (
    tester,
  ) async {
    final server = _Server()
      ..schedules = [
        {
          'scheduleId': 'sch-1',
          'status': 'scheduled',
          'sendAt': '2026-12-25T00:30:00.000Z',
          'targetMode': 'fixed',
          'subject': 'お礼',
          'targetCountAtApproval': 217,
          'revision': 2,
          'draft': {
            'subject': 'お礼',
            'body': '本文',
            'includeDetails': false,
            'includeQr': false,
          },
        },
        {
          'scheduleId': 'sch-2',
          'status': 'missed',
          'failureCode': 'too-late',
          'sendAt': '2026-12-01T00:00:00.000Z',
          'targetMode': 'atSend',
          'subject': 'リマインド',
          'targetCountAtApproval': 300,
          'revision': 1,
          'draft': {
            'subject': 'リマインド',
            'body': '本文',
            'includeDetails': false,
            'includeQr': false,
          },
        },
        {
          'scheduleId': 'sch-3',
          'status': 'started',
          'sendAt': '2026-11-30T00:00:00.000Z',
          'targetMode': 'fixed',
          'subject': '送信済み',
          'targetCountAtApproval': 10,
          'revision': 1,
          'jobId': 'broadcast-x',
          'draft': {
            'subject': '送信済み',
            'body': '本文',
            'includeDetails': false,
            'includeQr': false,
          },
        },
      ];
    await _pump(tester, server);
    expect(
      find.textContaining('2026/12/25(金) 09:30（日本時間） / 予約中'),
      findsOneWidget,
    );
    expect(find.textContaining('送信見送り'), findsOneWidget);
    expect(find.textContaining('許容時間を過ぎていました'), findsOneWidget);
    final started = find.byKey(const Key('schedule-sch-3'));
    expect(
      find.descendant(of: started, matching: find.text('予約を取り消す')),
      findsNothing,
    );
    expect(
      find.descendant(of: started, matching: find.text('内容・日時を変更')),
      findsNothing,
    );
    expect(
      find.descendant(of: started, matching: find.text('送信結果を見る')),
      findsOneWidget,
    );
    final first = find.byKey(const Key('schedule-sch-1'));
    await tester.ensureVisible(first);
    await tester.tap(
      find.descendant(of: first, matching: find.text('予約を取り消す')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(
      server.requests.containsKey('/cancelConfirmedBroadcastSchedule'),
      isFalse,
      reason: '確認でやめたら取り消さない',
    );
    await tester.tap(
      find.descendant(of: first, matching: find.text('予約を取り消す')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('確認して続行'));
    await tester.pumpAndSettle();
    expect(server.requests['/cancelConfirmedBroadcastSchedule']!.single, {
      'eventId': 'ev1',
      'scheduleId': 'sch-1',
      'expectedRevision': 2,
    });
    final missed = find.byKey(const Key('schedule-sch-2'));
    await tester.ensureVisible(missed);
    await tester.tap(find.descendant(of: missed, matching: find.text('今すぐ送信')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('確認して続行'));
    await tester.pumpAndSettle();
    expect(
      server
          .requests['/sendConfirmedBroadcastScheduleNow']!
          .single['scheduleId'],
      'sch-2',
    );
  });
}
