// 一斉メール画面のテスト用: 改修G・Hで画面が追加で呼ぶ読み取り専用API(予約一覧・対象者確認)に、
// 各テストのモックが返した送信対象から答える(各テストの既存の呼び出し順・内容の確認はそのまま)。
import 'dart:convert';

import 'package:http/http.dart' as http;

typedef MockHandler = Future<http.Response> Function(http.Request request);

MockHandler withBroadcastExtras(
  MockHandler handler, {
  List schedules = const [],
}) {
  List recipients = const [];
  http.Response ok(Object result) => http.Response(
    jsonEncode({'result': result}),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
  return (request) async {
    final path = request.url.path;
    if (path == '/listConfirmedBroadcastSchedules') {
      return ok({'schedules': schedules});
    }
    if (path == '/listConfirmedBroadcastTargets') {
      final draft = (jsonDecode(request.body)['data'] as Map)['draft'] as Map;
      final excluded = (draft['excludedParticipantIds'] as List? ?? const [])
          .toSet();
      final list = recipients
          .where((r) => !excluded.contains((r as Map)['participantId']))
          .toList();
      return ok({
        'recipients': list,
        'targetCount': list.length,
        'confirmation': 'targets',
        'testExcludedCount': 0,
        'audienceExcludedCount': 0,
      });
    }
    final response = await handler(request);
    if (path == '/getConfirmedBroadcastSettings' &&
        response.statusCode == 200) {
      final body = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
      final result = body['result'] as Map? ?? const {};
      recipients = result['recipients'] as List? ?? const [];
    }
    return response;
  };
}
