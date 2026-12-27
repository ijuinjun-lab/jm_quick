// クローク管理の画面・通信・出力。通信はすべて差し替え(外部通信0)。データはすべて架空。
import 'dart:convert';
import 'dart:io' show Directory, File;

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jm_quick/confirmed/access_role.dart';
import 'package:jm_quick/confirmed/assignment_service.dart';
import 'package:jm_quick/confirmed/cloak_counter_page.dart';
import 'package:jm_quick/confirmed/cloak_export.dart';
import 'package:jm_quick/confirmed/cloak_page.dart';
import 'package:jm_quick/confirmed/cloak_service.dart';
import 'package:jm_quick/confirmed/cloak_tag.dart';
import 'package:jm_quick/confirmed/cloak_tag_print.dart';
import 'package:jm_quick/confirmed/cloak_tags_page.dart';
import 'package:jm_quick/confirmed/console_page.dart';
import 'package:jm_quick/confirmed/import_models.dart';
import 'package:jm_quick/confirmed/walk_in_storage.dart';
import 'package:jm_quick/main.dart' show resolveRoute;
import 'package:qr_flutter/qr_flutter.dart';

import 'confirmed_auth_test.dart' show FakeAccessService, FakeAuthClient;
import 'import_page_test.dart' show FakeImportService;
import 'phase3_roles_test.dart' show FakeAssignmentService;
import 'reception_staff_key_fake.dart';

const _event = 'ev-cloak';
const _host = 'jm.example.invalid';
const _publicId = 'pub_000000000000000000000001';
const _qr =
    'https://$_host/reception?eventId=$_event&participantId=p1&publicId=$_publicId';
const _code = 'AAAAAAAAAAAAAAAAAAAAAA';
const _stubCode = 'BBBBBBBBBBBBBBBBBBBBBB';

/// 預かり品取付用のQR
String _tagQr(String number, {String event = _event}) =>
    'https://$_host/cloak-tag?e=$event&n=$number&u=item&k=$_code';

/// お客様控えのQR
String _stubQr(String number) =>
    'https://$_host/cloak-tag?e=$_event&n=$number&u=stub&k=$_stubCode';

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
  int revision = 3;
  List<Map<String, int>> tagRanges = [];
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
    'revision': revision,
    'tagRanges': tagRanges,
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
      if (request.headers['Authorization'] != 'Bearer test-token') {
        throw StateError('認証情報がありません');
      }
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

String _stepText(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const Key('cloak-step'))).data!;

/// 「QRが読めない場合：番号を入力」
Future<void> _typeNumber(WidgetTester tester, String number) async {
  await _tap(tester, 'cloak-type-number');
  await tester.enterText(find.byKey(const Key('cloak-number-input')), number);
  await _tap(tester, 'cloak-number-ok');
}

String _xml(List<int> bytes, String name) => utf8.decode(
  ZipDecoder().decodeBytes(bytes).findFile(name)!.content as List<int>,
);

http.Response _returned(Map<String, dynamic> d) => _Server.ok({
  'replay': false,
  'storedCount': 0,
  'capacity': 60,
  'items': [
    _item(
      ((d['itemTag'] as Map?)?['tagNumber'] ?? d['tagNumber']) as String,
      status: 'returned',
      sequence: 2,
    ),
  ],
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

  group('番号札のQR', () {
    test('参加者のQRと番号札のQRを区別し、壊れたQR・他サイト・別ホストは受け付けない', () {
      CloakScan parse(String raw) => parseCloakScan(raw, expectedHost: _host);
      expect(parse(_qr), isA<CloakPersonScan>());
      final tag = parse(_tagQr('012')) as CloakTagScan;
      expect(tag.eventId, _event);
      expect(tag.use, CloakTagUse.item);
      expect(tag.tag, (tagNumber: '012', code: _code));
      final stub = parse(_stubQr('012')) as CloakTagScan;
      expect(stub.use, CloakTagUse.stub);
      expect(stub.tag, (tagNumber: '012', code: _stubCode));
      for (final bad in [
        '012',
        'https://example.com/cloak-tag?e=$_event&n=012&u=item&k=$_code',
        'https://$_host/cloak-tag?e=$_event&n=012&u=item',
        'https://$_host/cloak-tag?e=$_event&n=12&u=item&k=$_code',
        'https://$_host/cloak-tag?e=$_event&n=0x1&u=item&k=$_code',
        'https://$_host/cloak-tag?n=012&k=$_code',
        'https://$_host/cloak-tag?e=%FF&n=012&u=item&k=$_code',
        'https://$_host/cloak-tag?e=$_event&n=012&k=$_code',
        'https://$_host/cloak-tag?e=$_event&n=012&u=other&k=$_code',
        'https://$_host/reception?eventId=$_event',
        'ftp://$_host/cloak-tag?e=$_event&n=012&u=item&k=$_code',
      ]) {
        expect(parse(bad), isA<CloakUnknownScan>(), reason: bad);
      }
      expect(cloakTagLabel(' ７ '), '007');
      expect(cloakTagLabel('0012'), '012');
      expect(cloakTagLabel('1000'), '1000');
    });

    test('参加者が自分のスマートフォンで開いた場合は、固定の案内だけを表示する', () {
      for (final url in [_tagQr('001'), _stubQr('001')]) {
        expect(resolveRoute(Uri.parse(url)), isA<CloakTagInfoPage>());
      }
    });

    test('PNG: QRの内容どおりの白黒画像になり、何度作っても同じ', () {
      final url = _tagQr('001');
      final png = buildCloakTagPng(url, scale: 3);
      expect(png, buildCloakTagPng(url, scale: 3));
      expect(png, isNot(buildCloakTagPng(_tagQr('002'), scale: 3)));
      final data = ByteData.sublistView(png);
      final size = data.getUint32(16);
      final qr = QrImage(
        QrCode.fromData(data: url, errorCorrectLevel: QrErrorCorrectLevel.M),
      );
      expect(size, (qr.moduleCount + 8) * 3);
      final length = data.getUint32(33);
      final raw = const ZLibDecoder().decodeBytes(png.sublist(41, 41 + length));
      final stride = (size + 7) ~/ 8 + 1;
      bool dark(int x, int y) =>
          raw[y * stride + 1 + (x >> 3)] & (0x80 >> (x & 7)) == 0;
      for (var row = -4; row < qr.moduleCount + 4; row++) {
        for (var col = -4; col < qr.moduleCount + 4; col++) {
          final inside =
              row >= 0 &&
              col >= 0 &&
              row < qr.moduleCount &&
              col < qr.moduleCount;
          expect(
            dark((col + 4) * 3 + 1, (row + 4) * 3 + 1),
            inside && qr.isDark(row, col),
          );
        }
      }
    });

    test('PDF: A4に1ページ5組。取付用と控えは、同じ番号で違うQRになる', () async {
      final tags = [
        for (var i = 1; i <= 12; i++)
          (
            tagNumber: '$i'.padLeft(3, '0'),
            itemUrl: _tagQr('$i'.padLeft(3, '0')),
            stubUrl: _stubQr('$i'.padLeft(3, '0')),
          ),
      ];
      final pdf = await buildCloakTagPdf(eventName: '架空イベント', tags: tags);
      expect(
        pdf,
        await buildCloakTagPdf(eventName: '架空イベント', tags: tags),
        reason: '再印刷しても同じ',
      );
      final text = latin1.decode(pdf);
      expect(text, startsWith('%PDF-1.6'));
      expect(text, contains('/Count 3 '));
      expect('/MediaBox [0 0 595.276 841.890]'.allMatches(text).length, 3);
      // 相互参照表の位置が、実際のオブジェクトの位置と一致する
      final offsets = RegExp(
        r'^(\d{10}) 00000 n $',
        multiLine: true,
      ).allMatches(text).map((m) => int.parse(m.group(1)!)).toList();
      for (final (i, offset) in offsets.indexed) {
        expect(text.substring(offset), startsWith('${i + 1} 0 obj\n'));
      }
      final contents = RegExp(r'/Contents (\d+) 0 R').allMatches(text).map((m) {
        final start = offsets[int.parse(m.group(1)!) - 1];
        final from = text.indexOf('stream\n', start) + 7;
        return latin1.decode(
          const ZLibDecoder().decodeBytes(
            pdf.sublist(from, text.indexOf('\nendstream', from)),
          ),
        );
      }).toList();
      expect(contents.length, 3);
      for (final (index, t) in tags.indexed) {
        final page = contents[index ~/ 5];
        expect('(${t.tagNumber}) Tj'.allMatches(page).length, 2);
        for (final use in CloakTagUse.values) {
          expect('/Q${index % 5}${use.name} Do'.allMatches(page).length, 1);
        }
      }
      expect('/Subtype /Form'.allMatches(text).length, 24);
    });
  });

  group('番号札の発行・印刷', () {
    Map<String, dynamic> issued(int from, int to) => {
      'eventName': '架空/イベント',
      'tagRanges': [
        {'from': 1, 'to': to},
      ],
      'tags': [
        for (var i = from; i <= to; i++)
          {
            'tagNumber': '$i'.padLeft(3, '0'),
            'itemUrl': _tagQr('$i'.padLeft(3, '0')),
            'stubUrl': _stubQr('$i'.padLeft(3, '0')),
          },
      ],
    };

    testWidgets('範囲を確認して発行し、PDF・ZIP・PNGの保存とURLのコピーができる。不正な範囲は送らない', (
      tester,
    ) async {
      final server = _Server(canManage: true)
        ..on['issueConfirmedCloakTags'] = ((d) =>
            _Server.ok(issued(d['from'] as int, d['to'] as int)))
        ..on['getConfirmedCloakTags'] = (d) =>
            _Server.ok(issued(d['from'] as int, d['to'] as int));
      final saved = <(String, String, List<int>)>[];
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.binding.setSurfaceSize(const Size(360, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: CloakTagsPage(
            operations: server.operations,
            ranges: const [],
            save: (bytes, name, type) => saved.add((name, type, bytes)),
          ),
        ),
      );
      for (final (from, to) in [('0', '5'), ('6', '5'), ('1', '10000')]) {
        await tester.enterText(find.byKey(const Key('cloak-tag-from')), from);
        await tester.enterText(find.byKey(const Key('cloak-tag-to')), to);
        await _tap(tester, 'cloak-issue');
        expect(find.textContaining('番号は1〜9999の整数'), findsOneWidget);
      }
      await tester.enterText(find.byKey(const Key('cloak-tag-from')), '1');
      await tester.enterText(find.byKey(const Key('cloak-tag-to')), '6');
      await _tap(tester, 'cloak-issue');
      expect(server.calls, isEmpty, reason: '確認するまで発行しない');
      await _tap(tester, 'cloak-issue-ok');
      expect(server.of('issueConfirmedCloakTags').single, {
        'eventId': _event,
        'from': 1,
        'to': 6,
      });
      expect(find.text('発行済み：001〜006（6組）'), findsOneWidget);
      expect(find.textContaining('A4で2ページ'), findsOneWidget);
      await _tap(tester, 'cloak-tags-pdf');
      await _tap(tester, 'cloak-tags-zip');
      await _tap(tester, 'cloak-png-002-item');
      await _tap(tester, 'cloak-png-002-stub');
      await _tap(tester, 'cloak-copy-002-item');
      expect(copied, _tagQr('002'));
      await _tap(tester, 'cloak-copy-002-stub');
      expect(copied, _stubQr('002'));
      expect(saved.map((s) => (s.$1, s.$2)), [
        ('クローク番号札_001-006_架空_イベント.pdf', 'application/pdf'),
        ('クローク番号札QR_001-006_架空_イベント.zip', 'application/zip'),
        ('クローク番号札QR_002_預かり品取付用.png', 'image/png'),
        ('クローク番号札QR_002_お客様控え.png', 'image/png'),
      ]);
      final zip = ZipDecoder().decodeBytes(saved[1].$3);
      expect(zip.files.map((f) => f.name), [
        for (var i = 1; i <= 6; i++)
          for (final use in ['預かり品取付用', 'お客様控え']) '00${i}_$use.png',
      ]);
      expect(zip.findFile('002_預かり品取付用.png')!.content, saved[2].$3);
      expect(zip.findFile('002_お客様控え.png')!.content, saved[3].$3);
      expect(saved[2].$3, isNot(saved[3].$3));
      await _tap(tester, 'cloak-show-tags');
      expect(server.of('getConfirmedCloakTags').length, 1);
      await _tap(tester, 'cloak-png-002-item');
      expect(saved.last.$3, saved[2].$3, reason: '再印刷でも同じQR');
      expect(tester.takeException(), isNull);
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

    testWidgets('参加者のQR→番号札のQR→種別→確定。番号の入力は不要。続けて同じ参加者の品を預かれる', (tester) async {
      final server = _Server()..on['depositConfirmedCloakItems'] = accepted;
      final scan = await _openCounter(tester, server, CloakCounterMode.deposit);
      expect(_stepText(tester), '参加者のQRを読み取る');
      for (final (raw, message) in [
        ('https://example.com/', 'クロークで使えるQRではありません'),
        (_qr.replaceFirst(_event, 'ev-other'), '別のイベントの参加者QR'),
        (_tagQr('012'), 'これは番号札のQRです'),
      ]) {
        scan(raw);
        await tester.pump();
        expect(find.textContaining(message), findsOneWidget);
      }
      expect(server.calls, isEmpty);

      scan(_qr);
      scan(_qr);
      await tester.pumpAndSettle();
      expect(server.of('lookupConfirmedCloak'), [
        {'eventId': _event, 'participantId': 'p1', 'publicId': _publicId},
      ]);
      expect(find.text('架空 花子 様'), findsOneWidget);
      expect(find.textContaining('第1部'), findsOneWidget);
      expect(_stepText(tester), '預かり品取付用のQRを読み取る');
      expect(find.byType(TextField), findsNothing, reason: '通常の操作に入力欄は無い');

      scan(_qr);
      await tester.pump();
      expect(
        find.byKey(const Key('cloak-scan-message')),
        findsNothing,
        reason: '読み取ったばかりの参加者QRが写っていても、間違いとして扱わない',
      );
      scan(_qr.replaceFirst('p1', 'p2'));
      await tester.pump();
      expect(find.textContaining('これは参加者のQRです'), findsOneWidget);
      scan(_tagQr('012', event: 'ev-other'));
      await tester.pump();
      expect(find.textContaining('別のイベントの番号札'), findsOneWidget);
      scan(_stubQr('012'));
      await tester.pump();
      expect(find.textContaining('これは「お客様控え」の番号札です'), findsOneWidget);
      expect(server.of('lookupConfirmedCloak').length, 1);

      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      expect(server.of('lookupConfirmedCloak').last, {
        'eventId': _event,
        'tagNumber': '012',
        'tagCode': _code,
        'forDeposit': true,
      });
      expect(
        tester.widget<Text>(find.byKey(const Key('cloak-number'))).data,
        '012',
      );
      await _tap(tester, 'cloak-deposit');
      expect(find.textContaining('種別を選んで'), findsWidgets);
      expect(server.of('depositConfirmedCloakItems'), isEmpty);
      await tester.tap(find.widgetWithText(ChoiceChip, 'コート'));
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-deposit');
      final sent = server.of('depositConfirmedCloakItems').single;
      expect(sent.remove('operationId'), matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(sent, {
        'eventId': _event,
        'participantId': 'p1',
        'publicId': _publicId,
        'items': [
          {'tagNumber': '012', 'tagCode': _code, 'itemTypeId': 'type-b'},
        ],
      });
      expect(find.text('預かりました'), findsOneWidget);
      expect(find.text('保管中 3 / 上限 60'), findsOneWidget);
      expect(find.byKey(const Key('cloak-deposit')), findsNothing);
      expect(server.operations.pending, isNull);

      await _tap(tester, 'cloak-another');
      expect(_stepText(tester), '預かり品取付用のQRを読み取る');
      expect(find.textContaining('預かり中：012'), findsOneWidget);
      scan(_tagQr('013'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'ベビーカー'));
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-deposit');
      expect(
        server.of('depositConfirmedCloakItems').last['participantId'],
        'p1',
      );
      await _tap(tester, 'cloak-next');
      expect(_stepText(tester), '参加者のQRを読み取る');
      expect(find.text('架空 花子 様'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('小さい画面でも表示が崩れない。両方の公演に参加する人は公演を選ぶ。資格のない人は預かれない', (
      tester,
    ) async {
      final server = _Server()
        ..programCount = 2
        ..on['depositConfirmedCloakItems'] = accepted;
      const small = Size(320, 568);
      var scan = await _openCounter(
        tester,
        server,
        CloakCounterMode.deposit,
        size: small,
      );
      scan(_qr);
      await tester.pumpAndSettle();
      scan(_tagQr('012', event: 'ev-other'));
      await tester.pumpAndSettle();
      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'コート'));
      await tester.tap(find.widgetWithText(ChoiceChip, 'コート'));
      await _tap(tester, 'cloak-deposit');
      expect(server.of('depositConfirmedCloakItems'), isEmpty);
      expect(find.textContaining('どの公演で預かるか'), findsOneWidget);
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, '第2部'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, '第2部'));
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-deposit');
      expect(
        server.of('depositConfirmedCloakItems').single['programId'],
        'part-2',
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      scan = await _openCounter(
        tester,
        _Server()..canDeposit = false,
        CloakCounterMode.deposit,
        size: small,
      );
      scan(_qr);
      await tester.pumpAndSettle();
      expect(find.textContaining('有効な参加資格がない'), findsOneWidget);
      expect(_stepText(tester), '参加者のQRを読み取る');
      expect(tester.takeException(), isNull);
    });

    testWidgets('使用済み・未発行の番号札は、読み取った時点で理由を表示して止まる。押すまで問い合わせを繰り返さない', (
      tester,
    ) async {
      final server = _Server();
      final scan = await _openCounter(tester, server, CloakCounterMode.deposit);
      scan(_qr);
      await tester.pumpAndSettle();
      server.on['lookupConfirmedCloak'] = (_) => _Server.refuse(
        'ALREADY_EXISTS',
        'tag-in-use',
        '管理番号 012 は使用済みです。別の番号札を使ってください。',
        http400: 409,
      );
      for (var i = 0; i < 3; i++) {
        scan(_tagQr('012'));
        await tester.pumpAndSettle();
      }
      expect(find.textContaining('012 は使用済み'), findsOneWidget);
      expect(server.of('lookupConfirmedCloak').length, 2);
      expect(_stepText(tester), '預かり品取付用のQRを読み取る');
      server.on.clear();
      await _tap(tester, 'cloak-resume');
      scan(_tagQr('013'));
      await tester.pumpAndSettle();
      expect(find.text('013 で預かる'), findsOneWidget);
    });

    testWidgets('QRが読めない場合だけ番号を入力できる。参加者QRがない場合は氏名で探せる', (tester) async {
      final server = _Server()
        ..on['depositConfirmedCloakItems'] = accepted
        ..on['searchConfirmedParticipants'] = (_) => _Server.ok({
          'total': 1,
          'truncated': false,
          'results': [
            {'participantId': 'p1', 'name': '架空 花子', 'programs': <Object>[]},
          ],
        });
      await _openCounter(tester, server, CloakCounterMode.deposit);
      await _tap(tester, 'cloak-find-participant');
      await tester.enterText(find.byKey(const Key('cloak-search')), '花子');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(find.text('架空 花子'));
      await tester.pumpAndSettle();
      await _typeNumber(tester, '12');
      expect(find.textContaining('番号を手入力しました'), findsOneWidget);
      expect(server.of('lookupConfirmedCloak').last, {
        'eventId': _event,
        'tagNumber': '012',
        'forDeposit': true,
      });
      await tester.tap(find.widgetWithText(ChoiceChip, 'コート'));
      await _tap(tester, 'cloak-deposit');
      final sent = server.of('depositConfirmedCloakItems').single;
      expect(sent.containsKey('publicId'), false);
      expect(sent['items'], [
        {'tagNumber': '012', 'itemTypeId': 'type-b'},
      ]);
    });

    testWidgets('確定時に上限・重複で拒否されたら、理由を表示して番号札を読み直せる', (tester) async {
      final server = _Server()
        ..on['depositConfirmedCloakItems'] = (_) => _Server.refuse(
          'FAILED_PRECONDITION',
          'capacity-reached',
          '保管上限(60点)に達しているため、預かれません。',
        );
      final scan = await _openCounter(tester, server, CloakCounterMode.deposit);
      scan(_qr);
      await tester.pumpAndSettle();
      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'コート'));
      await _tap(tester, 'cloak-deposit');
      expect(find.textContaining('保管上限(60点)に達している'), findsOneWidget);
      await _tap(tester, 'cloak-deposit');
      expect(
        server
            .of('depositConfirmedCloakItems')
            .map((d) => d['operationId'])
            .toSet()
            .length,
        2,
        reason: '拒否が確定した後の操作は、新しい操作として送る',
      );
      await _tap(tester, 'cloak-rescan-tag');
      expect(find.text('架空 花子 様'), findsOneWidget, reason: '参加者は読み直さなくてよい');
      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      expect(find.text('012 で預かる'), findsOneWidget);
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
      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'コート'));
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
          items: [(tagNumber: '099', tagCode: null, itemTypeId: 'type-a')],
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
      expect(reopened.pending!.label, '預かり 番号 012');
      mode = 'ok';
      await _tap(tester, 'cloak-resend');
      expect(find.text('預かりました'), findsOneWidget);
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
    testWidgets('半券→品物の番号札→参加者QR→確定。番号札が一致しなければ先へ進めない', (tester) async {
      final server = _Server()
        ..items = [_item('012'), _item('013')]
        ..on['returnConfirmedCloakItem'] = _returned;
      final scan = await _openCounter(
        tester,
        server,
        CloakCounterMode.giveBack,
        size: const Size(320, 700),
      );
      expect(_stepText(tester), 'お客様控えのQRを読み取る');
      scan(_qr);
      await tester.pump();
      expect(find.textContaining('これは参加者のQRです'), findsOneWidget);
      scan(_tagQr('012'));
      await tester.pump();
      expect(find.textContaining('これは「預かり品取付用」の番号札です'), findsOneWidget);
      expect(server.calls, isEmpty);
      scan(_stubQr('012'));
      scan(_stubQr('012'));
      await tester.pumpAndSettle();
      expect(server.of('lookupConfirmedCloak'), [
        {'eventId': _event, 'tagNumber': '012', 'tagCode': _stubCode},
      ]);
      expect(find.text('架空 花子 様'), findsOneWidget);
      expect(find.textContaining('ほかに 013 も'), findsOneWidget);
      scan(_stubQr('012'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('cloak-scan-item')),
        findsOneWidget,
        reason: '半券が写り続けていても、2枚目として読まない',
      );
      await _tap(tester, 'cloak-scan-item');
      expect(_stepText(tester), '預かり品取付用のQRを読み取る');
      scan(_stubQr('012'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('これは「お客様控え」の番号札です'),
        findsOneWidget,
        reason: '同じ札の2回読みでは進まない',
      );
      expect(find.byKey(const Key('cloak-return')), findsNothing);
      scan(_tagQr('013'));
      await tester.pumpAndSettle();
      expect(find.textContaining('番号が一致しません'), findsOneWidget);
      expect(find.textContaining('返却しないで'), findsOneWidget);
      expect(_stepText(tester), '預かり品取付用のQRを読み取る');
      expect(find.byKey(const Key('cloak-return')), findsNothing);
      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      expect(_stepText(tester), '参加者のQRを読み取る');
      scan(_tagQr('012'));
      await tester.pump();
      expect(find.byKey(const Key('cloak-scan-message')), findsNothing);
      scan(_qr.replaceFirst('p1', 'p2'));
      await tester.pumpAndSettle();
      expect(find.textContaining('預けた参加者のQRではありません'), findsOneWidget);
      scan(_qr);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cloak-check-identity')), findsNothing);
      await _tap(tester, 'cloak-return');
      expect(
        server.of('returnConfirmedCloakItem').single..remove('operationId'),
        {
          'eventId': _event,
          'stubTag': {'tagNumber': '012', 'tagCode': _stubCode},
          'itemTag': {'tagNumber': '012', 'tagCode': _code},
          'participantId': 'p1',
          'publicId': _publicId,
          'expectedSequence': 1,
        },
      );
      expect(find.text('返却しました'), findsOneWidget);
      expect(find.byKey(const Key('cloak-another')), findsNothing);
      await _tap(tester, 'cloak-next');
      expect(_stepText(tester), 'お客様控えのQRを読み取る');
      expect(tester.takeException(), isNull);
    });

    testWidgets('参加者QRがない場合は本人確認が必須。QR破損時の手入力でも、番号の一致が必要', (tester) async {
      final server = _Server()
        ..items = [_item('012')]
        ..on['returnConfirmedCloakItem'] = _returned;
      final scan = await _openCounter(
        tester,
        server,
        CloakCounterMode.giveBack,
      );
      await _typeNumber(tester, '12');
      await _tap(tester, 'cloak-scan-item');
      await _typeNumber(tester, '13');
      expect(find.textContaining('番号が一致しません'), findsOneWidget);
      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-by-identity');
      FilledButton button() =>
          tester.widget(find.byKey(const Key('cloak-return')));
      expect(button().onPressed, isNull);
      await _tap(tester, 'cloak-check-identity');
      await _tap(tester, 'cloak-return');
      expect(
        server.of('returnConfirmedCloakItem').single..remove('operationId'),
        {
          'eventId': _event,
          'stubTag': {'tagNumber': '012'},
          'itemTag': {'tagNumber': '012', 'tagCode': _code},
          'participantId': 'p1',
          'expectedSequence': 1,
          'identityConfirmed': true,
        },
      );
    });

    testWidgets('返却済みの半券では先へ進めない。ほかの端末で先に返却された場合は理由と最新の状態を表示する', (
      tester,
    ) async {
      final server = _Server()
        ..items = [_item('012', status: 'returned', sequence: 2)];
      final scan = await _openCounter(
        tester,
        server,
        CloakCounterMode.giveBack,
      );
      scan(_stubQr('012'));
      await tester.pumpAndSettle();
      expect(find.textContaining('012 は返却済みです'), findsOneWidget);
      expect(find.byKey(const Key('cloak-scan-item')), findsNothing);
      await _tap(tester, 'cloak-next');

      server.items = [_item('012')];
      server.on['returnConfirmedCloakItem'] = (_) {
        server.items = [_item('012', status: 'returned', sequence: 2)];
        return _Server.refuse(
          'FAILED_PRECONDITION',
          'already-returned',
          'この預かり品は返却済みです。',
        );
      };
      scan(_stubQr('012'));
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-scan-item');
      scan(_tagQr('012'));
      await tester.pumpAndSettle();
      scan(_qr);
      await tester.pumpAndSettle();
      await _tap(tester, 'cloak-return');
      expect(find.text('この預かり品は返却済みです。'), findsOneWidget);
      expect(find.byKey(const Key('cloak-not-stored')), findsOneWidget);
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

    testWidgets('番号の再使用: 取消済みで未返却の番号だけに出て、未使用の確認と理由がないと送れない', (tester) async {
      final cancelled = _item(
        '012',
        status: 'cancelled',
        sequence: 2,
        extra: {'releasable': true},
      );
      final server = _Server(canManage: true)
        ..items = [cancelled]
        ..on['manageConfirmedCloakItem'] = (_) => _Server.ok({
          'storedCount': 1,
          'capacity': 60,
          'items': [
            {...cancelled, 'status': 'released', 'releasable': false},
          ],
        });
      await openItem(tester, server);
      expect(find.text('訂正する'), findsNothing);
      expect(find.text('返却を取り消す'), findsNothing);
      await tester.tap(find.text('番号を再使用できるようにする'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('cloak-reason')), '入力間違い');
      await _tap(tester, 'cloak-manage-submit');
      expect(find.textContaining('使っていないことを確認してください'), findsOneWidget);
      expect(server.of('manageConfirmedCloakItem'), isEmpty);
      await _tap(tester, 'cloak-manage-identity');
      await _tap(tester, 'cloak-manage-submit');
      expect(
        server.of('manageConfirmedCloakItem').single..remove('operationId'),
        {
          'eventId': _event,
          'action': 'release',
          'reason': '入力間違い',
          'tagNumber': '012',
          'expectedSequence': 2,
          'unusedConfirmed': true,
        },
      );

      await tester.pumpWidget(const SizedBox());
      final used = _Server(canManage: true)
        ..items = [_item('012', status: 'cancelled', sequence: 4)];
      await openItem(tester, used);
      expect(find.text('番号を再使用できるようにする'), findsNothing);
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

  testWidgets('設定: 番号札は設定の保存後に発行できる。戻っても、保存していない入力は消えない', (tester) async {
    final server = _Server(canManage: true);
    await tester.binding.setSurfaceSize(const Size(390, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(home: CloakSettingsPage(operations: server.operations)),
    );
    await tester.pumpAndSettle();
    expect(find.text('発行済み：まだありません'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('cloak-capacity')), '77');
    await _tap(tester, 'cloak-open-tags');
    expect(find.text('番号札の発行・印刷'), findsOneWidget);
    server.tagRanges = [
      {'from': 1, 'to': 60},
      {'from': 101, 'to': 101},
    ];
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('発行済み：001〜060、101（61組）'), findsOneWidget);
    expect(find.widgetWithText(TextField, '77'), findsOneWidget);

    server.revision = 0;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      MaterialApp(home: CloakSettingsPage(operations: server.operations)),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('保存してから発行'), findsOneWidget);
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
        'verification': 'qr+tag-manual',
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

    expect(
      _xml(xlsx, 'xl/worksheets/sheet3.xml'),
      contains('預かり品取付用のQR照合を省略（番号を手入力）'),
    );
    List<String> skipped(String? verification) =>
        CloakHistoryEntry.fromJson({'verification': verification}).skippedQr;
    for (final none in ['qr+tag-qr', 'qr+stub-qr+item-qr', null]) {
      expect(skipped(none), isEmpty);
    }
    expect(skipped('search+tag-qr'), ['参加者QRの照合を省略（氏名で検索）']);
    expect(skipped('identity+stub-manual+item-manual'), [
      'お客様控えのQR照合を省略（番号を手入力）',
      '預かり品取付用のQR照合を省略（番号を手入力）',
      '参加者QRの照合を省略（本人確認）',
    ]);
    expect(skipped('identity+manager'), ['番号札・参加者のQR照合を省略（本人確認）']);

    final csv = buildCloakCsv(settings: settings, board: board);
    expect(csv.take(3), [0xEF, 0xBB, 0xBF]);
    final lines = utf8.decode(csv.skip(3).toList()).split('\r\n');
    expect(lines.first, '管理番号,状態,種別,公演,氏名,申込番号,預かり日時,返却日時,備考');
    expect(lines[1], "12,保管中,ベビーカー,第1部,'=1+1,\"R,1\",2027/02/14 10:05,,");
    expect(lines[2], contains('2027/02/14 12:10'));
    expect(lines.length, 5);
  });
}
