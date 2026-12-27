// クロークの窓口(預かり受付・返却受付)。スマートフォンで、QRを順番に読み取って確定する。
//
//   預かり: 参加者のQR → 預かり品取付用のQR → 種別を選んで確定
//   返却:   お客様控えのQR → 預かり品取付用のQR(番号が一致しなければ進めない) → 参加者のQRまたは本人確認 → 確定
//
// ■ 入場受付の画面・処理は使わない(カメラ部品とQRの形式の検証だけを共用する)。QRを読んでも入場受付は変わらない。
// ■ 番号の手入力は、QRが読めない場合だけ。サーバーの履歴に「手入力」と残る。
// ■ 取付用と控えはQRが違う。手順と違う札・同じ札の2回読みは、この画面でもサーバーでも受け付けない。
// ■ カメラは1つだけ起動して維持し、読み取り以外の画面では解析だけを止める(入場受付と同じ方式)。
// ■ 発行済み・未使用・上限・一致・権限は、サーバーが確定時に必ず検証する。

import 'package:flutter/material.dart';

import 'cloak_service.dart';
import 'cloak_tag.dart';
import 'cloak_widgets.dart';
import 'qr_scanner.dart';
import 'qr_scanner_page.dart' show QrCameraErrorView, QrSurfaceBuilder;
import 'web_qr_camera.dart';

enum CloakCounterMode {
  deposit('預かり受付', Color(0xff1f4e79), Color(0xffe3eef8)),
  giveBack('返却受付', Color(0xff9a4a00), Color(0xfffdeedd));

  const CloakCounterMode(this.title, this.color, this.tint);
  final String title;

  /// 預かりと返却を取り違えないための色。
  final Color color;
  final Color tint;
}

enum _Step {
  person(1, '参加者のQR', Icons.person),
  depositTag(2, '預かり品取付用のQR', Icons.confirmation_number, CloakTagUse.item),
  depositConfirm(3, '種別を選んで確定', null),
  stub(1, 'お客様控えのQR', Icons.receipt_long, CloakTagUse.stub),
  stubInfo(2, '預かり品を取り出す', null),
  itemTag(2, '預かり品取付用のQR', Icons.confirmation_number, CloakTagUse.item),
  owner(3, '参加者のQR', Icons.person),
  returnConfirm(3, '確認して返却', null),
  done(3, '完了', null);

  const _Step(this.number, this.label, this.icon, [this.use]);
  final int number;
  final String label;

  /// 読み取る画面だけにある。
  final IconData? icon;

  /// 読み取る番号札の用途(番号札を読む手順だけにある)。
  final CloakTagUse? use;
  bool get scanning => icon != null;
}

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
  late _Step _step = _first;
  bool _busy = false;
  String? _error;

  /// サーバーが拒否した・通信に失敗した。押すまで読み取りを再開しない(同じ問い合わせを繰り返さない)。
  bool _halted = false;

  /// 直前に受け付けたQR。まだカメラに写っていても、次のQRの間違いとして扱わない。
  String? _accepted;

  // 預かり
  String? _publicId;
  CloakParticipant? _person;
  final _keeping = <String>[]; // この参加者から預かり中の番号
  CloakTag? _tag;
  String? _type;
  String? _program;

  // 返却
  CloakTag? _stub;
  CloakLookup? _found;
  bool _identity = false;

  CloakResult? _result;

  CloakOperations get _operations => widget.operations;
  bool get _returning => widget.mode == CloakCounterMode.giveBack;
  _Step get _first => _returning ? _Step.stub : _Step.person;
  CloakItem? get _item =>
      _found?.items.where((i) => i.tagNumber == _found!.tagNumber).firstOrNull;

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
    super.dispose();
  }

  // ---- 手順の移動 ----

  void _go(_Step step, {String? error}) {
    if (!mounted) return;
    setState(() {
      _step = step;
      _error = error;
      _halted = false;
    });
    step.scanning ? _camera?.resumeDetection() : _camera?.pauseDetection();
  }

  /// 次の参加者(最初の手順)へ。
  void _restart() {
    _accepted = null;
    _publicId = null;
    _person = null;
    _keeping.clear();
    _tag = null;
    _type = null;
    _program = null;
    _stub = null;
    _found = null;
    _identity = false;
    _result = null;
    _go(_first);
  }

  /// 同じ参加者の、次の品の番号札へ(参加者と公演の選択は残す)。
  void _anotherItem() {
    _tag = null;
    _type = null;
    _result = null;
    _go(_Step.depositTag);
  }

  void _rescanTag() {
    _accepted = null; // 同じ番号札を、もう一度読み取れるようにする
    _tag = null;
    _go(_Step.depositTag);
  }

  void _reject(String message) {
    if (_error != message) setState(() => _error = message);
  }

  /// サーバーへの確認。失敗したら読み取りを止め、理由を表示する。
  Future<void> _check(Future<void> Function() action) async {
    _camera?.pauseDetection();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on CloakException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _halted = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ---- 読み取り ----

  void _onRaw(String raw) {
    if (!mounted || _busy || _halted || !_step.scanning || raw == _accepted) {
      return;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return; // 検索・入力中
    final host = widget.expectedHost ?? Uri.base.host;
    final scan = parseCloakScan(raw, expectedHost: host.isEmpty ? null : host);
    final wantsPerson = _step.use == null;
    switch (scan) {
      case CloakPersonScan(:final qr) when wantsPerson:
        if (qr.eventId != _operations.eventId) {
          return _reject('別のイベントの参加者QRです。このイベントでは使えません。');
        }
        if (_step == _Step.owner) return _matchOwner(qr);
        _openPerson(qr.participantId, publicId: qr.publicId, raw: raw);
      case CloakTagScan(:final eventId, :final use, :final tag)
          when !wantsPerson:
        if (eventId != _operations.eventId) {
          return _reject('別のイベントの番号札です。このイベントでは使えません。');
        }
        if (use != _step.use) {
          return _reject('これは「${use.label}」の番号札です。${_step.label}を読み取ってください。');
        }
        _onTag(tag, raw: raw);
      case CloakPersonScan():
        _reject('これは参加者のQRです。${_step.label}を読み取ってください。');
      case CloakTagScan():
        _reject('これは番号札のQRです。${_step.label}を読み取ってください。');
      case CloakUnknownScan():
        _reject('クロークで使えるQRではありません。${_step.label}を読み取ってください。');
    }
  }

  void _onTag(CloakTag tag, {String? raw}) {
    switch (_step) {
      case _Step.depositTag:
        _openTag(tag, raw: raw);
      case _Step.stub:
        _openStub(tag);
      case _Step.itemTag:
        _matchTag(tag, raw: raw);
      default:
    }
  }

  Future<void> _openPerson(String id, {String? publicId, String? raw}) =>
      _check(() async {
        final found = await _operations.service.lookup(
          _operations.eventId,
          participantId: id,
          publicId: publicId,
        );
        final person = found.participant;
        if (!found.canDeposit || person == null) {
          throw CloakException(
            '${person?.name ?? 'この参加者'} 様は、有効な参加資格がないため預かれません。',
          );
        }
        if (!mounted) return;
        _accepted = raw;
        _publicId = publicId;
        _person = person;
        _keeping
          ..clear()
          ..addAll([
            for (final i in found.items)
              if (i.stored) i.tagNumber,
          ]);
        _go(_Step.depositTag);
      });

  Future<void> _openTag(CloakTag tag, {String? raw}) => _check(() async {
    await _operations.service.checkTag(_operations.eventId, tag);
    if (!mounted) return;
    _accepted = raw;
    _tag = tag;
    final types = widget.settings.itemTypes;
    if (types.length == 1) _type = types.single.itemTypeId;
    _go(_Step.depositConfirm);
  });

  Future<void> _openStub(CloakTag tag) => _check(() async {
    final found = await _operations.service.lookup(
      _operations.eventId,
      tagNumber: tag.tagNumber,
      tagCode: tag.code,
    );
    if (!mounted) return;
    _stub = tag;
    _found = found;
    _go(_Step.stubInfo);
  });

  void _matchTag(CloakTag tag, {String? raw}) {
    if (tag.tagNumber != _stub!.tagNumber) {
      return _reject(
        '番号が一致しません。お客様控えは ${_stub!.tagNumber}、預かり品は ${tag.tagNumber} です。'
        '返却しないで、正しい預かり品を確認してください。',
      );
    }
    _accepted = raw; // 参加者のQRへ向ける間、同じ番号札が写っていても無視する
    _tag = tag;
    _identity = false;
    _go(_found!.participant == null ? _Step.returnConfirm : _Step.owner);
  }

  void _matchOwner(ScannedReceptionQr qr) {
    if (qr.participantId != _item!.participantId) {
      return _reject('この預かり品を預けた参加者のQRではありません。返却しないでください。');
    }
    _publicId = qr.publicId;
    _go(_Step.returnConfirm);
  }

  // ---- QRがない・読めない場合 ----

  Future<void> _search() async {
    _camera?.pauseDetection();
    final id = await pickCloakParticipant(
      context,
      service: _operations.service,
      eventId: _operations.eventId,
    );
    if (!mounted) return;
    id == null ? _go(_step) : await _openPerson(id);
  }

  Future<void> _typeNumber() async {
    _camera?.pauseDetection();
    final step = _step;
    final text = await showDialog<String>(
      context: context,
      builder: (_) => _TagNumberDialog(what: step.label.replaceAll('のQR', '')),
    );
    if (!mounted) return;
    if (text == null) return _go(step);
    setState(() => _halted = false);
    _onTag((tagNumber: cloakTagLabel(text), code: null));
    // 番号が一致しなかった場合は、読み取りに戻る
    if (_step == step && !_busy) _camera?.resumeDetection();
  }

  void _byIdentity() {
    _publicId = null;
    _identity = false;
    _go(_Step.returnConfirm);
  }

  // ---- 確定 ----

  Future<void> _submit(Future<CloakResult> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await operation();
      if (mounted) _finish(result);
    } on CloakException catch (e) {
      // 結果不明のときは、控えの案内(CloakPendingNotice)が表示される
      if (mounted && !e.uncertain) await _refused(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _finish(CloakResult result) {
    _result = result;
    _keeping.addAll([
      for (final i in result.items)
        if (i.stored && i.participantId == _person?.participantId) i.tagNumber,
    ]);
    _go(_Step.done);
  }

  Future<void> _refused(CloakException e) async {
    if (!_returning) return setState(() => _error = e.message);
    // ほかの端末で状態が変わっている場合があるため、最新の状態を読み直して最初から照合する
    try {
      final found = await _operations.service.lookup(
        _operations.eventId,
        tagNumber: _stub!.tagNumber,
        tagCode: _stub!.code,
      );
      if (mounted) _found = found;
    } on CloakException {
      // 理由の表示を優先する
    }
    _go(_Step.stubInfo, error: e.message);
  }

  void _deposit() {
    final programs = _person!.programs;
    final problem = programs.length > 1 && _program == null
        ? 'どの公演で預かるかを選んでください。'
        : _type == null
        ? '預かり品の種別を選んでください。'
        : null;
    if (problem != null) return setState(() => _error = problem);
    _submit(
      () => _operations.deposit(
        participantId: _person!.participantId,
        publicId: _publicId,
        programId: programs.length > 1 ? _program : null,
        items: [
          (tagNumber: _tag!.tagNumber, tagCode: _tag!.code, itemTypeId: _type!),
        ],
      ),
    );
  }

  void _giveBack() => _submit(
    () => _operations.giveBack(
      _item!,
      stub: _stub!,
      tag: _tag!,
      publicId: _publicId,
      identityConfirmed: _identity,
    ),
  );

  // ---- 表示 ----

  @override
  Widget build(BuildContext context) {
    final mode = widget.mode;
    return PopScope(
      canPop: _step == _first && !_busy,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !_busy) _restart(); // 途中の「戻る」は、最初の読み取りへ
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('クローク ${mode.title}'),
          backgroundColor: mode.color,
          foregroundColor: Colors.white,
        ),
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_step != _Step.done) _banner(),
              if (_busy) const LinearProgressIndicator(),
              Expanded(child: _step.scanning ? _scanner() : _detail()),
            ],
          ),
        ),
      ),
    );
  }

  /// いま何をするか(読み取るQRの種類)。
  Widget _banner() => Container(
    color: widget.mode.tint,
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    child: Row(
      children: [
        if (_step.icon != null) ...[
          Icon(_step.icon, size: 32, color: widget.mode.color),
          const SizedBox(width: 12),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '手順 ${_step.number} / 3',
                style: TextStyle(color: widget.mode.color, fontSize: 12),
              ),
              Text(
                _step.scanning ? '${_step.label}を読み取る' : _step.label,
                key: const Key('cloak-step'),
                style: TextStyle(
                  color: widget.mode.color,
                  fontSize: 19,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _cameraView() {
    final camera = _camera;
    return ColoredBox(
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
    );
  }

  Widget _scanner() {
    final person = _person;
    return Column(
      children: [
        Expanded(child: _cameraView()),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_step == _Step.depositTag && person != null) ...[
                Text(
                  '${person.name} 様',
                  key: const Key('cloak-participant-name'),
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  [
                    person.programs.map((p) => p.name).join('・'),
                    if (_keeping.isNotEmpty) '預かり中：${_keeping.join('、')}',
                  ].join('　'),
                ),
              ],
              if (_step == _Step.itemTag)
                Text(
                  'お客様控えの番号：${_stub!.tagNumber}',
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              if (_step == _Step.owner)
                Text(
                  '番号が一致しました：${_stub!.tagNumber}\n預けた方：${_found!.participant!.name} 様',
                  style: const TextStyle(
                    color: cloakOk,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              if (_error != null)
                CloakNotice(_error!, key: const Key('cloak-scan-message')),
              if (_halted)
                FilledButton(
                  key: const Key('cloak-resume'),
                  onPressed: _busy ? null : () => _go(_step),
                  child: const Text('もう一度読み取る'),
                ),
              _withoutQr(),
              if (_step == _Step.stub)
                const Text(
                  'お客様控えがない場合は返却せず、イベント管理者を呼んでください。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cloakMuted, fontSize: 12),
                ),
              if (_step != _first) _cancel(),
            ],
          ),
        ),
      ],
    );
  }

  Widget _withoutQr() => switch (_step) {
    _Step.person => OutlinedButton.icon(
      key: const Key('cloak-find-participant'),
      onPressed: _busy ? null : _search,
      icon: const Icon(Icons.person_search),
      label: const Text('参加者QRがない場合：氏名で探す'),
    ),
    _Step.owner => OutlinedButton.icon(
      key: const Key('cloak-by-identity'),
      onPressed: _busy ? null : _byIdentity,
      icon: const Icon(Icons.badge_outlined),
      label: const Text('参加者QRがない場合：本人確認で返却'),
    ),
    _ => TextButton(
      key: const Key('cloak-type-number'),
      onPressed: _busy ? null : _typeNumber,
      child: const Text('QRが読めない場合：番号を入力'),
    ),
  };

  Widget _bigNumber(String number, {Color? color}) => Text(
    number,
    key: const Key('cloak-number'),
    textAlign: TextAlign.center,
    style: TextStyle(
      fontSize: 76,
      height: 1.15,
      fontWeight: FontWeight.w900,
      color: color ?? widget.mode.color,
    ),
  );

  Widget _primary(String key, String label, VoidCallback? onPressed) =>
      FilledButton(
        key: Key(key),
        style: FilledButton.styleFrom(
          minimumSize: const Size.fromHeight(58),
          backgroundColor: widget.mode.color,
        ),
        onPressed: _busy ? null : onPressed,
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
      );

  Widget _cancel() => TextButton(
    key: const Key('cloak-next'),
    onPressed: _busy ? null : _restart,
    child: const Text('やめて最初に戻る'),
  );

  Widget _choices(
    String title,
    List<(String, String)> options,
    String? selected,
    void Function(String value) onSelected,
  ) => CloakSection(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final (value, label) in options)
              ChoiceChip(
                label: Text(label, style: const TextStyle(fontSize: 17)),
                padding: const EdgeInsets.all(10),
                selected: value == selected,
                onSelected: _busy
                    ? null
                    : (_) => setState(() {
                        onSelected(value);
                        _error = null;
                      }),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _detail() {
    final pending = _operations.pending != null && !_busy;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error != null)
                CloakNotice(_error!, key: const Key('cloak-error')),
              if (pending)
                CloakPendingNotice(
                  operations: _operations,
                  onResolved: (result, refused) async {
                    if (result != null) _finish(result);
                    if (refused != null) await _refused(refused);
                  },
                ),
              ...switch (_step) {
                _Step.depositConfirm => _depositPanel(pending),
                _Step.stubInfo => _stubPanel(pending),
                _Step.returnConfirm => _returnPanel(pending),
                _Step.done => _donePanel(),
                _ => const <Widget>[],
              },
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _depositPanel(bool pending) {
    final person = _person!;
    return [
      _bigNumber(_tag!.tagNumber),
      if (_tag!.code == null) const _ManualNote(),
      CloakParticipantCard(participant: person),
      if (!pending) ...[
        if (person.programs.length > 1)
          _choices(
            '公演',
            [for (final p in person.programs) (p.programId, p.name)],
            _program,
            (v) => _program = v,
          ),
        _choices(
          '預かり品の種別',
          [for (final t in widget.settings.itemTypes) (t.itemTypeId!, t.name)],
          _type,
          (v) => _type = v,
        ),
        _primary('cloak-deposit', '${_tag!.tagNumber} で預かる', _deposit),
        const SizedBox(height: 8),
        OutlinedButton(
          key: const Key('cloak-rescan-tag'),
          onPressed: _busy ? null : _rescanTag,
          child: const Text('番号札を読み直す'),
        ),
      ],
      const SizedBox(height: 8),
      _cancel(),
    ];
  }

  Widget _itemFacts(CloakItem item) {
    final program = widget.settings.programName(item.programId);
    return CloakSection(
      child: Column(
        children: [
          CloakInfoRow('種別', item.itemTypeName),
          if (program.isNotEmpty) CloakInfoRow('公演', program),
          CloakInfoRow('預かり', cloakTime(item.depositedAt)),
        ],
      ),
    );
  }

  /// 同じ参加者が、ほかにも預けている番号の案内。
  List<Widget> _othersNotice() {
    final others = [
      for (final i in _found?.items ?? const <CloakItem>[])
        if (i.stored && i.tagNumber != _item?.tagNumber) i.tagNumber,
    ];
    return [
      if (others.isNotEmpty)
        CloakNotice(
          'この参加者は、ほかに ${others.join('、')} も預けています。',
          color: cloakWarn,
        ),
    ];
  }

  List<Widget> _stubPanel(bool pending) {
    final item = _item!;
    final state = item.status == CloakStatus.returned ? '返却済み' : '取消済み';
    final returnedAt = item.returnedAt == null
        ? ''
        : '（${cloakTime(item.returnedAt)} 返却）';
    return [
      _bigNumber(item.tagNumber, color: item.stored ? null : cloakMuted),
      if (_stub!.code == null) const _ManualNote(),
      if (!item.stored)
        CloakNotice(
          '管理番号 ${item.tagNumber} は$stateです。返却できません。$returnedAt',
          key: const Key('cloak-not-stored'),
        ),
      CloakParticipantCard(participant: _found!.participant),
      _itemFacts(item),
      ..._othersNotice(),
      if (item.stored && !pending) ...[
        const Text('預かり品を取り出し、品物に付いている番号札（預かり品取付用）を読み取ってください。'),
        const SizedBox(height: 8),
        _primary('cloak-scan-item', '預かり品取付用を読み取る', () => _go(_Step.itemTag)),
      ],
      const SizedBox(height: 8),
      _cancel(),
    ];
  }

  List<Widget> _returnPanel(bool pending) {
    final item = _item!;
    final byQr = _publicId != null;
    final person = _found!.participant;
    return [
      _bigNumber(item.tagNumber),
      const CloakNotice('お客様控えと品物の番号が一致しました。', color: cloakOk),
      if (_stub!.code == null || _tag!.code == null) const _ManualNote(),
      CloakParticipantCard(participant: person),
      _itemFacts(item),
      if (!pending) ...[
        if (byQr)
          const CloakNotice('預けた参加者のQRと一致しました。', color: cloakOk)
        else
          CloakSection(
            child: CheckboxListTile(
              key: const Key('cloak-check-identity'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _identity,
              onChanged: _busy ? null : (v) => setState(() => _identity = v!),
              title: Text(
                person == null
                    ? '預けた方であることを確認した'
                    : '${person.name} 様本人であることを確認した',
              ),
            ),
          ),
        _primary(
          'cloak-return',
          '${item.tagNumber} を返却する',
          byQr || _identity ? _giveBack : null,
        ),
      ],
      const SizedBox(height: 8),
      _cancel(),
    ];
  }

  List<Widget> _donePanel() {
    final result = _result!;
    // 前回の操作を再確認した場合もあるため、画面の種類ではなく結果の内容で表示する
    final returned = result.items.every((i) => !i.stored);
    final numbers = result.items.map((i) => i.tagNumber).join('、');
    return [
      const SizedBox(height: 16),
      const Icon(Icons.check_circle, size: 64, color: cloakOk),
      Text(
        numbers,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: numbers.length > 4 ? 36 : 76,
          fontWeight: FontWeight.w900,
        ),
      ),
      Text(
        returned ? '返却しました' : '預かりました',
        key: const Key('cloak-done'),
        textAlign: TextAlign.center,
        style: const TextStyle(
          fontSize: 24,
          fontWeight: FontWeight.bold,
          color: cloakOk,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        '保管中 ${result.storedCount} / 上限 ${result.capacity}',
        textAlign: TextAlign.center,
      ),
      if (!returned) ...[
        const SizedBox(height: 8),
        const Text(
          '「預かり品取付用」を品物に付け、同じ番号の「お客様控え」を参加者へ渡してください。',
          textAlign: TextAlign.center,
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
      ],
      ..._othersNotice(),
      const SizedBox(height: 24),
      _primary('cloak-next', _returning ? '次の返却へ' : '次の参加者へ', _restart),
      if (!_returning && _person != null) ...[
        const SizedBox(height: 10),
        OutlinedButton(
          key: const Key('cloak-another'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size.fromHeight(52),
          ),
          onPressed: _anotherItem,
          child: const Text('同じ参加者の品をもう1つ預かる'),
        ),
      ],
    ];
  }
}

class _ManualNote extends StatelessWidget {
  const _ManualNote();
  @override
  Widget build(BuildContext context) => const CloakNotice(
    '番号を手入力しました。番号札に印刷された番号と同じか、もう一度確認してください。',
    color: cloakWarn,
  );
}

/// QRが破損している場合だけ使う、番号の入力。
class _TagNumberDialog extends StatefulWidget {
  const _TagNumberDialog({required this.what});
  final String what;
  @override
  State<_TagNumberDialog> createState() => _TagNumberDialogState();
}

class _TagNumberDialogState extends State<_TagNumberDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    if (_text.text.trim().isNotEmpty) Navigator.of(context).pop(_text.text);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('番号を入力'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('${widget.what}に印刷された番号を入力してください。QRが読めない場合だけ使います。'),
        const SizedBox(height: 12),
        TextField(
          key: const Key('cloak-number-input'),
          controller: _text,
          autofocus: true,
          keyboardType: TextInputType.number,
          style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold),
          decoration: const InputDecoration(labelText: '管理番号'),
          onSubmitted: (_) => _submit(),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('やめる'),
      ),
      FilledButton(
        key: const Key('cloak-number-ok'),
        onPressed: _submit,
        child: const Text('次へ'),
      ),
    ],
  );
}
