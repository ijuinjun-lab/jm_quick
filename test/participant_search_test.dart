// 参加者検索・正式QR表示(改修B)と、QRなし直接受付(改修C)の画面。通信は差し替える(サーバー側はEmulatorテスト)。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jm_quick/confirmed/participant_search_page.dart';
import 'package:jm_quick/confirmed/participant_search_service.dart';
import 'package:jm_quick/confirmed/reception_service.dart';

import 'confirmed_pass_reception_test.dart' show FakeReceptionService, rp;

// 1×1の白いPNG(画面の表示確認用。実際のQR画像はサーバーが当選メールと同じ方法で作る)
final _png = Uint8List.fromList(const [
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1f,
  0x15,
  0xc4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9c,
  0x63,
  0xf8,
  0xff,
  0xff,
  0x3f,
  0x00,
  0x05,
  0xfe,
  0x02,
  0xfe,
  0xa7,
  0x35,
  0x81,
  0x84,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4e,
  0x44,
  0xae,
  0x42,
  0x60,
  0x82,
]);

SearchHit _hit(
  String id,
  String name, {
  String ref = '',
  bool checkedIn = false,
  bool revoked = false,
}) => SearchHit(
  participantId: id,
  name: name,
  kana: 'かくう',
  sourceReference: ref,
  email: '$id@example.invalid',
  importSequence: 1,
  programs: revoked
      ? const []
      : [
          SearchProgram(
            programId: 'alpha',
            name: '譲渡会',
            timeText: '10:30-11:10',
            plannedCount: 2,
            checkedIn: checkedIn,
          ),
        ],
);

class _FakeSearch implements ParticipantSearchService {
  _FakeSearch(this.hits);
  List<SearchHit> hits;
  final queries = <String>[];
  final cards = <String>[];
  Completer<void>? slow;
  ReceptionException? cardError;

  @override
  Future<SearchResult> search({
    required String eventId,
    required String query,
  }) async {
    queries.add(query);
    final gate = slow;
    if (gate != null && query == 'slow') await gate.future;
    final found = hits
        .where(
          (h) => h.name.contains(query) || h.sourceReference.contains(query),
        )
        .toList();
    return SearchResult(total: found.length, hits: found, truncated: false);
  }

  @override
  Future<ParticipantCard> card({
    required String eventId,
    required String participantId,
  }) async {
    cards.add(participantId);
    if (cardError != null) throw cardError!;
    final hit = hits.firstWhere((h) => h.participantId == participantId);
    return ParticipantCard(
      participantId: participantId,
      publicId: 'pub_${participantId}0123456789012345678',
      view: ReceptionView(
        eventName: '架空イベント',
        participantName: hit.name,
        programs: [
          rp(
            'alpha',
            '譲渡会',
            2,
            time: '10:30-11:10',
            checkedIn: hit.programs.first.checkedIn,
          ),
        ],
      ),
      kana: hit.kana,
      sourceReference: hit.sourceReference,
      email: hit.email,
      qrPayload:
          'https://app.invalid/reception?eventId=ev1&participantId=$participantId&publicId=pub_x',
      qrPng: _png,
    );
  }

  final testChanges = <(String, bool)>[];

  @override
  Future<void> setTestParticipant({
    required String eventId,
    required String participantId,
    required bool isTest,
  }) async {
    testChanges.add((participantId, isTest));
  }
}

Future<void> _pumpPage(
  WidgetTester tester,
  _FakeSearch search,
  FakeReceptionService reception, {
  double width = 390,
}) async {
  tester.view.physicalSize = Size(width, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: ParticipantSearchPage(
        eventId: 'ev1',
        service: search,
        receptionService: reception,
        debounce: Duration.zero,
      ),
    ),
  );
}

void main() {
  testWidgets('入力するとすぐ候補が出て、同姓同名は申込番号・メールで見分けられる。1件ならEnterで開ける', (
    tester,
  ) async {
    final search = _FakeSearch([
      _hit('p1', '山田 花子', ref: 'R1001'),
      _hit('p2', '山田 花子', ref: 'R1002'),
      _hit('p3', '佐藤 一郎', ref: 'R2001'),
    ]);
    await _pumpPage(tester, search, FakeReceptionService(programs: []));
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      '山田',
    );
    await tester.pumpAndSettle();
    expect(find.text('2名が該当'), findsOneWidget);
    expect(find.textContaining('申込番号 R1001'), findsOneWidget);
    expect(find.textContaining('申込番号 R1002'), findsOneWidget);
    expect(find.textContaining('p1@example.invalid'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      'R2001',
    );
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(search.cards, ['p3']);
    expect(find.text('佐藤 一郎 様'), findsOneWidget);
    expect(find.byKey(const Key('participant-qr-image')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('古い検索の結果が後から届いても、最新の入力の結果を上書きしない', (tester) async {
    final search = _FakeSearch([_hit('p1', 'slow'), _hit('p3', '佐藤 一郎')])
      ..slow = Completer<void>();
    await _pumpPage(tester, search, FakeReceptionService(programs: []));
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      'slow',
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      '佐藤',
    );
    await tester.pumpAndSettle();
    search.slow!.complete();
    await tester.pumpAndSettle();
    expect(find.text('佐藤 一郎'), findsOneWidget);
    expect(find.text('slow'), findsNothing);
  });

  testWidgets('受付状態・資格なしを候補で区別して表示する', (tester) async {
    final search = _FakeSearch([
      _hit('p1', '受付済の人', checkedIn: true),
      _hit('p2', '未受付の人'),
      _hit('p3', '取消の人', revoked: true),
    ]);
    await _pumpPage(
      tester,
      search,
      FakeReceptionService(programs: []),
      width: 1200,
    );
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      'の人',
    );
    await tester.pumpAndSettle();
    expect(find.text('受付済み'), findsOneWidget);
    expect(find.text('未受付'), findsOneWidget);
    expect(find.text('有効な参加資格なし'), findsOneWidget);
  });

  testWidgets('QRなし直接受付: 詳細画面からそのまま受付でき、QR側の表示も受付済みに変わる(読み込みの通信は1回だけ)', (
    tester,
  ) async {
    final search = _FakeSearch([_hit('p1', '山田 花子', ref: 'R1001')]);
    final reception = FakeReceptionService(
      programs: [rp('alpha', '譲渡会', 2, time: '10:30-11:10')],
    );
    await _pumpPage(tester, search, reception);
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      '山田',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('participant-hit-p1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('未受付'), findsWidgets);
    await tester.tap(find.text('この端末で受付'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('受付する'));
    await tester.tap(find.text('受付する'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('受付する'),
      ),
    );
    await tester.pumpAndSettle();
    expect(reception.checkIns, [
      {'programId': 'alpha', 'attendedCount': 2},
    ]);
    expect(reception.viewCalls, 0, reason: 'cardで取得済みの内容を使い、受付画面の読み込みを重ねない');
    expect(find.text('受付済み'), findsOneWidget);
    await tester.tap(find.text('QRを表示'));
    await tester.pumpAndSettle();
    expect(find.textContaining('予定2名　受付済み'), findsOneWidget);
    // 戻ると同じ検索語で候補を読み直す(受付状態を反映)
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      search.queries.where((q) => q == '山田').length,
      greaterThanOrEqualTo(2),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('広い画面(PC・タブレット)ではQRと受付を並べて表示する', (tester) async {
    final search = _FakeSearch([_hit('p1', '山田 花子')]);
    await _pumpPage(
      tester,
      search,
      FakeReceptionService(programs: [rp('alpha', '譲渡会', 2)]),
      width: 1280,
    );
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      '山田',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('participant-hit-p1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('participant-detail-mode')), findsNothing);
    expect(find.byKey(const Key('participant-qr-image')), findsOneWidget);
    expect(find.text('受付する'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('受付できない参加者(全取消など)は理由を表示し、QRも受付も出さない', (tester) async {
    final search = _FakeSearch(
      [_hit('p1', '取消の人', revoked: true)],
    )..cardError = const ReceptionException('この参加証は受付できません。', notAllowed: true);
    await _pumpPage(tester, search, FakeReceptionService(programs: []));
    await tester.enterText(
      find.byKey(const Key('participant-search-field')),
      '取消',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('participant-hit-p1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('participant-detail-error')), findsOneWidget);
    expect(find.byKey(const Key('participant-qr-image')), findsNothing);
  });

  testWidgets('社内テスト参加者の指定はイベント管理者だけに表示し、切り替えるとサーバーへ送って読み直す', (tester) async {
    for (final manager in [false, true]) {
      final search = _FakeSearch([_hit('p1', '山田 花子')]);
      tester.view.physicalSize = const Size(390, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: ParticipantDetailPage(
            key: ValueKey(manager), // 繰り返しごとに新しい画面として作る
            eventId: 'ev1',
            participantId: 'p1',
            service: search,
            receptionService: FakeReceptionService(programs: []),
            canManageTests: manager,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final toggle = find.byKey(const Key('participant-test-switch'));
      expect(toggle, manager ? findsOneWidget : findsNothing);
      if (manager) {
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(search.testChanges, [('p1', true)]);
        expect(search.cards.length, 2, reason: '切り替え後に最新の状態を読み直す');
      }
    }
  });

  test('画面は個人情報を端末に保存せず、Firestoreを直接読まない', () {
    for (final path in [
      'lib/confirmed/participant_search_page.dart',
      'lib/confirmed/participant_search_service.dart',
    ]) {
      final source = File(path).readAsStringSync();
      for (final forbidden in [
        'localStorage',
        'sessionStorage',
        'SharedPreferences',
        'cloud_firestore',
        'snapshots(',
        'debugPrint(',
        'print(',
      ]) {
        expect(
          source.contains(forbidden),
          isFalse,
          reason: '$path: $forbidden',
        );
      }
    }
  });
}
