// クローク管理の画面で共通に使う部品。

import 'dart:async';

import 'package:flutter/material.dart';

import 'cloak_service.dart';
import 'participant_search_service.dart';

const cloakMuted = Color(0xff5c6670);
const cloakOk = Color(0xff067647);
const cloakWarn = Color(0xffb54708);
const cloakError = Color(0xffb42318);

/// 案内・警告・エラーの枠。
class CloakNotice extends StatelessWidget {
  const CloakNotice(this.text, {super.key, this.color = cloakError});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.symmetric(vertical: 8),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.08),
      border: Border.all(color: color),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      text,
      style: TextStyle(color: color, fontWeight: FontWeight.w600),
    ),
  );
}

class CloakSection extends StatelessWidget {
  const CloakSection({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Card(
      child: Padding(padding: const EdgeInsets.all(16), child: child),
    ),
  );
}

/// 項目名と値(値が長くても折り返す)。
class CloakInfoRow extends StatelessWidget {
  const CloakInfoRow(this.label, this.value, {super.key});
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 110,
          child: Text(label, style: const TextStyle(color: cloakMuted)),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
      ],
    ),
  );
}

/// 参加者の情報(返却時に、本人と照合するために大きく表示する)。入場受付の状態は参考表示だけで、操作の条件にはしない。
class CloakParticipantCard extends StatelessWidget {
  const CloakParticipantCard({super.key, required this.participant});
  final CloakParticipant? participant;

  @override
  Widget build(BuildContext context) {
    final p = participant;
    if (p == null) {
      return const CloakSection(child: Text('参加者の記録が見つかりません。番号札と控えを照合してください。'));
    }
    return CloakSection(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${p.name} 様',
            key: const Key('cloak-participant-name'),
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
          ),
          if (p.kana.isNotEmpty)
            Text(p.kana, style: const TextStyle(color: cloakMuted)),
          if (p.sourceReference.isNotEmpty)
            Text(
              '申込番号：${p.sourceReference}',
              style: const TextStyle(color: cloakMuted),
            ),
          const SizedBox(height: 6),
          if (p.programs.isEmpty)
            const Text('有効な参加資格はありません', style: TextStyle(color: cloakWarn)),
          for (final program in p.programs)
            Text(
              '${program.name}${program.timeText.isEmpty ? '' : ' ${program.timeText}'}'
              '（入場受付：${program.checkedIn ? '済み' : 'まだ'}）',
            ),
        ],
      ),
    );
  }
}

/// 氏名などで参加者を探して選ぶ。選んだ参加者のIDを返す。
Future<String?> pickCloakParticipant(
  BuildContext context, {
  required CallableCloakService service,
  required String eventId,
}) => Navigator.of(context).push<String>(
  MaterialPageRoute(
    builder: (_) => _ParticipantPicker(service: service, eventId: eventId),
  ),
);

class _ParticipantPicker extends StatefulWidget {
  const _ParticipantPicker({required this.service, required this.eventId});
  final CallableCloakService service;
  final String eventId;
  @override
  State<_ParticipantPicker> createState() => _ParticipantPickerState();
}

class _ParticipantPickerState extends State<_ParticipantPicker> {
  Timer? _timer;
  int _generation = 0;
  SearchResult? _result;
  String? _error;
  bool _loading = false;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _changed(String text) {
    _timer?.cancel();
    final generation = ++_generation;
    if (text.trim().isEmpty) {
      setState(() {
        _result = null;
        _error = null;
        _loading = false;
      });
      return;
    }
    _timer = Timer(const Duration(milliseconds: 300), () async {
      setState(() => _loading = true);
      SearchResult? result;
      String? error;
      try {
        result = await widget.service.search.search(
          eventId: widget.eventId,
          query: text,
        );
      } catch (e) {
        error = '$e';
      }
      if (!mounted || generation != _generation) return;
      setState(() {
        _result = result;
        _error = error;
        _loading = false;
      });
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('参加者を探す')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextField(
              key: const Key('cloak-search'),
              autofocus: true,
              onChanged: _changed,
              decoration: const InputDecoration(
                labelText: '氏名・ふりがな・申込番号',
                prefixIcon: Icon(Icons.search),
              ),
            ),
            if (_loading) const LinearProgressIndicator(),
            if (_error != null) CloakNotice(_error!),
            if (_result != null && _result!.hits.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('該当する参加者はいません。'),
              ),
            for (final hit in _result?.hits ?? const <SearchHit>[])
              Card(
                margin: const EdgeInsets.only(top: 8),
                child: ListTile(
                  title: Text(hit.name),
                  subtitle: Text(
                    [
                      if (hit.kana.isNotEmpty) hit.kana,
                      if (hit.sourceReference.isNotEmpty) hit.sourceReference,
                      if (hit.programs.isNotEmpty)
                        hit.programs.map((p) => p.name).join('・'),
                    ].join('\n'),
                  ),
                  onTap: () => Navigator.of(context).pop(hit.participantId),
                ),
              ),
            if (_result?.truncated == true)
              const Text('候補が多いため一部だけ表示しています。文字を追加してください。'),
          ],
        ),
      ),
    ),
  );
}

/// 預かる品(管理番号と種別。複数可)と公演の入力値。
class CloakItemsController {
  final rows = <({TextEditingController tag, ValueNotifier<String?> type})>[];
  String? programId;

  void add(String? type) => rows.add((
    tag: TextEditingController(),
    type: ValueNotifier<String?>(type),
  ));

  void dispose() {
    for (final r in rows) {
      r.tag.dispose();
      r.type.dispose();
    }
  }

  /// 入力の不足があれば案内文を返す(なければnull)。番号の形式・重複はサーバーが検証する。
  String? problem(int programCount) {
    if (rows.any((r) => r.tag.text.trim().isEmpty)) return '管理番号を入力してください。';
    if (rows.any((r) => r.type.value == null)) return '種別を選んでください。';
    if (programCount > 1 && programId == null) return 'どの公演で預かるかを選んでください。';
    return null;
  }

  List<({String tagNumber, String itemTypeId})> get items => [
    for (final r in rows)
      (tagNumber: r.tag.text.trim(), itemTypeId: r.type.value!),
  ];
}

class CloakItemsForm extends StatefulWidget {
  const CloakItemsForm({
    super.key,
    required this.itemTypes,
    required this.programs,
    required this.enabled,
    required this.controller,
  });
  final List<CloakItemType> itemTypes;

  /// 参加者の公演(2つ以上ある場合だけ選択欄を出す)。
  final List<CloakEventProgram> programs;
  final bool enabled;
  final CloakItemsController controller;
  @override
  State<CloakItemsForm> createState() => _CloakItemsFormState();
}

class _CloakItemsFormState extends State<CloakItemsForm> {
  String? get _defaultType =>
      widget.itemTypes.isEmpty ? null : widget.itemTypes.first.itemTypeId;

  @override
  void initState() {
    super.initState();
    if (widget.controller.rows.isEmpty) widget.controller.add(_defaultType);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.programs.length > 1) ...[
          const Text('公演', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final p in widget.programs)
                ChoiceChip(
                  label: Text(p.name),
                  selected: c.programId == p.programId,
                  onSelected: widget.enabled
                      ? (_) => setState(() => c.programId = p.programId)
                      : null,
                ),
            ],
          ),
          const SizedBox(height: 14),
        ],
        for (final (index, row) in c.rows.indexed)
          Padding(
            key: ObjectKey(row.tag),
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                Expanded(
                  flex: 4,
                  child: TextField(
                    key: Key('cloak-tag-$index'),
                    controller: row.tag,
                    enabled: widget.enabled,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                    ),
                    decoration: const InputDecoration(labelText: '管理番号'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 5,
                  child: DropdownButtonFormField<String>(
                    key: Key('cloak-type-$index'),
                    initialValue: row.type.value,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '種別'),
                    items: [
                      for (final t in widget.itemTypes)
                        DropdownMenuItem(
                          value: t.itemTypeId,
                          child: Text(t.name, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: widget.enabled
                        ? (v) => row.type.value = v
                        : null,
                  ),
                ),
                if (c.rows.length > 1)
                  IconButton(
                    tooltip: 'この品を外す',
                    icon: const Icon(Icons.close),
                    onPressed: widget.enabled
                        ? () => setState(() => c.rows.removeAt(index))
                        : null,
                  ),
              ],
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('cloak-add-item'),
            onPressed: widget.enabled && c.rows.length < 10
                ? () => setState(() => c.add(_defaultType))
                : null,
            icon: const Icon(Icons.add),
            label: const Text('同じ組の品をもう1つ追加'),
          ),
        ),
      ],
    );
  }
}

/// 上限を超える登録の確認(イベント管理者の紙台帳入力・返却の取消だけ)。
Future<bool> confirmOverCapacity(BuildContext context, String message) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('保管上限を超えます'),
        content: Text('$message\n\n実物を既に預かっている場合だけ登録してください。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('やめる'),
          ),
          FilledButton(
            key: const Key('cloak-over-capacity-ok'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('上限を超えて登録する'),
          ),
        ],
      ),
    ) ??
    false;

/// 結果が分からない操作の案内と、同じ操作の再確認。確定したら[onResolved]を呼ぶ。
class CloakPendingNotice extends StatefulWidget {
  const CloakPendingNotice({
    super.key,
    required this.operations,
    required this.onResolved,
  });
  final CloakOperations operations;

  /// 成功なら結果、サーバーが拒否して登録されなかったことが確定したら例外を渡す。
  final void Function(CloakResult? result, CloakException? refused) onResolved;
  @override
  State<CloakPendingNotice> createState() => _CloakPendingNoticeState();
}

class _CloakPendingNoticeState extends State<CloakPendingNotice> {
  bool _busy = false;
  String? _error;

  Future<void> _resend() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.operations.resend();
      if (mounted) widget.onResolved(result, null);
    } on CloakException catch (e) {
      if (!mounted) return;
      if (e.uncertain) {
        setState(() => _error = e.message);
      } else {
        widget.onResolved(null, e);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = widget.operations.pending;
    if (pending == null) return const SizedBox.shrink();
    return CloakSection(
      child: Column(
        key: const Key('cloak-pending'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CloakNotice(
            '通信が不安定なため、「${pending.label}」が登録できたか確認できていません。\n'
            '通信が回復したら、下のボタンで確認してください。何度押しても二重に登録されません。',
            color: cloakWarn,
          ),
          if (_error != null) CloakNotice(_error!),
          FilledButton(
            key: const Key('cloak-resend'),
            onPressed: _busy ? null : _resend,
            child: Text(_busy ? '確認しています…' : '結果を確認する'),
          ),
        ],
      ),
    );
  }
}
