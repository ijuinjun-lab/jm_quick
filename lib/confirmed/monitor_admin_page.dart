// 主催者向けモニターの管理(改修E。イベント管理者以上)。閲覧URL・QRの発行、期限の変更、無効化、公開終了。
// 公開終了は取り消せない(同じURLのまま「このイベントは終了しました。」だけを表示し、集計の取得も止まる)。データは削除しない。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../widgets/common.dart';
import 'monitor_service.dart';
import 'reception_service.dart';

const _muted = Color(0xff5c6670);
const _danger = Color(0xffb42318);

String _jst(DateTime at) {
  final t = at.toUtc().add(const Duration(hours: 9));
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}/${two(t.month)}/${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

/// 期限の選択肢(発行・変更時)。日本時間の23:59まで。
List<({String label, DateTime at})> monitorExpiryChoices(DateTime now) {
  DateTime endOfJstDay(int daysAhead) {
    final jst = now.toUtc().add(const Duration(hours: 9));
    return DateTime.utc(
      jst.year,
      jst.month,
      jst.day + daysAhead,
      23,
      59,
    ).subtract(const Duration(hours: 9));
  }

  return [
    (label: '今日の23:59まで', at: endOfJstDay(0)),
    (label: '明日の23:59まで', at: endOfJstDay(1)),
    (label: '3日後の23:59まで', at: endOfJstDay(3)),
    (label: '7日後の23:59まで', at: endOfJstDay(7)),
    (label: '13日後の23:59まで', at: endOfJstDay(13)),
  ];
}

class MonitorAdminPage extends StatefulWidget {
  const MonitorAdminPage({
    super.key,
    required this.eventId,
    required this.eventName,
    required this.service,
    this.baseUri,
    DateTime Function()? clock,
  }) : _clock = clock;

  final String eventId;
  final String eventName;
  final MonitorAdminService service;
  final Uri? baseUri;
  final DateTime Function()? _clock;

  @override
  State<MonitorAdminPage> createState() => _MonitorAdminPageState();
}

class _MonitorAdminPageState extends State<MonitorAdminPage> {
  MonitorLink? _link;
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int _expiryChoice = 1;

  DateTime get _now => (widget._clock ?? DateTime.now)();
  String get _origin => (widget.baseUri ?? Uri.base).origin;

  @override
  void initState() {
    super.initState();
    _run(() => widget.service.status(widget.eventId), initial: true);
  }

  Future<void> _run(
    Future<MonitorLink?> Function() action, {
    bool initial = false,
    String? done,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final link = await action();
      if (!mounted) return;
      setState(() => _link = link);
      if (done != null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(done)));
      }
    } on ReceptionException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = '処理できませんでした。もう一度お試しください。');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          if (initial) _loading = false;
        });
      }
    }
  }

  Future<bool> _confirm(
    String title,
    String body,
    String action, {
    bool danger = false,
  }) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('やめる'),
            ),
            FilledButton(
              style: danger
                  ? FilledButton.styleFrom(backgroundColor: _danger)
                  : null,
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  @override
  Widget build(BuildContext context) {
    final link = _link;
    final choices = monitorExpiryChoices(_now);
    return PageFrame(
      title: '主催者モニター',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.eventName,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 6),
          const Text(
            '主催者がログインせずに来場状況(集計値だけ)を見られる閲覧専用ページです。30秒ごとに自動で更新されます。個人情報は表示されません。'
            '社内テスト参加者は、「参加者検索・QR表示」で指定したものだけが集計から除かれます。',
            style: TextStyle(color: _muted),
          ),
          const SizedBox(height: 16),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else ...[
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  _error!,
                  key: const Key('monitor-admin-error'),
                  style: const TextStyle(color: _danger),
                ),
              ),
            if (link == null || link.status == 'revoked')
              ..._issueSection(choices),
            if (link != null && link.status != 'revoked')
              ..._linkSection(link, choices),
          ],
        ],
      ),
    );
  }

  List<Widget> _expiryPicker(List<({String label, DateTime at})> choices) => [
    DropdownButtonFormField<int>(
      key: const Key('monitor-expiry'),
      initialValue: _expiryChoice,
      decoration: const InputDecoration(labelText: '閲覧期限'),
      items: [
        for (var i = 0; i < choices.length; i++)
          DropdownMenuItem(
            value: i,
            child: Text('${choices[i].label}（${_jst(choices[i].at)}）'),
          ),
      ],
      onChanged: _busy ? null : (v) => setState(() => _expiryChoice = v ?? 1),
    ),
  ];

  List<Widget> _issueSection(List<({String label, DateTime at})> choices) => [
    ..._expiryPicker(choices),
    const SizedBox(height: 12),
    FilledButton.icon(
      key: const Key('monitor-issue'),
      onPressed: _busy
          ? null
          : () => _run(
              () => widget.service.issue(
                widget.eventId,
                choices[_expiryChoice].at,
              ),
              done: '閲覧URLを発行しました。',
            ),
      icon: const Icon(Icons.link),
      label: const Text('閲覧URLとQRを発行する'),
    ),
  ];

  List<Widget> _linkSection(
    MonitorLink link,
    List<({String label, DateTime at})> choices,
  ) {
    final url = link.url(_origin);
    final ended = link.status == 'ended';
    final expired = link.status == 'expired';
    return [
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                ended
                    ? '公開終了'
                    : expired
                    ? '閲覧期限切れ'
                    : '公開中',
                key: const Key('monitor-admin-status'),
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: ended || expired ? _danger : const Color(0xff067647),
                ),
              ),
              if (link.expiresAt != null && !ended)
                Text('閲覧期限：${_jst(link.expiresAt!)}（日本時間）'),
              if (ended && link.endedAt != null)
                Text(
                  '公開終了：${_jst(link.endedAt!)}（日本時間）。このURLでは「このイベントは終了しました。」だけが表示されます。',
                ),
              const SizedBox(height: 12),
              if (!ended) ...[
                Center(
                  child: Container(
                    color: Colors.white,
                    padding: const EdgeInsets.all(8),
                    child: QrImageView(
                      key: ValueKey('monitor-qr:$url'),
                      data: url,
                      size: 220,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              SelectableText(url, key: const Key('monitor-url')),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: url));
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('URLをコピーしました。')),
                        );
                      }
                    },
                    icon: const Icon(Icons.copy),
                    label: const Text('URLをコピー'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      if (!ended) ...[
        const SizedBox(height: 16),
        ..._expiryPicker(choices),
        const SizedBox(height: 8),
        OutlinedButton(
          key: const Key('monitor-update-expiry'),
          onPressed: _busy
              ? null
              : () => _run(
                  () => widget.service.updateExpiry(
                    widget.eventId,
                    choices[_expiryChoice].at,
                  ),
                  done: '閲覧期限を変更しました。',
                ),
          child: const Text('閲覧期限を変更する'),
        ),
        const SizedBox(height: 24),
        const Text('イベントが終わったら', style: TextStyle(fontWeight: FontWeight.bold)),
        const Text(
          '「公開を終了する」と、同じURLのままイベント名・開催日・「このイベントは終了しました。」だけが表示され、集計の取得も止まります。'
          '公開終了は取り消せず、このイベントで新しいURLも発行できません。イベントのデータは削除されません。',
          style: TextStyle(color: _muted),
        ),
        const SizedBox(height: 8),
        FilledButton(
          key: const Key('monitor-end'),
          style: FilledButton.styleFrom(backgroundColor: _danger),
          onPressed: _busy
              ? null
              : () async {
                  if (!await _confirm(
                    '公開を終了します',
                    '取り消せません。このイベントのモニターは「終了しました」の表示になります。',
                    '公開を終了する',
                    danger: true,
                  )) {
                    return;
                  }
                  await _run(
                    () => widget.service.end(widget.eventId),
                    done: '公開を終了しました。',
                  );
                },
          child: const Text('公開を終了する'),
        ),
        const SizedBox(height: 12),
        TextButton(
          key: const Key('monitor-revoke'),
          style: TextButton.styleFrom(foregroundColor: _danger),
          onPressed: _busy
              ? null
              : () async {
                  if (!await _confirm(
                    'URLを無効にします',
                    'このURLは使えなくなります(QRも同じです)。必要なら新しいURLを発行できます。',
                    '無効にする',
                    danger: true,
                  )) {
                    return;
                  }
                  await _run(
                    () => widget.service.revoke(widget.eventId),
                    done: 'URLを無効にしました。',
                  );
                },
          child: const Text('URLを無効にする(誤って共有した場合など)'),
        ),
      ],
    ];
  }
}
