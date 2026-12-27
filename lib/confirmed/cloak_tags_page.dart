// 番号札の発行・印刷(イベント管理者)と、番号札のQRを参加者が自分で開いた場合の案内。
//
// ■ 発行した番号とQRは変わらない。発行済みの範囲を「表示する」と、同じQRを何度でも印刷できる。
// ■ 発行枚数と保管上限は別のもの(ここでは上限を扱わない)。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/download_service.dart';
import '../services/participant_csv_export_service.dart'
    show safeExportFileName;
import '../widgets/common.dart';
import 'cloak_service.dart';
import 'cloak_tag.dart' show CloakTagUse, cloakTagLabel;
import 'cloak_tag_print.dart';
import 'cloak_widgets.dart';

String cloakRangesText(List<CloakTagRange> ranges) {
  if (ranges.isEmpty) return 'まだありません';
  final count = ranges.fold(0, (sum, r) => sum + r.to - r.from + 1);
  final names = ranges.map((r) {
    final from = cloakTagLabel('${r.from}');
    return r.from == r.to ? from : '$from〜${cloakTagLabel('${r.to}')}';
  });
  return '${names.join('、')}（$count組）';
}

typedef SaveCloakFile =
    void Function(Uint8List bytes, String fileName, String mimeType);

class CloakTagsPage extends StatefulWidget {
  const CloakTagsPage({
    super.key,
    required this.operations,
    required this.ranges,
    this.save,
  });
  final CloakOperations operations;
  final List<CloakTagRange> ranges;

  /// テスト用(ファイルの保存の差し替え)。
  final SaveCloakFile? save;
  @override
  State<CloakTagsPage> createState() => _CloakTagsPageState();
}

class _CloakTagsPageState extends State<CloakTagsPage> {
  late List<CloakTagRange> _ranges = widget.ranges;
  late final _from = TextEditingController(
    text: _ranges.isEmpty ? '1' : '${_ranges.first.from}',
  );
  late final _to = TextEditingController(
    text: _ranges.isEmpty ? '' : '${_ranges.last.to}',
  );
  CloakIssuedTags? _shown;
  bool _busy = false;
  String? _error;
  String? _message;

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      await action();
    } on CloakException catch (e) {
      if (mounted) {
        setState(
          () => _error = e.uncertain
              ? '${e.message}\nもう一度押しても、同じ番号が二重に発行されることはありません。'
              : e.message,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  CloakTagRange? _range() {
    final from = int.tryParse(_from.text.trim());
    final to = int.tryParse(_to.text.trim());
    if (from == null || to == null || from < 1 || to > 9999 || from > to) {
      setState(() => _error = '番号は1〜9999の整数で、開始番号を終了番号以下にしてください。');
      return null;
    }
    return (from: from, to: to);
  }

  Future<void> _issue() async {
    final range = _range();
    if (range == null) return;
    final label = cloakRangesText([range]);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('番号札を発行しますか？'),
        content: Text('$label を発行します。\n発行した番号は取り消せません。発行済みの番号のQRは変わりません。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('やめる'),
          ),
          FilledButton(
            key: const Key('cloak-issue-ok'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('発行する'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _run(() async {
      final result = await widget.operations.service.issueTags(
        widget.operations.eventId,
        range,
      );
      _show(result, '$label を発行しました。');
    });
  }

  Future<void> _load() async {
    final range = _range();
    if (range == null) return;
    await _run(() async {
      final result = await widget.operations.service.issuedTags(
        widget.operations.eventId,
        range,
      );
      _show(result, result.tags.isEmpty ? 'この範囲に、発行済みの番号札はありません。' : null);
    });
  }

  void _show(CloakIssuedTags result, String? message) {
    if (!mounted) return;
    setState(() {
      _shown = result;
      _ranges = result.ranges;
      _message = message;
    });
  }

  String _fileName(String kind) {
    final tags = _shown!.tags;
    return 'クローク$kind'
        '_${tags.first.tagNumber}-${tags.last.tagNumber}'
        '_${safeExportFileName(_shown!.eventName)}';
  }

  void _save(Uint8List bytes, String name, String mimeType) {
    final save = widget.save;
    save == null
        ? downloadBytes(bytes, name, mimeType: mimeType)
        : save(bytes, name, mimeType);
  }

  Future<void> _pdf() => _run(() async {
    final bytes = await buildCloakTagPdf(
      eventName: _shown!.eventName,
      tags: _shown!.tags,
    );
    if (mounted) _save(bytes, '${_fileName('番号札')}.pdf', 'application/pdf');
  });

  Future<void> _zip() => _run(() async {
    final bytes = await buildCloakTagZip(_shown!.tags);
    if (mounted) _save(bytes, '${_fileName('番号札QR')}.zip', 'application/zip');
  });

  Future<void> _copy(CloakPrintTag t, CloakTagUse use) async {
    await Clipboard.setData(ClipboardData(text: t.url(use)));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text('${t.tagNumber}（${use.label}）のURLをコピーしました。')),
      );
  }

  Widget _number(String key, String label, TextEditingController c) => Expanded(
    child: TextField(
      key: Key(key),
      controller: c,
      enabled: !_busy,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(labelText: label),
    ),
  );

  Widget _issuePanel() => CloakSection(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '発行済み：${cloakRangesText(_ranges)}',
          key: const Key('cloak-tags-issued'),
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        const Text(
          '番号札は、預かり品取付用とお客様控えの2枚で1組です。印刷される番号は同じですが、QRは違います。発行する数は、保管上限と同じでなくてもかまいません。',
          style: TextStyle(color: cloakMuted, fontSize: 12),
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            _number('cloak-tag-from', '開始番号', _from),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 8),
              child: Text('〜'),
            ),
            _number('cloak-tag-to', '終了番号', _to),
          ],
        ),
        const SizedBox(height: 12),
        FilledButton(
          key: const Key('cloak-issue'),
          onPressed: _busy ? null : _issue,
          child: const Text('この範囲を発行する'),
        ),
        const SizedBox(height: 8),
        OutlinedButton(
          key: const Key('cloak-show-tags'),
          onPressed: _busy || _ranges.isEmpty ? null : _load,
          child: const Text('発行済みの番号札を表示する（再印刷）'),
        ),
      ],
    ),
  );

  Widget _printPanel(List<CloakPrintTag> tags) => CloakSection(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '${tags.first.tagNumber}〜${tags.last.tagNumber}（${tags.length}組）'
          'の印刷：A4で${(tags.length / cloakTagsPerPage).ceil()}ページ',
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const Key('cloak-tags-pdf'),
              onPressed: _busy ? null : _pdf,
              icon: const Icon(Icons.picture_as_pdf),
              label: const Text('印刷用PDFを保存'),
            ),
            OutlinedButton.icon(
              key: const Key('cloak-tags-zip'),
              onPressed: _busy ? null : _zip,
              icon: const Icon(Icons.folder_zip_outlined),
              label: const Text('QR画像(PNG)をまとめて保存'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          '印刷するときは、倍率を「100%（実際のサイズ）」にしてください。',
          style: TextStyle(color: cloakMuted, fontSize: 12),
        ),
      ],
    ),
  );

  Widget _tagRow(CloakPrintTag t) => Card(
    margin: const EdgeInsets.only(bottom: 6),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              t.tagNumber,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (final use in CloakTagUse.values)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(use.label, style: const TextStyle(fontSize: 12)),
                    TextButton(
                      key: Key('cloak-png-${t.tagNumber}-${use.name}'),
                      onPressed: () => _save(
                        buildCloakTagPng(t.url(use)),
                        'クローク番号札QR_${cloakTagFileName(t.tagNumber, use)}.png',
                        'image/png',
                      ),
                      child: const Text('PNG'),
                    ),
                    TextButton(
                      key: Key('cloak-copy-${t.tagNumber}-${use.name}'),
                      onPressed: () => _copy(t, use),
                      child: const Text('URLコピー'),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final tags = _shown?.tags ?? const <CloakPrintTag>[];
    return Scaffold(
      appBar: AppBar(title: const Text('番号札の発行・印刷')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.all(16),
                sliver: SliverList.list(
                  children: [
                    if (_busy) const LinearProgressIndicator(),
                    if (_error != null) CloakNotice(_error!),
                    if (_message != null)
                      CloakNotice(_message!, color: cloakOk),
                    _issuePanel(),
                    if (tags.isNotEmpty) _printPanel(tags),
                  ],
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                sliver: SliverList.builder(
                  itemCount: tags.length,
                  itemBuilder: (context, index) => _tagRow(tags[index]),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// `/cloak-tag?…`: 参加者が控えのQRを自分のスマートフォンで開いた場合の案内。
class CloakTagInfoPage extends StatelessWidget {
  const CloakTagInfoPage({super.key});
  @override
  Widget build(BuildContext context) => const PageFrame(
    title: 'クローク番号札',
    child: CloakSection(
      child: Text('クロークの番号札です。\nお預かり品の返却時に、この番号札をクロークのスタッフへお渡しください。'),
    ),
  );
}
