// 参加者検索・正式QR表示(改修B)の通信。サーバー(searchConfirmedParticipants / getConfirmedParticipantCard)が
// 権限(対象イベントの受付スタッフ以上)を毎回検証する。Firestoreは直接読まない。端末には保存しない(メモリ上だけ)。

import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'auth_client.dart';
import 'reception_service.dart';

/// 検索結果の参加資格(有効なものだけ)。
class SearchProgram {
  const SearchProgram({
    required this.programId,
    required this.name,
    required this.plannedCount,
    required this.checkedIn,
    this.timeText,
    this.attendedCount,
  });

  factory SearchProgram.fromJson(Map<String, dynamic> json) => SearchProgram(
    programId: json['programId'] as String? ?? '',
    name: json['name'] as String? ?? '',
    timeText: json['timeText'] as String?,
    plannedCount: (json['plannedCount'] as num?)?.toInt() ?? 0,
    checkedIn: json['checkedIn'] == true,
    attendedCount: (json['attendedCount'] as num?)?.toInt(),
  );

  final String programId;
  final String name;
  final String? timeText;
  final int plannedCount;
  final bool checkedIn;
  final int? attendedCount;
}

class SearchHit {
  const SearchHit({
    required this.participantId,
    required this.name,
    required this.kana,
    required this.sourceReference,
    required this.email,
    required this.programs,
    this.importSequence,
    this.hebelLabel,
    this.isTestParticipant = false,
  });

  factory SearchHit.fromJson(Map<String, dynamic> json) {
    final hebel = json['hebelResidence'];
    final programs = json['programs'];
    return SearchHit(
      participantId: json['participantId'] as String? ?? '',
      name: json['name'] as String? ?? '',
      kana: json['kana'] as String? ?? '',
      sourceReference: json['sourceReference'] as String? ?? '',
      email: json['email'] as String? ?? '',
      importSequence: (json['importSequence'] as num?)?.toInt(),
      hebelLabel: hebel is Map ? hebel['label'] as String? : null,
      isTestParticipant: json['isTestParticipant'] == true,
      programs: programs is List
          ? programs
                .whereType<Map>()
                .map(
                  (p) => SearchProgram.fromJson(Map<String, dynamic>.from(p)),
                )
                .toList()
          : const [],
    );
  }

  final String participantId;
  final String name;
  final String kana;
  final String sourceReference;
  final String email;
  final int? importSequence;
  final String? hebelLabel;
  final List<SearchProgram> programs;

  /// 社内テスト参加者(名簿・報告書・モニター・一斉メールの対象から除く)。
  final bool isTestParticipant;

  bool get hasActiveQualification => programs.isNotEmpty;
  bool get allCheckedIn =>
      programs.isNotEmpty && programs.every((p) => p.checkedIn);
  bool get anyCheckedIn => programs.any((p) => p.checkedIn);
}

class SearchResult {
  const SearchResult({
    required this.total,
    required this.hits,
    required this.truncated,
    this.eventArchived = false,
  });

  /// アーカイブ済み(閲覧だけ)。
  final bool eventArchived;
  final int total;
  final List<SearchHit> hits;
  final bool truncated;
}

/// 選んだ参加者の最新状態と、発行済みの正式QR。
class ParticipantCard {
  const ParticipantCard({
    required this.participantId,
    required this.publicId,
    required this.view,
    required this.kana,
    required this.sourceReference,
    required this.email,
    required this.qrPayload,
    required this.qrPng,
    this.isTestParticipant = false,
    this.eventArchived = false,
  });

  factory ParticipantCard.fromJson(Map<String, dynamic> json) =>
      ParticipantCard(
        participantId: json['participantId'] as String? ?? '',
        publicId: json['publicId'] as String? ?? '',
        view: ReceptionView.fromJson(json),
        kana: json['kana'] as String? ?? '',
        sourceReference: json['sourceReference'] as String? ?? '',
        email: json['email'] as String? ?? '',
        qrPayload: json['qrPayload'] as String? ?? '',
        qrPng: base64Decode(json['qrPngBase64'] as String? ?? ''),
        isTestParticipant: json['isTestParticipant'] == true,
        eventArchived: json['eventArchived'] == true,
      );

  final String participantId;
  final String publicId;

  /// 受付画面と同じ内容(参加資格・時間・予定人数・受付状態・HEBEL属性)。
  final ReceptionView view;
  final String kana;
  final String sourceReference;
  final String email;
  final String qrPayload;
  final Uint8List qrPng;
  final bool isTestParticipant;

  /// アーカイブ済み(受付・変更の操作を出さない)。
  final bool eventArchived;
}

abstract class ParticipantSearchService {
  Future<SearchResult> search({required String eventId, required String query});
  Future<ParticipantCard> card({
    required String eventId,
    required String participantId,
  });

  /// 社内テスト参加者の指定・解除(イベント管理者以上。サーバーが検証する)。
  Future<void> setTestParticipant({
    required String eventId,
    required String participantId,
    required bool isTest,
  });
}

class CallableParticipantSearchService implements ParticipantSearchService {
  CallableParticipantSearchService({
    required this.authClient,
    http.Client? httpClient,
    String? baseUrl,
  }) : _httpClient = httpClient ?? http.Client(),
       baseUrl = baseUrl ?? CallableReceptionService.defaultBaseUrl;

  final AuthClient authClient;
  final http.Client _httpClient;
  final String baseUrl;

  @override
  Future<SearchResult> search({
    required String eventId,
    required String query,
  }) async {
    final result = await _call('searchConfirmedParticipants', {
      'eventId': eventId,
      'query': query,
    });
    final hits = result['results'];
    return SearchResult(
      total: (result['total'] as num?)?.toInt() ?? 0,
      truncated: result['truncated'] == true,
      eventArchived: result['eventArchived'] == true,
      hits: hits is List
          ? hits
                .whereType<Map>()
                .map((h) => SearchHit.fromJson(Map<String, dynamic>.from(h)))
                .toList()
          : const [],
    );
  }

  @override
  Future<ParticipantCard> card({
    required String eventId,
    required String participantId,
  }) async => ParticipantCard.fromJson(
    await _call('getConfirmedParticipantCard', {
      'eventId': eventId,
      'participantId': participantId,
    }),
  );

  @override
  Future<void> setTestParticipant({
    required String eventId,
    required String participantId,
    required bool isTest,
  }) async {
    await _call('setConfirmedTestParticipant', {
      'eventId': eventId,
      'participantId': participantId,
      'isTest': isTest,
    });
  }

  Future<Map<String, dynamic>> walkIn(String name, Map<String, dynamic> data) async {
    try { return await _call(name, data); }
    on ReceptionException catch(e) {
      final message = switch(e.code) {
        'event-ended' => '終了済みイベントには登録できません。',
        'invalid-program-slot' => 'プログラム・時間枠が変更されました。画面を開き直してください。',
        'request-conflict' => 'この操作は既に登録済みです。参加者検索から登録結果を確認してください。',
        'invalid-email' => 'メールアドレスを確認してください。未登録の場合は空欄にしてください。',
        _ => e.message,
      };
      throw ReceptionException(message,code:e.code,uncertain:e.uncertain,notAllowed:e.notAllowed);
    }
  }

  Future<Map<String, dynamic>> _call(
    String name,
    Map<String, dynamic> data,
  ) async {
    final token = await authClient.idToken();
    if (token == null) throw const ReceptionException('ログインが必要です。');
    http.Response response;
    try {
      response = await _httpClient
          .post(
            Uri.parse('$baseUrl/$name'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({'data': data}),
          )
          .timeout(receptionRequestTimeout);
    } catch (_) {
      throw receptionTransportFailure;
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
    return Future.error(
      CallableReceptionService.errorFrom(response.statusCode, decoded),
    );
  }
}
