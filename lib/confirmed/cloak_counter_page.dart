// クロークの窓口(預かり受付・返却受付)。スマートフォンで、QR読取 → 番号の入力/照合 → 確定 を続けて行う。
//
// ■ 入場受付の画面・処理は使わない(カメラ部品とQRの形式の検証だけを共用する)。QRを読んでも入場受付は変わらない。
// ■ 返却は、半券の照合と、参加者の確認(QRの一致、または本人確認)の両方を済ませないと確定できない(サーバーも検証する)。
// ■ カメラは1つだけ起動して維持し、参加者を表示している間は解析だけを止める(入場受付と同じ方式)。

import 'package:flutter/material.dart';

import 'cloak_service.dart';
import 'cloak_widgets.dart';
import 'qr_scanner.dart';
import 'qr_scanner_page.dart' show QrCameraErrorView, QrSurfaceBuilder;
import 'web_qr_camera.dart';

enum CloakCounterMode {
  deposit('預かり受付'),
  giveBack('返却受付');

  const CloakCounterMode(this.title);
  final String title;
}

/// 読み取り・検索で決まった対象。
typedef CloakTarget = ({
  String? participantId,
  String? publicId,
  String? tagNumber,
});

class CloakCounterPage extends StatefulWidget {
  const CloakCounterPage({
    super.key,
    required this.mode,
    required this.operations,
    required this.settings,
    this.surfaceBuilder,
    this.expectedHost,
  });
  final CloakCounterMode mode;
  final CloakOperations operations;
  final CloakSettings settings;

  /// テスト用(実カメラの差し替えと、QRのホスト検証)。
  final QrSurfaceBuilder? surfaceBuilder;
  final String? expectedHost;

  @override
  State<CloakCounterPage> createState() => _CloakCounterPageState();
}

class _CloakCounterPageState extends State<CloakCounterPage> {
  late final QrCameraController? _camera = widget.surfaceBuilder == null
      ? QrCameraController()
      : null;
  final _tag = TextEditingController();
  CloakTarget? _target;
  String? _message;
  bool _searching = false;

  bool get _returning => widget.mode == CloakCounterMode.giveBack;

  @override
  void initState() {
    super.initState();
    _camera
      ?..onDetected = _onRaw
      ..start();
  }

  @override
  void dispose() {
    _camera?.onDetected = null;
    _camera?.dispose();
    _tag.dispose();
    super.dispose();
  }

  void _onRaw(String raw) {
    if (!mounted || _target != null || _searching) return;
    final host = widget.expectedHost ?? Uri.base.host;
    final parsed = parseReceptionQrPayload(
      raw,
      expectedHost: host.isEmpty ? null : host,
    ).value;
    final problem = parsed == null
        ? 'このQRは参加者のQRではありません。参加者の受付QRを読み取ってください。'
        : parsed.eventId != widget.operations.eventId
        ? '別のイベントのQRです。このイベントでは使えません。'
        : null;
    if (problem != null) {
      if (_message != problem) setState(() => _message = problem);
      return;
    }
    _open((
      participantId: parsed!.participantId,
      publicId: parsed.publicId,
      tagNumber: null,
    ));
  }

  void _open(CloakTarget target) {
    _camera?.pauseDetection();
    setState(() {
      _target = target;
      _message = null;
    });
  }

  void _next() {
    if (!mounted) return;
    _tag.clear();
    setState(() => _target = null);
    _camera?.resumeDetection();
  }

  Future<void> _search() async {
    _searching = true;
    _camera?.pauseDetection();
    final id = await pickCloakParticipant(
      context,
      service: widget.operations.service,
      eventId: widget.operations.eventId,
    );
    _searching = false;
    if (!mounted) return;
    if (id == null) {
      _camera?.resumeDetection();
    } else {
      _open((participantId: id, publicId: null, tagNumber: null));
    }
  }

  void _openTag() {
    final text = _tag.text.trim();
    if (text.isEmpty) return;
    FocusScope.of(context).unfocus();
    _open((participantId: null, publicId: null, tagNumber: text));
  }

  @override
  Widget build(BuildContext context) {
    final target = _target;
    if (target != null) {
      return CloakTargetPage(
        key: ValueKey(target),
        mode: widget.mode,
        target: target,
        operations: widget.operations,
        settings: widget.settings,
        onNext: _next,
      );
    }
    final camera = _camera;
    return Scaffold(
      appBar: AppBar(title: Text('クローク ${widget.mode.title}')),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ColoredBox(
                color: Colors.black,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (camera == null)
                      widget.surfaceBuilder!(context, onRaw: _onRaw)
                    else
                      QrCameraPreview(
                        controller: camera,
                        errorBuilder: (context, problem) => QrCameraErrorView(
                          problem: problem,
                          onRetry: problem == QrCameraProblem.unsupported
                              ? null
                              : camera.retry,
                        ),
                      ),
                    IgnorePointer(
                      child: Center(
                        child: Container(
                          width: 220,
                          height: 220,
                          decoration: BoxDecoration(
                            border: Border.all(color: Colors.white, width: 3),
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_message != null)
                    CloakNotice(_message!, key: const Key('cloak-scan-message'))
                  else
                    Text(
                      _returning
                          ? '参加者のQRを読み取るか、番号札の管理番号を入力してください。'
                          : '参加者のQRを読み取ってください。入場受付の状態は変わりません。',
                      textAlign: TextAlign.center,
                    ),
                  const SizedBox(height: 8),
                  if (_returning) ...[
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('cloak-return-tag'),
                            controller: _tag,
                            autocorrect: false,
                            enableSuggestions: false,
                            decoration: const InputDecoration(
                              labelText: '管理番号',
                              isDense: true,
                            ),
                            onSubmitted: (_) => _openTag(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          key: const Key('cloak-return-tag-open'),
                          onPressed: _openTag,
                          child: const Text('番号で開く'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                  OutlinedButton.icon(
                    key: const Key('cloak-find-participant'),
                    onPressed: _search,
                    icon: const Icon(Icons.person_search),
                    label: const Text('QRがない場合：氏名で探す'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 対象の参加者・預かり品を表示して、預かり/返却を確定する。
class CloakTargetPage extends StatefulWidget {
  const CloakTargetPage({
    super.key,
    required this.mode,
    required this.target,
    required this.operations,
    required this.settings,
    required this.onNext,
  });
  final CloakCounterMode mode;
  final CloakTarget target;
  final CloakOperations operations;
  final CloakSettings settings;
  final VoidCallback onNext;
  @override
  State<CloakTargetPage> createState() => _CloakTargetPageState();
}

class _CloakTargetPageState extends State<CloakTargetPage> {
  final _form = CloakItemsController();
  CloakLookup? _found;
  String? _selected; // 返却する品の管理番号
  bool _stub = false, _identity = false, _busy = true;
  String? _error;
  String? _done;

  bool get _returning => widget.mode == CloakCounterMode.giveBack;
  bool get _byQr => widget.target.publicId != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _form.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final t = widget.target;
      final found = await widget.operations.service.lookup(
        widget.operations.eventId,
        participantId: t.participantId,
        publicId: t.publicId,
        tagNumber: t.tagNumber,
      );
      if (!mounted) return;
      final stored = found.items.where((i) => i.stored).toList();
      setState(() {
        _found = found;
        _stub = false;
        _identity = false;
        _selected = found.tagNumber != null && _done == null
            ? found.tagNumber
            : stored.length == 1
            ? stored.single.tagNumber
            : null;
      });
    } on CloakException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _run(Future<CloakResult> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await operation();
      if (mounted) await _finish(result);
    } on CloakException catch (e) {
      // 結果不明のときは、控えの案内(CloakPendingNotice)が表示される
      if (mounted && !e.uncertain) await _refused(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finish(CloakResult result) async {
    final numbers = result.items.map((i) => i.tagNumber).join('、');
    final returned = result.items.every((i) => !i.stored);
    setState(() {
      _error = null;
      _done =
          '管理番号 $numbers を${returned ? '返却しました' : '預かりました'}。'
          '（保管中 ${result.storedCount} / 上限 ${result.capacity}）';
    });
    if (_returning) await _load();
  }

  Future<void> _refused(CloakException e) async {
    // 返却は、他の端末の操作で状態が変わっている場合があるため、最新の状態を読み直してから理由を表示する
    if (_returning) await _load();
    if (mounted) setState(() => _error = e.message);
  }

  void _deposit() {
    final programs = _found!.participant!.programs;
    final problem = _form.problem(programs.length);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    FocusScope.of(context).unfocus();
    _run(
      () => widget.operations.deposit(
        participantId: _found!.participant!.participantId,
        publicId: widget.target.publicId,
        programId: programs.length > 1 ? _form.programId : null,
        items: _form.items,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final found = _found;
    final pending = widget.operations.pending != null && !_busy;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !_busy) widget.onNext(); // 戻る操作は読み取り画面へ
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('クローク ${widget.mode.title}'),
          leading: IconButton(
            tooltip: '読み取りへ戻る',
            icon: const Icon(Icons.arrow_back),
            onPressed: _busy ? null : widget.onNext,
          ),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_busy) const LinearProgressIndicator(),
                if (_done != null)
                  CloakNotice(
                    _done!,
                    key: const Key('cloak-done'),
                    color: cloakOk,
                  ),
                if (pending)
                  CloakPendingNotice(
                    operations: widget.operations,
                    onResolved: (result, refused) async {
                      if (result != null) await _finish(result);
                      if (refused != null) await _refused(refused);
                      if (mounted) setState(() {});
                    },
                  ),
                if (_error != null)
                  CloakNotice(_error!, key: const Key('cloak-error')),
                if (found == null && !_busy)
                  OutlinedButton(
                    onPressed: _load,
                    child: const Text('もう一度読み込む'),
                  ),
                if (found != null) ...[
                  CloakParticipantCard(participant: found.participant),
                  if (!pending)
                    if (_returning)
                      ..._returnPanel(found)
                    else if (_done == null)
                      ..._depositPanel(found),
                ],
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const Key('cloak-next'),
                  onPressed: _busy ? null : widget.onNext,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: const Text('次の参加者へ'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _depositPanel(CloakLookup found) {
    final kept = found.items.where((i) => i.stored).toList();
    return [
      if (kept.isNotEmpty)
        CloakNotice(
          'この参加者から預かり中：${kept.map((i) => '${i.tagNumber}（${i.itemTypeName}）').join('、')}',
          color: cloakWarn,
        ),
      if (!found.canDeposit)
        const CloakNotice('有効な参加資格がないため、新しく預かれません。')
      else ...[
        CloakSection(
          child: CloakItemsForm(
            controller: _form,
            enabled: !_busy,
            itemTypes: widget.settings.itemTypes,
            programs: [
              for (final p in found.participant!.programs)
                (programId: p.programId, name: p.name),
            ],
          ),
        ),
        FilledButton(
          key: const Key('cloak-deposit'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
          onPressed: _busy ? null : _deposit,
          child: const Text('預かる', style: TextStyle(fontSize: 18)),
        ),
      ],
    ];
  }

  List<Widget> _returnPanel(CloakLookup found) {
    final stored = found.items.where((i) => i.stored).toList();
    final item = found.items.where((i) => i.tagNumber == _selected).firstOrNull;
    if (stored.isEmpty && (item == null || _done != null)) {
      return [
        CloakNotice(
          _done == null ? '保管中の預かり品はありません。' : 'この参加者の預かり品は、すべて返却済みです。',
          color: _done == null ? cloakWarn : cloakOk,
        ),
      ];
    }
    return [
      if (stored.isNotEmpty)
        CloakSection(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '保管中の預かり品（${stored.length}点）',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              for (final i in stored)
                ListTile(
                  key: Key('cloak-item-${i.tagNumber}'),
                  contentPadding: EdgeInsets.zero,
                  selected: i.tagNumber == _selected,
                  leading: Icon(
                    i.tagNumber == _selected
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                  ),
                  title: Text(
                    i.tagNumber,
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  subtitle: Text(
                    '${i.itemTypeName}　${cloakTime(i.depositedAt)} 預かり',
                  ),
                  onTap: _busy
                      ? null
                      : () => setState(() {
                          _selected = i.tagNumber;
                          _stub = false;
                        }),
                ),
            ],
          ),
        ),
      if (item != null && !item.stored)
        CloakNotice(
          '管理番号 ${item.tagNumber} は${item.status.label}です。'
          '${item.returnedAt == null ? '' : '（${cloakTime(item.returnedAt)}）'}',
        ),
      if (item != null && item.stored) ...[
        CloakSection(
          child: Column(
            children: [
              CheckboxListTile(
                key: const Key('cloak-check-stub'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _stub,
                onChanged: _busy ? null : (v) => setState(() => _stub = v!),
                title: Text('番号札と半券の番号が、どちらも「${item.tagNumber}」で一致している'),
              ),
              if (_byQr)
                const ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.verified, color: cloakOk),
                  title: Text('QRで参加者を確認しました'),
                )
              else
                CheckboxListTile(
                  key: const Key('cloak-check-identity'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _identity,
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _identity = v!),
                  title: const Text('上の参加者本人であることを確認した'),
                ),
            ],
          ),
        ),
        FilledButton(
          key: const Key('cloak-return'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
          onPressed: _busy || !_stub || !(_byQr || _identity)
              ? null
              : () => _run(
                  () => widget.operations.giveBack(
                    item,
                    publicId: widget.target.publicId,
                    stubConfirmed: _stub,
                    identityConfirmed: _identity,
                  ),
                ),
          child: Text(
            '${item.tagNumber} を返却する',
            style: const TextStyle(fontSize: 18),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          '半券がない場合は返却せず、イベント管理者を呼んでください（管理者が「保管状況」から、本人確認と理由を記録して返却します）。',
          style: TextStyle(color: cloakMuted, fontSize: 12),
        ),
      ],
    ];
  }
}
