// イベントのアーカイブ・復元と、テストイベントの区分の変更(システム管理者専用)。
//
// ■ どの操作も、対象のイベントと「何が変わり、何が変わらないか」を示す確認画面を通す。
// ■ アーカイブできない理由(未返却品・処理中のメールなど)は、押す前から表示する。サーバーも実行時に改めて確認する。

import 'package:flutter/material.dart';

import '../widgets/common.dart';
import 'event_archive.dart';
import 'event_archive_service.dart';
import 'reception_status_page.dart' show formatJstDateTime;

const _muted = Color(0xff5c6670);
const _error = Color(0xffb42318);

class EventArchivePage extends StatefulWidget {
  const EventArchivePage({
    super.key,
    required this.eventId,
    required this.service,
  });
  final String eventId;
  final EventArchiveService service;

  @override
  State<EventArchivePage> createState() => _EventArchivePageState();
}

class _EventArchivePageState extends State<EventArchivePage> {
  EventArchiveStatus? _status;
  bool _busy = false;
  String? _errorText;
  String? _done;

  @override
  void initState() {
    super.initState();
    _guard(() async {});
  }

  /// [action]のあと、必ずサーバーの最新の状態を読み直す。
  Future<void> _guard(Future<void> Function() action, {String? done}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorText = null;
      _done = null;
    });
    String? failure;
    try {
      await action();
    } on EventArchiveException catch (e) {
      failure = e.message;
    }
    try {
      final latest = await widget.service.status(widget.eventId);
      if (mounted) setState(() => _status = latest);
    } on EventArchiveException catch (e) {
      failure ??= e.message;
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _errorText = failure;
        _done = failure == null ? done : null;
      });
    }
  }

  Future<void> _confirm({
    required String title,
    required List<String> lines,
    required String confirmLabel,
    required Future<void> Function(EventArchiveStatus current) action,
    required String done,
  }) async {
    final current = _status!;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                current.eventName,
                key: const Key('archive-confirm-event'),
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text(
                '${formatDateTimeMinute(current.startAt)} / '
                '${current.venue.isEmpty ? '会場未設定' : current.venue}',
                style: const TextStyle(color: _muted),
              ),
              const SizedBox(height: 12),
              for (final line in lines)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text('・$line'),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('やめる'),
          ),
          FilledButton(
            key: const Key('archive-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await _guard(() => action(current), done: done);
  }

  void _archive() => _confirm(
    title: 'イベントをアーカイブします',
    lines: const [
      '通常の一覧から外れ、「アーカイブ」に表示されます。',
      '受付・参加者の変更・メール送信・クロークの預かりと返却はできなくなります。',
      '発行済みの受付スタッフ用QRは使えなくなります（復元しても元には戻りません）。',
      '参加者・受付・メール・クロークなどの記録はすべて残り、閲覧と出力はこれまでどおりできます。',
      '必要になったら復元できます。',
    ],
    confirmLabel: 'アーカイブする',
    action: widget.service.archive,
    done: 'アーカイブしました。',
  );

  void _restore() => _confirm(
    title: 'イベントを復元します',
    lines: [
      '「${_status!.restoredCategory.label}」の一覧に戻り、受付・変更・メール送信などが再びできるようになります。',
      '記録はアーカイブ前のまま変わりません。',
      '復元しても、メールは自動で送信されません。',
      '以前の受付スタッフ用QRは使えないままです。受付を行う場合は、新しいQRを表示してください。',
    ],
    confirmLabel: '復元する',
    action: widget.service.restore,
    done: '復元しました。',
  );

  void _setTest(bool isTest) => _confirm(
    title: isTest ? 'テストイベントに移します' : '通常イベントに移します',
    lines: [
      '「${(isTest ? EventCategory.test : EventCategory.normal).label}」の一覧に表示されます。',
      '変わるのは一覧の分け方だけです。受付・メール・集計・出力の動作と記録は変わりません。',
    ],
    confirmLabel: '移す',
    action: (current) => widget.service.setTestEvent(current, isTest),
    done: isTest ? 'テストイベントに移しました。' : '通常イベントに移しました。',
  );

  Widget _card(String title, List<Widget> children) => Card(
    margin: const EdgeInsets.only(bottom: 12),
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    ),
  );

  Widget _button(Key key, String label, VoidCallback? onPressed) => Align(
    alignment: Alignment.centerLeft,
    child: FilledButton.tonal(
      key: key,
      onPressed: _busy ? null : onPressed,
      child: Text(label),
    ),
  );

  String _who(DateTime? at, String? email) => [
    if (at != null) formatJstDateTime(at),
    email ?? '実行者のメールアドレスなし',
  ].join('　');

  @override
  Widget build(BuildContext context) {
    final s = _status;
    return PageFrame(
      title: 'アーカイブ・テスト区分',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_errorText != null)
            Container(
              key: const Key('archive-error'),
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(12),
              color: const Color(0xffffe8e8),
              child: Text(_errorText!),
            ),
          if (_done != null)
            Container(
              key: const Key('archive-done'),
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(12),
              color: const Color(0xffe7f5ec),
              child: Text(
                _done!,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          if (s != null) ...[
            _card(s.eventName, [
              Text(
                '${formatDateTimeMinute(s.startAt)} / '
                '${s.venue.isEmpty ? '会場未設定' : s.venue}',
                style: const TextStyle(color: _muted),
              ),
              const SizedBox(height: 8),
              Text(
                '現在の区分：${s.category.label}',
                key: const Key('archive-category'),
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              if (s.archived)
                Text(
                  'アーカイブ：${_who(s.archivedAt, s.archivedByEmail)}',
                  key: const Key('archive-by'),
                ),
            ]),
            if (s.archived)
              _card('復元', [
                Text('「${s.restoredCategory.label}」の一覧へ戻し、運営の操作を再びできるようにします。'),
                const SizedBox(height: 10),
                _button(
                  const Key('archive-restore'),
                  'このイベントを復元…',
                  _restore,
                ),
              ])
            else ...[
              _card('アーカイブ', [
                const Text('終了したイベントを通常の一覧から外し、閲覧専用にします。記録はすべて残り、後から復元できます。'),
                const SizedBox(height: 10),
                if (s.blockers.isNotEmpty)
                  Container(
                    key: const Key('archive-blockers'),
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    color: const Color(0xffffe8e8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '今はアーカイブできません',
                          style: TextStyle(
                            color: _error,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        for (final b in s.blockers) Text('・$b'),
                      ],
                    ),
                  ),
                _button(
                  const Key('archive-archive'),
                  'このイベントをアーカイブ…',
                  s.blockers.isEmpty ? _archive : null,
                ),
              ]),
              _card('テストイベントの区分', [
                Text(
                  s.isTestEvent
                      ? 'テストイベントとして、通常のイベントとは別の一覧に表示しています。'
                      : '確認や練習に使うイベントを、通常のイベントとは別の一覧に分けられます。',
                ),
                const SizedBox(height: 10),
                _button(
                  const Key('archive-set-test'),
                  s.isTestEvent ? '通常イベントに移す…' : 'テストイベントに移す…',
                  () => _setTest(!s.isTestEvent),
                ),
              ]),
            ],
            if (s.history.isNotEmpty)
              _card('操作履歴', [
                for (final h in s.history)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text('${h.action}　${_who(h.at, h.byEmail)}'),
                  ),
              ]),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              key: const Key('archive-reload'),
              onPressed: _busy ? null : () => _guard(() async {}),
              child: const Text('最新の状態を読み込む'),
            ),
          ),
        ],
      ),
    );
  }
}
