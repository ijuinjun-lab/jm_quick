// イベントのアーカイブ・復元・テストイベントの区分の通信(システム管理者専用。サーバーが毎回検証する)。

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'auth_client.dart';
import 'event_archive.dart';

class EventArchiveException implements Exception {
  const EventArchiveException(this.message, {this.code});
  final String message;
  final String? code;
  @override
  String toString() => message;
}

DateTime? _date(Object? v) => v is String ? DateTime.tryParse(v) : null;
String? _textOrNull(Object? v) => v is String && v.isNotEmpty ? v : null;

/// 操作履歴の1件。
class EventLifecycleEntry {
  EventLifecycleEntry.fromJson(Map<String, dynamic> j)
    : action = switch (j['action']) {
        'archived' => 'アーカイブしました',
        'restored' => '復元しました',
        'marked-test' => 'テストイベントに移しました',
        'marked-normal' => '通常イベントに移しました',
        _ => '状態を変更しました',
      },
      at = _date(j['at']),
      byEmail = _textOrNull(j['byEmail']);
  final String action;
  final DateTime? at;
  final String? byEmail;
}

class EventArchiveStatus {
  EventArchiveStatus.fromJson(Map<String, dynamic> j)
    : eventId = j['eventId'] as String? ?? '',
      eventName = j['eventName'] as String? ?? '',
      startAt = _date(j['startAt'])?.toLocal(),
      venue = j['venue'] as String? ?? '',
      archived = j['archived'] == true,
      isTestEvent = j['isTestEvent'] == true,
      sequence = (j['sequence'] as num?)?.toInt() ?? 0,
      archivedAt = _date(j['archivedAt']),
      archivedByEmail = _textOrNull(j['archivedByEmail']),
      blockers = [
        for (final b in j['blockers'] is List ? j['blockers'] as List : const [])
          if (b is Map && b['message'] is String) b['message'] as String,
      ],
      history = [
        for (final h in j['history'] is List ? j['history'] as List : const [])
          if (h is Map)
            EventLifecycleEntry.fromJson(Map<String, dynamic>.from(h)),
      ];

  final String eventId;
  final String eventName;
  final DateTime? startAt;
  final String venue;
  final bool archived;
  final bool isTestEvent;

  /// 状態を変えるたびに増える番号(古い画面からの操作をサーバーが拒否する)。
  final int sequence;
  final DateTime? archivedAt;
  final String? archivedByEmail;

  /// 今はアーカイブできない理由(サーバーの文言)。
  final List<String> blockers;

  /// 新しい順。
  final List<EventLifecycleEntry> history;

  EventCategory get category =>
      EventCategory.of(archived: archived, isTest: isTestEvent);

  /// 復元したときに戻る一覧。
  EventCategory get restoredCategory =>
      EventCategory.of(archived: false, isTest: isTestEvent);
}

abstract class EventArchiveService {
  Future<EventArchiveStatus> status(String eventId);
  Future<void> archive(EventArchiveStatus current);
  Future<void> restore(EventArchiveStatus current);
  Future<void> setTestEvent(EventArchiveStatus current, bool isTestEvent);
}

class CallableEventArchiveService implements EventArchiveService {
  CallableEventArchiveService({
    required this.authClient,
    http.Client? httpClient,
    String? baseUrl,
  }) : _httpClient = httpClient ?? http.Client(),
       baseUrl = baseUrl ?? defaultBaseUrl;

  static const defaultBaseUrl =
      'https://asia-northeast1-jm-quick.cloudfunctions.net';

  final AuthClient authClient;
  final http.Client _httpClient;
  final String baseUrl;

  @override
  Future<EventArchiveStatus> status(String eventId) async =>
      EventArchiveStatus.fromJson(
        await _call('getConfirmedEventArchiveStatus', {'eventId': eventId}),
      );

  Map<String, dynamic> _request(EventArchiveStatus s) => {
    'eventId': s.eventId,
    'expectedSequence': s.sequence,
    'confirmed': true,
  };

  @override
  Future<void> archive(EventArchiveStatus current) =>
      _call('archiveConfirmedEvent', _request(current));

  @override
  Future<void> restore(EventArchiveStatus current) =>
      _call('restoreConfirmedEvent', _request(current));

  @override
  Future<void> setTestEvent(EventArchiveStatus current, bool isTestEvent) =>
      _call('setConfirmedEventCategory', {
        ..._request(current),
        'isTestEvent': isTestEvent,
      });

  Future<Map<String, dynamic>> _call(
    String name,
    Map<String, dynamic> data,
  ) async {
    final token = await authClient.idToken();
    if (token == null) throw const EventArchiveException('ログインが必要です。');
    http.Response response;
    try {
      response = await _httpClient.post(
        Uri.parse('$baseUrl/$name'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
        },
        body: jsonEncode({'data': data}),
      );
    } catch (_) {
      throw const EventArchiveException(
        '通信に失敗しました。処理された可能性があるため、「最新の状態を読み込む」で確認してください。',
        code: 'network',
      );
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
    throw errorFrom(decoded);
  }

  static EventArchiveException errorFrom(Object? decoded) {
    final error = decoded is Map && decoded['error'] is Map
        ? decoded['error'] as Map
        : const {};
    final details = error['details'];
    final code = details is Map ? details['code'] as String? : null;
    final message = error['message'];
    return switch (error['status']) {
      'PERMISSION_DENIED' => EventArchiveException(
        'この操作はシステム管理者だけが行えます。',
        code: code,
      ),
      'UNAUTHENTICATED' => EventArchiveException('ログインが必要です。', code: code),
      // サーバーが、理由を画面用の文言で返すもの(未返却品がある・状態が変わった等)
      'FAILED_PRECONDITION' || 'ABORTED'
          when code != null && message is String && message.isNotEmpty =>
        EventArchiveException(message, code: code),
      _ => EventArchiveException(
        '処理の結果を確認できませんでした。「最新の状態を読み込む」で確認してください。',
        code: code,
      ),
    };
  }
}
