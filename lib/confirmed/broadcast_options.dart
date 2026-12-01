// 一斉メールの拡充(改修G)・予約送信(改修H)の画面部品。サーバーが対象・送信元・予約の正しさを必ず確かめ直す
// (ここでの選択は、サーバーへ送る条件を作るだけ)。

import 'package:flutter/material.dart';

/// 送信対象の条件・形式・送信元(原稿の新しい項目)。
class BroadcastOptions {
  String kind = 'all'; // all / attended / absent
  final programIds = <String>{};
  final slots = <String>{}; // "programId\ntimeText"
  final hebel = <String>{};
  String format = 'html';
  final senderName = TextEditingController();
  final replyTo = TextEditingController();
  String? fromEmail; // null = 既定のFrom

  void dispose() {
    senderName.dispose();
    replyTo.dispose();
  }

  Map<String, dynamic> get audience => {
    'kind': kind,
    if (programIds.isNotEmpty) 'programIds': programIds.toList()..sort(),
    if (slots.isNotEmpty)
      'slots': [
        for (final s in slots.toList()..sort())
          {'programId': s.split('\n').first, 'timeText': s.split('\n').last},
      ],
    if (hebel.isNotEmpty)
      'attributes': {'hebelResidence': hebel.toList()..sort()},
  };

  Map<String, dynamic>? get sender {
    final out = <String, dynamic>{
      if (senderName.text.trim().isNotEmpty)
        'senderName': senderName.text.trim(),
      'fromEmail': ?fromEmail,
      if (replyTo.text.trim().isNotEmpty) 'replyTo': replyTo.text.trim(),
    };
    return out.isEmpty ? null : out;
  }

  /// 原稿へ加える項目(新しい形の原稿にする)。
  Map<String, dynamic> get draftFields => {
    'audience': audience,
    'format': format,
    'sender': ?sender,
  };

  void apply(Map saved) {
    final a = saved['audience'];
    kind = a is Map ? (a['kind'] as String? ?? 'all') : 'all';
    programIds
      ..clear()
      ..addAll(
        a is Map ? (a['programIds'] as List? ?? []).cast<String>() : const [],
      );
    slots
      ..clear()
      ..addAll(
        a is Map
            ? [
                for (final s in a['slots'] as List? ?? [])
                  '${(s as Map)['programId']}\n${s['timeText']}',
              ]
            : const [],
      );
    hebel
      ..clear()
      ..addAll(
        a is Map && a['attributes'] is Map
            ? ((a['attributes'] as Map)['hebelResidence'] as List? ?? [])
                  .cast<String>()
            : const [],
      );
    format = saved['format'] as String? ?? 'html';
    final s = saved['sender'];
    senderName.text = s is Map ? s['senderName'] as String? ?? '' : '';
    replyTo.text = s is Map ? s['replyTo'] as String? ?? '' : '';
    fromEmail = s is Map ? s['fromEmail'] as String? : null;
  }
}

const hebelCategoryLabels = {
  'hebelHaus': 'ヘーベルハウスにお住まい',
  'hebelMaison': 'ヘーベルメゾンにお住まい',
  'none': 'いいえ',
  'unset': '未回答',
  'unknown': '未知の分類',
  'missing': '属性未登録',
};

/// 送信対象の条件・形式・送信元の入力欄。
class BroadcastOptionsPanel extends StatelessWidget {
  const BroadcastOptionsPanel({
    super.key,
    required this.options,
    required this.settings,
    required this.enabled,
    required this.onChanged,
  });

  final BroadcastOptions options;
  final Map<String, dynamic>? settings;
  final bool enabled;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final audienceOptions = settings?['audienceOptions'] as Map? ?? const {};
    final programs = audienceOptions['programs'] as List? ?? const [];
    final slots = audienceOptions['slots'] as List? ?? const [];
    final attributes = audienceOptions['attributes'] as Map? ?? const {};
    final hebelCounts = attributes['hebelResidence'] as Map?;
    final senders = settings?['senders'] as Map? ?? const {};
    final allowed = (senders['allowedFrom'] as List? ?? const [])
        .cast<String>();
    void update(VoidCallback change) {
      change();
      onChanged();
    }

    Widget chip(
      String label,
      bool selected,
      ValueChanged<bool> onSelected, {
      Key? key,
    }) => FilterChip(
      key: key,
      label: Text(label),
      selected: selected,
      onSelected: enabled ? (v) => update(() => onSelected(v)) : null,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('送信対象の条件', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 6),
        SegmentedButton<String>(
          key: const Key('broadcastAudienceKind'),
          segments: const [
            ButtonSegment(value: 'all', label: Text('全参加確定者')),
            ButtonSegment(value: 'attended', label: Text('実来場者のみ')),
            ButtonSegment(value: 'absent', label: Text('未来場者のみ')),
          ],
          selected: {options.kind},
          onSelectionChanged: enabled
              ? (s) => update(() => options.kind = s.single)
              : null,
        ),
        const SizedBox(height: 6),
        const Text(
          'プログラム・時間枠・属性を選ぶと、そのいずれかに当てはまる申込だけに送ります(選ばなければ全員)。'
          'プログラムを選んで「実来場者のみ」にすると、そのプログラムを受付済みの申込に送ります。'
          '社内テスト参加者(参加者検索で指定)には送りません。1申込につき1通です。',
          style: TextStyle(fontSize: 12),
        ),
        if (programs.isNotEmpty) ...[
          const SizedBox(height: 8),
          const Text('プログラム'),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final p in programs)
                chip(
                  '${p['name']}(${p['count']})',
                  options.programIds.contains(p['programId']),
                  (v) => v
                      ? options.programIds.add(p['programId'] as String)
                      : options.programIds.remove(p['programId']),
                  key: Key('broadcastProgram-${p['programId']}'),
                ),
            ],
          ),
        ],
        if (slots.isNotEmpty) ...[
          const SizedBox(height: 8),
          const Text('時間枠'),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final s in slots)
                chip(
                  '${s['name']} ${s['timeText'] == '' ? '時間指定なし' : s['timeText']}(${s['count']})',
                  options.slots.contains('${s['programId']}\n${s['timeText']}'),
                  (v) {
                    final key = '${s['programId']}\n${s['timeText']}';
                    v ? options.slots.add(key) : options.slots.remove(key);
                  },
                ),
            ],
          ),
        ],
        if (hebelCounts != null && hebelCounts.isNotEmpty) ...[
          const SizedBox(height: 8),
          const Text('参加者属性(HEBEL)'),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final e in hebelCategoryLabels.entries)
                if (hebelCounts[e.key] != null)
                  chip(
                    '${e.value}(${hebelCounts[e.key]})',
                    options.hebel.contains(e.key),
                    (v) => v
                        ? options.hebel.add(e.key)
                        : options.hebel.remove(e.key),
                  ),
            ],
          ),
        ],
        const SizedBox(height: 16),
        Text('形式と送信元', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 6),
        SegmentedButton<String>(
          key: const Key('broadcastFormat'),
          segments: const [
            ButtonSegment(value: 'html', label: Text('HTMLメール(テキスト版つき)')),
            ButtonSegment(value: 'text', label: Text('テキストメール')),
          ],
          selected: {options.format},
          onSelectionChanged: enabled
              ? (s) => update(() => options.format = s.single)
              : null,
        ),
        const Text(
          '本文に [表示する文字](https://…) と書くと、その文字がリンクになります(テキスト版では「表示する文字（URL）」)。'
          'テキストメールではQR画像を入れられません(Web参加証のURLは入ります)。',
          style: TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const Key('broadcastSenderName'),
          controller: options.senderName,
          enabled: enabled,
          decoration: const InputDecoration(labelText: '送信元の表示名(空欄ならイベントの既定)'),
          onChanged: (_) => onChanged(),
        ),
        const SizedBox(height: 8),
        if (senders['supported'] == true)
          DropdownButtonFormField<String?>(
            key: const Key('broadcastFromEmail'),
            initialValue: allowed.contains(options.fromEmail)
                ? options.fromEmail
                : null,
            decoration: const InputDecoration(
              labelText: '送信元アドレス(認証済みのアドレスだけ)',
            ),
            items: [
              DropdownMenuItem<String?>(
                value: null,
                child: Text('既定(${senders['defaultFrom'] ?? ''})'),
              ),
              for (final a in allowed)
                if (a != senders['defaultFrom'])
                  DropdownMenuItem<String?>(value: a, child: Text(a)),
            ],
            onChanged: enabled
                ? (v) => update(() => options.fromEmail = v)
                : null,
          )
        else
          const Text(
            '送信元アドレスは既定のアドレスを使います(送信サービスが送信元の選択に対応していないため)。',
            key: Key('broadcastFromUnsupported'),
            style: TextStyle(fontSize: 12),
          ),
        const SizedBox(height: 8),
        TextField(
          key: const Key('broadcastReplyTo'),
          controller: options.replyTo,
          enabled: enabled && senders['supported'] == true,
          decoration: const InputDecoration(labelText: '返信先(Reply-To。空欄なら既定)'),
          onChanged: (_) => onChanged(),
        ),
        const Divider(height: 40, thickness: 2),
      ],
    );
  }
}

/// 日本時間の表示(yyyy/MM/dd(曜) HH:mm)。
String jstLabel(DateTime at) {
  final t = at.toUtc().add(const Duration(hours: 9));
  const days = ['月', '火', '水', '木', '金', '土', '日'];
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}/${two(t.month)}/${two(t.day)}(${days[t.weekday - 1]}) ${two(t.hour)}:${two(t.minute)}';
}

/// 日本時間の年月日・時分から、UTCの時刻を作る。
DateTime fromJst(DateTime date, TimeOfDay time) => DateTime.utc(
  date.year,
  date.month,
  date.day,
  time.hour,
  time.minute,
).subtract(const Duration(hours: 9));

const scheduleStatusLabels = {
  'scheduled': '予約中',
  'starting': '送信開始中',
  'started': '送信開始済み',
  'cancelled': '取消済み',
  'missed': '送信見送り(予定時刻を過ぎたため未送信)',
  'failed': '開始できませんでした(未送信)',
};

const scheduleFailureLabels = {
  'too-late': '予定時刻から許容時間を過ぎていました。',
  'start-interrupted': '開始処理が中断したまま時間が過ぎました。',
  'targets-changed': '予約時から対象者が変わりました(対象者を固定する予約のため送っていません)。',
  'no-targets': '送信時点の対象者がいません。',
  'sender-not-allowed': '送信元アドレスが認証済みではありません。',
  'sender-not-supported': '送信サービスが送信元の指定に対応していません。',
};
