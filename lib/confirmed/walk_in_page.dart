import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'participant_search_service.dart';
import 'walk_in_storage.dart';
import 'reception_service.dart';

class WalkInPage extends StatefulWidget {
  const WalkInPage({super.key, required this.eventId, required this.service});
  final String eventId;
  final CallableParticipantSearchService service;
  @override
  State<WalkInPage> createState() => _WalkInPageState();
}

class _WalkInPageState extends State<WalkInPage> {
  final _name = TextEditingController(),
      _kana = TextEditingController(),
      _email = TextEditingController();
  final _form = GlobalKey<FormState>();
  List<Map<String, dynamic>> _programs = [];
  final _selected = <String, Map<String, dynamic>>{};
  bool _busy = true, _hebel = false;
  String _attribute = 'unset';
  String? _error;
  Map<String, dynamic>? _pending, _review;
  String get _key =>
      'jm-walkin-${widget.service.authClient.currentEmail}-${widget.eventId}';
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final saved = readWalkIn(_key);
      if (saved != null) {
        _pending = Map<String, dynamic>.from(jsonDecode(saved) as Map);
      }
      if (_pending != null) {
        _name.text = _pending!['name'];
        _kana.text = _pending!['kana'];
        _email.text = _pending!['email'];
        _attribute = _pending!['hebelResidence'] ?? 'unset';
        for (final q in _pending!['qualifications']) {
          _selected[q['programId']] = Map<String, dynamic>.from(q);
        }
      }
      final options = await widget.service.walkIn('getConfirmedWalkInOptions', {
        'eventId': widget.eventId,
      });
      _programs = (options['programs'] as List)
          .map((p) => Map<String, dynamic>.from(p as Map))
          .toList();
      _hebel = options['hebelResidence'] == true;
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _submit() async {
    if (_busy || !(_form.currentState?.validate() ?? false)) return;
    if (_selected.isEmpty) {
      setState(() => _error = '参加プログラムを選択してください。');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      _pending ??= {
        'eventId': widget.eventId,
        'requestId': List.generate(
          24,
          (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join(),
        'name': _name.text.trim(),
        'kana': _kana.text.trim(),
        'email': _email.text.trim(),
        'qualifications': _selected.values.toList(),
        if (_hebel) 'hebelResidence': _attribute,
      };
      if (_review != null) _pending!['confirmation'] = _review!['confirmation'];
      saveWalkIn(_key, jsonEncode(_pending)); // 送信前に保存。通信結果不明時は同じ要求だけを再送。
      final result = await widget.service.walkIn(
        'registerConfirmedWalkIn',
        _pending!,
      );
      if (result['needsConfirmation'] == true) {
        _pending!.remove('confirmation');
        saveWalkIn(_key, jsonEncode(_pending));
        if (mounted) setState(() => _review = result);
      } else {
        clearWalkIn(_key);
        if (mounted) {
          Navigator.of(context).pop(result['participantId'] as String);
        }
      }
    } catch (e) {
      if (e is ReceptionException &&
          !e.uncertain &&
          (_pending?['confirmation'] == null ||
              [
                'invalid-program-slot',
                'invalid-qualification',
                'event-ended',
                'invalid-event',
              ].contains(e.code))) {
        clearWalkIn(_key);
        _pending = null;
        _review = null;
      }
      if (mounted) {
        setState(
          () => _error = '$e\n通信結果が不明な場合も同じ登録を再確認します。別画面から新規登録しないでください。',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _kana.dispose();
    _email.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('当日参加者登録')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: Form(
          key: _form,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const Text(
                'メールなしで登録できます。今受付するプログラムだけ「今受付する」を選択してください。メールは自動送信しません。',
              ),
              if (_pending != null)
                const Text('登録確認中：入力を固定しています。再試行しても二重登録されません。'),
              for (final field in [
                (_name, '氏名'),
                (_kana, 'ふりがな'),
                (_email, 'メールアドレス（任意）'),
              ])
                TextFormField(
                  controller: field.$1,
                  enabled: !_busy && _pending == null,
                  decoration: InputDecoration(labelText: field.$2),
                  keyboardType: field.$1 == _email
                      ? TextInputType.emailAddress
                      : TextInputType.text,
                  validator: (v) {
                    final text = v?.trim() ?? '';
                    if (field.$1 == _email) {
                      return text.isNotEmpty &&
                              !RegExp(
                                r'^[^\s@]+@[^\s@]+\.[^\s@]+$',
                              ).hasMatch(text)
                          ? 'メールアドレスを確認してください'
                          : text.length > 254
                          ? '254文字以内で入力してください'
                          : null;
                    }
                    return text.isEmpty || text.length > 100
                        ? '1〜100文字で入力してください'
                        : null;
                  },
                ),
              if (_hebel)
                DropdownButtonFormField<String>(
                  initialValue: _attribute,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'HEBEL属性'),
                  items: const [
                    DropdownMenuItem(value: 'unset', child: Text('未回答')),
                    DropdownMenuItem(
                      value: 'hebelHaus',
                      child: Text('ヘーベルハウス（メゾンオーナー含む）'),
                    ),
                    DropdownMenuItem(
                      value: 'hebelMaison',
                      child: Text('ヘーベルメゾン'),
                    ),
                    DropdownMenuItem(value: 'none', child: Text('該当なし')),
                  ],
                  onChanged: _busy || _pending != null
                      ? null
                      : (v) => setState(() => _attribute = v!),
                ),
              for (final p in _programs) ...[
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(p['name'] as String),
                  value: _selected.containsKey(p['programId']),
                  onChanged: _busy || _pending != null
                      ? null
                      : (v) => setState(() {
                          if (v == true) {
                            _selected[p['programId']] = {
                              'programId': p['programId'],
                              'plannedCount': 1,
                              'slotLabel':
                                  (p['slots'] as List).firstOrNull ?? '',
                              'checkIn': false,
                            };
                          } else {
                            _selected.remove(p['programId']);
                          }
                        }),
                ),
                if (_selected.containsKey(p['programId'])) ...[
                  if ((p['slots'] as List).isNotEmpty)
                    DropdownButtonFormField<String>(
                      initialValue: _selected[p['programId']]!['slotLabel'],
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: '参加時間枠'),
                      items: [
                        for (final slot in p['slots'])
                          DropdownMenuItem(
                            value: slot as String,
                            child: Text(slot),
                          ),
                      ],
                      onChanged: _busy || _pending != null
                          ? null
                          : (v) => _selected[p['programId']]!['slotLabel'] = v,
                    ),
                  TextFormField(
                    initialValue:
                        '${_selected[p['programId']]!['plannedCount']}',
                    enabled: !_busy && _pending == null,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '参加人数'),
                    validator: (v) {
                      final n = int.tryParse(v ?? '');
                      return n == null || n < 1 || n > 999
                          ? '1〜999名で入力してください'
                          : null;
                    },
                    onChanged: (v) =>
                        _selected[p['programId']]!['plannedCount'] =
                            int.tryParse(v),
                  ),
                  CheckboxListTile(
                    title: const Text('今受付する'),
                    value: _selected[p['programId']]!['checkIn'] == true,
                    onChanged: _busy || _pending != null
                        ? null
                        : (v) => setState(
                            () => _selected[p['programId']]!['checkIn'] = v,
                          ),
                  ),
                ],
              ],
              if (_review != null) ...[
                const Divider(),
                const Text(
                  '登録内容の確認',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                for (final q in _selected.values)
                  Text(
                    '${_programs.firstWhere((p) => p['programId'] == q['programId'])['name']} ${q['slotLabel']} ${q['plannedCount']}名：${q['checkIn'] == true ? '受付確定' : '未受付で登録'}',
                  ),
                for (final w in _review!['warnings']) Text(w as String),
                if ((_review!['candidates'] as List).isNotEmpty)
                  const Text('既存参加者の重複候補です。別の申込であることを確認してください。'),
                for (final c in _review!['candidates'])
                  Text('${c['name']} ／ ${c['sourceReference']}'),
                if (!_pending!.containsKey('confirmation'))
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () {
                            clearWalkIn(_key);
                            setState(() {
                              _pending = null;
                              _review = null;
                            });
                          },
                    child: const Text('入力を修正する'),
                  ),
              ],
              if (_error != null)
                Text(_error!, style: const TextStyle(color: Colors.red)),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _busy ? null : _submit,
                child: Text(
                  _busy
                      ? '処理中…'
                      : _review != null
                      ? '確認して登録・選択分を受付'
                      : _pending != null
                      ? '同じ登録の結果を確認・再試行'
                      : '登録内容を確認',
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
