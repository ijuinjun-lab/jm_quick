import 'walk_in_page.dart';
// 参加者検索・正式QR表示(改修B)と、QRを使わない直接受付(改修C)。
//
// ■ 検索: 氏名・ふりがな・申込番号・メールアドレスの一部を入力すると、候補がすぐ表示される(ひらがな/カタカナ・全角/半角・
//   空白の違いはサーバーが吸収する)。候補が1件ならEnterで開ける。
// ■ 参加者を選ぶと、最新の参加資格・時間・予定人数・受付状態と、発行済みの正式QR(当選メールと同じ文字列・画像)を表示する。
//   QRは新しく発行しない・無効化しない。表示しても受付済みにはならない。
// ■ 直接受付: 同じ画面で、既存の受付画面([ConfirmedReceptionPage])をそのまま使って受付・人数訂正・取消を行う
//   (受付APIは既存のもの。二重受付防止・受付履歴・参加資格の確認はQR受付と共通。別の集計・別のデータは作らない)。
// ■ 権限: 対象イベントの受付スタッフ以上(サーバーが毎回検証)。受付キー端末(アカウントなし)からは使えない。
// ■ 個人情報は端末へ保存しない(画面を閉じれば消える)。ログへ出さない。常時監視(リアルタイム購読)はしない。

import 'dart:async';

import 'package:flutter/material.dart';

import 'access_role.dart';
import 'access_service.dart';
import 'assignment_pages.dart';
import 'auth_client.dart';
import 'auth_gate.dart';
import 'event_archive.dart';
import 'participant_search_service.dart';
import 'reception_page.dart';
import 'reception_service.dart';
import 'reception_status_page.dart' show formatJstDateTime;

const _muted = Color(0xff5c6670);
const _ok = Color(0xff067647);
const _warn = Color(0xffb54708);

/// `/console/participants?eventId=…`: ログインと権限を確認してから検索画面を開く。
class ParticipantSearchRoute extends StatelessWidget {
  ParticipantSearchRoute({
    super.key,
    required this.eventId,
    this.initialWalkIn = false,
    AuthClient? authClient,
    this.accessService,
  }) : authClient = authClient ?? FirebaseAuthClient();

  final String? eventId;
  final bool initialWalkIn;
  final AuthClient authClient;
  final AccessService? accessService;

  @override
  Widget build(BuildContext context) {
    final id = (eventId ?? '').trim();
    Widget page({required bool canManageTests}) => ParticipantSearchPage(
      eventId: id,
      initialWalkIn: initialWalkIn,
      canManageTests: canManageTests,
      service: CallableParticipantSearchService(authClient: authClient),
      receptionService: CallableReceptionService(authClient: authClient),
    );
    Widget denied(Future<void> Function() signOut) => EventScopeDenied(
      title: '参加者検索・QR表示',
      message: id.isEmpty ? 'イベントを選んでから開いてください。' : 'このイベントの参加者検索を行う権限がありません。',
      signOut: signOut,
    );
    return AuthGate(
      authClient: authClient,
      accessService:
          accessService ?? CallableAccessService(authClient: authClient),
      adminBuilder: (context, signOut) =>
          id.isEmpty ? denied(signOut) : page(canManageTests: true),
      // 従来の全体staffはイベント単位の権限を持たない(サーバーも拒否する)。
      staffBuilder: (context, signOut) => denied(signOut),
      eventScopedBuilder: (context, signOut, assignments) {
        final mine = assignments.where((a) => a.eventId == id).toList();
        if (id.isEmpty || mine.isEmpty) return denied(signOut);
        // 社内テスト参加者の指定はイベント管理者だけ(サーバーもイベント管理者以上に限る)
        return page(
          canManageTests: mine.any((a) => a.role == EventRole.eventManager),
        );
      },
    );
  }
}

class ParticipantSearchPage extends StatefulWidget {
  const ParticipantSearchPage({
    super.key,
    required this.eventId,
    this.initialWalkIn = false,
    required this.service,
    required this.receptionService,
    this.canManageTests = false,
    this.debounce = const Duration(milliseconds: 250),
  });

  final String eventId;
  final bool initialWalkIn;

  /// 社内テスト参加者の指定・解除を表示する(イベント管理者以上)。
  final bool canManageTests;
  final ParticipantSearchService service;
  final ReceptionService receptionService;
  final Duration debounce;

  @override
  State<ParticipantSearchPage> createState() => _ParticipantSearchPageState();
}

class _ParticipantSearchPageState extends State<ParticipantSearchPage> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  Timer? _timer;
  int _sequence = 0;
  bool _loading = false;
  String? _error;
  SearchResult? _result;

  @override
  void initState() {
    super.initState();
    if (widget.initialWalkIn) WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _register(); });
  }
  Future<void> _register() async {
            final id = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => WalkInPage(eventId:widget.eventId,service:widget.service as CallableParticipantSearchService)));
            if (id != null && mounted) {
              await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ParticipantDetailPage(
                eventId:widget.eventId, participantId:id,service:widget.service,receptionService:widget.receptionService,canManageTests:widget.canManageTests)));
            }
          }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged(String _) {
    _timer?.cancel();
    _timer = Timer(widget.debounce, _search);
  }

  Future<void> _search() async {
    final query = _controller.text.trim();
    final sequence = ++_sequence; // 古い検索の結果が後から届いても表示しない
    if (query.isEmpty) {
      setState(() {
        _loading = false;
        _error = null;
        _result = null;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await widget.service.search(
        eventId: widget.eventId,
        query: query,
      );
      if (!mounted || sequence != _sequence) return;
      setState(() => _result = result);
    } on ReceptionException catch (e) {
      if (!mounted || sequence != _sequence) return;
      setState(() => _error = e.message);
    } catch (_) {
      if (!mounted || sequence != _sequence) return;
      setState(() => _error = '検索できませんでした。もう一度お試しください。');
    } finally {
      if (mounted && sequence == _sequence) setState(() => _loading = false);
    }
  }

  Future<void> _open(SearchHit hit) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ParticipantDetailPage(
          eventId: widget.eventId,
          participantId: hit.participantId,
          service: widget.service,
          receptionService: widget.receptionService,
          canManageTests: widget.canManageTests,
        ),
      ),
    );
    if (!mounted) return;
    // 戻ったら、受付状態の変化を候補にも反映する(同じ検索語で読み直す)。
    unawaited(_search());
    _focus.requestFocus();
    _controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _controller.text.length,
    );
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final query = _controller.text.trim();
    return Scaffold(
      appBar: AppBar(
        title: const Text('参加者検索・QR表示'),
        backgroundColor: Colors.white,
        actions: [if (widget.service is CallableParticipantSearchService && result?.eventArchived != true) TextButton(
          onPressed: _register, child:const Text('当日参加者登録'))],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 案内の有無で検索欄の位置を変えない(作り直されると、日本語入力の変換が途切れる)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: result?.eventArchived == true
                    ? const Padding(
                        padding: EdgeInsets.only(top: 16),
                        child: ArchivedNotice(),
                      )
                    : null,
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: TextField(
                  key: const Key('participant-search-field'),
                  controller: _controller,
                  focusNode: _focus,
                  autofocus: true,
                  onChanged: _onChanged,
                  onSubmitted: (_) {
                    final hits = _result?.hits ?? const [];
                    if (hits.length == 1) _open(hits.single);
                  },
                  style: const TextStyle(fontSize: 22),
                  decoration: InputDecoration(
                    labelText: '氏名・ふりがな・申込番号・メールアドレス',
                    hintText: '一部だけでも検索できます',
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'クリア',
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _controller.clear();
                              _onChanged('');
                              _focus.requestFocus();
                            },
                          ),
                  ),
                ),
              ),
              SizedBox(
                height: 3,
                child: _loading ? const LinearProgressIndicator() : null,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Text(
                  _error ??
                      (query.isEmpty
                          ? 'ひらがな・カタカナ・空白の違いは気にせず入力できます。'
                          : result == null
                          ? '検索しています…'
                          : result.total == 0
                          ? '該当する参加者はいません。別の表記・申込番号・メールアドレスでお試しください。'
                          : '${result.total}名が該当${result.truncated ? '(先頭${result.hits.length}名を表示。さらに絞り込んでください)' : ''}'
                                '${result.hits.length == 1 ? '　Enterで開けます' : ''}'),
                  key: const Key('participant-search-status'),
                  style: TextStyle(
                    color: _error != null ? const Color(0xffb42318) : _muted,
                  ),
                ),
              ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  itemCount: result?.hits.length ?? 0,
                  itemBuilder: (context, index) {
                    final hit = result!.hits[index];
                    return _HitCard(hit: hit, onTap: () => _open(hit));
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HitCard extends StatelessWidget {
  const _HitCard({required this.hit, required this.onTap});
  final SearchHit hit;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final (label, color) = !hit.hasActiveQualification
        ? ('有効な参加資格なし', const Color(0xffb42318))
        : hit.allCheckedIn
        ? ('受付済み', _ok)
        : hit.anyCheckedIn
        ? ('一部受付済み', _warn)
        : ('未受付', _muted);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        key: Key('participant-hit-${hit.participantId}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.end,
                spacing: 10,
                runSpacing: 4,
                children: [
                  Text(
                    hit.name,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  if (hit.kana.isNotEmpty)
                    Text(hit.kana, style: const TextStyle(color: _muted)),
                  Text(
                    label,
                    style: TextStyle(color: color, fontWeight: FontWeight.bold),
                  ),
                  if (hit.isTestParticipant)
                    const Text(
                      '社内テスト',
                      style: TextStyle(
                        color: _warn,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              // 同姓同名を見分けるための情報(申込番号・メールアドレス・取込回)
              Text(
                [
                  '申込番号 ${hit.sourceReference.isEmpty ? 'なし' : hit.sourceReference}',
                  if (hit.email.isNotEmpty) hit.email,
                  if (hit.importSequence != null) '第${hit.importSequence}回取込',
                  if (hit.hebelLabel != null) 'HEBEL属性：${hit.hebelLabel}',
                ].join('　／　'),
                style: const TextStyle(color: _muted),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final p in hit.programs) _ProgramChip(program: p),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProgramChip extends StatelessWidget {
  const _ProgramChip({required this.program});
  final SearchProgram program;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: program.checkedIn
          ? const Color(0xffe8f5ec)
          : const Color(0xffeef3f8),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      [
        program.name,
        if (program.timeText != null) program.timeText!,
        '予定${program.plannedCount}名',
        program.checkedIn
            ? '受付済み${program.attendedCount != null ? '(${program.attendedCount}名)' : ''}'
            : '未受付',
      ].join('　'),
    ),
  );
}

enum _DetailMode { qr, reception }

/// 選んだ参加者の詳細: 正式QRの表示と、この端末での直接受付。
class ParticipantDetailPage extends StatefulWidget {
  const ParticipantDetailPage({
    super.key,
    required this.eventId,
    required this.participantId,
    required this.service,
    required this.receptionService,
    this.canManageTests = false,
  });

  final String eventId;
  final String participantId;
  final ParticipantSearchService service;
  final ReceptionService receptionService;
  final bool canManageTests;

  @override
  State<ParticipantDetailPage> createState() => _ParticipantDetailPageState();
}

class _ParticipantDetailPageState extends State<ParticipantDetailPage> {
  ParticipantCard? _card;
  ReceptionException? _error;
  bool _loading = true;
  int _generation = 0; // 読み直したら受付部分を作り直す
  _DetailMode _mode = _DetailMode.qr;
  ReceptionView? _latestView; // 直接受付の後の最新状態(QR側の表示に使う)

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final card = await widget.service.card(
        eventId: widget.eventId,
        participantId: widget.participantId,
      );
      if (!mounted) return;
      setState(() {
        _card = card;
        _latestView = card.view;
        _generation += 1;
      });
    } on ReceptionException catch (e) {
      if (mounted) setState(() => _error = e);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = const ReceptionException('表示できませんでした。もう一度お試しください。'),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final card = _card;
    return Scaffold(
      appBar: AppBar(
        title: const Text('参加者'),
        backgroundColor: Colors.white,
        actions: [
          IconButton(
            key: const Key('participant-detail-refresh'),
            tooltip: '最新の状態に更新',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: card == null ? _placeholder() : _detail(context, card),
    );
  }

  Widget _placeholder() {
    final error = _error;
    if (_loading || error == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              error.notAllowed
                  ? 'この参加者は受付できません(参加をすべて取り消された方などです)。責任者へ確認してください。'
                  : error.message,
              key: const Key('participant-detail-error'),
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            if (!error.notAllowed) ...[
              const SizedBox(height: 16),
              FilledButton(onPressed: _load, child: const Text('再試行')),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _setTest(bool isTest) async {
    try {
      await widget.service.setTestParticipant(
        eventId: widget.eventId,
        participantId: widget.participantId,
        isTest: isTest,
      );
      await _load();
    } on ReceptionException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }

  Widget _detail(BuildContext context, ParticipantCard card) {
    final canManageTests = widget.canManageTests && !card.eventArchived;
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (card.eventArchived) const ArchivedNotice(),
        _Header(card: card),
        if (card.isTestParticipant && !canManageTests)
          const Text(
            '社内テスト参加者',
            style: TextStyle(color: _warn, fontWeight: FontWeight.bold),
          ),
        if (canManageTests)
          SwitchListTile(
            key: const Key('participant-test-switch'),
            contentPadding: EdgeInsets.zero,
            value: card.isTestParticipant,
            onChanged: _loading ? null : _setTest,
            title: const Text('社内テスト参加者として扱う'),
            subtitle: const Text('名簿・実績報告書・主催者モニター・一斉メールの対象から除きます。受付はできます。'),
          ),
      ],
    );
    final qr = _QrPanel(card: card, view: _latestView ?? card.view);
    if (card.eventArchived) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                const SizedBox(height: 12),
                _ArchivedReceptionPanel(view: card.view),
                const SizedBox(height: 12),
                qr,
              ],
            ),
          ),
        ),
      );
    }
    final reception = ConfirmedReceptionPage(
      key: ValueKey('reception-$_generation'),
      embedded: true,
      service: widget.receptionService,
      adminService: widget.receptionService is ReceptionAdminService
          ? widget.receptionService as ReceptionAdminService
          : null,
      eventId: widget.eventId,
      participantId: card.participantId,
      publicId: card.publicId,
      initialView: card.view,
      onViewChanged: (view) {
        if (!identical(view, _latestView)) {
          // 受付画面のsetStateの中から呼ばれるため、次のフレームで反映する。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() => _latestView = view);
          });
        }
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= 900) {
          return SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1200),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    header,
                    const SizedBox(height: 16),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: qr),
                        const SizedBox(width: 24),
                        Expanded(child: reception),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        }
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              header,
              const SizedBox(height: 12),
              SegmentedButton<_DetailMode>(
                key: const Key('participant-detail-mode'),
                segments: const [
                  ButtonSegment(
                    value: _DetailMode.qr,
                    icon: Icon(Icons.qr_code_2),
                    label: Text('QRを表示'),
                  ),
                  ButtonSegment(
                    value: _DetailMode.reception,
                    icon: Icon(Icons.how_to_reg),
                    label: Text('この端末で受付'),
                  ),
                ],
                selected: {_mode},
                onSelectionChanged: (s) => setState(() => _mode = s.single),
              ),
              const SizedBox(height: 12),
              // 両方を保持し、切り替えても受付の入力・状態を失わない
              Offstage(offstage: _mode != _DetailMode.qr, child: qr),
              Offstage(
                offstage: _mode != _DetailMode.reception,
                child: reception,
              ),
            ],
          ),
        );
      },
    );
  }
}

/// アーカイブ済みのイベントで、受付の結果だけを表示する(操作は出さない)。
class _ArchivedReceptionPanel extends StatelessWidget {
  const _ArchivedReceptionPanel({required this.view});
  final ReceptionView view;

  @override
  Widget build(BuildContext context) => Card(
    key: const Key('archived-reception'),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '受付の記録',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          if (view.programs.isEmpty) const Text('有効な参加資格はありません。'),
          for (final p in view.programs)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                '${p.name}${p.timeText != null ? '　${p.timeText}' : ''}\n'
                '予定${p.plannedCount}名　'
                '${p.checkedIn ? '受付済み${p.attendedCount != null ? '（${p.attendedCount}名）' : ''}'
                          '${p.checkedInAt != null ? '　${formatJstDateTime(p.checkedInAt!)}' : ''}' : '未受付'}',
              ),
            ),
        ],
      ),
    ),
  );
}

class _Header extends StatelessWidget {
  const _Header({required this.card});
  final ParticipantCard card;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        '${card.view.participantName} 様',
        key: const Key('participant-detail-name'),
        style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold),
      ),
      if (card.kana.isNotEmpty)
        Text(card.kana, style: const TextStyle(color: _muted)),
      const SizedBox(height: 4),
      Text(
        '申込番号 ${card.sourceReference.isEmpty ? 'なし' : card.sourceReference}'
        '${card.email.isEmpty ? '' : '　／　${card.email}'}',
        style: const TextStyle(color: _muted),
      ),
    ],
  );
}

class _QrPanel extends StatelessWidget {
  const _QrPanel({required this.card, required this.view});
  final ParticipantCard card;
  final ReceptionView view;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Text(
            card.eventArchived ? '発行済みのQR' : '受付端末で、このQRを読み取ってください',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              final size = constraints.maxWidth.clamp(160.0, 420.0);
              return Container(
                color: Colors.white,
                padding: const EdgeInsets.all(8),
                child: Image.memory(
                  card.qrPng,
                  key: const Key('participant-qr-image'),
                  width: size,
                  height: size,
                  filterQuality: FilterQuality.none, // QRの境界をぼかさない
                  gaplessPlayback: true,
                  semanticLabel: '${card.view.participantName} 様の受付QR',
                ),
              );
            },
          ),
          const SizedBox(height: 10),
          for (final p in view.programs)
            Text(
              '${p.name}${p.timeText != null ? '　${p.timeText}' : ''}　予定${p.plannedCount}名　'
              '${p.checkedIn ? '受付済み' : '未受付'}',
              textAlign: TextAlign.center,
            ),
          const SizedBox(height: 8),
          const Text(
            '発行済みのQRを表示しています(新しく発行していません)。表示しただけでは受付済みになりません。',
            textAlign: TextAlign.center,
            style: TextStyle(color: _muted, fontSize: 12),
          ),
        ],
      ),
    ),
  );
}
