// クローク管理の画面・通信・出力。通信はすべて差し替え(外部通信0)。データはすべて架空。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jm_quick/confirmed/access_role.dart';
import 'package:jm_quick/confirmed/assignment_service.dart';
import 'package:jm_quick/confirmed/cloak_counter_page.dart';
import 'package:jm_quick/confirmed/cloak_export.dart';
import 'package:jm_quick/confirmed/cloak_page.dart';
import 'package:jm_quick/confirmed/cloak_service.dart';
import 'package:jm_quick/confirmed/console_page.dart';
import 'package:jm_quick/confirmed/import_models.dart';
import 'package:jm_quick/confirmed/walk_in_storage.dart';
import 'package:jm_quick/main.dart' show resolveRoute;

import 'confirmed_auth_test.dart' show FakeAccessService, FakeAuthClient;
import 'import_page_test.dart' show FakeImportService;
import 'phase3_roles_test.dart' show FakeAssignmentService;
import 'reception_staff_key_fake.dart';

const _event = 'ev-cloak';
const _host = 'jm.example.invalid';
const _publicId = 'pub_000000000000000000000001';
const _qr =
    'https://$_host/reception?eventId=$_event&participantId=p1&publicId=$_publicId';

Map<String, dynamic> _item(
  String tag, {
  String status = 'stored',
  int sequence = 1,
  Map<String, dynamic> extra = const {},
}) => {
  'tagNumber': tag,
  'status': status,
  'sequence': sequence,
  'itemTypeId': 'type-a',
  'itemTypeName': 'ベビーカー',
  'participantId': 'p1',
  'programId': 'part-1',
  'depositedAt': '2027-02-14T01:05:00.000Z',
  'depositSource': 'normal',
  'returnedAt': status == 'returned' ? '2027-02-14T03:10:00.000Z' : null,
  'returnSource': status == 'returned' ? 'normal' : null,
  'stubLost': false,
  ...extra,
};

/// サーバーの代わり。呼ばれたAPIと内容を記録し、[on]で応答を差し替える。
class _Server {
  _Server({this.enabled = true, this.canManage = false});
  bool enabled;
  bool canManage;
  int stored = 1;
  int capacity = 60;
  int activity = 1;
  List<Map<String, dynamic>> items = [];
  bool canDeposit = true;
  int programCount = 1;
  final calls = <(String, Map<String, dynamic>)>[];
  final Map<String, http.Response Function(Map<String, dynamic>)> on = {};
  final auth = FakeAuthClient(signedIn: true);

  static http.Response ok(Map<String, dynamic> result) => http.Response(
    jsonEncode({'result': result}),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
  static http.Response refuse(
    String status,
    String code,
    String message, {
    int http400 = 400,
  }) => http.Response(
    jsonEncode({
      'error': {
        'status': status,
        'message': message,
        'details': {'code': code},
      },
    }),
    http400,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  Map<String, dynamic> get settings => {
    'eventName': '架空イベント',
    'enabled': enabled,
    'capacity': capacity,
    'itemTypes': [
      {'itemTypeId': 'type-a', 'name': 'ベビーカー'},
      {'itemTypeId': 'type-b', 'name': 'コート'},
    ],
    'programs': [
      {'programId': 'part-1', 'name': '第1部'},
      {'programId': 'part-2', 'name': '第2部'},
    ],
    'revision': 3,
    'storedCount': stored,
    'returnedCount': 2,
    'cancelledCount': 0,
    'activity': activity,
    'canManage': canManage,
  };

  Map<String, dynamic> get lookup => {
    'participant': {
      'participantId': 'p1',
      'name': '架空 花子',
      'kana': 'かくう はなこ',
      'sourceReference': 'R001',
      'programs': [
        for (var i = 1; i <= programCount; i++)
          {'programId': 'part-$i', 'name': '第$i部', 'checkedIn': false},
      ],
    },
    'canDeposit': canDeposit,
    'items': items,
    'storedCount': stored,
    'capacity': capacity,
  };

  late final service = CallableCloakService(
    authClient: auth,
    baseUrl: 'https://api.example.invalid',
    httpClient: MockClient((request) async {
      final name = request.url.pathSegments.last;
      final data = Map<String, dynamic>.from(
        (jsonDecode(request.body) as Map)['data'] as Map,
      );
      calls.add((name, data));
      expect(request.headers['Authorization'], 'Bearer test-token');
      final custom = on[name];
      if (custom != null) return custom(data);
      return switch (name) {
        'getConfirmedCloakSettings' => ok(settings),
        'lookupConfirmedCloak' => ok({
          ...lookup,
          'tagNumber': ?data['tagNumber'],
        }),
        'getConfirmedCloakBoard' => ok({
          'activity': activity,
          'capacity': capacity,
          'counts': {'stored': 1, 'returned': 1, 'cancelled': 0, 'total': 2},
          'items': items,
        }),
        'getConfirmedCloakHistory' => ok({'entries': <Object>[]}),
        _ => throw StateError('想定外のAPI: $name'),
      };
    }),
  );
  late final operations = CloakOperations(service: service, eventId: _event);

  List<Map<String, dynamic>> of(String name) => [
    for (final c in calls)
      if (c.$1 == name) c.$2,
  ];
}

Future<void Function(String)> _openCounter(
  WidgetTester tester,
  _Server server,
  CloakCounterMode mode, {
  Size size = const Size(390, 844),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  late void Function(String) scan;
  await tester.pumpWidget(
    MaterialApp(
      home: CloakCounterPage(
        mode: mode,
        operations: server.operations,
        settings: CloakSettings.fromJson(server.settings),
        expectedHost: _host,
        surfaceBuilder: (_, {required onRaw}) {
          scan = onRaw;
          return const SizedBox.expand();
        },
      ),
    ),
  );
  return (raw) => scan(raw);
}

Future<void> _tap(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

String _xml(List<int> bytes, String name) => utf8.decode(
  ZipDecoder().decodeBytes(bytes).findFile(name)!.content as List<int>,
);

http.Response _returned(Map<String, dynamic> d) => _Server.ok({
  'replay': false,
  'storedCount': 0,
  'capacity': 60,
  'items': [_item(d['tagNumber'] as String, status: 'returned', sequence: 2)],
});

void main() {
  setUp(
    () => clearWalkIn(
      'jm-cloak-${FakeAuthClient(signedIn: true).currentEmail}-$_event',
    ),
  );

  test('日時は日本時間で表示・入力し、存在しない日時は受け付けない', () {
    final at = DateTime.utc(2027, 2, 14, 1, 5);
    expect(cloakTime(at), '2/14 10:05');
    expect(cloakTime(at, withYear: true), '2027/02/14 10:05');
    expect(parseCloakTime('2027/02/14 10:05'), at);
    expect(parseCloakTime(' 2027-2-14 9:05 '), DateTime.utc(2027, 2, 14, 0, 5));
    for (final bad in [
      '',
      '2027/02/14',
      '2027/02/30 10:00',
      '2027/02/14 24:00',
      '2027/13/01 10:00',
      '10:05',
    ]) {
      expect(parseCloakTime(bad), isNull, reason: bad);
    }
  });

  test('クロークの画面は、入場受付の処理を呼ばない。URLは専用で、従来の画面のURLは変わらない', () {
    for (final file in Directory(
      'lib/confirmed',
    ).listSync().whereType<File>()) {
      if (!file.path.contains('/cloak_')) continue;
      final source = file.readAsStringSync();
      expect(
        source,
        isNot(
          matches(
            RegExp(
              'checkInConfirmed|cancelConfirmedProgram|correctConfirmedProgram|ByStaffKey|registerConfirmedWalkIn|Mail\\b',
            ),
          ),
        ),
        reason: file.path,
      );
    }
    final page = resolveRoute(Uri.parse('/console/cloak?eventId=e1'));
    expect(
      page,
      isA<CloakRoute>().having((p) => (p.eventId, p.settings), 'args', (
        'e1',
        false,
      )),
    );
    final settings = resolveRoute(
      Uri.parse('/console/cloak/settings?eventId=e1'),
    );
    expect(
      settings,
      isA<CloakRoute>().having((p) => p.settings, 'settings', true),
    );
  });

  group('入口', () {
    Widget staffHome(_Server server) => MaterialApp(
      home: ConfirmedConsolePage(
        initialEventId: _event,
        authClient: server.auth,
        accessService: FakeAccessService([
          const AccessCheck.eventScoped([
            EventAssignment(eventId: _event, role: EventRole.staff),
          ]),
        ]),
        assignmentService: FakeAssignmentService(
          myEvents: const [
            MyEvent(
              eventId: _event,
              eventName: '架空イベント',
              startAt: null,
              venue: '架空会場',
              eventRole: EventRole.staff,
            ),
          ],
        ),
        receptionStaffKeyIssuer: FakeReceptionStaffKeyIssuer(),
        cloakService: server.service,
      ),
    );

    testWidgets('受付スタッフ: 有効なイベントでだけ「クローク管理」が出る。設定は出ない。取得に失敗しても既存の機能は使える', (
      tester,
    ) async {
      await tester.pumpWidget(staffHome(_Server()));
      await tester.pumpAndSettle();
      expect(find.text('クローク管理'), findsOneWidget);
      expect(find.text('クローク設定'), findsNothing);

      for (final broken in [false, true]) {
        await tester.pumpWidget(const SizedBox());
        final server = _Server(enabled: false);
        if (broken) {
          server.on['getConfirmedCloakSettings'] = (_) =>
              http.Response('', 500);
        }
        await tester.pumpWidget(staffHome(server));
        await tester.pumpAndSettle();
        expect(find.text('クローク管理'), findsNothing);
        expect(find.text('参加者検索・QR表示'), findsOneWidget);
        expect(find.text('当日参加者登録'), findsOneWidget);
      }
    });

    testWidgets('イベント管理: 「クローク設定」は常に出て、「クローク管理」は有効なイベントでだけ出る', (tester) async {
      for (final enabled in [true, false]) {
        final server = _Server(enabled: enabled, canManage: true);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          MaterialApp(
            home: ConfirmedConsolePage(
              initialEventId: _event,
              authClient: server.auth,
              accessService: FakeAccessService([
                const AccessCheck.granted(AccessRole.admin),
              ]),
              eventSummaryService: FakeImportService(
                event: const ImportEventSummary(
                  eventId: _event,
                  eventName: '架空イベント',
                  startAt: null,
                  venue: '架空会場',
                  programs: [],
                ),
              ),
              cloakService: server.service,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('クローク設定'), findsOneWidget);
        expect(find.text('クローク管理'), enabled ? findsOneWidget : findsNothing);
      }
    });

    testWidgets('権限: 他イベントの担当者・従来の全体staffは開けず、受付スタッフは設定を開けない', (tester) async {
      for (final (check, settings) in [
        (
          const AccessCheck.eventScoped([
            EventAssignment(eventId: 'other', role: EventRole.eventManager),
          ]),
          false,
        ),
        (const AccessCheck.granted(AccessRole.staff), false),
        (
          const AccessCheck.eventScoped([
            EventAssignment(eventId: _event, role: EventRole.staff),
          ]),
          true,
        ),
      ]) {
        final server = _Server();
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          MaterialApp(
            home: CloakRoute(
              eventId: _event,
              settings: settings,
              authClient: server.auth,
              accessService: FakeAccessService([check]),
              service: server.service,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('権限がありません'), findsOneWidget);
        expect(server.calls, isEmpty);
      }
    });
  });

  group('クローク管理のトップ', () {
    Future<void> open(
      WidgetTester tester,
      _Server server, {
      double width = 390,
    }) async {
      await tester.binding.setSurfaceSize(Size(width, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(home: CloakHomePage(operations: server.operations)),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('保管台数・総数・返却済み・未返却を表示し、10秒ごとに更新する。管理者の機能はスタッフに出さない', (
      tester,
    ) async {
      final server = _Server()..stored = 59;
      await open(tester, server, width: 360);
      expect(find.text('59 / 60'), findsOneWidget);
      expect(find.text('61'), findsOneWidget, reason: '総数=保管中59+返却済み2');
      expect(find.byKey(const Key('cloak-full')), findsNothing);
      for (final label in ['預かり受付', '返却受付', '現在の保管状況', '未返却一覧']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.text('紙台帳から入力'), findsNothing);
      expect(find.text('履歴・実績出力'), findsNothing);
      server.stored = 60;
      server.activity = 2;
      await tester.pump(cloakPollInterval);
      await tester.pumpAndSettle();
      expect(find.text('60 / 60'), findsOneWidget);
      expect(find.byKey(const Key('cloak-full')), findsOneWidget);
      expect(
        server.of('getConfirmedCloakBoard'),
        isEmpty,
        reason: '件数の更新では一覧を読まない',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('イベント管理者には紙台帳・履歴が出る。無効なイベントでは操作を出さない', (tester) async {
      await open(tester, _Server(canManage: true));
      expect(find.text('紙台帳から入力'), findsOneWidget);
      expect(find.text('履歴・実績出力'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await open(tester, _Server(enabled: false));
      expect(find.textContaining('使用していません'), findsOneWidget);
      expect(find.text('預かり受付'), findsNothing);
    });
  });

  group('預かり受付', () {
    http.Response accepted(Map<String, dynamic> d) => _Server.ok({
      'replay': false,
      'storedCount': 3,
      'capacity': 60,
      'items': [
        for (final i in d['items'] as List) _item(i['tagNumber'] as String),
      ],
    });

    testWidgets('QRで参加者を確認し、複数品を1回で預かる。他のQR・別イベントのQRは開かない', (tester) async {
      final server = _Server()..on['depositConfirmedCloakItems'] = accepted;
      final scan = await _openCounter(tester, server, CloakCounterMode.deposit);
      scan('https://example.com/');
      await tester.pump();
      expect(find.textContaining('参加者のQRではありません'), findsOneWidget);
      scan(_qr.replaceFirst(_event, 'ev-other'));
      await tester.pump();
      expect(find.textContaining('別のイベントのQR'), findsOneWidget);
      expect(server.calls, isEmpty);

      scan(_qr);
      scan(_qr);
      await tester.pumpAndSettle();
      expect(find.text('架空 花子 様'), findsOneWidget);
      expect(server.of('lookupConfirmedCloak'), [
        {'eventId': _event, 'participantId': 'p1', 'publicId': _publicId},
      ]);
      await _tap(tester, 'cloak-deposit');
      expect(find.text('管理番号を入力してください。'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('cloak-tag-0')), ' 12 ');
      await _tap(tester, 'cloak-add-item');
      await tester.enterText(find.byKey(const Key('cloak-tag-1')), '13');
      await _tap(tester, 'cloak-deposit');
      final sent = server.of('depositConfirmedCloakItems').single;
      expect(sent.remove('operationId'), matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(sent, {
        'eventId': _event,
        'participantId': 'p1',
        'publicId': _publicId,
        'items': [
          {'tagNumber': '12', 'itemTypeId': 'type-a'},
          {'tagNumber': '13', 'itemTypeId': 'type-a'},
        ],
      });
      expect(find.textContaining('管理番号 12、13 を預かりました'), findsOneWidget);
      expect(
        find.byKey(const Key('cloak-deposit')),
        findsNothing,
        reason: '同じ画面から続けて二重に送れない',
      );
      expect(server.operations.pending, isNull);
      await _tap(tester, 'cloak-next');
      expect(find.byKey(const Key('cloak-find-participant')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('両方の公演に参加する人は公演を選ぶ。資格のない人は預かれない', (tester) async {
      final server = _Server()
        ..programCount = 2
        ..on['depositConfirmedCloakItems'] = accepted;
      var scan = await _openCounter(tester, server, CloakCounterMode.deposit);
      scan(_qr);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('cloak-tag-0')), '12');
      await _tap(tester, 'cloak-deposit');
      expect(find.textContaining('どの公演で預かるか'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, '第2部'));
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-deposit');
      expect(
        server.of('depositConfirmedCloakItems').single['programId'],
        'part-2',
      );

      await tester.pumpWidget(const SizedBox());
      scan = await _openCounter(
        tester,
        _Server()..canDeposit = false,
        CloakCounterMode.deposit,
      );
      scan(_qr);
      await tester.pumpAndSettle();
      expect(find.textContaining('有効な参加資格がない'), findsOneWidget);
      expect(find.byKey(const Key('cloak-deposit')), findsNothing);
    });

    testWidgets('上限・番号の重複は、サーバーの理由を表示し、入力を残したまま直せる', (tester) async {
      final server = _Server()
        ..on['depositConfirmedCloakItems'] = (_) => _Server.refuse(
          'FAILED_PRECONDITION',
          'capacity-reached',
          '保管上限(60点)に達しているため、預かれません。',
        );
      final scan = await _openCounter(tester, server, CloakCounterMode.deposit);
      scan(_qr);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('cloak-tag-0')), '12');
      await _tap(tester, 'cloak-deposit');
      expect(find.textContaining('保管上限(60点)に達している'), findsOneWidget);
      server.on['depositConfirmedCloakItems'] = (_) => _Server.refuse(
        'ALREADY_EXISTS',
        'tag-in-use',
        '管理番号 12 は使用済みです。別の番号札を使ってください。',
        http400: 409,
      );
      await _tap(tester, 'cloak-deposit');
      expect(find.textContaining('12 は使用済み'), findsOneWidget);
      final ids = server
          .of('depositConfirmedCloakItems')
          .map((d) => d['operationId'])
          .toSet();
      expect(ids.length, 2, reason: '拒否が確定した後の操作は、新しい操作として送る');
      expect(find.widgetWithText(TextField, '12'), findsOneWidget);
    });

    testWidgets('通信断: 自動で再送せず、同じ操作IDで結果を確認する。確認が済むまで次の操作はできない', (tester) async {
      var mode = 'lost';
      final server = _Server()
        ..on['depositConfirmedCloakItems'] = (d) => mode == 'ok'
            ? accepted(d)
            : mode == 'lost'
            ? throw http.ClientException('offline')
            : http.Response('error', 500);
      final scan = await _openCounter(tester, server, CloakCounterMode.deposit);
      scan(_qr);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('cloak-tag-0')), '12');
      await _tap(tester, 'cloak-deposit');
      expect(
        server.of('depositConfirmedCloakItems').length,
        1,
        reason: '自動では再送しない',
      );
      expect(find.textContaining('登録できたか確認できていません'), findsOneWidget);
      expect(find.byKey(const Key('cloak-deposit')), findsNothing);
      expect(
        find.byKey(const Key('cloak-done')),
        findsNothing,
        reason: '預かったとは表示しない',
      );
      expect(
        () => server.operations.deposit(
          participantId: 'p1',
          items: [(tagNumber: '99', itemTypeId: 'type-a')],
        ),
        throwsA(
          isA<CloakException>().having(
            (e) => e.code,
            'code',
            'pending-operation',
          ),
        ),
      );
      mode = '500';
      await _tap(tester, 'cloak-resend');
      expect(
        find.byKey(const Key('cloak-pending')),
        findsOneWidget,
        reason: 'サーバーの一時障害でも控えを残す',
      );
      // 画面を開き直しても(ページの再読み込みに相当)、控えから確認できる
      final reopened = CloakOperations(
        service: server.service,
        eventId: _event,
      );
      expect(reopened.pending!.label, '預かり 番号 12');
      mode = 'ok';
      await _tap(tester, 'cloak-resend');
      expect(find.textContaining('管理番号 12 を預かりました'), findsOneWidget);
      final sent = server.of('depositConfirmedCloakItems');
      expect(sent.length, 3);
      expect(
        sent.map(jsonEncode).toSet().length,
        1,
        reason: '3回とも、同じ操作IDの同じ内容',
      );
      expect(reopened.pending, isNull);
    });
  });

  group('返却受付', () {
    testWidgets('QR: 半券の照合を済ませるまで返却できない。複数品は1点ずつ照合する', (tester) async {
      final server = _Server();
      server
        ..items = [_item('12'), _item('13')]
        ..on['returnConfirmedCloakItem'] = (d) {
          server.items = [
            _item('12', status: 'returned', sequence: 2),
            _item('13'),
          ];
          return _returned(d);
        };
      final scan = await _openCounter(
        tester,
        server,
        CloakCounterMode.giveBack,
      );
      scan(_qr);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('cloak-return')),
        findsNothing,
        reason: '品を選ぶまで返却できない',
      );
      await _tap(tester, 'cloak-item-12');
      FilledButton button() =>
          tester.widget(find.byKey(const Key('cloak-return')));
      expect(button().onPressed, isNull, reason: 'QRだけでは返却できない');
      expect(find.byKey(const Key('cloak-check-identity')), findsNothing);
      await _tap(tester, 'cloak-check-stub');
      await _tap(tester, 'cloak-item-13');
      expect(button().onPressed, isNull, reason: '品を選び直したら、照合もやり直す');
      await _tap(tester, 'cloak-item-12');
      await _tap(tester, 'cloak-check-stub');
      await _tap(tester, 'cloak-return');
      final sent = server.of('returnConfirmedCloakItem').single
        ..remove('operationId');
      expect(sent, {
        'eventId': _event,
        'tagNumber': '12',
        'participantId': 'p1',
        'publicId': _publicId,
        'expectedSequence': 1,
        'stubConfirmed': true,
      });
      expect(find.textContaining('管理番号 12 を返却しました'), findsOneWidget);
      expect(
        find.byKey(const Key('cloak-item-13')),
        findsOneWidget,
        reason: '残りの品を続けて返却できる',
      );
      expect(button().onPressed, isNull, reason: '次の品の照合は最初から');
    });

    testWidgets('QRなし: 管理番号で開き、半券と本人確認の両方が必要。返却済みの番号は返却できない', (tester) async {
      final server = _Server()
        ..items = [_item('12')]
        ..on['returnConfirmedCloakItem'] = _returned;
      await _openCounter(tester, server, CloakCounterMode.giveBack);
      await tester.enterText(find.byKey(const Key('cloak-return-tag')), '12');
      await _tap(tester, 'cloak-return-tag-open');
      FilledButton button() =>
          tester.widget(find.byKey(const Key('cloak-return')));
      await _tap(tester, 'cloak-check-stub');
      expect(button().onPressed, isNull);
      await _tap(tester, 'cloak-check-identity');
      expect(button().onPressed, isNotNull);
      server.items = [_item('12', status: 'returned', sequence: 2)];
      await _tap(tester, 'cloak-return');
      final sent = server.of('returnConfirmedCloakItem').single;
      expect(sent['identityConfirmed'], true);
      expect(sent.containsKey('publicId'), false);
      expect(find.textContaining('すべて返却済み'), findsOneWidget);
      await _tap(tester, 'cloak-next');

      await tester.enterText(find.byKey(const Key('cloak-return-tag')), '12');
      await _tap(tester, 'cloak-return-tag-open');
      expect(find.textContaining('管理番号 12 は返却済みです'), findsOneWidget);
      expect(find.byKey(const Key('cloak-return')), findsNothing);
    });

    testWidgets('ほかの端末で先に返却された場合は、最新の状態に更新して理由を表示する', (tester) async {
      final server = _Server();
      server
        ..items = [_item('12')]
        ..on['returnConfirmedCloakItem'] = (_) {
          server.items = [_item('12', status: 'returned', sequence: 2)];
          return _Server.refuse(
            'FAILED_PRECONDITION',
            'already-returned',
            'この預かり品は返却済みです。',
          );
        };
      final scan = await _openCounter(
        tester,
        server,
        CloakCounterMode.giveBack,
      );
      scan(_qr);
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-check-stub');
      await _tap(tester, 'cloak-return');
      expect(find.text('この預かり品は返却済みです。'), findsOneWidget);
      expect(find.byKey(const Key('cloak-return')), findsNothing);
      expect(find.byKey(const Key('cloak-done')), findsNothing);
    });
  });

  group('保管状況・例外の操作', () {
    final people = {
      'participantName': '架空 花子',
      'kana': 'かくう はなこ',
      'sourceReference': 'R001',
    };

    testWidgets('一覧: 保管中が最初に出て、番号・氏名(かな/カナ・全角の違いを吸収)で検索できる', (tester) async {
      final server = _Server()
        ..items = [
          _item('12', extra: people),
          _item(
            '13',
            extra: {
              'participantName': '架空 次郎',
              'kana': 'かくう じろう',
              'sourceReference': 'R002',
            },
          ),
          _item('14', status: 'returned', extra: people),
        ];
      await tester.binding.setSurfaceSize(const Size(360, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(home: CloakBoardPage(operations: server.operations)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cloak-row-12')), findsOneWidget);
      expect(find.byKey(const Key('cloak-row-14')), findsNothing);
      await tester.enterText(
        find.byKey(const Key('cloak-board-search')),
        'ジロウ',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cloak-row-12')), findsNothing);
      expect(find.byKey(const Key('cloak-row-13')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('cloak-board-search')), '１４');
      await tester.tap(find.widgetWithText(ChoiceChip, 'すべて'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cloak-row-14')), findsOneWidget);
      final reads = server.of('getConfirmedCloakBoard').length;
      await tester.pump(cloakPollInterval);
      await tester.pumpAndSettle();
      expect(
        server.of('getConfirmedCloakBoard').length,
        reads,
        reason: '変化がなければ一覧を読み直さない',
      );
      server.activity += 1;
      await tester.pump(cloakPollInterval);
      await tester.pumpAndSettle();
      expect(server.of('getConfirmedCloakBoard').length, reads + 1);
      expect(tester.takeException(), isNull);
    });

    Future<void> openItem(WidgetTester tester, _Server server) async {
      await tester.binding.setSurfaceSize(const Size(390, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: CloakItemPage(
            operations: server.operations,
            settings: CloakSettings.fromJson(server.settings),
            item: CloakItem.fromJson(server.items.first),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('受付スタッフには例外の操作・履歴を出さない', (tester) async {
      final server = _Server()..items = [_item('12')];
      await openItem(tester, server);
      expect(find.text('保管中'), findsOneWidget);
      expect(find.text('イベント管理者の操作'), findsNothing);
      expect(server.of('getConfirmedCloakHistory'), isEmpty);
    });

    testWidgets('半券紛失の返却: 理由と本人確認がないと送れない', (tester) async {
      final server = _Server(canManage: true)
        ..items = [_item('12')]
        ..on['manageConfirmedCloakItem'] = _returned;
      await openItem(tester, server);
      await tester.tap(find.text('半券紛失の返却'));
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-manage-submit');
      expect(find.textContaining('理由を200文字以内'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('cloak-reason')), '半券を紛失');
      await _tap(tester, 'cloak-manage-submit');
      expect(find.textContaining('本人確認を済ませて'), findsOneWidget);
      expect(server.of('manageConfirmedCloakItem'), isEmpty);
      await _tap(tester, 'cloak-manage-identity');
      await _tap(tester, 'cloak-manage-submit');
      expect(
        server.of('manageConfirmedCloakItem').single..remove('operationId'),
        {
          'eventId': _event,
          'action': 'return-stub-lost',
          'reason': '半券を紛失',
          'tagNumber': '12',
          'expectedSequence': 1,
          'identityConfirmed': true,
        },
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('訂正: 変更した項目だけを送り、窓口で記録した日時は変更欄を出さない', (tester) async {
      final server = _Server(canManage: true)
        ..items = [_item('12')]
        ..on['manageConfirmedCloakItem'] = (_) => _Server.ok({
          'storedCount': 1,
          'capacity': 60,
          'items': [_item('12', status: 'cancelled', sequence: 2), _item('21')],
        });
      await openItem(tester, server);
      await tester.tap(find.text('訂正する'));
      await tester.pumpAndSettle();
      expect(find.text('実際の預かり日時'), findsNothing);
      await tester.enterText(find.byKey(const Key('cloak-reason')), '番号の入力間違い');
      await _tap(tester, 'cloak-manage-submit');
      expect(find.textContaining('変更する項目を入力'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('cloak-correct-tag')), '21');
      await _tap(tester, 'cloak-manage-submit');
      expect(server.of('manageConfirmedCloakItem').single['changes'], {
        'tagNumber': '21',
      });
      expect(find.text('管理番号 21'), findsOneWidget, reason: '訂正後の番号の表示へ移る');
    });

    testWidgets('紙台帳: 実際の日時と理由が必須。上限超過は警告を確認したときだけ登録する', (tester) async {
      final server = _Server(canManage: true)
        ..on['searchConfirmedParticipants'] = ((_) => _Server.ok({
          'total': 1,
          'truncated': false,
          'results': [
            {'participantId': 'p1', 'name': '架空 花子', 'programs': <Object>[]},
          ],
        }))
        ..on['manageConfirmedCloakItem'] = (d) =>
            d['overCapacityConfirmed'] == true
            ? _Server.ok({
                'storedCount': 61,
                'capacity': 60,
                'items': [_item('70')],
              })
            : _Server.refuse(
                'FAILED_PRECONDITION',
                'over-capacity-confirmation',
                '保管上限(60点)を超えます。内容を確認してください。',
              );
      await tester.binding.setSurfaceSize(const Size(390, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: CloakLedgerPage(
            operations: server.operations,
            settings: CloakSettings.fromJson(server.settings),
          ),
        ),
      );
      await _tap(tester, 'cloak-ledger-pick');
      await tester.enterText(find.byKey(const Key('cloak-search')), '花子');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(find.text('架空 花子'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('cloak-tag-0')), '70');
      await _tap(tester, 'cloak-ledger-submit');
      expect(find.textContaining('実際の預かり日時を確認'), findsOneWidget);
      final time = find.descendant(
        of: find.byKey(const Key('cloak-ledger-deposited-at')),
        matching: find.byType(TextField),
      );
      await tester.enterText(time, '2027/02/14 10:05');
      await _tap(tester, 'cloak-ledger-submit');
      expect(find.text('理由を入力してください。'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('cloak-ledger-reason')),
        '通信障害',
      );
      await _tap(tester, 'cloak-ledger-submit');
      expect(find.text('保管上限を超えます'), findsOneWidget);
      await tester.tap(find.text('やめる'));
      await tester.pumpAndSettle();
      expect(server.of('manageConfirmedCloakItem').length, 1);
      expect(find.textContaining('を登録しました'), findsNothing);
      await _tap(tester, 'cloak-ledger-submit');
      await _tap(tester, 'cloak-over-capacity-ok');
      final sent = server.of('manageConfirmedCloakItem').last;
      expect(sent['overCapacityConfirmed'], true);
      expect(sent['depositedAt'], '2027-02-14T01:05:00.000Z');
      expect(find.textContaining('管理番号 70 を登録しました'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('設定: 上限・種別・有効を保存する。不正な上限は送らず、競合の理由を表示する', (tester) async {
    final server = _Server(enabled: false, canManage: true);
    server.on['updateConfirmedCloakSettings'] = (d) => _Server.ok({
      ...server.settings,
      'enabled': d['enabled'],
      'revision': 4,
    });
    await tester.binding.setSurfaceSize(const Size(390, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(home: CloakSettingsPage(operations: server.operations)),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'cloak-enabled');
    await tester.enterText(find.byKey(const Key('cloak-capacity')), '0');
    await _tap(tester, 'cloak-save-settings');
    expect(find.textContaining('1〜9999'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('cloak-capacity')), '80');
    await tester.enterText(find.byKey(const Key('cloak-type-name-1')), '手荷物');
    await tester.tap(find.text('種別を追加'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('cloak-type-name-2')), '傘');
    await _tap(tester, 'cloak-save-settings');
    expect(server.of('updateConfirmedCloakSettings').single, {
      'eventId': _event,
      'enabled': true,
      'capacity': 80,
      'itemTypes': [
        {'itemTypeId': 'type-a', 'name': 'ベビーカー'},
        {'itemTypeId': 'type-b', 'name': '手荷物'},
        {'name': '傘'},
      ],
      'expectedRevision': 3,
    });
    expect(find.text('保存しました。'), findsOneWidget);
    server.on['updateConfirmedCloakSettings'] = (_) => _Server.refuse(
      'FAILED_PRECONDITION',
      'items-still-stored',
      '返却していない預かり品があるため、無効にできません。',
    );
    await _tap(tester, 'cloak-save-settings');
    expect(find.textContaining('無効にできません'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('出力: Excelは集計・一覧・履歴の3シート、CSVは一覧。メールアドレスは載せず、数式になる文字列は無害化する', () {
    final server = _Server();
    final settings = CloakSettings.fromJson(server.settings);
    final board = CloakBoard.fromJson({
      'activity': 1,
      'capacity': 60,
      'counts': {'stored': 1, 'returned': 1, 'cancelled': 1, 'total': 2},
      'items': [
        _item(
          '12',
          extra: {
            'participantName': '=1+1',
            'sourceReference': 'R,1',
            'email': 'secret@example.invalid',
          },
        ),
        _item(
          '13',
          status: 'returned',
          extra: {
            'participantName': '架空 次郎',
            'programId': 'part-2',
            'stubLost': true,
            'depositSource': 'ledger',
          },
        ),
        _item(
          '14',
          status: 'cancelled',
          extra: {'replacedBy': '41', 'programId': null},
        ),
      ],
    });
    final history = [
      CloakHistoryEntry.fromJson({
        'tagNumber': '12',
        'sequence': 2,
        'action': 'correct',
        'source': 'normal',
        'reason': '渡し間違い',
        'changedAt': '2027-02-14T02:00:00.000Z',
        'occurredAt': '2027-02-14T02:00:00.000Z',
        'actor': 'manager@example.invalid',
        'before': {
          'status': 'stored',
          'participantId': 'p0',
          'itemTypeName': 'コート',
          'programId': 'part-1',
        },
        'after': {
          'status': 'stored',
          'participantId': 'p1',
          'itemTypeName': 'ベビーカー',
          'programId': 'part-2',
        },
      }),
    ];
    final xlsx = buildCloakXlsx(
      settings: settings,
      board: board,
      history: history,
      exportedAt: DateTime.utc(2027, 2, 14, 8),
    );
    final workbook = _xml(xlsx, 'xl/workbook.xml');
    for (final name in ['集計', '預かり一覧', '操作履歴']) {
      expect(workbook, contains('name="$name"'));
    }
    final summary = _xml(xlsx, 'xl/worksheets/sheet1.xml');
    expect(summary, contains('2027/02/14 17:00'));
    expect(summary, contains('公演の指定なし'));
    final list = _xml(xlsx, 'xl/worksheets/sheet2.xml');
    expect(list, isNot(contains('secret@')));
    expect(list, isNot(contains('<f>')));
    expect(list, contains('預かり：紙台帳から入力、半券紛失'));
    expect(list, contains('番号を 41 へ訂正'));
    expect(
      _xml(xlsx, 'xl/worksheets/sheet3.xml'),
      contains('種別：コート→ベビーカー、公演：第1部→第2部'),
    );

    final csv = buildCloakCsv(settings: settings, board: board);
    expect(csv.take(3), [0xEF, 0xBB, 0xBF]);
    final lines = utf8.decode(csv.skip(3).toList()).split('\r\n');
    expect(lines.first, '管理番号,状態,種別,公演,氏名,申込番号,預かり日時,返却日時,備考');
    expect(lines[1], "12,保管中,ベビーカー,第1部,'=1+1,\"R,1\",2027/02/14 10:05,,");
    expect(lines[2], contains('2027/02/14 12:10'));
    expect(lines.length, 5);
  });
}
