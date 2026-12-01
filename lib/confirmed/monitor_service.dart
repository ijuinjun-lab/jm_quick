// 主催者向けモニター(改修E)の通信。
//   公開(閲覧URL・ログイン不要): getConfirmedMonitorSummary。App Checkトークンと、URLのtokenだけを送る。
//   管理(イベント管理者以上): getConfirmedMonitorLink / issueConfirmedMonitorLink / updateConfirmedMonitorLinkExpiry /
//     revokeConfirmedMonitorLink / endConfirmedMonitorLink。
// 返るのは集計値だけ(氏名・メール・参加者IDは含まれない)。端末へ保存しない。

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../services/app_check.dart';
import 'auth_client.dart';
import 'reception_service.dart';

class MonitorBucket {
  const MonitorBucket({
    required this.label,
    required this.applications,
    required this.checked,
    required this.unchecked,
    required this.planned,
    required this.actual,
    required this.unknownActual,
    this.rate,
  });

  factory MonitorBucket.fromJson(Map<String, dynamic> json) => MonitorBucket(
    label: json['label'] as String? ?? '',
    applications: (json['applications'] as num?)?.toInt() ?? 0,
    checked: (json['checked'] as num?)?.toInt() ?? 0,
    unchecked: (json['unchecked'] as num?)?.toInt() ?? 0,
    planned: (json['planned'] as num?)?.toInt() ?? 0,
    actual: (json['actual'] as num?)?.toInt() ?? 0,
    unknownActual: (json['unknownActual'] as num?)?.toInt() ?? 0,
    rate: (json['rate'] as num?)?.toDouble(),
  );

  final String label;
  final int applications;
  final int checked;
  final int unchecked;
  final int planned;
  final int actual;
  final int unknownActual;
  final double? rate;
}

class MonitorAttribute {
  const MonitorAttribute({
    required this.key,
    required this.label,
    required this.categories,
  });
  final String key;
  final String label;
  final List<MonitorBucket> categories;
}

class MonitorSlotAttribute {
  const MonitorSlotAttribute({
    required this.slotLabel,
    required this.attribute,
    required this.categories,
  });
  final String slotLabel;
  final String attribute;
  final List<MonitorBucket> categories;
}

class MonitorSummary {
  const MonitorSummary({
    required this.total,
    this.advance,
    this.walkIn,
    required this.programs,
    required this.slots,
    required this.attributes,
    required this.slotAttributes,
  });

  factory MonitorSummary.fromJson(Map<String, dynamic> json) {
    List<Map<String, dynamic>> list(Object? v) => v is List
        ? v.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
        : const [];
    List<MonitorBucket> buckets(Object? v) =>
        list(v).map(MonitorBucket.fromJson).toList();
    return MonitorSummary(
      total: MonitorBucket.fromJson(
        Map<String, dynamic>.from(json['total'] as Map? ?? const {}),
      ),
      advance: json['advance'] is Map ? MonitorBucket.fromJson(Map<String,dynamic>.from(json['advance'])) : null,
      walkIn: json['walkIn'] is Map ? MonitorBucket.fromJson(Map<String,dynamic>.from(json['walkIn'])) : null,
      programs: buckets(json['programs']),
      slots: buckets(json['slots']),
      attributes: list(json['attributes'])
          .map(
            (a) => MonitorAttribute(
              key: a['key'] as String? ?? '',
              label: a['label'] as String? ?? '',
              categories: buckets(a['categories']),
            ),
          )
          .toList(),
      slotAttributes: list(json['slotAttributes'])
          .map(
            (a) => MonitorSlotAttribute(
              slotLabel: a['slotLabel'] as String? ?? '',
              attribute: a['attribute'] as String? ?? '',
              categories: buckets(a['categories']),
            ),
          )
          .toList(),
    );
  }

  final MonitorBucket total;
  final MonitorBucket? advance, walkIn;
  final List<MonitorBucket> programs;
  final List<MonitorBucket> slots;
  final List<MonitorAttribute> attributes;
  final List<MonitorSlotAttribute> slotAttributes;
}

enum MonitorStatus { active, expired, ended }

class MonitorResponse {
  const MonitorResponse({
    required this.status,
    this.eventName = '',
    this.dateText = '',
    this.updatedAt,
    this.stale = false,
    this.refreshSeconds = 30,
    this.expiresAt,
    this.summary,
  });

  factory MonitorResponse.fromJson(Map<String, dynamic> json) {
    final status = switch (json['status']) {
      'active' => MonitorStatus.active,
      'ended' => MonitorStatus.ended,
      _ => MonitorStatus.expired,
    };
    final summary = json['summary'];
    return MonitorResponse(
      status: status,
      eventName: json['eventName'] as String? ?? '',
      dateText: json['dateText'] as String? ?? '',
      updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? ''),
      stale: json['stale'] == true,
      refreshSeconds: (json['refreshSeconds'] as num?)?.toInt() ?? 30,
      expiresAt: DateTime.tryParse(json['expiresAt'] as String? ?? ''),
      summary: summary is Map
          ? MonitorSummary.fromJson(Map<String, dynamic>.from(summary))
          : null,
    );
  }

  final MonitorStatus status;
  final String eventName;
  final String dateText;
  final DateTime? updatedAt;
  final bool stale;
  final int refreshSeconds;
  final DateTime? expiresAt;
  final MonitorSummary? summary;
}

/// 閲覧URLが使えない(無効化・存在しない)。
class MonitorLinkInvalid implements Exception {
  const MonitorLinkInvalid();
}

abstract class MonitorSummaryService {
  Future<MonitorResponse> summary(String token);
}

class CallableMonitorSummaryService implements MonitorSummaryService {
  CallableMonitorSummaryService({
    http.Client? httpClient,
    AppCheckTokenProvider? appCheck,
    String? baseUrl,
  }) : _httpClient = httpClient ?? http.Client(),
       _appCheck = appCheck ?? FirebaseAppCheckTokenProvider(),
       baseUrl = baseUrl ?? CallableReceptionService.defaultBaseUrl;

  final http.Client _httpClient;
  final AppCheckTokenProvider _appCheck;
  final String baseUrl;

  @override
  Future<MonitorResponse> summary(String token) async {
    String? appCheckToken;
    try {
      appCheckToken = await _appCheck.token();
    } catch (_) {
      appCheckToken = null;
    }
    if (appCheckToken == null) throw receptionTransportFailure;
    http.Response response;
    try {
      response = await _httpClient
          .post(
            Uri.parse('$baseUrl/getConfirmedMonitorSummary'),
            headers: {
              'Content-Type': 'application/json',
              appCheckHeaderName: appCheckToken,
            },
            body: jsonEncode({
              'data': {'token': token},
            }),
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
      if (result is Map) {
        return MonitorResponse.fromJson(Map<String, dynamic>.from(result));
      }
    }
    final error = decoded is Map && decoded['error'] is Map
        ? decoded['error'] as Map
        : const {};
    if (error['status'] == 'NOT_FOUND') throw const MonitorLinkInvalid();
    throw receptionTransportFailure;
  }
}

class MonitorLink {
  const MonitorLink({
    required this.status,
    required this.token,
    this.expiresAt,
    this.createdAt,
    this.endedAt,
  });

  factory MonitorLink.fromJson(Map<String, dynamic> json) => MonitorLink(
    status: json['status'] as String? ?? '',
    token: json['token'] as String? ?? '',
    expiresAt: DateTime.tryParse(json['expiresAt'] as String? ?? ''),
    createdAt: DateTime.tryParse(json['createdAt'] as String? ?? ''),
    endedAt: DateTime.tryParse(json['endedAt'] as String? ?? ''),
  );

  /// active(公開中) / expired(期限切れ) / ended(公開終了)
  final String status;
  final String token;
  final DateTime? expiresAt;
  final DateTime? createdAt;
  final DateTime? endedAt;

  String url(String origin) => '$origin/m#$token';
}

abstract class MonitorAdminService {
  Future<MonitorLink?> status(String eventId);
  Future<MonitorLink?> issue(String eventId, DateTime expiresAt);
  Future<MonitorLink?> updateExpiry(String eventId, DateTime expiresAt);
  Future<MonitorLink?> revoke(String eventId);
  Future<MonitorLink?> end(String eventId);

  /// 主催者向け実績報告書(集計のみ)。閲覧URLが無くても作れる。
  Future<MonitorResponse> report(String eventId);
}

class CallableMonitorAdminService implements MonitorAdminService {
  CallableMonitorAdminService({
    required this.authClient,
    http.Client? httpClient,
    String? baseUrl,
  }) : _httpClient = httpClient ?? http.Client(),
       baseUrl = baseUrl ?? CallableReceptionService.defaultBaseUrl;

  final AuthClient authClient;
  final http.Client _httpClient;
  final String baseUrl;

  @override
  Future<MonitorLink?> status(String eventId) =>
      _link('getConfirmedMonitorLink', {'eventId': eventId});

  @override
  Future<MonitorLink?> issue(String eventId, DateTime expiresAt) => _link(
    'issueConfirmedMonitorLink',
    {'eventId': eventId, 'expiresAt': expiresAt.toUtc().toIso8601String()},
  );

  @override
  Future<MonitorLink?> updateExpiry(String eventId, DateTime expiresAt) =>
      _link('updateConfirmedMonitorLinkExpiry', {
        'eventId': eventId,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
      });

  @override
  Future<MonitorLink?> revoke(String eventId) =>
      _link('revokeConfirmedMonitorLink', {'eventId': eventId});

  @override
  Future<MonitorLink?> end(String eventId) =>
      _link('endConfirmedMonitorLink', {'eventId': eventId});

  @override
  Future<MonitorResponse> report(String eventId) async {
    final result = await _call('getConfirmedMonitorReport', {
      'eventId': eventId,
    });
    return MonitorResponse.fromJson({...result, 'status': 'active'});
  }

  Future<MonitorLink?> _link(String name, Map<String, dynamic> data) async {
    final result = await _call(name, data);
    final link = result['link'];
    return link is Map
        ? MonitorLink.fromJson(Map<String, dynamic>.from(link))
        : null;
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
    final error = decoded is Map && decoded['error'] is Map
        ? Map<String, dynamic>.from(decoded['error'] as Map)
        : const <String, dynamic>{};
    final message = error['message'];
    if (error['status'] == 'FAILED_PRECONDITION' &&
        message is String &&
        message.isNotEmpty) {
      throw ReceptionException(message);
    }
    throw CallableReceptionService.errorFrom(response.statusCode, decoded);
  }
}

// 事前登録者の分母を固定した区分集計。人数は既存仕様どおりプログラム別延べ人数。
List<(String,num?)> registrationMetrics(MonitorSummary s) {
  final a=s.advance, w=s.walkIn;
  if(a==null || w==null) return [];
  return [
    ('事前参加確定申込件数',a.applications),('事前参加予定人数',a.planned),
    ('事前登録者の実来場申込件数',a.checked),('事前登録者の実来場人数',a.actual),
    ('事前登録者の来場率（%）',a.rate),('当日参加申込件数',w.applications),
    ('当日参加者の実来場人数',w.actual),('全実来場申込件数',s.total.checked),('全実来場人数',s.total.actual),
  ];
}
