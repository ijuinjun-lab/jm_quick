// クローク管理の通信。サーバー(cloak_api.js)が権限・イベント・上限・重複を毎回検証する。Firestoreは直接読まない。
//
// ■ 書き込みは必ず[CloakOperations]を通す。操作ごとに1つの操作ID(operationId)を付け、送信前に端末へ控える。
//   結果が分からない場合(通信断・タイムアウト)は控えを残し、「同じ操作」を同じIDで再送して確認する。
//   サーバーは同じIDを二重に処理しないため、何度再送しても二重登録・二重返却にならない。自動では再送しない。

import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'auth_client.dart';
import 'cloak_tag.dart';
import 'event_archive.dart';
import 'participant_search_service.dart';
import 'reception_service.dart'
    show CallableReceptionService, receptionRequestTimeout;
import 'walk_in_storage.dart';

class CloakException implements Exception {
  const CloakException(this.message, {this.code, this.uncertain = false});
  final String message;
  final String? code;

  /// 処理されたか分からない(同じ操作を再送して確認する)。
  final bool uncertain;
  @override
  String toString() => message;
}

int _int(Object? v) => (v as num?)?.toInt() ?? 0;
String _text(Object? v) => v is String ? v : '';
DateTime? _date(Object? v) => v is String ? DateTime.tryParse(v) : null;
List<T> _list<T>(Object? v, T Function(Map<String, dynamic>) f) => v is List
    ? v.whereType<Map>().map((m) => f(Map<String, dynamic>.from(m))).toList()
    : <T>[];

/// 日本時間の「2/14 10:05」。[withYear]なら「2027/02/14 10:05」。
String cloakTime(DateTime? at, {bool withYear = false}) {
  if (at == null) return '';
  final t = at.toUtc().add(const Duration(hours: 9));
  String two(int v) => v.toString().padLeft(2, '0');
  final time = '${two(t.hour)}:${two(t.minute)}';
  return withYear
      ? '${t.year}/${two(t.month)}/${two(t.day)} $time'
      : '${t.month}/${t.day} $time';
}

/// 「2027/02/14 10:05」(日本時間)を日時にする。不正ならnull。
DateTime? parseCloakTime(String text) {
  final m = RegExp(
    r'^(\d{4})[/-](\d{1,2})[/-](\d{1,2})\s+(\d{1,2}):(\d{2})$',
  ).firstMatch(text.trim());
  if (m == null) return null;
  final v = [for (var i = 1; i <= 5; i++) int.parse(m.group(i)!)];
  final wall = DateTime.utc(v[0], v[1], v[2], v[3], v[4]);
  if (wall.month != v[1] || wall.day != v[2] || v[3] > 23 || v[4] > 59) {
    return null;
  }
  return wall.subtract(const Duration(hours: 9));
}

typedef CloakItemType = ({String? itemTypeId, String name});
typedef CloakEventProgram = ({String programId, String name});

/// 発行済みの番号の範囲。
typedef CloakTagRange = ({int from, int to});
CloakTagRange _range(Map<String, dynamic> r) =>
    (from: _int(r['from']), to: _int(r['to']));

/// 預かる品。[tagCode]は番号札のQRを読んだ場合だけ入る(手入力ではnull)。
typedef CloakDepositItem = ({
  String tagNumber,
  String? tagCode,
  String itemTypeId,
});

/// 印刷用の番号札([url]がQRの内容)。
class CloakIssuedTags {
  CloakIssuedTags.fromJson(Map<String, dynamic> j)
    : eventName = _text(j['eventName']),
      ranges = _list(j['tagRanges'], _range),
      tags = _list(
        j['tags'],
        (t) => (
          tagNumber: _text(t['tagNumber']),
          itemUrl: _text(t['itemUrl']),
          stubUrl: _text(t['stubUrl']),
        ),
      );
  final String eventName;
  final List<CloakTagRange> ranges;
  final List<({String tagNumber, String itemUrl, String stubUrl})> tags;
}

class CloakSettings {
  CloakSettings.fromJson(Map<String, dynamic> j)
    : eventName = _text(j['eventName']),
      enabled = j['enabled'] == true,
      capacity = (j['capacity'] as num?)?.toInt(),
      itemTypes = _list(
        j['itemTypes'],
        (t) => (itemTypeId: t['itemTypeId'] as String?, name: _text(t['name'])),
      ),
      programs = _list(
        j['programs'],
        (p) => (programId: _text(p['programId']), name: _text(p['name'])),
      ),
      revision = _int(j['revision']),
      storedCount = _int(j['storedCount']),
      returnedCount = _int(j['returnedCount']),
      cancelledCount = _int(j['cancelledCount']),
      activity = _int(j['activity']),
      tagRanges = _list(j['tagRanges'], _range),
      canManage = j['canManage'] == true,
      eventArchived = j['eventArchived'] == true;

  final String eventName;
  final bool enabled;
  final int? capacity;
  final List<CloakItemType> itemTypes;
  final List<CloakEventProgram> programs;
  final int revision;
  final int storedCount;
  final int returnedCount;
  final int cancelledCount;

  /// 預かり・返却などのたびに増える番号(変化したときだけ一覧を読み直す)。
  final int activity;
  final List<CloakTagRange> tagRanges;
  final bool canManage;

  /// アーカイブ済み(保管状況・履歴の閲覧と出力だけ)。
  final bool eventArchived;

  bool get full => capacity != null && storedCount >= capacity!;
  String programName(String? id) {
    for (final p in programs) {
      if (p.programId == id) return p.name;
    }
    return '';
  }
}

enum CloakStatus {
  stored('保管中'),
  returned('返却済み'),
  cancelled('取消'),

  /// 取消したうえで、イベント管理者が番号の再使用を認めた。
  released('取消（番号は再使用可）');

  const CloakStatus(this.label);
  final String label;

  bool get isCancelled => this == cancelled || this == released;
  static CloakStatus of(Object? v) =>
      values.firstWhere((s) => s.name == v, orElse: () => cancelled);
}

class CloakItem {
  CloakItem.fromJson(Map<String, dynamic> j)
    : tagNumber = _text(j['tagNumber']),
      status = CloakStatus.of(j['status']),
      sequence = _int(j['sequence']),
      itemTypeId = _text(j['itemTypeId']),
      itemTypeName = _text(j['itemTypeName']),
      participantId = _text(j['participantId']),
      programId = j['programId'] as String?,
      depositedAt = _date(j['depositedAt']),
      depositFromLedger = j['depositSource'] == 'ledger',
      returnedAt = _date(j['returnedAt']),
      returnFromLedger = j['returnSource'] == 'ledger',
      stubLost = j['stubLost'] == true,
      replacedBy = j['replacedBy'] as String?,
      releasable = j['releasable'] == true,
      participantName = _text(j['participantName']),
      kana = _text(j['kana']),
      sourceReference = _text(j['sourceReference']),
      email = _text(j['email']);

  final String tagNumber;
  final CloakStatus status;
  final int sequence;
  final String itemTypeId;
  final String itemTypeName;
  final String participantId;
  final String? programId;
  final DateTime? depositedAt;
  final bool depositFromLedger;
  final DateTime? returnedAt;
  final bool returnFromLedger;
  final bool stubLost;
  final String? replacedBy;

  /// 番号を再使用できるようにしてよい(取消済みで、返却の記録が一度もない)。
  final bool releasable;

  // 一覧([CloakBoard])だけが持つ、参加者の表示用の情報(参加者の記録から毎回読む)。
  final String participantName;
  final String kana;
  final String sourceReference;
  final String email;

  bool get stored => status == CloakStatus.stored;
}

class CloakParticipant {
  CloakParticipant.fromJson(Map<String, dynamic> j)
    : participantId = _text(j['participantId']),
      name = _text(j['name']),
      kana = _text(j['kana']),
      sourceReference = _text(j['sourceReference']),
      programs = _list(
        j['programs'],
        (p) => (
          programId: _text(p['programId']),
          name: _text(p['name']),
          timeText: _text(p['timeText']),
          checkedIn: p['checkedIn'] == true,
        ),
      );
  final String participantId;
  final String name;
  final String kana;
  final String sourceReference;
  final List<({String programId, String name, String timeText, bool checkedIn})>
  programs;
}

class CloakLookup {
  CloakLookup.fromJson(Map<String, dynamic> j)
    : participant = j['participant'] is Map
          ? CloakParticipant.fromJson(
              Map<String, dynamic>.from(j['participant'] as Map),
            )
          : null,
      canDeposit = j['canDeposit'] == true,
      items = _list(j['items'], CloakItem.fromJson),
      tagNumber = j['tagNumber'] as String?,
      storedCount = _int(j['storedCount']),
      capacity = _int(j['capacity']);

  /// 参加者の記録が無くなっている場合はnull(預かり品の返却はできる)。
  final CloakParticipant? participant;
  final bool canDeposit;
  final List<CloakItem> items;
  final String? tagNumber;
  final int storedCount;
  final int capacity;
}

class CloakBoard {
  CloakBoard.fromJson(Map<String, dynamic> j)
    : activity = _int(j['activity']),
      capacity = _int(j['capacity']),
      stored = _int((j['counts'] as Map?)?['stored']),
      returned = _int((j['counts'] as Map?)?['returned']),
      cancelled = _int((j['counts'] as Map?)?['cancelled']),
      total = _int((j['counts'] as Map?)?['total']),
      items = _list(j['items'], CloakItem.fromJson);
  final int activity;
  final int capacity;
  final int stored;
  final int returned;
  final int cancelled;
  final int total;
  final List<CloakItem> items;
}

const _actionLabels = {
  'deposit': '預かり',
  'return': '返却',
  'return-stub-lost': '返却(半券紛失)',
  'cancel': '取消',
  'release': '番号の再使用を許可',
  'undo-return': '返却の取消',
  'correct': '訂正',
  'ledger-deposit': '紙台帳から預かり入力',
  'ledger-return': '紙台帳から返却入力',
};

/// サーバーが記録した確認方法(verification)のうち、QRを読まずに行ったもの。
List<String> _skippedQr(String verification) => [
  if (verification == 'identity+manager') '番号札・参加者のQR照合を省略（本人確認）',
  if (verification.contains('stub-manual')) 'お客様控えのQR照合を省略（番号を手入力）',
  if (verification.contains('item-manual') ||
      verification.contains('tag-manual'))
    '預かり品取付用のQR照合を省略（番号を手入力）',
  if (verification.startsWith('search+')) '参加者QRの照合を省略（氏名で検索）',
  if (verification.startsWith('identity+stub')) '参加者QRの照合を省略（本人確認）',
];

/// 履歴の1件に記録された、その時点の内容。
typedef CloakAudit = ({
  CloakStatus status,
  String participantId,
  String itemTypeName,
  String? programId,
});

class CloakHistoryEntry {
  CloakHistoryEntry.fromJson(Map<String, dynamic> j)
    : tagNumber = _text(j['tagNumber']),
      sequence = _int(j['sequence']),
      action = _actionLabels[j['action']] ?? _text(j['action']),
      fromLedger = j['source'] == 'ledger',
      reason = _text(j['reason']),
      skippedQr = _skippedQr(_text(j['verification'])),
      occurredAt = _date(j['occurredAt']),
      changedAt = _date(j['changedAt']),
      actor = _text(j['actor']),
      overCapacity = j['overCapacity'] == true,
      before = _audit(j['before']),
      after = _audit(j['after']);

  static CloakAudit? _audit(Object? v) => v is Map
      ? (
          status: CloakStatus.of(v['status']),
          participantId: _text(v['participantId']),
          itemTypeName: _text(v['itemTypeName']),
          programId: v['programId'] as String?,
        )
      : null;

  final String tagNumber;
  final int sequence;
  final String action;
  final bool fromLedger;
  final String reason;

  /// 例外対応で、QRによる照合を省略した内容(省略していなければ空)。
  final List<String> skippedQr;

  /// 実際の日時(紙台帳の入力では台帳の時刻)。
  final DateTime? occurredAt;

  /// 記録した日時(サーバー時刻)。
  final DateTime? changedAt;
  final String actor;
  final bool overCapacity;
  final CloakAudit? before;
  final CloakAudit? after;
}

typedef CloakResult = ({List<CloakItem> items, int storedCount, int capacity});

class CallableCloakService {
  CallableCloakService({
    required this.authClient,
    http.Client? httpClient,
    String? baseUrl,
  }) : _http = httpClient ?? http.Client(),
       _baseUrl = baseUrl ?? CallableReceptionService.defaultBaseUrl;

  final AuthClient authClient;
  final http.Client _http;
  final String _baseUrl;

  /// 氏名などでの参加者検索(既存の検索APIをそのまま使う)。
  late final ParticipantSearchService search = CallableParticipantSearchService(
    authClient: authClient,
    httpClient: _http,
    baseUrl: _baseUrl,
  );

  Future<CloakSettings> settings(String eventId) async =>
      CloakSettings.fromJson(
        await call('getConfirmedCloakSettings', {'eventId': eventId}),
      );

  Future<CloakSettings> updateSettings({
    required String eventId,
    required bool enabled,
    required int capacity,
    required List<CloakItemType> itemTypes,
    required int expectedRevision,
  }) async => CloakSettings.fromJson(
    await call('updateConfirmedCloakSettings', {
      'eventId': eventId,
      'enabled': enabled,
      'capacity': capacity,
      'itemTypes': [
        for (final t in itemTypes)
          {
            if (t.itemTypeId != null) 'itemTypeId': t.itemTypeId,
            'name': t.name,
          },
      ],
      'expectedRevision': expectedRevision,
    }),
  );

  Future<CloakLookup> lookup(
    String eventId, {
    String? participantId,
    String? publicId,
    String? tagNumber,
    String? tagCode,
  }) async => CloakLookup.fromJson(
    await call('lookupConfirmedCloak', {
      'eventId': eventId,
      'participantId': ?participantId,
      'publicId': ?publicId,
      'tagNumber': ?tagNumber,
      'tagCode': ?tagCode,
    }),
  );

  /// これから預かりに使う番号札を確認する(発行済み・未使用でなければ例外)。
  Future<void> checkTag(String eventId, CloakTag tag) => call(
    'lookupConfirmedCloak',
    {'eventId': eventId, ..._tag(tag), 'forDeposit': true},
  );

  static Map<String, Object> _tag(CloakTag tag) => {
    'tagNumber': tag.tagNumber,
    'tagCode': ?tag.code,
  };

  /// 番号札の一括発行。発行済みの番号を含んでいてもよい(QRは変わらない)。
  Future<CloakIssuedTags> issueTags(String eventId, CloakTagRange range) =>
      _tags('issueConfirmedCloakTags', eventId, range);

  /// 発行済みの番号札(再印刷用)。
  Future<CloakIssuedTags> issuedTags(String eventId, CloakTagRange range) =>
      _tags('getConfirmedCloakTags', eventId, range);

  Future<CloakIssuedTags> _tags(
    String name,
    String eventId,
    CloakTagRange range,
  ) async => CloakIssuedTags.fromJson(
    await call(name, {'eventId': eventId, 'from': range.from, 'to': range.to}),
  );

  Future<CloakBoard> board(String eventId) async => CloakBoard.fromJson(
    await call('getConfirmedCloakBoard', {'eventId': eventId}),
  );

  Future<List<CloakHistoryEntry>> history(
    String eventId, {
    String? tagNumber,
  }) async => _list(
    (await call('getConfirmedCloakHistory', {
      'eventId': eventId,
      'tagNumber': ?tagNumber,
    }))['entries'],
    CloakHistoryEntry.fromJson,
  );

  Future<Map<String, dynamic>> call(
    String name,
    Map<String, dynamic> data,
  ) async {
    const lost = CloakException(
      '通信に失敗しました。通信状態を確認して、もう一度お試しください。',
      uncertain: true,
    );
    final http.Response response;
    try {
      final token = await authClient.idToken();
      if (token == null) {
        throw const CloakException('ログインが必要です。', uncertain: true);
      }
      response = await _http
          .post(
            Uri.parse('$_baseUrl/$name'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({'data': data}),
          )
          .timeout(receptionRequestTimeout);
    } on CloakException {
      rethrow;
    } catch (_) {
      throw lost;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      decoded = null;
    }
    if (response.statusCode == 200 && decoded is Map) {
      final result = decoded['result'] ?? decoded['data'];
      if (result is Map) return Map<String, dynamic>.from(result);
    }
    throw _error(decoded);
  }

  static CloakException _error(Object? decoded) {
    final error = decoded is Map && decoded['error'] is Map
        ? decoded['error'] as Map
        : const {};
    final details = error['details'];
    final code = details is Map ? details['code'] as String? : null;
    switch (error['status']) {
      case 'PERMISSION_DENIED':
        return CloakException('この操作を行う権限がありません。', code: code);
      case 'UNAUTHENTICATED':
        return const CloakException(
          'ログインの有効期限が切れています。ログインし直してください。',
          uncertain: true,
        );
      case 'INVALID_ARGUMENT':
        return CloakException(
          _inputMessages[code] ?? '入力内容を確認してください。',
          code: code ?? 'invalid-input',
        );
      case 'FAILED_PRECONDITION' || 'ALREADY_EXISTS' || 'NOT_FOUND' || 'ABORTED'
          when code != null:
        return CloakException(_text(error['message']), code: code);
    }
    // サーバーの一時的な障害など。処理されたか分からないため、結果不明として扱う。
    return const CloakException('処理の結果を確認できませんでした。', uncertain: true);
  }

  static const _inputMessages = {
    'invalid-tag-number': '管理番号は、番号札に印刷された数字を入力してください。',
    'invalid-tag-range': '番号は1〜9999の整数で、開始番号を終了番号以下にしてください。',
    'duplicate-tag-in-request': '同じ管理番号が2回入力されています。',
    'invalid-capacity': '保管上限は1〜9999の整数で入力してください。',
    'item-type-required': '預かり品の種別を1つ以上登録してください。',
    'invalid-item-type-name': '種別の名前は1〜30文字で入力してください。',
    'duplicate-item-type': '同じ名前の種別があります。',
    'reason-required': '理由を200文字以内で入力してください。',
    'future-time': '未来の日時は入力できません。',
    'invalid-time-order': '返却の日時は、預かりの日時より後にしてください。',
    'invalid-deposited-at': '預かりの日時を確認してください。',
    'invalid-returned-at': '返却の日時を確認してください。',
    'same-tag-number': '同じ管理番号です。別の番号を入力してください。',
  };
}

/// 結果をまだ確認できていない操作の控え。
typedef PendingCloakOperation = ({
  String name,
  String label,
  Map<String, dynamic> data,
});

/// 預かり・返却などの書き込み。同時に扱う操作は1つだけで、結果が確定するまで次の操作を始めない。
class CloakOperations {
  CloakOperations({required this.service, required this.eventId});
  final CallableCloakService service;
  final String eventId;

  String get _key => 'jm-cloak-${service.authClient.currentEmail}-$eventId';

  PendingCloakOperation? get pending {
    final saved = readWalkIn(_key);
    if (saved == null) return null;
    try {
      final j = jsonDecode(saved) as Map;
      return (
        name: j['name'] as String,
        label: j['label'] as String,
        data: Map<String, dynamic>.from(j['data'] as Map),
      );
    } catch (_) {
      return null;
    }
  }

  static String _newOperationId() => List.generate(
    16,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<CloakResult> _submit(
    String name,
    String label,
    Map<String, dynamic> data,
  ) {
    if (pending != null) {
      throw const CloakException(
        '結果を確認していない操作があります。先にその結果を確認してください。',
        code: 'pending-operation',
      );
    }
    final request = {
      'eventId': eventId,
      'operationId': _newOperationId(),
      ...data,
    };
    // 送信の前に控える(送信中に画面を閉じても、同じ操作として結果を確認できる)
    saveWalkIn(
      _key,
      jsonEncode({'name': name, 'label': label, 'data': request}),
    );
    return _send(name, request);
  }

  /// 結果が分からない操作を、同じ操作IDで再送して結果を確定させる。
  Future<CloakResult> resend() {
    final p = pending;
    if (p == null) throw const CloakException('確認が必要な操作はありません。');
    return _send(p.name, p.data, resending: true);
  }

  Future<CloakResult> _send(
    String name,
    Map<String, dynamic> data, {
    bool resending = false,
  }) async {
    try {
      final r = await service.call(name, data);
      clearWalkIn(_key);
      return (
        items: _list(r['items'], CloakItem.fromJson),
        storedCount: _int(r['storedCount']),
        capacity: _int(r['capacity']),
      );
    } on CloakException catch (e) {
      // アーカイブ済みによる拒否では、再送した操作が前に登録できていたかどうかは分からない
      final unknown = e.uncertain || (resending && e.code == eventArchivedCode);
      if (!unknown) clearWalkIn(_key);
      if (unknown && !e.uncertain) {
        throw CloakException(
          '${e.message}\n登録できていたかは「現在の保管状況」で確認してください。',
          code: e.code,
          uncertain: true,
        );
      }
      rethrow;
    }
  }

  Future<CloakResult> deposit({
    required String participantId,
    String? publicId,
    String? programId,
    required List<CloakDepositItem> items,
  }) => _submit(
    'depositConfirmedCloakItems',
    '預かり 番号 ${items.map((i) => i.tagNumber).join('、')}',
    {
      'participantId': participantId,
      'publicId': ?publicId,
      'programId': ?programId,
      'items': _items(items),
    },
  );

  static List<Map<String, String>> _items(List<CloakDepositItem> items) => [
    for (final i in items)
      {
        'tagNumber': i.tagNumber,
        'tagCode': ?i.tagCode,
        'itemTypeId': i.itemTypeId,
      },
  ];

  /// 返却。[stub]はお客様控え、[tag]は預かり品に付いている番号札。
  Future<CloakResult> giveBack(
    CloakItem item, {
    required CloakTag stub,
    required CloakTag tag,
    String? publicId,
    required bool identityConfirmed,
  }) => _submit('returnConfirmedCloakItem', '返却 番号 ${item.tagNumber}', {
    'stubTag': CallableCloakService._tag(stub),
    'itemTag': CallableCloakService._tag(tag),
    'participantId': item.participantId,
    'publicId': ?publicId,
    'expectedSequence': item.sequence,
    if (publicId == null) 'identityConfirmed': identityConfirmed,
  });

  /// イベント管理者の操作(取消・訂正・返却の取消・半券紛失の返却・紙台帳の返却)。
  Future<CloakResult> manage(
    String action,
    CloakItem item, {
    required String reason,
    Map<String, dynamic> extra = const {},
  }) => _submit(
    'manageConfirmedCloakItem',
    '${_actionLabels[action]} 番号 ${item.tagNumber}',
    {
      'action': action,
      'reason': reason,
      'tagNumber': item.tagNumber,
      'expectedSequence': item.sequence,
      ...extra,
    },
  );

  Future<CloakResult> ledgerDeposit({
    required String participantId,
    String? programId,
    required List<CloakDepositItem> items,
    required DateTime depositedAt,
    DateTime? returnedAt,
    required String reason,
    bool overCapacityConfirmed = false,
  }) => _submit(
    'manageConfirmedCloakItem',
    '紙台帳から預かり入力 番号 ${items.map((i) => i.tagNumber).join('、')}',
    {
      'action': 'ledger-deposit',
      'reason': reason,
      'participantId': participantId,
      'programId': ?programId,
      'items': _items(items),
      'depositedAt': depositedAt.toUtc().toIso8601String(),
      if (returnedAt != null)
        'returnedAt': returnedAt.toUtc().toIso8601String(),
      if (overCapacityConfirmed) 'overCapacityConfirmed': true,
    },
  );
}
