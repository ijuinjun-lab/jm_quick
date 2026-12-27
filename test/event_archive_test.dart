// イベントのアーカイブ・復元・テストイベントの区分の画面。通信はすべて差し替え(外部通信0)。データはすべて架空。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jm_quick/confirmed/access_role.dart';
import 'package:jm_quick/confirmed/assignment_pages.dart';
import 'package:jm_quick/confirmed/assignment_service.dart';
import 'package:jm_quick/confirmed/attendance_report_service.dart';
import 'package:jm_quick/confirmed/broadcast_page.dart';
import 'package:jm_quick/confirmed/cloak_page.dart';
import 'package:jm_quick/confirmed/cloak_service.dart';
import 'package:jm_quick/confirmed/confirmed_event_list_page.dart';
import 'package:jm_quick/confirmed/console_page.dart';
import 'package:jm_quick/confirmed/delivery_confirmation_page.dart';
import 'package:jm_quick/confirmed/delivery_confirmation_service.dart';
import 'package:jm_quick/confirmed/event_archive.dart';
import 'package:jm_quick/confirmed/event_archive_page.dart';
import 'package:jm_quick/confirmed/event_archive_service.dart';
import 'package:jm_quick/confirmed/event_list_service.dart';
import 'package:jm_quick/confirmed/event_settings_page.dart';
import 'package:jm_quick/confirmed/event_settings_service.dart';
import 'package:jm_quick/confirmed/import_service.dart';
import 'package:jm_quick/confirmed/participant_search_page.dart';
import 'package:jm_quick/confirmed/participant_search_service.dart';
import 'package:jm_quick/confirmed/qualification_change_dialog.dart';
import 'package:jm_quick/confirmed/reception_service.dart';
import 'package:jm_quick/confirmed/reception_staff_key_service.dart';
import 'package:jm_quick/confirmed/test_mail_page.dart';
import 'package:jm_quick/confirmed/walk_in_storage.dart';
import 'package:jm_quick/confirmed/winner_mail_service.dart';
import 'package:jm_quick/confirmed/winner_send_job_page.dart';
import 'package:jm_quick/confirmed/winner_send_page.dart';
import 'package:jm_quick/confirmed/winner_send_service.dart';

import 'app_check_fake.dart';
import 'confirmed_auth_test.dart' show FakeAccessService, FakeAuthClient;

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const _refusal = {
  'error': {
    'status': 'FAILED_PRECONDITION',
    'message': eventArchivedMessage,
    'details': {'code': eventArchivedCode},
  },
};

/// サーバーの代わり。1件のイベント(ev1)の状態を持ち、呼ばれたAPIを記録する。
class _Server {
  _Server({this.archived = false, this.isTest = false});
  bool archived;
  bool isTest;
  int sequence = 0;
  List<Map<String, dynamic>> blockers = [];
  List<Map<String, dynamic>> history = [];
  List<Map<String, dynamic>> others = [];
  final calls = <(String, Map<String, dynamic>)>[];
  final Map<String, http.Response Function(Map<String, dynamic>)> on = {};
  final auth = FakeAuthClient(signedIn: true);

  static http.Response json(Object body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
  static http.Response ok(Map<String, dynamic> result) =>
      json({'result': result});
  static http.Response refuse(String status, String code, String message) =>
      json({
        'error': {
          'status': status,
          'message': message,
          'details': {'code': code},
        },
      }, 400);

  Iterable<String> get names => calls.map((c) => c.$1);
  Map<String, dynamic> get flags => {
    if (archived) ...{
      'archived': true,
      'archivedAt': '2027-01-05T03:04:05.000Z',
      'archivedByEmail': 'admin@example.invalid',
    },
    if (isTest) 'isTestEvent': true,
  };
  Map<String, dynamic> get event => {
    'eventId': 'ev1',
    'eventName': '架空イベント',
    'startAt': '2026-11-01T01:00:00.000Z',
    'venue': '架空会場',
    'flow': 'confirmed',
    ...flags,
  };
  Map<String, dynamic> get _status => {
    ...event,
    'archived': archived,
    'isTestEvent': isTest,
    'sequence': sequence,
    'blockers': blockers,
    'history': history,
  };
  void _record(String action) {
    sequence += 1;
    history.insert(0, {
      'sequence': sequence,
      'action': action,
      'at': '2027-01-05T03:04:05.000Z',
      'byEmail': 'admin@example.invalid',
    });
  }

  Map<String, dynamic> _reply(String name, Map<String, dynamic> data) {
    switch (name) {
      case 'getConfirmedEventArchiveStatus':
        return _status;
      case 'archiveConfirmedEvent':
        archived = true;
        _record('archived');
        return _status;
      case 'restoreConfirmedEvent':
        archived = false;
        _record('restored');
        return _status;
      case 'setConfirmedEventCategory':
        isTest = data['isTestEvent'] as bool;
        _record(isTest ? 'marked-test' : 'marked-normal');
        return _status;
      case 'listLegacyEvents':
        return {
          'events': [event, ...others],
        };
      case 'getConfirmedEventSummary':
        return {...event, 'programs': const []};
      case 'getConfirmedCloakSettings':
        return {
          'eventName': '架空イベント',
          'enabled': true,
          'capacity': 60,
          'itemTypes': [
            {'itemTypeId': 't1', 'name': 'ベビーカー'},
          ],
          'programs': const [],
          'revision': 2,
          'storedCount': 0,
          'returnedCount': 1,
          'activity': 2,
          'tagRanges': [
            {'from': 1, 'to': 60},
          ],
          'canManage': true,
        };
      case 'lookupConfirmedCloak':
        return {
          'participant': {'participantId': 'p1', 'name': '架空 太郎'},
          'items': [_cloakItem],
          'tagNumber': '001',
          'capacity': 60,
        };
      case 'getConfirmedCloakHistory':
        return {'history': const []};
      case 'getConfirmedEventSettings':
        return {
          'settings': {
            'eventName': '架空イベント',
            'startAt': '2026-11-01T01:00:00.000Z',
            'venue': '架空会場',
          },
          'sentMail': {'sentCount': 3},
        };
      case 'searchConfirmedParticipants':
        return {
          'total': 1,
          'truncated': false,
          'results': [
            {
              'participantId': 'p1',
              'name': '架空 太郎',
              'programs': [_program],
            },
          ],
        };
      case 'getConfirmedParticipantCard':
        return {
          'participantId': 'p1',
          'publicId': 'pub1',
          'eventName': '架空イベント',
          'participantName': '架空 太郎',
          'programs': [_program],
          'qrPngBase64': _png,
        };
      case 'listConfirmedWinnerMailBatches':
        return {
          'eventId': 'ev1',
          'eventName': '架空イベント',
          'template': {'version': 1, 'ready': true},
          'batches': [
            {
              'batchId': 'b1',
              'sequence': 1,
              'label': '第1回取込',
              'status': 'committed',
              'targetCount': 3,
              'canCreateJob': true,
              'mail': {'subject': '当選のお知らせ', 'templateVersion': 1},
            },
            {
              'batchId': 'b2',
              'sequence': 2,
              'label': '第2回取込',
              'status': 'committed',
              'targetCount': 3,
              'canCreateJob': false,
              'blockedReasons': ['job-exists'],
              'job': _job,
            },
          ],
        };
      case 'getConfirmedWinnerMailJob':
        return {'job': _job, 'items': const []};
      case 'getConfirmedBroadcastSettings':
        return {
          'recipients': [
            {
              'participantId': 'p1',
              'name': '架空 太郎',
              'email': 'p1@example.invalid',
              'programs': const [],
            },
          ],
          'history': [
            {
              'jobId': 'broadcast-1',
              'subject': 'お礼',
              'createdAt': '2026-11-02',
              'createdBy': 'admin',
              'targetCount': 1,
              'sentCount': 0,
              'failedCount': 1,
              'unknownCount': 0,
            },
          ],
        };
      case 'listConfirmedBroadcastSchedules':
        return {
          'schedules': [
            {
              'scheduleId': 's1',
              'status': 'failed',
              'sendAt': '2026-11-02T00:00:00.000Z',
              'subject': '予約したお礼',
              'targetMode': 'fixed',
              'targetCountAtApproval': 1,
              'revision': 1,
              'jobId': 'broadcast-1',
              'draft': const {},
            },
          ],
        };
      case 'getConfirmedBroadcastJob':
        return {
          'job': {
            'status': 'completed',
            'subject': 'お礼',
            'body': '本文',
            'counts': {'failed': 1},
          },
          'items': [
            {'name': '架空 太郎', 'status': 'failed'},
          ],
        };
      case 'getDeliveryConfirmationSettings':
        return {
          'canManage': true,
          'policy': {
            'enabled': true,
            'version': 1,
            'recipients': [
              {
                'email': 'check@example.invalid',
                'name': '確認担当',
                'enabled': true,
                'kinds': ['normal'],
              },
            ],
          },
          'reports': [
            {
              'reportId': 'r1',
              'kind': 'normal',
              'status': 'ready',
              'subject': '配信確認',
            },
          ],
        };
      case 'getDeliveryConfirmationReport':
        return {
          'reportId': 'r1',
          'sourceJobId': 'winner-1',
          'html': '',
          'text': '確認用サンプル',
          'deliveries': [
            {
              'name': '確認担当',
              'email': 'check@example.invalid',
              'recipientKey': 'k',
              'status': 'failed',
              'attemptCount': 1,
            },
          ],
        };
      case 'getConfirmedQualificationChange':
        return {
          'name': '架空 太郎',
          'email': 'p1@example.invalid',
          'fingerprint': 'f',
          'activeQualificationCount': 1,
          'programs': [
            {'programId': 'alpha', 'name': '第1部'},
          ],
          'qualifications': [
            {'programId': 'alpha', 'slotLabel': '', 'plannedCount': 2},
          ],
          'history': [
            {
              'changedAt': '2026-10-20',
              'reason': '本人からの変更依頼',
              'changedBy': 'admin',
              'before': const [],
              'after': const [],
            },
          ],
          'deliveries': [
            {
              'status': 'unknown',
              'recoverable': true,
              'kind': 'notice',
              'id': 'd1',
            },
          ],
        };
    }
    throw StateError('このテストで想定していない呼び出し: $name');
  }

  static const _program = {
    'programId': 'alpha',
    'name': '第1部',
    'timeText': '10:00-11:00',
    'plannedCount': 2,
    'checkedIn': true,
    'attendedCount': 2,
    'checkedInAt': '2026-11-01T01:05:00.000Z',
  };
  static const _cloakItem = {
    'tagNumber': '001',
    'status': 'returned',
    'sequence': 2,
    'itemTypeId': 't1',
    'itemTypeName': 'ベビーカー',
    'participantId': 'p1',
    'depositedAt': '2026-11-01T01:05:00.000Z',
    'returnedAt': '2026-11-01T03:05:00.000Z',
  };
  static const _job = {
    'jobId': 'winner-b2',
    'batchId': 'b2',
    'batchLabel': '第2回取込',
    'status': 'completed',
    'templateVersion': 1,
    'targetCount': 3,
    'counts': {'sent': 2, 'failed': 1},
    'conservation': {'consistent': true, 'completedConsistent': true},
  };

  late final http.Client client = MockClient((request) async {
    final name = request.url.path.split('/').last;
    final data = Map<String, dynamic>.from(
      (jsonDecode(request.body) as Map)['data'] as Map,
    );
    calls.add((name, data));
    final custom = on[name];
    if (custom != null) return custom(data);
    final result = _reply(name, data);
    // アーカイブ済みのとき、サーバーは閲覧系の応答に印を付ける
    return ok({...result, if (archived) 'eventArchived': true});
  });

  EventArchiveService get archiveService =>
      CallableEventArchiveService(authClient: auth, httpClient: client);
  CallableCloakService get cloak =>
      CallableCloakService(authClient: auth, httpClient: client);
  CallableWinnerSendService get send =>
      CallableWinnerSendService(authClient: auth, httpClient: client);
  TestMailService get mail =>
      TestMailService(auth: auth, appCheck: FakeAppCheck(), client: client);
}

/// 応答が「閲覧・出力」のAPIだけであること(functions/index.jsの許可一覧と同じ名前だけ)。
const _readOnly = {
  'getConfirmedEventArchiveStatus',
  'listLegacyEvents',
  'getConfirmedEventSummary',
  'getConfirmedCloakSettings',
  'lookupConfirmedCloak',
  'getConfirmedCloakHistory',
  'getConfirmedEventSettings',
  'searchConfirmedParticipants',
  'getConfirmedParticipantCard',
  'listConfirmedWinnerMailBatches',
  'getConfirmedWinnerMailJob',
  'getConfirmedBroadcastSettings',
  'listConfirmedBroadcastSchedules',
  'getConfirmedBroadcastJob',
  'getDeliveryConfirmationSettings',
  'getDeliveryConfirmationReport',
  'getConfirmedQualificationChange',
};

Future<void> _pump(
  WidgetTester tester,
  Widget page, {
  double width = 900,
  double height = 2400,
}) async {
  await tester.binding.setSurfaceSize(Size(width, height));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(MaterialApp(home: page));
  await tester.pumpAndSettle();
}

Widget _console(_Server server) => ConfirmedConsolePage(
  initialEventId: 'ev1',
  authClient: server.auth,
  accessService: FakeAccessService([
    const AccessCheck.granted(AccessRole.admin),
  ]),
  eventSummaryService: CallableImportService(
    authClient: server.auth,
    httpClient: server.client,
  ),
  cloakService: server.cloak,
  eventArchiveService: server.archiveService,
);

void main() {
  group('イベント一覧', () {
    ConfirmedEventListPage page(_Server server, {bool manage = true}) =>
        ConfirmedEventListPage(
          service: CallableEventListService(
            authClient: server.auth,
            httpClient: server.client,
          ),
          archiveService: manage ? server.archiveService : null,
        );
    Map<String, dynamic> event(
      String id,
      String name, [
      Map<String, dynamic> extra = const {},
    ]) => {
      'eventId': id,
      'eventName': name,
      'startAt': '2020-01-01T00:00:00.000Z',
      'venue': '架空会場',
      'flow': 'confirmed',
      ...extra,
    };

    testWidgets('最初は通常イベントだけ。名前に「テスト」を含む・開催日が過ぎただけでは分類せず、サーバーの明示の値で3つに分ける', (
      tester,
    ) async {
      final server = _Server()
        ..others = [
          event('ev2', '【社内テスト専用】架空'),
          event('ev3', '架空の練習会', {'isTestEvent': true}),
          event('ev4', '架空の過去イベント', {
            'archived': true,
            'archivedAt': '2027-01-05T03:04:05.000Z',
            'archivedByEmail': 'admin@example.invalid',
          }),
          event('ev5', '架空の過去の練習会', {'archived': true, 'isTestEvent': true}),
        ];
      await _pump(tester, page(server));
      expect(find.text('通常 2'), findsOneWidget);
      expect(find.text('アーカイブ 2'), findsOneWidget);
      expect(find.text('テスト 1'), findsOneWidget);
      expect(find.text('架空イベント'), findsOneWidget);
      expect(find.text('【社内テスト専用】架空'), findsOneWidget);
      expect(find.text('架空の練習会'), findsNothing);
      expect(find.text('架空の過去イベント'), findsNothing);

      await tester.tap(find.text('アーカイブ 2'));
      await tester.pumpAndSettle();
      expect(find.text('架空の過去イベント'), findsOneWidget);
      expect(find.text('架空の過去の練習会'), findsOneWidget);
      expect(find.text('架空イベント'), findsNothing);
      // 実行者・日時(日本時間)
      expect(
        find.textContaining('アーカイブ：2027/01/05 12:04:05　admin@example.invalid'),
        findsOneWidget,
      );
      expect(find.text('復元…'), findsNWidgets(2));

      await tester.tap(find.text('テスト 1'));
      await tester.pumpAndSettle();
      expect(find.text('架空の練習会'), findsOneWidget);
      expect(find.text('架空の過去の練習会'), findsNothing);
      expect(server.names.toSet(), {'listLegacyEvents'});
    });

    testWidgets('アーカイブ一覧から復元すると、元の一覧へ戻る。確認画面でやめれば何も送らない', (tester) async {
      final server = _Server(archived: true);
      await _pump(tester, page(server));
      expect(
        find.byKey(const Key('event-list-category-empty')),
        findsOneWidget,
      );
      await tester.tap(find.text('アーカイブ 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('event-manage-ev1')));
      await tester.pumpAndSettle();
      expect(find.text('現在の区分：アーカイブ'), findsOneWidget);
      expect(find.byKey(const Key('archive-set-test')), findsNothing);

      await tester.tap(find.byKey(const Key('archive-restore')));
      await tester.pumpAndSettle();
      expect(find.text('イベントを復元します'), findsOneWidget);
      expect(find.textContaining('メールは自動で送信されません'), findsOneWidget);
      expect(find.textContaining('受付スタッフ用QRは使えないまま'), findsOneWidget);
      await tester.tap(find.text('やめる'));
      await tester.pumpAndSettle();
      expect(server.names, isNot(contains('restoreConfirmedEvent')));

      await tester.tap(find.byKey(const Key('archive-restore')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      expect(
        server.calls.lastWhere((c) => c.$1 == 'restoreConfirmedEvent').$2,
        {'eventId': 'ev1', 'expectedSequence': 0, 'confirmed': true},
      );
      expect(find.text('復元しました。'), findsOneWidget);
      expect(find.text('現在の区分：通常イベント'), findsOneWidget);
      expect(
        find.text('復元しました　2027/01/05 12:04:05　admin@example.invalid'),
        findsOneWidget,
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('通常 1'), findsOneWidget, reason: '戻ると一覧を読み直す');
      expect(find.text('アーカイブ 0'), findsOneWidget);
    });

    testWidgets('操作のサービスが無ければ、区分の表示だけにする', (tester) async {
      await _pump(tester, page(_Server(), manage: false));
      expect(find.byKey(const Key('event-manage-ev1')), findsNothing);
      expect(find.text('通常 1'), findsOneWidget);
    });

    testWidgets('390px幅で、一覧・操作画面・アーカイブ済みの管理画面がはみ出さない', (tester) async {
      final server = _Server(archived: true, isTest: true)
        ..others = [
          for (var i = 0; i < 120; i++)
            event('n$i', '架空の長い名前のイベント 第$i回 犬猫譲渡会・トークショー'),
        ];
      await _pump(tester, page(server), width: 390, height: 900);
      await tester.tap(find.text('アーカイブ 1'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await _pump(
        tester,
        EventArchivePage(eventId: 'ev1', service: server.archiveService),
        width: 390,
      );
      expect(tester.takeException(), isNull);
      await _pump(tester, _console(server), width: 390);
      expect(tester.takeException(), isNull);
    });
  });

  group('アーカイブ・区分の操作画面', () {
    Future<_Server> open(WidgetTester tester, _Server server) async {
      await _pump(
        tester,
        EventArchivePage(eventId: 'ev1', service: server.archiveService),
      );
      return server;
    }

    testWidgets('確認画面で対象と影響を示し、確認した番号つきで1回だけ送る', (tester) async {
      final server = await open(tester, _Server()..sequence = 4);
      await tester.tap(find.byKey(const Key('archive-archive')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('archive-confirm-event')), findsOneWidget);
      expect(find.textContaining('記録はすべて残り'), findsWidgets);
      expect(find.textContaining('受付スタッフ用QRは使えなくなります'), findsOneWidget);
      expect(server.names, ['getConfirmedEventArchiveStatus']);
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      expect(
        server.calls.where((c) => c.$1 == 'archiveConfirmedEvent').single.$2,
        {'eventId': 'ev1', 'expectedSequence': 4, 'confirmed': true},
      );
      expect(find.text('アーカイブしました。'), findsOneWidget);
      expect(
        find.text('アーカイブ：2027/01/05 12:04:05　admin@example.invalid'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('archive-restore')), findsOneWidget);
    });

    testWidgets('未返却品・処理中のメールがあれば、理由を表示してアーカイブを押せない', (tester) async {
      await open(
        tester,
        _Server()
          ..blockers = [
            {
              'code': 'cloak-items-stored',
              'count': 2,
              'message': 'クロークに未返却の預かり品が2点あります。',
            },
            {
              'code': 'mail-in-progress',
              'count': 1,
              'message': '処理中のメール送信があります。',
            },
          ],
      );
      expect(find.text('今はアーカイブできません'), findsOneWidget);
      expect(find.text('・クロークに未返却の預かり品が2点あります。'), findsOneWidget);
      expect(find.text('・処理中のメール送信があります。'), findsOneWidget);
      expect(
        tester
            .widget<ButtonStyleButton>(find.byKey(const Key('archive-archive')))
            .onPressed,
        isNull,
      );
    });

    testWidgets('表示した後に理由ができた・ほかの人が操作した場合は、サーバーの理由を示して最新の状態を読み直す', (
      tester,
    ) async {
      final server = _Server();
      server.on['archiveConfirmedEvent'] = (_) {
        server.blockers = [
          {'message': '処理中のメール送信があります。'},
        ];
        return _Server.refuse(
          'FAILED_PRECONDITION',
          'archive-blocked',
          '処理中のメール送信があります。',
        );
      };
      await open(tester, server);
      await tester.tap(find.byKey(const Key('archive-archive')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('archive-error')), findsOneWidget);
      expect(find.text('アーカイブしました。'), findsNothing);
      expect(find.byKey(const Key('archive-blockers')), findsOneWidget);
      expect(server.names.last, 'getConfirmedEventArchiveStatus');

      server.on['setConfirmedEventCategory'] = (_) => _Server.refuse(
        'ABORTED',
        'event-lifecycle-changed',
        'ほかの操作で状態が変わりました。',
      );
      await tester.tap(find.byKey(const Key('archive-set-test')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      expect(find.text('ほかの操作で状態が変わりました。'), findsOneWidget);
    });

    testWidgets('テストイベントへの移動と、通常イベントへの復帰', (tester) async {
      final server = await open(tester, _Server());
      await tester.tap(find.byKey(const Key('archive-set-test')));
      await tester.pumpAndSettle();
      expect(find.textContaining('変わるのは一覧の分け方だけです'), findsOneWidget);
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      expect(server.isTest, isTrue);
      expect(find.text('現在の区分：テストイベント'), findsOneWidget);
      await tester.tap(find.text('通常イベントに移す…'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      expect(server.isTest, isFalse);
      expect(find.text('現在の区分：通常イベント'), findsOneWidget);
    });

    testWidgets('通信が切れたら、成功とは表示せず、サーバーの状態を読み直して示す', (tester) async {
      final server = _Server();
      server.on['archiveConfirmedEvent'] = (_) {
        server.archived = true; // 処理はされたが、応答が届かなかった
        throw http.ClientException('lost');
      };
      await open(tester, server);
      await tester.tap(find.byKey(const Key('archive-archive')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      expect(find.textContaining('通信に失敗しました'), findsOneWidget);
      expect(find.text('現在の区分：アーカイブ'), findsOneWidget);
    });
  });

  group('イベント管理画面', () {
    testWidgets('アーカイブ済みは、閲覧・出力の機能だけを表示する。システム管理者には復元の入口を出す', (
      tester,
    ) async {
      final server = _Server(archived: true);
      await _pump(tester, _console(server));
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      for (final label in archivedConsoleFeatures.keys) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      for (final label in [
        '参加者ファイル取込',
        '当選メール設定',
        'スタッフ管理',
        '受付',
        '当日参加者登録',
        '主催者モニター',
        'クローク設定',
        '準備中',
      ]) {
        expect(find.text(label), findsNothing, reason: label);
      }
      expect(find.text('預かり品の一覧・履歴の閲覧と出力'), findsOneWidget);
      await tester.tap(find.byKey(const Key('event-archive-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-restore')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('archived-notice')), findsNothing);
      expect(find.text('参加者ファイル取込'), findsOneWidget);
    });

    testWidgets('通常・テストイベントでは、これまでの機能がすべて表示される。テストイベントは区分を示す', (tester) async {
      final server = _Server();
      await _pump(tester, _console(server));
      for (final label in eventConsoleFeatureLabels) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      expect(find.byKey(const Key('event-header-test')), findsNothing);
      server.isTest = true;
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, _console(server));
      expect(find.byKey(const Key('event-header-test')), findsOneWidget);
      expect(find.text('参加者ファイル取込'), findsOneWidget);
    });

    Widget scoped(
      _Server server,
      List<MyEvent> events, {
      String? eventId,
    }) => ConfirmedConsolePage(
      initialEventId: eventId,
      authClient: server.auth,
      accessService: FakeAccessService([
        AccessCheck.eventScoped([
          for (final e in events)
            EventAssignment(eventId: e.eventId, role: e.eventRole!),
        ]),
      ]),
      assignmentService: _Assignments(events),
      eventSummaryService: CallableImportService(
        authClient: server.auth,
        httpClient: server.client,
      ),
      cloakService: server.cloak,
      eventArchiveService: server.archiveService,
    );
    MyEvent mine(
      String id,
      EventRole role, {
      bool archived = false,
      bool isTest = false,
    }) => MyEvent(
      eventId: id,
      eventName: '担当$id',
      startAt: null,
      venue: '架空会場',
      eventRole: role,
      archived: archived,
      isTestEvent: isTest,
    );

    testWidgets('イベント管理者には、アーカイブ・復元の操作を出さない', (tester) async {
      for (final archived in [false, true]) {
        await tester.pumpWidget(const SizedBox());
        await _pump(
          tester,
          scoped(_Server(archived: archived), [
            mine('ev1', EventRole.eventManager, archived: archived),
          ], eventId: 'ev1'),
        );
        expect(find.text('架空イベント'), findsOneWidget);
        expect(find.byKey(const Key('event-archive-menu')), findsNothing);
      }
    });

    testWidgets('受付スタッフ: アーカイブ済みでは受付・当日登録を出さず、検索とクロークの閲覧だけ', (tester) async {
      await _pump(
        tester,
        scoped(_Server(archived: true), [
          mine('ev1', EventRole.staff, archived: true),
        ], eventId: 'ev1'),
      );
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      expect(find.text('受付スタッフ用QRを表示する'), findsNothing);
      expect(find.text('当日参加者登録'), findsNothing);
      expect(find.text('参加者検索'), findsOneWidget);
      expect(find.text('クローク管理'), findsOneWidget);
    });

    testWidgets('担当イベントの一覧: アーカイブ・テストがあるときだけ区分で分ける(最初は通常イベント)', (tester) async {
      await _pump(
        tester,
        scoped(_Server(), [
          mine('n1', EventRole.staff),
          mine('n2', EventRole.staff),
        ]),
      );
      expect(find.byKey(const Key('event-category-tabs')), findsNothing);
      expect(find.text('担当n1'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await _pump(
        tester,
        scoped(_Server(), [
          mine('n1', EventRole.staff),
          mine('a1', EventRole.staff, archived: true),
        ]),
      );
      expect(find.text('担当n1'), findsOneWidget);
      expect(find.text('担当a1'), findsNothing);
      await tester.tap(find.text('アーカイブ 1'));
      await tester.pumpAndSettle();
      expect(find.text('担当a1'), findsOneWidget);
      expect(find.byType(CategorizedMyEventList), findsOneWidget);
    });
  });

  group('アーカイブ済みのイベントの各画面は、閲覧だけ', () {
    late _Server server;
    setUp(() => server = _Server(archived: true));
    void onlyReads() =>
        expect(server.names.toSet().difference(_readOnly), isEmpty);

    testWidgets('当選メール: 履歴と送信状況だけ', (tester) async {
      await _pump(
        tester,
        WinnerSendPage(
          initialEventId: 'ev1',
          service: server.send,
          mailService: CallableWinnerMailService(
            authClient: server.auth,
            httpClient: server.client,
          ),
        ),
      );
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      expect(find.text('この取込回へ送信…'), findsNothing);
      expect(find.text('プレビューを表示'), findsNothing);
      await tester.tap(find.text('送信状況を開く'));
      await tester.pumpAndSettle();
      expect(find.byType(WinnerSendJobPage), findsOneWidget);
      expect(find.textContaining('送信処理が完了しました'), findsOneWidget);
      expect(find.textContaining('失敗分だけ再送'), findsNothing);
      expect(find.textContaining('通知'), findsNothing);
      onlyReads();
    });

    testWidgets('一斉メール: 予約・送信の履歴と結果だけ', (tester) async {
      await _pump(tester, BroadcastPage(eventId: 'ev1', service: server.mail));
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.byKey(const Key('broadcastSaveDraft')), findsNothing);
      expect(find.text('件名：予約したお礼'), findsOneWidget);
      expect(find.text('内容・日時を変更'), findsNothing);
      expect(find.text('予約を取り消す'), findsNothing);
      await tester.tap(find.text('送信結果を見る'));
      await tester.pumpAndSettle();
      expect(find.textContaining('架空 太郎 / 送信失敗'), findsOneWidget);
      for (final label in ['このジョブの未送信分を続行', '確実な送信失敗分を再開準備', '変更により停止した宛先を再確認']) {
        expect(find.text(label), findsNothing);
      }
      expect(server.names, isNot(contains('listConfirmedBroadcastTargets')));
      onlyReads();
    });

    testWidgets('配信確認先: 設定の変更・再試行・再開を出さない', (tester) async {
      await _pump(
        tester,
        DeliveryConfirmationPage(
          eventId: 'ev1',
          service: DeliveryConfirmationService(
            auth: server.auth,
            appCheck: FakeAppCheck(),
            client: server.client,
          ),
        ),
      );
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      expect(find.text('確認先設定を保存'), findsNothing);
      expect(find.text('確認先を削除'), findsNothing);
      await tester.tap(find.text('配信確認'));
      await tester.pumpAndSettle();
      expect(find.text('確認用サンプル'), findsOneWidget);
      expect(find.text('失敗分を再試行'), findsNothing);
      expect(find.text('中断した未送信処理を再開'), findsNothing);
      onlyReads();
    });

    testWidgets('イベント情報: 入力・保存できない', (tester) async {
      await _pump(
        tester,
        EventSettingsPage(
          eventId: 'ev1',
          service: CallableEventSettingsService(
            authClient: server.auth,
            httpClient: server.client,
          ),
        ),
      );
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      expect(find.byKey(const Key('event-settings-save')), findsNothing);
      for (final f in tester.widgetList<TextField>(find.byType(TextField))) {
        expect(f.readOnly, isTrue);
      }
      onlyReads();
    });

    testWidgets('参加者検索: 参加内容・受付の記録・QRを表示し、受付・登録・指定の操作を出さない', (tester) async {
      await _pump(
        tester,
        ParticipantSearchPage(
          eventId: 'ev1',
          canManageTests: true,
          service: CallableParticipantSearchService(
            authClient: server.auth,
            httpClient: server.client,
          ),
          receptionService: CallableReceptionService(
            authClient: server.auth,
            httpClient: server.client,
          ),
        ),
      );
      final input = tester.state(find.byType(EditableText));
      await tester.enterText(find.byType(TextField), '架空');
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      expect(
        tester.state(find.byType(EditableText)),
        same(input),
        reason: '案内が出ても検索欄を作り直さない(日本語入力の変換を途切れさせない)',
      );
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      expect(find.text('当日参加者登録'), findsNothing);
      await tester.tap(find.byKey(const Key('participant-hit-p1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('archived-reception')), findsOneWidget);
      expect(
        find.textContaining('受付済み（2名）　2026/11/01 10:05:00'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('participant-qr-image')), findsOneWidget);
      expect(find.byKey(const Key('participant-test-switch')), findsNothing);
      expect(find.text('この端末で受付'), findsNothing);
      expect(find.textContaining('人数を訂正'), findsNothing);
      onlyReads();
    });

    testWidgets('クローク: 預かり・返却・設定・品物の操作を出さず、一覧と出力だけ', (tester) async {
      final operations = CloakOperations(service: server.cloak, eventId: 'ev1');
      await _pump(tester, CloakHomePage(operations: operations));
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      for (final label in ['預かり受付', '返却受付', '紙台帳から入力']) {
        expect(find.text(label), findsNothing);
      }
      expect(find.text('現在の保管状況'), findsOneWidget);
      expect(find.text('履歴・実績出力'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await _pump(
        tester,
        CloakItemPage(
          operations: operations,
          settings: await server.cloak.settings('ev1'),
          item: CloakItem.fromJson(_Server._cloakItem),
        ),
      );
      expect(find.text('返却済み'), findsOneWidget);
      expect(find.text('イベント管理者の操作'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await _pump(tester, CloakSettingsPage(operations: operations));
      expect(find.byKey(const Key('archived-notice')), findsOneWidget);
      for (final key in ['cloak-save-settings', 'cloak-open-tags']) {
        expect(
          tester.widget<ButtonStyleButton>(find.byKey(Key(key))).onPressed,
          isNull,
        );
      }
      await tester.pumpWidget(const SizedBox());
      onlyReads();
    });

    testWidgets('参加資格: 変更・通知・復旧の操作を出さず、変更と配送の履歴だけ', (tester) async {
      await _pump(
        tester,
        QualificationChangeDialog(
          service: CallableAttendanceReportService(
            authClient: server.auth,
            httpClient: server.client,
          ),
          eventId: 'ev1',
          participantId: 'p1',
        ),
      );
      expect(find.text('参加資格と変更履歴'), findsOneWidget);
      expect(find.textContaining('第1部'), findsOneWidget);
      expect(find.text('取消'), findsNothing);
      expect(find.text('確認へ'), findsNothing);
      expect(find.text('状態確認・復旧'), findsNothing);
      await tester.tap(find.text('変更履歴 2026-10-20'));
      await tester.pumpAndSettle();
      expect(find.text('変更通知を確認・手動送信'), findsNothing);
      onlyReads();
    });
  });

  test('開いたままの古い画面からの操作は、各画面で「アーカイブ済み」の理由を示す', () async {
    Object? caught(void Function() f) {
      try {
        f();
      } catch (e) {
        return e;
      }
      return null;
    }

    for (final e in [
      CallableReceptionService.errorFrom(400, _refusal),
      receptionStaffKeyErrorFrom(400, _refusal),
      CallableImportService.errorFrom(400, _refusal),
      CallableWinnerSendService.errorFrom(400, _refusal),
      CallableEventSettingsService.errorFrom(400, _refusal),
      CallableAttendanceReportService.errorFrom(400, _refusal),
      const DeliveryConfirmationException(eventArchivedCode).message,
      caught(
        () => CallableAssignmentService.interpret(400, jsonEncode(_refusal)),
      ),
    ]) {
      expect('$e', contains(eventArchivedMessage));
    }
    final refused = _Server()..on['x'] = (_) => _Server.json(_refusal, 400);
    await expectLater(
      refused.cloak.call('x', const {}),
      throwsA(
        isA<CloakException>().having(
          (e) => e.message,
          'message',
          eventArchivedMessage,
        ),
      ),
    );
  });

  test('クローク: 結果不明の操作を確認する前にアーカイブされた場合、「登録されていない」と決めつけず控えを残す', () async {
    final server = _Server();
    final operations = CloakOperations(service: server.cloak, eventId: 'ev1');
    addTearDown(() => clearWalkIn('jm-cloak-${server.auth.currentEmail}-ev1'));
    server.on['returnConfirmedCloakItem'] = (_) =>
        throw http.ClientException('lost');
    server.on['depositConfirmedCloakItems'] = (_) =>
        _Server.json(_refusal, 400);
    Future<CloakException> failure(Future<Object?> f) async {
      try {
        await f;
      } on CloakException catch (e) {
        return e;
      }
      throw StateError('例外が起きなかった');
    }

    deposit() => operations.deposit(participantId: 'p1', items: const []);
    // 最初の送信がアーカイブ済みで拒否された場合は、登録されていないことが確定している
    expect((await failure(deposit())).uncertain, isFalse);
    expect(operations.pending, isNull);

    server.on['depositConfirmedCloakItems'] = (_) =>
        throw http.ClientException('lost');
    expect((await failure(deposit())).uncertain, isTrue);
    server.on['depositConfirmedCloakItems'] = (_) =>
        _Server.json(_refusal, 400);
    final e = await failure(operations.resend());
    expect(e.uncertain, isTrue);
    expect(e.message, contains('現在の保管状況'));
    expect(operations.pending, isNotNull);
  });
}

class _Assignments implements AssignmentService {
  _Assignments(this.events);
  final List<MyEvent> events;
  @override
  Future<List<MyEvent>> listMyEvents() async => events;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
