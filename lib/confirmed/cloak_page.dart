// クローク管理の入口・設定・保管状況・未返却一覧・例外の操作・紙台帳の入力・実績出力。
//
// ■ 入場受付とは独立した画面。有効なイベントでだけメニューに表示する(設定はイベント管理者がいつでも開ける)。
// ■ 権限の判断はサーバー。画面の出し分け(canManage)は、サーバーが返した値に従う。
// ■ 保管台数は10秒ごとに確認する。確認は設定の1件だけを読み、変化があったときだけ一覧を読み直す。

import 'dart:async';

import 'package:flutter/material.dart';

import '../services/download_service.dart';
import '../services/participant_csv_export_service.dart'
    show safeExportFileName;
import '../widgets/common.dart';
import 'access_service.dart';
import 'assignment_pages.dart' show EventScopeDenied;
import 'auth_client.dart';
import 'auth_gate.dart';
import 'cloak_counter_page.dart';
import 'cloak_export.dart';
import 'cloak_service.dart';
import 'cloak_tags_page.dart';
import 'cloak_widgets.dart';
import 'event_archive.dart';
import 'xlsx_workbook.dart' show xlsxMimeType;

const cloakPollInterval = Duration(seconds: 10);

String cloakPath(String eventId, {bool settings = false}) =>
    '/console/cloak${settings ? '/settings' : ''}?eventId=${Uri.encodeQueryComponent(eventId)}';

/// `/console/cloak?eventId=…`(クローク管理)と `/console/cloak/settings?eventId=…`(クローク設定)。
class CloakRoute extends StatelessWidget {
  CloakRoute({
    super.key,
    required this.eventId,
    this.settings = false,
    AuthClient? authClient,
    this.accessService,
    this.service,
  }) : authClient = authClient ?? FirebaseAuthClient();

  final String? eventId;
  final bool settings;
  final AuthClient authClient;
  final AccessService? accessService;
  final CallableCloakService? service;

  @override
  Widget build(BuildContext context) {
    final id = (eventId ?? '').trim();
    final title = settings ? 'クローク設定' : 'クローク管理';
    Widget page() {
      final operations = CloakOperations(
        service: service ?? CallableCloakService(authClient: authClient),
        eventId: id,
      );
      return settings
          ? CloakSettingsPage(operations: operations)
          : CloakHomePage(operations: operations);
    }

    Widget denied(Future<void> Function() signOut) => EventScopeDenied(
      title: title,
      message: id.isEmpty ? 'イベントを選んでから開いてください。' : 'このイベントのクロークを利用する権限がありません。',
      signOut: signOut,
    );
    return AuthGate(
      authClient: authClient,
      accessService:
          accessService ?? CallableAccessService(authClient: authClient),
      adminBuilder: (context, signOut) => id.isEmpty ? denied(signOut) : page(),
      // 従来の全体staffはイベント単位の権限を持たない(サーバーも拒否する)。
      staffBuilder: (context, signOut) => denied(signOut),
      eventScopedBuilder: (context, signOut, assignments) {
        final mine = assignments.where((a) => a.eventId == id);
        final allowed = settings
            ? mine.any((a) => a.role.isManager)
            : mine.isNotEmpty;
        return id.isEmpty || !allowed ? denied(signOut) : page();
      },
    );
  }
}

/// イベントの画面に置く入口。クロークが有効なイベントでだけ[builder]を表示する(無効・取得失敗では何も出さない)。
class CloakMenuGate extends StatefulWidget {
  const CloakMenuGate({
    super.key,
    required this.eventId,
    required this.service,
    required this.builder,
  });
  final String eventId;
  final CallableCloakService service;
  final Widget Function(BuildContext context, VoidCallback open) builder;
  @override
  State<CloakMenuGate> createState() => _CloakMenuGateState();
}

class _CloakMenuGateState extends State<CloakMenuGate> {
  bool _enabled = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    try {
      final settings = await widget.service.settings(widget.eventId);
      if (mounted) setState(() => _enabled = settings.enabled);
    } on CloakException {
      // 既存の画面の邪魔をしない
    }
  }

  @override
  Widget build(BuildContext context) => _enabled
      ? widget.builder(
          context,
          () => Navigator.of(context).pushNamed(cloakPath(widget.eventId)),
        )
      : const SizedBox.shrink();
}

/// 設定(件数つき)を定期的に読み直す画面の共通処理。
mixin _SettingsPolling<T extends StatefulWidget> on State<T> {
  CloakOperations get operations;
  CloakSettings? settings;
  String? loadError;
  Timer? _timer;
  bool _reading = false;

  /// 件数などが変わったとき(初回を含む)に呼ばれる。
  void onActivity() {}

  @override
  void initState() {
    super.initState();
    refresh();
    _timer = Timer.periodic(cloakPollInterval, (_) {
      if (ModalRoute.of(context)?.isCurrent ?? true) refresh();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> refresh() async {
    if (_reading) return;
    _reading = true;
    try {
      final next = await operations.service.settings(operations.eventId);
      if (!mounted) return;
      final changed =
          settings?.activity != next.activity ||
          settings?.revision != next.revision;
      setState(() {
        settings = next;
        loadError = null;
      });
      if (changed) onActivity();
    } on CloakException catch (e) {
      if (mounted) setState(() => loadError = e.message);
    } finally {
      _reading = false;
    }
  }
}

/// 件数の表示(保管台数・上限・返却済み・預かり総数・未返却)。
class CloakCounts extends StatelessWidget {
  const CloakCounts({super.key, required this.settings});
  final CloakSettings settings;

  Widget _count(String label, int value) => Column(
    children: [
      Text(
        '$value',
        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
      ),
      Text(label, style: const TextStyle(color: cloakMuted, fontSize: 12)),
    ],
  );

  @override
  Widget build(BuildContext context) => CloakSection(
    child: Column(
      children: [
        const Text('現在の保管台数', style: TextStyle(color: cloakMuted)),
        Text(
          '${settings.storedCount} / ${settings.capacity ?? '-'}',
          key: const Key('cloak-stored'),
          style: TextStyle(
            fontSize: 40,
            fontWeight: FontWeight.bold,
            color: settings.full ? cloakError : null,
          ),
        ),
        if (settings.full)
          const CloakNotice(
            '保管上限に達しています。返却されるまで、新しい預かりはできません。',
            key: Key('cloak-full'),
          ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _count('預かり総数', settings.storedCount + settings.returnedCount),
            _count('返却済み', settings.returnedCount),
            _count('未返却', settings.storedCount),
          ],
        ),
      ],
    ),
  );
}

class CloakHomePage extends StatefulWidget {
  const CloakHomePage({super.key, required this.operations});
  final CloakOperations operations;
  @override
  State<CloakHomePage> createState() => _CloakHomePageState();
}

class _CloakHomePageState extends State<CloakHomePage> with _SettingsPolling {
  String? _message;
  bool _refused = false;

  @override
  CloakOperations get operations => widget.operations;

  Future<void> _push(Widget page) async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => page));
    if (mounted) {
      setState(() => _message = null);
      refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = settings;
    Widget menu(
      String label,
      IconData icon,
      String description,
      Widget Function(CloakSettings s) page, {
      bool primary = false,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        color: primary ? const Color(0xffe8f0f8) : null,
        child: ListTile(
          leading: Icon(icon),
          title: Text(
            label,
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          subtitle: Text(description),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _push(page(s!)),
        ),
      ),
    );
    return PageFrame(
      title: 'クローク管理',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (loadError != null)
            CloakNotice(s == null ? loadError! : '最新の件数を取得できていません。$loadError'),
          if (s == null && loadError == null) const LinearProgressIndicator(),
          if (s == null && loadError != null)
            OutlinedButton(onPressed: refresh, child: const Text('再試行')),
          if (s?.eventArchived == true) const ArchivedNotice(),
          if (s != null && !s.enabled)
            CloakSection(
              child: Text(
                s.canManage && !s.eventArchived
                    ? 'このイベントではクローク管理を使用していません。イベント管理の「クローク設定」で有効にしてください。'
                    : 'このイベントではクローク管理を使用していません。',
              ),
            ),
          if (s != null && s.enabled) ...[
            Text(
              s.eventName,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            if (!s.eventArchived) CloakPendingNotice(
              operations: operations,
              onResolved: (result, refused) {
                setState(() {
                  _refused = refused != null;
                  _message = refused != null
                      ? '登録されていませんでした：${refused.message}'
                      : '登録済みであることを確認しました（番号 ${result!.items.map((i) => i.tagNumber).join('、')}）。';
                });
                refresh();
              },
            ),
            if (_message != null)
              CloakNotice(_message!, color: _refused ? cloakError : cloakOk),
            CloakCounts(settings: s),
            if (!s.eventArchived) menu(
              '預かり受付',
              Icons.move_to_inbox,
              '参加者のQRと、番号札のQRを読み取って預かる',
              (s) => CloakCounterPage(
                mode: CloakCounterMode.deposit,
                operations: operations,
                settings: s,
              ),
              primary: true,
            ),
            if (!s.eventArchived) menu(
              '返却受付',
              Icons.outbox,
              'お客様控えと、品物の番号札のQRを照合して返却する',
              (s) => CloakCounterPage(
                mode: CloakCounterMode.giveBack,
                operations: operations,
                settings: s,
              ),
              primary: true,
            ),
            menu(
              '現在の保管状況',
              Icons.inventory_2_outlined,
              '預かり品の一覧と、管理番号・参加者の検索',
              (_) => CloakBoardPage(operations: operations),
            ),
            menu(
              '未返却一覧',
              Icons.assignment_late_outlined,
              'まだ返却していない預かり品',
              (_) => CloakBoardPage(operations: operations, unreturned: true),
            ),
            if (s.canManage) ...[
              if (!s.eventArchived) menu(
                '紙台帳から入力',
                Icons.edit_note,
                '通信障害などで紙に記録した預かりを、後から登録する',
                (s) => CloakLedgerPage(operations: operations, settings: s),
              ),
              menu(
                '履歴・実績出力',
                Icons.download,
                '操作履歴の確認と、Excel・CSVの出力',
                (_) => CloakReportPage(operations: operations),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// 有効・無効、預かり品の種別、保管上限の設定(イベント管理者)。
class CloakSettingsPage extends StatefulWidget {
  const CloakSettingsPage({super.key, required this.operations});
  final CloakOperations operations;
  @override
  State<CloakSettingsPage> createState() => _CloakSettingsPageState();
}

class _CloakSettingsPageState extends State<CloakSettingsPage> {
  CloakSettings? _saved;
  bool _enabled = false, _busy = false;
  bool get _archived => _saved?.eventArchived == true;
  final _capacity = TextEditingController();
  final _types = <({String? id, TextEditingController name})>[];
  String? _error;
  String? _message;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _capacity.dispose();
    for (final t in _types) {
      t.name.dispose();
    }
    super.dispose();
  }

  void _apply(CloakSettings s) {
    _saved = s;
    _enabled = s.enabled;
    _capacity.text = s.capacity == null ? '' : '${s.capacity}';
    for (final t in _types) {
      t.name.dispose();
    }
    _types
      ..clear()
      ..addAll([
        for (final t in s.itemTypes)
          (id: t.itemTypeId, name: TextEditingController(text: t.name)),
      ]);
    if (_types.isEmpty) _types.add((id: null, name: TextEditingController()));
  }

  Future<void> _guard(
    Future<CloakSettings> Function() run, {
    String? done,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      final s = await run();
      if (mounted) {
        setState(() {
          _apply(s);
          _message = done;
        });
      }
    } on CloakException catch (e) {
      if (mounted) {
        setState(
          () => _error = e.uncertain && done != null
              ? '${e.message}\n保存できたか分からないため、「最新の内容を読み込む」で確認してください。'
              : e.message,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() => _guard(
    () => widget.operations.service.settings(widget.operations.eventId),
  );

  Future<void> _openTags() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CloakTagsPage(
          operations: widget.operations,
          ranges: _saved!.tagRanges,
        ),
      ),
    );
    if (!mounted) return;
    try {
      final s = await widget.operations.service.settings(
        widget.operations.eventId,
      );
      // 発行済みの表示だけを更新する(保存していない入力は残す)
      if (mounted && s.revision == _saved!.revision) {
        setState(() => _saved = s);
      }
    } on CloakException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  void _save() {
    final capacity = int.tryParse(_capacity.text.trim());
    if (capacity == null || capacity < 1) {
      setState(() => _error = '保管上限は1〜9999の整数で入力してください。');
      return;
    }
    _guard(
      () => widget.operations.service.updateSettings(
        eventId: widget.operations.eventId,
        enabled: _enabled,
        capacity: capacity,
        itemTypes: [
          for (final t in _types)
            if (t.name.text.trim().isNotEmpty)
              (itemTypeId: t.id, name: t.name.text.trim()),
        ],
        expectedRevision: _saved!.revision,
      ),
      done: '保存しました。',
    );
  }

  @override
  Widget build(BuildContext context) => PageFrame(
    title: 'クローク設定',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_error != null) CloakNotice(_error!),
        if (_message != null) CloakNotice(_message!, color: cloakOk),
        if (_archived) const ArchivedNotice(),
        if (_saved != null)
          CloakSection(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _saved!.eventName,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                SwitchListTile(
                  key: const Key('cloak-enabled'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('このイベントでクローク管理を使用する'),
                  subtitle: const Text('有効にすると、受付スタッフの画面に「クローク管理」が表示されます'),
                  value: _enabled,
                  onChanged: _busy || _archived
                      ? null
                      : (v) => setState(() => _enabled = v),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const Key('cloak-capacity'),
                  controller: _capacity,
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: '保管上限（全種別・全公演の合計）',
                    helperText:
                        '現在の保管数 ${_saved!.storedCount}。上限に達すると、新しい預かりを停止します。',
                    helperMaxLines: 2,
                  ),
                ),
                const SizedBox(height: 16),
                const Text(
                  '預かり品の種別',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                for (final (index, t) in _types.indexed)
                  Padding(
                    key: ObjectKey(t.name),
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: Key('cloak-type-name-$index'),
                            controller: t.name,
                            enabled: !_busy,
                            decoration: const InputDecoration(
                              hintText: '例：ベビーカー',
                              isDense: true,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'この種別を外す',
                          icon: const Icon(Icons.close),
                          onPressed: _busy || _types.length == 1
                              ? null
                              : () => setState(() => _types.removeAt(index)),
                        ),
                      ],
                    ),
                  ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _busy || _archived || _types.length >= 20
                        ? null
                        : () => setState(
                            () => _types.add((
                              id: null,
                              name: TextEditingController(),
                            )),
                          ),
                    icon: const Icon(Icons.add),
                    label: const Text('種別を追加'),
                  ),
                ),
                const SizedBox(height: 8),
                FilledButton(
                  key: const Key('cloak-save-settings'),
                  onPressed: _busy || _archived ? null : _save,
                  child: const Text('保存する'),
                ),
              ],
            ),
          ),
        OutlinedButton(
          onPressed: _busy ? null : _load,
          child: const Text('最新の内容を読み込む'),
        ),
        if (_saved != null) ...[
          const SizedBox(height: 12),
          CloakSection(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  '番号札',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                Text(
                  _saved!.revision == 0
                      ? '番号札は、上の設定を保存してから発行できます。'
                      : '発行済み：${cloakRangesText(_saved!.tagRanges)}',
                  key: const Key('cloak-issued'),
                ),
                const SizedBox(height: 10),
                FilledButton.tonalIcon(
                  key: const Key('cloak-open-tags'),
                  onPressed: _busy || _archived || _saved!.revision == 0
                      ? null
                      : _openTags,
                  icon: const Icon(Icons.qr_code_2),
                  label: const Text('番号札の発行・印刷'),
                ),
              ],
            ),
          ),
        ],
      ],
    ),
  );
}

/// 保管状況・未返却一覧(検索・絞り込み)。
class CloakBoardPage extends StatefulWidget {
  const CloakBoardPage({
    super.key,
    required this.operations,
    this.unreturned = false,
  });
  final CloakOperations operations;
  final bool unreturned;
  @override
  State<CloakBoardPage> createState() => _CloakBoardPageState();
}

/// 検索用: 全角/半角・大文字/小文字・ひらがな/カタカナ・空白の違いを吸収する。
String cloakSearchKey(String value) => String.fromCharCodes(
  value.runes
      .where((c) => c != 0x20 && c != 0x3000)
      .map(
        (c) => c >= 0xff01 && c <= 0xff5e
            ? c - 0xfee0
            : c >= 0x30a1 && c <= 0x30f6
            ? c - 0x60
            : c,
      ),
).toLowerCase();

class _CloakBoardPageState extends State<CloakBoardPage> with _SettingsPolling {
  CloakBoard? _board;
  DateTime? _updatedAt;
  String? _boardError;
  String _query = '';
  CloakStatus? _status = CloakStatus.stored;

  @override
  CloakOperations get operations => widget.operations;

  @override
  void onActivity() => _loadBoard();

  Future<void> _loadBoard() async {
    try {
      final board = await operations.service.board(operations.eventId);
      if (!mounted) return;
      setState(() {
        _board = board;
        _updatedAt = DateTime.now();
        _boardError = null;
      });
    } on CloakException catch (e) {
      if (mounted) setState(() => _boardError = e.message);
    }
  }

  List<CloakItem> get _visible {
    final query = cloakSearchKey(_query);
    return [
      for (final i in _board?.items ?? const <CloakItem>[])
        if ((_status == null ||
                i.status == _status ||
                (_status == CloakStatus.cancelled && i.status.isCancelled)) &&
            (query.isEmpty ||
                [
                  i.tagNumber,
                  i.participantName,
                  i.kana,
                  i.sourceReference,
                ].any((v) => cloakSearchKey(v).contains(query))))
          i,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final error = _boardError ?? loadError;
    final items = _visible;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.unreturned ? '未返却一覧' : '現在の保管状況'),
        actions: [
          IconButton(
            tooltip: '更新',
            icon: const Icon(Icons.refresh),
            onPressed: () {
              refresh();
              _loadBoard();
            },
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                sliver: SliverList.list(
                  children: [
                    if (error != null) CloakNotice('最新の状態を取得できていません。$error'),
                    if (s != null && !widget.unreturned)
                      CloakCounts(settings: s),
                    TextField(
                      key: const Key('cloak-board-search'),
                      onChanged: (v) => setState(() => _query = v),
                      decoration: const InputDecoration(
                        labelText: '管理番号・氏名・申込番号で検索',
                        prefixIcon: Icon(Icons.search),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (!widget.unreturned)
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final status in [
                            CloakStatus.stored,
                            CloakStatus.returned,
                            CloakStatus.cancelled,
                            null,
                          ])
                            ChoiceChip(
                              label: Text(status?.label ?? 'すべて'),
                              selected: _status == status,
                              onSelected: (_) =>
                                  setState(() => _status = status),
                            ),
                        ],
                      ),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        _board == null
                            ? (error == null ? '読み込んでいます…' : '')
                            : '${items.length}点（${cloakTime(_updatedAt)} 時点）',
                        style: const TextStyle(color: cloakMuted),
                      ),
                    ),
                  ],
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                sliver: SliverList.builder(
                  itemCount: items.length,
                  itemBuilder: (context, index) {
                    final i = items[index];
                    final program = s?.programName(i.programId) ?? '';
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        key: Key('cloak-row-${i.tagNumber}'),
                        title: Text(
                          '${i.tagNumber}　${i.participantName.isEmpty ? '(参加者の記録なし)' : i.participantName}',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        subtitle: Text(
                          [
                            [
                              i.status.label,
                              i.itemTypeName,
                              if (program.isNotEmpty) program,
                            ].join('・'),
                            '${cloakTime(i.depositedAt)} 預かり'
                                '${i.returnedAt == null ? '' : ' → ${cloakTime(i.returnedAt)} 返却'}',
                          ].join('\n'),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: s == null
                            ? null
                            : () async {
                                await Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => CloakItemPage(
                                      operations: operations,
                                      settings: s,
                                      item: i,
                                    ),
                                  ),
                                );
                                if (mounted) refresh();
                              },
                      ),
                    );
                  },
                ),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 1つの預かり品の詳細。イベント管理者は、取消・訂正などの例外の操作と履歴の確認ができる。
class CloakItemPage extends StatefulWidget {
  const CloakItemPage({
    super.key,
    required this.operations,
    required this.settings,
    required this.item,
  });
  final CloakOperations operations;
  final CloakSettings settings;
  final CloakItem item;
  @override
  State<CloakItemPage> createState() => _CloakItemPageState();
}

class _CloakItemPageState extends State<CloakItemPage> {
  late String _tag = widget.item.tagNumber;
  CloakLookup? _found;
  List<CloakHistoryEntry>? _history;
  bool _busy = false;
  String? _error;
  String? _message;

  CallableCloakService get _service => widget.operations.service;
  CloakItem? get _item =>
      _found?.items.where((i) => i.tagNumber == _tag).firstOrNull;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _busy = true);
    try {
      final eventId = widget.operations.eventId;
      final (found, history) = await (
        _service.lookup(eventId, tagNumber: _tag),
        widget.settings.canManage
            ? _service.history(eventId, tagNumber: _tag)
            : Future.value(<CloakHistoryEntry>[]),
      ).wait;
      if (mounted) {
        setState(() {
          _found = found;
          _history = history;
        });
      }
    } on ParallelWaitError catch (e) {
      final errors = e.errors as (AsyncError?, AsyncError?);
      final first = (errors.$1 ?? errors.$2)?.error;
      if (mounted) setState(() => _error = '$first');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _manage(
    String action, {
    required String title,
    required String description,
    bool identity = false,
    bool time = false,
    bool correction = false,
    bool unused = false,
  }) async {
    final item = _item!;
    final input =
        await showDialog<({String reason, Map<String, dynamic> extra})>(
          context: context,
          builder: (_) => _ManageDialog(
            title: title,
            description: description,
            identity: identity,
            time: time,
            correction: correction,
            unused: unused,
            item: item,
            settings: widget.settings,
            operations: widget.operations,
          ),
        );
    if (input == null || !mounted) return;
    await _submit(
      action,
      item,
      input.reason,
      input.extra,
      done: '$titleを記録しました。',
    );
  }

  Future<void> _submit(
    String action,
    CloakItem item,
    String reason,
    Map<String, dynamic> extra, {
    required String done,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      final result = await widget.operations.manage(
        action,
        item,
        reason: reason,
        extra: extra,
      );
      if (mounted) await _finished(result, done);
    } on CloakException catch (e) {
      if (!mounted) return;
      if (e.code == 'over-capacity-confirmation') {
        setState(() => _busy = false); // 確認を待つ間は処理中にしない
        if (await confirmOverCapacity(context, e.message) && mounted) {
          await _submit(action, item, reason, {
            ...extra,
            'overCapacityConfirmed': true,
          }, done: done);
        }
      } else if (!e.uncertain) {
        await _load();
        if (mounted) setState(() => _error = e.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finished(CloakResult result, String done) async {
    setState(() {
      _message = done;
      _error = null;
      // 番号を訂正した場合は、新しい番号の表示へ移る
      if (result.items.isNotEmpty) _tag = result.items.last.tagNumber;
    });
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final item = _item;
    final pending = widget.operations.pending != null && !_busy;
    final archived = widget.settings.eventArchived;
    final manage = widget.settings.canManage && !pending && !archived;
    Widget action(String label, VoidCallback onPressed) =>
        OutlinedButton(onPressed: _busy ? null : onPressed, child: Text(label));
    return PageFrame(
      title: '管理番号 $_tag',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_message != null) CloakNotice(_message!, color: cloakOk),
          if (_error != null) CloakNotice(_error!),
          if (pending && !archived)
            CloakPendingNotice(
              operations: widget.operations,
              onResolved: (result, refused) async {
                if (result != null) {
                  await _finished(result, '登録済みであることを確認しました。');
                }
                if (refused != null) {
                  await _load();
                  if (mounted) setState(() => _error = refused.message);
                }
              },
            ),
          if (item != null) ...[
            CloakParticipantCard(participant: _found!.participant),
            // 連絡先は、サーバーがイベント管理者にだけ返す(保管中の品だけ)
            if (item.stored && widget.item.email.isNotEmpty)
              CloakSection(
                child: SelectableText('連絡先メールアドレス：${widget.item.email}'),
              ),
            CloakSection(
              child: Column(
                children: [
                  CloakInfoRow('状態', item.status.label),
                  CloakInfoRow('種別', item.itemTypeName),
                  if (widget.settings.programName(item.programId).isNotEmpty)
                    CloakInfoRow(
                      '公演',
                      widget.settings.programName(item.programId),
                    ),
                  CloakInfoRow(
                    '預かり',
                    '${cloakTime(item.depositedAt)}${item.depositFromLedger ? '（紙台帳）' : ''}',
                  ),
                  if (item.returnedAt != null)
                    CloakInfoRow(
                      '返却',
                      '${cloakTime(item.returnedAt)}${item.returnFromLedger ? '（紙台帳）' : ''}',
                    ),
                  if (item.stubLost) const CloakInfoRow('半券', '紛失'),
                  if (item.replacedBy != null)
                    CloakInfoRow('訂正後の番号', item.replacedBy!),
                ],
              ),
            ),
            if (manage && (!item.status.isCancelled || item.releasable))
              CloakSection(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      'イベント管理者の操作',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (item.releasable)
                          action(
                            '番号を再使用できるようにする',
                            () => _manage(
                              'release',
                              title: '番号の再使用の許可',
                              description:
                                  '管理番号 ${item.tagNumber} の番号札を、もう一度使えるようにします。'
                                  '入力の間違いなどで、番号札を実際には使っていない場合だけ行ってください。',
                              unused: true,
                            ),
                          ),
                        if (item.stored) ...[
                          action(
                            '半券紛失の返却',
                            () => _manage(
                              'return-stub-lost',
                              title: '半券紛失の返却',
                              description:
                                  '管理番号 ${item.tagNumber} を、半券なしで返却します。',
                              identity: true,
                            ),
                          ),
                          action(
                            '紙台帳の返却を入力',
                            () => _manage(
                              'ledger-return',
                              title: '紙台帳の返却',
                              description: '紙の台帳に記録した返却を、後から登録します。',
                              time: true,
                            ),
                          ),
                        ] else if (item.status == CloakStatus.returned)
                          action(
                            '返却を取り消す',
                            () => _manage(
                              'undo-return',
                              title: '返却の取消',
                              description: '返却の記録を取り消し、「保管中」に戻します。',
                            ),
                          ),
                        if (!item.status.isCancelled) ...[
                          action(
                            '訂正する',
                            () => _manage(
                              'correct',
                              title: '訂正',
                              description: '変更する項目だけを入力してください。',
                              correction: true,
                            ),
                          ),
                          action(
                            '預かりを取り消す',
                            () => _manage(
                              'cancel',
                              title: '預かりの取消',
                              description:
                                  '誤って登録した預かりを取り消します。管理番号 ${item.tagNumber} は、取り消した後は使えなくなります'
                                  '（実際には使っていない番号札は、取消の後で再使用の許可ができます）。'
                                  '参加者や種別の間違いは「訂正する」を使ってください。',
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
          ],
          if (_history?.isNotEmpty == true) ...[
            const Text('操作履歴', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            for (final e in _history!.reversed) CloakHistoryTile(entry: e),
          ],
        ],
      ),
    );
  }
}

class CloakHistoryTile extends StatelessWidget {
  const CloakHistoryTile({super.key, required this.entry});
  final CloakHistoryEntry entry;
  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(bottom: 8),
    child: ListTile(
      dense: true,
      title: Text('${entry.tagNumber}　${entry.action}'),
      subtitle: Text(
        [
          '${cloakTime(entry.changedAt)} 記録　担当：${entry.actor}',
          if (entry.fromLedger) '実際の日時：${cloakTime(entry.occurredAt)}',
          if (entry.reason.isNotEmpty) '理由：${entry.reason}',
          if (entry.manualTag) '番号を手入力',
          if (entry.overCapacity) '上限超過を確認して登録',
        ].join('\n'),
      ),
    ),
  );
}

/// 日時の入力欄(日本時間)。
class _TimeField extends StatelessWidget {
  const _TimeField({super.key, required this.label, required this.controller});
  final String label;
  final TextEditingController controller;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: TextField(
      controller: controller,
      decoration: InputDecoration(
        labelText: label,
        hintText: '2027/02/14 10:05',
        helperText: '例：2027/02/14 10:05（24時間表記）',
      ),
    ),
  );
}

class _ManageDialog extends StatefulWidget {
  const _ManageDialog({
    required this.title,
    required this.description,
    required this.identity,
    required this.time,
    required this.correction,
    required this.unused,
    required this.item,
    required this.settings,
    required this.operations,
  });
  final String title;
  final String description;
  final bool identity;
  final bool time;
  final bool correction;
  final bool unused;
  final CloakItem item;
  final CloakSettings settings;
  final CloakOperations operations;
  @override
  State<_ManageDialog> createState() => _ManageDialogState();
}

class _ManageDialogState extends State<_ManageDialog> {
  final _reason = TextEditingController();
  final _tag = TextEditingController();
  late final _depositedAt = TextEditingController(
    text: cloakTime(widget.item.depositedAt, withYear: true),
  );
  late final _returnedAt = TextEditingController(
    text: cloakTime(widget.item.returnedAt ?? DateTime.now(), withYear: true),
  );
  bool _confirmed = false;
  String? _type;
  String? _program;
  CloakParticipant? _person;
  String? _error;

  @override
  void dispose() {
    for (final c in [_reason, _tag, _depositedAt, _returnedAt]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pick() async {
    final id = await pickCloakParticipant(
      context,
      service: widget.operations.service,
      eventId: widget.operations.eventId,
    );
    if (id == null || !mounted) return;
    try {
      final found = await widget.operations.service.lookup(
        widget.operations.eventId,
        participantId: id,
      );
      if (!mounted) return;
      setState(() {
        _person = found.participant;
        _program = null;
        _error = null;
      });
    } on CloakException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  void _submit() {
    void fail(String message) => setState(() => _error = message);
    final reason = _reason.text.trim();
    if (reason.isEmpty || reason.length > 200) {
      return fail('理由を200文字以内で入力してください。');
    }
    if (widget.identity && !_confirmed) return fail('本人確認を済ませてください。');
    if (widget.unused && !_confirmed) return fail('番号札を使っていないことを確認してください。');
    final extra = <String, dynamic>{
      if (widget.identity) 'identityConfirmed': true,
      if (widget.unused) 'unusedConfirmed': true,
    };
    if (widget.time) {
      final at = parseCloakTime(_returnedAt.text);
      if (at == null) return fail('返却の日時を確認してください。');
      extra['returnedAt'] = at.toIso8601String();
    }
    if (widget.correction) {
      final item = widget.item;
      final changes = <String, dynamic>{};
      if (_person != null && _person!.participantId != item.participantId) {
        changes['participantId'] = _person!.participantId;
        if (_person!.programs.length > 1 && _program == null) {
          return fail('公演を選んでください。');
        }
      }
      if (_program != null) changes['programId'] = _program;
      if (_type != null && _type != item.itemTypeId) {
        changes['itemTypeId'] = _type;
      }
      if (_tag.text.trim().isNotEmpty) changes['tagNumber'] = _tag.text.trim();
      for (final (enabled, key, controller, before) in [
        (item.depositFromLedger, 'depositedAt', _depositedAt, item.depositedAt),
        (item.returnFromLedger, 'returnedAt', _returnedAt, item.returnedAt),
      ]) {
        if (!enabled ||
            controller.text.trim() == cloakTime(before, withYear: true)) {
          continue;
        }
        final at = parseCloakTime(controller.text);
        if (at == null) return fail('日時を確認してください。');
        changes[key] = at.toIso8601String();
      }
      if (changes.isEmpty) return fail('変更する項目を入力してください。');
      extra['changes'] = changes;
    }
    Navigator.of(context).pop((reason: reason, extra: extra));
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final programs = _person == null
        ? widget.settings.programs
        : [
            for (final p in _person!.programs)
              (programId: p.programId, name: p.name),
          ];
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.description),
              if (widget.identity || widget.unused)
                CheckboxListTile(
                  key: const Key('cloak-manage-identity'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _confirmed,
                  onChanged: (v) => setState(() => _confirmed = v!),
                  title: Text(
                    widget.unused
                        ? '番号札が2枚とも手元にあり、預かりに使っていないことを確認した'
                        : '責任者として、参加者本人であることと預かり品を確認した',
                  ),
                ),
              if (widget.time)
                _TimeField(
                  key: const Key('cloak-returned-at'),
                  label: '実際の返却日時',
                  controller: _returnedAt,
                ),
              if (widget.correction) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _pick,
                  icon: const Icon(Icons.person_search),
                  label: Text(
                    _person == null ? '参加者を変更する' : '参加者：${_person!.name}',
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  key: ValueKey('program-${_person?.participantId}'),
                  initialValue: _program,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '公演（変更する場合）'),
                  items: [
                    for (final p in programs)
                      DropdownMenuItem(value: p.programId, child: Text(p.name)),
                  ],
                  onChanged: (v) => _program = v,
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  key: const Key('cloak-correct-type'),
                  initialValue: _type,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '種別（変更する場合）'),
                  items: [
                    for (final t in widget.settings.itemTypes)
                      DropdownMenuItem(
                        value: t.itemTypeId,
                        child: Text(t.name),
                      ),
                  ],
                  onChanged: (v) => _type = v,
                ),
                if (item.stored) ...[
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('cloak-correct-tag'),
                    controller: _tag,
                    decoration: InputDecoration(
                      labelText: '正しい管理番号（変更する場合）',
                      helperText: '元の番号 ${item.tagNumber} は、取消になります',
                      helperMaxLines: 2,
                    ),
                  ),
                ],
                if (item.depositFromLedger)
                  _TimeField(label: '実際の預かり日時', controller: _depositedAt),
                if (item.returnFromLedger && !item.stored)
                  _TimeField(label: '実際の返却日時', controller: _returnedAt),
              ],
              const SizedBox(height: 12),
              TextField(
                key: const Key('cloak-reason'),
                controller: _reason,
                maxLines: 2,
                decoration: const InputDecoration(labelText: '理由（必須）'),
              ),
              if (_error != null) CloakNotice(_error!),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('やめる'),
        ),
        FilledButton(
          key: const Key('cloak-manage-submit'),
          onPressed: _submit,
          child: const Text('記録する'),
        ),
      ],
    );
  }
}

/// 紙台帳からの後追い入力(イベント管理者)。
class CloakLedgerPage extends StatefulWidget {
  const CloakLedgerPage({
    super.key,
    required this.operations,
    required this.settings,
  });
  final CloakOperations operations;
  final CloakSettings settings;
  @override
  State<CloakLedgerPage> createState() => _CloakLedgerPageState();
}

class _CloakLedgerPageState extends State<CloakLedgerPage> {
  CloakItemsController _form = CloakItemsController();
  final _depositedAt = TextEditingController();
  final _returnedAt = TextEditingController();
  final _reason = TextEditingController();
  CloakParticipant? _person;
  bool _returned = false, _busy = false;
  String? _error;
  String? _message;

  @override
  void dispose() {
    _form.dispose();
    _depositedAt.dispose();
    _returnedAt.dispose();
    _reason.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    final id = await pickCloakParticipant(
      context,
      service: widget.operations.service,
      eventId: widget.operations.eventId,
    );
    if (id == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final found = await widget.operations.service.lookup(
        widget.operations.eventId,
        participantId: id,
      );
      if (mounted) {
        setState(() {
          _person = found.participant;
          _form.programId = null;
          _error = null;
          _message = null;
        });
      }
    } on CloakException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit({bool overCapacity = false}) async {
    final person = _person!;
    final depositedAt = parseCloakTime(_depositedAt.text);
    final returnedAt = _returned ? parseCloakTime(_returnedAt.text) : null;
    final problem =
        _form.problem(person.programs.length) ??
        (depositedAt == null
            ? '実際の預かり日時を確認してください。'
            : _returned && returnedAt == null
            ? '実際の返却日時を確認してください。'
            : _reason.text.trim().isEmpty
            ? '理由を入力してください。'
            : null);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      final result = await widget.operations.ledgerDeposit(
        participantId: person.participantId,
        programId: person.programs.length > 1 ? _form.programId : null,
        items: _form.items,
        depositedAt: depositedAt!,
        returnedAt: returnedAt,
        reason: _reason.text.trim(),
        overCapacityConfirmed: overCapacity,
      );
      if (mounted) _finished(result);
    } on CloakException catch (e) {
      if (!mounted) return;
      if (e.code == 'over-capacity-confirmation') {
        setState(() => _busy = false); // 確認を待つ間は処理中にしない
        if (await confirmOverCapacity(context, e.message) && mounted) {
          await _submit(overCapacity: true);
        }
      } else if (!e.uncertain) {
        setState(() => _error = e.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _finished(CloakResult result) => setState(() {
    _message =
        '管理番号 ${result.items.map((i) => i.tagNumber).join('、')} を登録しました。'
        '（保管中 ${result.storedCount} / 上限 ${result.capacity}）';
    _error = null;
    // 続けて次の行を入力できるよう、参加者と番号だけを空にする(理由・日時は残す)
    _person = null;
    final old = _form;
    _form = CloakItemsController();
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  });

  @override
  Widget build(BuildContext context) {
    final pending = widget.operations.pending != null && !_busy;
    final person = _person;
    return PageFrame(
      title: '紙台帳から入力',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '紙に記録した預かりを、後から登録します。紙台帳からの入力であること、実際の日時、入力した日時と担当者が記録されます。'
            '預かり済みの品の返却は、「現在の保管状況」から番号を選んで入力してください。',
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_message != null) CloakNotice(_message!, color: cloakOk),
          if (_error != null) CloakNotice(_error!),
          if (pending)
            CloakPendingNotice(
              operations: widget.operations,
              onResolved: (result, refused) => result != null
                  ? _finished(result)
                  : setState(() => _error = refused!.message),
            ),
          const SizedBox(height: 12),
          if (person != null) CloakParticipantCard(participant: person),
          OutlinedButton.icon(
            key: const Key('cloak-ledger-pick'),
            onPressed: _busy || pending ? null : _pick,
            icon: const Icon(Icons.person_search),
            label: Text(person == null ? '参加者を選ぶ' : '参加者を選び直す'),
          ),
          if (person != null && !pending) ...[
            const SizedBox(height: 12),
            CloakSection(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  CloakItemsForm(
                    key: ObjectKey(_form),
                    controller: _form,
                    enabled: !_busy,
                    itemTypes: widget.settings.itemTypes,
                    programs: [
                      for (final p in person.programs)
                        (programId: p.programId, name: p.name),
                    ],
                  ),
                  _TimeField(
                    key: const Key('cloak-ledger-deposited-at'),
                    label: '実際の預かり日時',
                    controller: _depositedAt,
                  ),
                  CheckboxListTile(
                    key: const Key('cloak-ledger-returned'),
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _returned,
                    onChanged: _busy
                        ? null
                        : (v) => setState(() => _returned = v!),
                    title: const Text('返却まで済んでいる'),
                  ),
                  if (_returned)
                    _TimeField(
                      key: const Key('cloak-ledger-returned-at'),
                      label: '実際の返却日時',
                      controller: _returnedAt,
                    ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('cloak-ledger-reason'),
                    controller: _reason,
                    decoration: const InputDecoration(labelText: '理由（必須）'),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    key: const Key('cloak-ledger-submit'),
                    onPressed: _busy ? null : _submit,
                    child: const Text('登録する'),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 操作履歴の確認と、Excel・CSVの出力(イベント管理者。読み取りだけ)。
class CloakReportPage extends StatefulWidget {
  const CloakReportPage({super.key, required this.operations});
  final CloakOperations operations;
  @override
  State<CloakReportPage> createState() => _CloakReportPageState();
}

class _CloakReportPageState extends State<CloakReportPage> {
  ({CloakSettings settings, CloakBoard board, List<CloakHistoryEntry> history})?
  _data;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<bool> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final service = widget.operations.service;
    final id = widget.operations.eventId;
    try {
      final settings = await service.settings(id);
      final board = await service.board(id);
      final history = await service.history(id);
      if (!mounted) return false;
      setState(
        () => _data = (settings: settings, board: board, history: history),
      );
      return true;
    } on CloakException catch (e) {
      if (mounted) setState(() => _error = e.message);
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _export({required bool excel}) async {
    if (!await _load()) return; // 出力の直前に最新の内容を読み直す
    final d = _data!;
    final now = DateTime.now();
    final stamp = cloakTime(
      now,
      withYear: true,
    ).replaceAll(RegExp('[/:]'), '').replaceAll(' ', '_');
    final name = 'クローク実績_${safeExportFileName(d.settings.eventName)}_$stamp';
    if (excel) {
      downloadBytes(
        buildCloakXlsx(
          settings: d.settings,
          board: d.board,
          history: d.history,
          exportedAt: now,
        ),
        '$name.xlsx',
        mimeType: xlsxMimeType,
      );
    } else {
      downloadBytes(
        buildCloakCsv(settings: d.settings, board: d.board),
        '$name.csv',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = _data;
    return PageFrame(
      title: '履歴・実績出力',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_error != null) CloakNotice(_error!),
          if (d != null) CloakCounts(settings: d.settings),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const Key('cloak-export-xlsx'),
                onPressed: _busy ? null : () => _export(excel: true),
                icon: const Icon(Icons.download),
                label: const Text('Excelで出力'),
              ),
              OutlinedButton.icon(
                key: const Key('cloak-export-csv'),
                onPressed: _busy ? null : () => _export(excel: false),
                icon: const Icon(Icons.download),
                label: const Text('預かり一覧をCSVで出力'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (d != null) ...[
            Text(
              '操作履歴（新しい順・最新100件を表示。全${d.history.length}件はExcelで確認できます）',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            for (final e in d.history.reversed.take(100))
              CloakHistoryTile(entry: e),
          ],
        ],
      ),
    );
  }
}
