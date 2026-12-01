// 主催者向けリアルタイムモニター(改修E)の閲覧画面 `/m#<token>`(ログイン不要・閲覧専用)。
//
// ■ 30秒ごとに自動更新(前回の取得が終わってから次を予約し、取得を重ねない)。「今すぐ更新」は10秒に1回まで。
// ■ ページが非表示(画面ロック・タブ切替)の間は取得しない(閲覧者がいなければFirestoreの読み取りは0)。
// ■ 取得に失敗しても直前の集計値を残し、「更新できていません」と表示する。期限切れ・無効化では数値を消して止める。
// ■ 公開終了後は、同じURLのまま、イベント名・開催日・「このイベントは終了しました。」だけを表示し、何も取得しない。
// ■ 表示するのは集計値だけ(個人情報は受け取らない)。tokenはURLのフラグメント(#以降)にだけあり、ログへ出さない。

import 'dart:async';

import 'package:flutter/material.dart';

import '../services/download_service.dart';
import 'monitor_report_xlsx.dart';
import 'monitor_service.dart';
import 'xlsx_workbook.dart' show xlsxMimeType;
import 'web_qr_camera_stub.dart'
    if (dart.library.js_interop) 'web_qr_camera_web.dart'
    as page_visibility;

const _muted = Color(0xff5c6670);
const _warnColor = Color(0xffb54708);
const _tokenPattern = r'^[A-Za-z0-9_-]{43}$';

String _jst(DateTime at) {
  final t = at.toUtc().add(const Duration(hours: 9));
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}/${two(t.month)}/${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

String _num(int n) {
  final s = n.toString();
  return s.replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');
}

String _rate(MonitorBucket b) =>
    b.rate == null ? '—' : '${b.rate!.toStringAsFixed(1)}%';
String _actual(MonitorBucket b) =>
    _num(b.actual) + (b.unknownActual > 0 ? '（人数未記録 ${b.unknownActual}件）' : '');

class MonitorPage extends StatefulWidget {
  const MonitorPage({
    super.key,
    required this.token,
    MonitorSummaryService? service,
    Stream<bool>? visibilityChanges,
    this.manualInterval = const Duration(seconds: 10),
    DateTime Function()? clock,
  }) : _service = service,
       _visibility = visibilityChanges,
       _clock = clock;

  final String token;
  final MonitorSummaryService? _service;
  final Stream<bool>? _visibility;
  final Duration manualInterval;
  final DateTime Function()? _clock;

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

enum _View { loading, active, ended, expired, invalid }

class _MonitorPageState extends State<MonitorPage> {
  late final MonitorSummaryService _service =
      widget._service ?? CallableMonitorSummaryService();
  StreamSubscription<bool>? _visibility;
  Timer? _timer;
  bool _busy = false;
  bool _stopped = false;
  bool _hidden = false;
  bool _failed = false;
  DateTime? _lastManual;
  _View _view = _View.loading;
  MonitorResponse? _data;

  DateTime get _now => (widget._clock ?? DateTime.now)();
  bool get _validToken => RegExp(_tokenPattern).hasMatch(widget.token);

  @override
  void initState() {
    super.initState();
    if (!_validToken) {
      _view = _View.invalid;
      _stopped = true;
      return;
    }
    _visibility =
        (widget._visibility ?? page_visibility.pageVisibilityChanges()).listen((
          visible,
        ) {
          _hidden = !visible;
          if (!visible) {
            _timer?.cancel(); // 非表示の間は取得しない
            if (mounted) setState(() {});
          } else {
            unawaited(_refresh());
          }
        });
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _stopped = true;
    _timer?.cancel();
    unawaited(_visibility?.cancel());
    super.dispose();
  }

  void _schedule(int seconds) {
    _timer?.cancel();
    if (_stopped || _hidden) return;
    _timer = Timer(Duration(seconds: seconds), () => unawaited(_refresh()));
  }

  void _stop(_View view) {
    _stopped = true;
    _timer?.cancel();
    if (mounted) {
      setState(() {
        _view = view;
        if (view != _View.ended) _data = null; // 期限切れ・無効では数値を消す
      });
    }
  }

  Future<void> _refresh({bool manual = false}) async {
    if (_stopped || _busy) return;
    if (manual) {
      final last = _lastManual;
      if (last != null && _now.difference(last) < widget.manualInterval) return;
      _lastManual = _now;
    }
    _busy = true;
    _timer?.cancel();
    if (mounted) setState(() {});
    var next = _data?.refreshSeconds ?? 30;
    try {
      final result = await _service.summary(widget.token);
      if (!mounted || _stopped) return;
      switch (result.status) {
        case MonitorStatus.ended:
          setState(() => _data = result);
          _stop(_View.ended);
          return;
        case MonitorStatus.expired:
          _stop(_View.expired);
          return;
        case MonitorStatus.active:
          next = result.refreshSeconds;
          setState(() {
            _data = result;
            _failed = false;
            _view = _View.active;
          });
      }
    } on MonitorLinkInvalid {
      _stop(_View.invalid);
      return;
    } catch (_) {
      // 通信の失敗: 直前の値は残し、30秒後に自動で再試行する
      if (mounted) setState(() => _failed = true);
    } finally {
      _busy = false;
      if (mounted) setState(() {});
      _schedule(next);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.white,
    body: SafeArea(
      child: switch (_view) {
        _View.ended => _Ended(
          eventName: _data?.eventName ?? '',
          dateText: _data?.dateText ?? '',
        ),
        _View.invalid => const _Notice('このURLは使用できません。主催者から届いた専用URLをご確認ください。'),
        _View.expired => const _Notice('閲覧期限が終了しました。'),
        _View.loading when _data == null =>
          _failed
              ? const _Notice('集計値を取得できませんでした。通信が回復すると自動で再試行します。')
              : const Center(child: CircularProgressIndicator()),
        _ => _dashboard(context, _data!),
      },
    ),
  );

  Widget _dashboard(BuildContext context, MonitorResponse data) {
    final summary = data.summary!;
    final total = summary.total;
    final stale = data.stale || _failed;
    final status = _hidden
        ? '非表示の間は更新を止めています。'
        : stale
        ? '更新できていません。最後に取得した集計値を表示しています。通信が回復すると自動で再試行します。'
        : '30秒ごとに自動で更新しています。';
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1100),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '閲覧専用',
                style: TextStyle(color: Colors.grey.shade700, fontSize: 12),
              ),
              Text(
                data.eventName,
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                ),
              ),
              if (data.dateText.isNotEmpty)
                Text(data.dateText, style: const TextStyle(color: _muted)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.icon(
                    key: const Key('monitor-refresh'),
                    onPressed: _busy ? null : () => _refresh(manual: true),
                    icon: const Icon(Icons.refresh),
                    label: Text(_busy ? '更新中…' : '今すぐ更新'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('monitor-xlsx'),
                    onPressed: () => downloadBytes(
                      buildMonitorReportXlsx(
                        eventName: data.eventName,
                        dateText: data.dateText,
                        updatedAt: data.updatedAt,
                        summary: summary,
                      ),
                      monitorReportFileName(data.eventName, data.updatedAt),
                      mimeType: xlsxMimeType,
                    ),
                    icon: const Icon(Icons.download),
                    label: const Text('実績をExcelで保存'),
                  ),
                  Text(
                    '最終更新：${data.updatedAt == null ? '未取得' : '${_jst(data.updatedAt!)}（日本時間）'}',
                    key: const Key('monitor-updated'),
                    style: const TextStyle(color: _muted),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                status,
                key: const Key('monitor-health'),
                style: TextStyle(
                  color: stale ? _warnColor : _muted,
                  fontWeight: stale ? FontWeight.bold : FontWeight.normal,
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final m in registrationMetrics(summary)) _Card(m.$1,'${m.$2 ?? "—"}', '人数はプログラム別延べ人数'),
                  _Card('有効申込件数', '${_num(total.applications)}件', '申込者単位'),
                  _Card(
                    '参加予定人数',
                    '${_num(total.planned)}名',
                    '同伴者を含むプログラム別の延べ人数',
                  ),
                  _Card('実来場人数', '${_actual(total)}名', '受付した実人数の延べ人数'),
                  _Card('受付済み件数', '${_num(total.checked)}件', 'いずれかのプログラムを受付済み'),
                  _Card('未受付件数', '${_num(total.unchecked)}件', 'どのプログラムも未受付'),
                  if (summary.walkIn == null) _Card('受付率', _rate(total), '受付済み件数 ÷ 有効申込件数'),
                ],
              ),
              const SizedBox(height: 20),
              _Section('プログラム別', _Table(rows: summary.programs)),
              _Section('時間枠別', _Table(rows: summary.slots)),
              for (final attribute in summary.attributes) ...[
                _Section(
                  '${attribute.label}別',
                  _Table(rows: attribute.categories),
                ),
                _Section(
                  '時間枠別の${attribute.label}（予定人数／実来場人数）',
                  _SlotAttributeTable(
                    entries: summary.slotAttributes
                        .where((s) => s.attribute == attribute.key)
                        .toList(),
                    categories: attribute.categories
                        .map((c) => c.label)
                        .toList(),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              const Text(
                '申込件数は申込者単位です。予定人数・実来場人数は同伴者を含むプログラム別の延べ人数で、会場全体で重複を除いた人数ではありません。'
                '取り消された参加資格と社内テスト参加者は含みません。属性は申込者本人の回答で、同伴者の属性ではありません。',
                style: TextStyle(color: _muted, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card(this.label, this.value, this.note);
  final String label;
  final String value;
  final String note;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 170,
    child: Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: const TextStyle(color: _muted)),
            const SizedBox(height: 4),
            Text(
              value,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
            ),
            Text(note, style: const TextStyle(color: _muted, fontSize: 11)),
          ],
        ),
      ),
    ),
  );
}

class _Section extends StatelessWidget {
  const _Section(this.title, this.child);
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
        SingleChildScrollView(scrollDirection: Axis.horizontal, child: child),
      ],
    ),
  );
}

class _Table extends StatelessWidget {
  const _Table({required this.rows});
  final List<MonitorBucket> rows;

  @override
  Widget build(BuildContext context) => DataTable(
    headingRowHeight: 36,
    dataRowMinHeight: 32,
    dataRowMaxHeight: 48,
    columns: const [
      DataColumn(label: Text('区分')),
      DataColumn(label: Text('申込件数'), numeric: true),
      DataColumn(label: Text('予定人数'), numeric: true),
      DataColumn(label: Text('実来場人数'), numeric: true),
      DataColumn(label: Text('受付済み'), numeric: true),
      DataColumn(label: Text('未受付'), numeric: true),
      DataColumn(label: Text('受付率'), numeric: true),
    ],
    rows: [
      for (final b in rows)
        DataRow(
          cells: [
            DataCell(Text(b.label)),
            DataCell(Text(_num(b.applications))),
            DataCell(Text(_num(b.planned))),
            DataCell(Text(_actual(b))),
            DataCell(Text(_num(b.checked))),
            DataCell(Text(_num(b.unchecked))),
            DataCell(Text(_rate(b))),
          ],
        ),
    ],
  );
}

class _SlotAttributeTable extends StatelessWidget {
  const _SlotAttributeTable({required this.entries, required this.categories});
  final List<MonitorSlotAttribute> entries;
  final List<String> categories;

  @override
  Widget build(BuildContext context) => DataTable(
    headingRowHeight: 48,
    columns: [
      const DataColumn(label: Text('時間枠')),
      for (final c in categories)
        DataColumn(
          label: SizedBox(width: 120, child: Text(c, softWrap: true)),
          numeric: true,
        ),
    ],
    rows: [
      for (final e in entries)
        DataRow(
          cells: [
            DataCell(Text(e.slotLabel)),
            for (final c in e.categories)
              DataCell(Text('${_num(c.planned)} ／ ${_actual(c)}')),
          ],
        ),
    ],
  );
}

/// 公開終了後の表示(イベント名・開催日・終了の案内だけ)。何も取得しない。
class _Ended extends StatelessWidget {
  const _Ended({required this.eventName, required this.dateText});
  final String eventName;
  final String dateText;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            eventName,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
          ),
          if (dateText.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(dateText, textAlign: TextAlign.center),
          ],
          const SizedBox(height: 24),
          const Text(
            'このイベントは終了しました。',
            key: Key('monitor-ended'),
            style: TextStyle(fontSize: 18),
          ),
        ],
      ),
    ),
  );
}

class _Notice extends StatelessWidget {
  const _Notice(this.message);
  final String message;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(
        message,
        key: const Key('monitor-notice'),
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 16),
      ),
    ),
  );
}
