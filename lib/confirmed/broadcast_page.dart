import 'dart:math';
import 'manual_delivery_confirmation.dart';
import 'package:flutter/material.dart';
import 'mail_html_preview.dart';
import 'test_mail_page.dart';

/// No Firestore client writes. All actions use authenticated, event-scoped APIs.
class BroadcastPage extends StatefulWidget {
  const BroadcastPage({super.key, required this.eventId, this.service});
  final String eventId;
  final TestMailService? service;
  @override
  State<BroadcastPage> createState() => _BroadcastPageState();
}

class _BroadcastPageState extends State<BroadcastPage> {
  static const deliveryLabels = {
    'pending': '未送信',
    'sending': '送信中',
    'sent': '送信済み',
    'failed': '送信失敗',
    'unknown': '結果不明（自動再送しません）',
  };
  String countsText(Map? counts) => deliveryLabels.entries
      .map((e) => '${e.value} ${counts?[e.key] ?? 0}件')
      .join(' / ');
  late final service = widget.service ?? TestMailService();
  final subject = TextEditingController(),
      body = TextEditingController(),
      closing = TextEditingController();
  // 原稿形式: 前半本文 → ＜お申込内容＞(自動) → 後半本文
  bool applicationLayout = false;
  // この送信に限り宛先から外す申込(社内テスト等)。参加者・資格は変更しない。
  final excluded = <String>{};
  int savedRevision = 0;
  String? savedInfo;
  final recipientsScroll = ScrollController();
  final recipientsHorizontalScroll = ScrollController();
  Map<String, dynamic>? settings, preview, detail;
  String? person, error, selectedJob;
  bool busy = false,
      reviewed = false,
      details = true,
      qr = true,
      attempted = false,
      confirming = false;
  String operationId = _newId();
  static String _newId() => List.generate(
    32,
    (_) => Random.secure().nextInt(16).toRadixString(16),
  ).join();
  Map<String, dynamic> get draft => {
    'subject': subject.text,
    'body': body.text,
    'includeDetails': applicationLayout || details,
    'includeQr': qr,
    if (applicationLayout) 'closingBody': closing.text,
    if (excluded.isNotEmpty)
      'excludedParticipantIds': excluded.toList()..sort(),
  };
  List get allRecipients => settings?['recipients'] as List? ?? [];
  List get sendRecipients => allRecipients
      .where((r) => !excluded.contains(r['participantId']))
      .toList();
  Map<String, List> get candidateReasons => {
    for (final c in settings?['testCandidates'] as List? ?? [])
      c['participantId'] as String: c['reasons'] as List,
  };
  bool get draftReady =>
      subject.text.trim().isNotEmpty &&
      body.text.trim().isNotEmpty &&
      (!applicationLayout || closing.text.trim().isNotEmpty);
  Future<Map<String, dynamic>> call(
    String name, [
    Map<String, dynamic> data = const {},
  ]) => service.call(name, {'eventId': widget.eventId, ...data});
  @override
  void initState() {
    super.initState();
    run(load);
  }

  @override
  void dispose() {
    subject.dispose();
    body.dispose();
    closing.dispose();
    recipientsScroll.dispose();
    recipientsHorizontalScroll.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() task) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await task();
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> load() async {
    final value = await call('getConfirmedBroadcastSettings');
    if (!mounted) return;
    setState(() {
      final firstLoad = settings == null;
      settings = value;
      final saved = value['savedDraft'] as Map?;
      if (saved != null) {
        savedRevision = saved['revision'] as int;
        savedInfo = '保存済み下書き（第$savedRevision版 ${saved['updatedAt'] ?? ''}）';
        // 入力中の内容は上書きしない。初回表示で未入力のときだけ読み込む。
        if (firstLoad && subject.text.isEmpty && body.text.isEmpty) {
          applyDraft(saved);
        }
      }
      final ids = sendRecipients.map((r) => r['participantId']).toList();
      if (!ids.contains(person)) {
        person = ids.isEmpty ? null : ids.first as String;
      }
    });
  }

  void applyDraft(Map saved) {
    subject.text = saved['subject'] as String? ?? '';
    body.text = saved['body'] as String? ?? '';
    applicationLayout = saved['closingBody'] != null;
    closing.text = saved['closingBody'] as String? ?? '';
    details = saved['includeDetails'] as bool? ?? true;
    qr = saved['includeQr'] as bool? ?? true;
    excluded
      ..clear()
      ..addAll((saved['excludedParticipantIds'] as List? ?? []).cast<String>());
  }

  Future<void> saveDraft() async {
    final result = await call('saveConfirmedBroadcastDraft', {
      'draft': draft,
      'expectedRevision': savedRevision,
    });
    savedRevision = result['revision'] as int;
    await load();
    if (mounted) {
      setState(() => savedInfo = '下書きを保存しました（第$savedRevision版）。送信はしていません。');
    }
  }

  void toggleExcluded(String id, bool value) {
    if (value) {
      excluded.add(id);
    } else {
      excluded.remove(id);
    }
    final ids = sendRecipients.map((r) => r['participantId']).toList();
    if (!ids.contains(person)) {
      person = ids.isEmpty ? null : ids.first as String;
    }
    changed();
  }

  void changed() => setState(() {
    preview = null;
    reviewed = false;
  });

  Widget recipientPanel() {
    final recipients = settings?['recipients'] as List? ?? [];
    final batches = settings?['batchCounts'] as List?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('一斉メール送信対象', style: Theme.of(context).textTheme.titleLarge),
        if (settings == null)
          const Text('送信対象を取得しています。')
        else ...[
          Text('現在の送信対象総数：${recipients.length}申込'),
          Text(
            '除外指定：${recipients.where((r) => excluded.contains(r['participantId'])).length}申込 → 送信予定：${sendRecipients.length}申込（1申込につき1通）',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          if (candidateReasons.isNotEmpty) ...[
            Text(
              '社内テストの可能性がある申込：${candidateReasons.length}件（自動では除外しません。表の「除外」で指定してください）',
            ),
            for (final r in recipients)
              if (candidateReasons.containsKey(r['participantId']))
                Text(
                  '・${r['name']} / ${r['email']}：${candidateReasons[r['participantId']]!.join('、')}${excluded.contains(r['participantId']) ? '（除外指定済み）' : ''}',
                ),
          ],
          const Text('取込回別件数（参加者の初回取込を基準に集計）'),
          if (batches == null)
            const Text('取込回情報を取得できません。対象総数・宛先一覧をご確認ください。')
          else
            for (final batch in batches)
              Text(
                '${batch['sequence'] == null ? '取込回不明' : '第${batch['sequence']}回'}：${batch['count']}申込',
              ),
          if (recipients.isEmpty)
            const Text('現在の送信対象者はいません。')
          else
            LayoutBuilder(
              builder: (context, constraints) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (constraints.maxWidth < 900) const Text('表は左右にスクロールできます。'),
                  Container(
                    height: 320,
                    decoration: BoxDecoration(
                      border: Border.all(color: Theme.of(context).dividerColor),
                    ),
                    child: Scrollbar(
                      controller: recipientsHorizontalScroll,
                      thumbVisibility: true,
                      notificationPredicate: (notification) =>
                          notification.metrics.axis == Axis.horizontal,
                      child: SingleChildScrollView(
                        key: const Key('broadcastRecipientsHorizontal'),
                        controller: recipientsHorizontalScroll,
                        scrollDirection: Axis.horizontal,
                        child: SizedBox(
                          width: 990,
                          child: Scrollbar(
                            controller: recipientsScroll,
                            thumbVisibility: true,
                            child: SingleChildScrollView(
                              key: const Key('broadcastRecipients'),
                              controller: recipientsScroll,
                              child: DataTable(
                                horizontalMargin: 12,
                                columnSpacing: 16,
                                dataRowMinHeight: 48,
                                dataRowMaxHeight: double.infinity,
                                headingRowColor: WidgetStatePropertyAll(
                                  Theme.of(
                                    context,
                                  ).colorScheme.surfaceContainerHighest,
                                ),
                                columns: const [
                                  DataColumn(
                                    label: SizedBox(
                                      width: 50,
                                      child: Text('除外'),
                                    ),
                                  ),
                                  DataColumn(
                                    label: SizedBox(
                                      width: 120,
                                      child: Text('氏名'),
                                    ),
                                  ),
                                  DataColumn(
                                    label: SizedBox(
                                      width: 250,
                                      child: Text('メールアドレス'),
                                    ),
                                  ),
                                  DataColumn(
                                    label: SizedBox(
                                      width: 170,
                                      child: Text('参加プログラム'),
                                    ),
                                  ),
                                  DataColumn(
                                    label: SizedBox(
                                      width: 140,
                                      child: Text('参加時間'),
                                    ),
                                  ),
                                  DataColumn(
                                    label: SizedBox(
                                      width: 70,
                                      child: Text('参加人数'),
                                    ),
                                  ),
                                ],
                                rows: [
                                  for (final r in recipients)
                                    for (final entry
                                        in ((r['programs'] as List? ?? [])
                                                    .isEmpty
                                                ? <dynamic>[{}]
                                                : r['programs'] as List)
                                            .asMap()
                                            .entries)
                                      DataRow(
                                        color:
                                            excluded.contains(
                                              r['participantId'],
                                            )
                                            ? WidgetStatePropertyAll(
                                                Theme.of(
                                                  context,
                                                ).colorScheme.errorContainer,
                                              )
                                            : null,
                                        cells: [
                                          DataCell(
                                            entry.key == 0
                                                ? Checkbox(
                                                    key: Key(
                                                      'exclude-${r['participantId']}',
                                                    ),
                                                    value: excluded.contains(
                                                      r['participantId'],
                                                    ),
                                                    onChanged: busy || attempted
                                                        ? null
                                                        : (v) => setState(
                                                            () => toggleExcluded(
                                                              r['participantId']
                                                                  as String,
                                                              v!,
                                                            ),
                                                          ),
                                                  )
                                                : const SizedBox(width: 50),
                                          ),
                                          DataCell(
                                            SizedBox(
                                              width: 120,
                                              child: Text(
                                                entry.key == 0
                                                    ? '${r['name']}'
                                                    : '',
                                              ),
                                            ),
                                          ),
                                          DataCell(
                                            SizedBox(
                                              width: 250,
                                              child: Text(
                                                entry.key == 0
                                                    ? '${r['email']}'
                                                    : '',
                                              ),
                                            ),
                                          ),
                                          DataCell(
                                            SizedBox(
                                              width: 170,
                                              child: Text(
                                                '${entry.value['name'] ?? ''}',
                                              ),
                                            ),
                                          ),
                                          DataCell(
                                            SizedBox(
                                              width: 140,
                                              child: Text(
                                                '${entry.value['timeText'] ?? ''}',
                                              ),
                                            ),
                                          ),
                                          DataCell(
                                            SizedBox(
                                              width: 70,
                                              child: Text(
                                                entry.value['plannedCount'] ==
                                                        null
                                                    ? ''
                                                    : '${entry.value['plannedCount']}名',
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: busy ? null : () => run(load),
          child: const Text('送信対象を更新'),
        ),
        const Text('資格変更・キャンセル後は「送信対象を更新」で再取得してください。正式送信前にも最新の対象を確認します。'),
        const Divider(height: 40, thickness: 2),
      ],
    );
  }

  Future<bool> confirm(String title, String text) async {
    setState(() => confirming = true);
    try {
      return await showDialog<bool>(
            context: context,
            builder: (c) => AlertDialog(
              title: Text(title),
              content: Text(text),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(c, true),
                  child: const Text('確認して続行'),
                ),
              ],
            ),
          ) ??
          false;
    } finally {
      if (mounted) setState(() => confirming = false);
    }
  }

  Future<void> start() async {
    if (!await confirm(
      '正式な一斉メールを送信',
      '${preview!['targetCount']}申込へ「${subject.text}」を送信します。'
          '${excluded.isEmpty ? '' : '除外指定${preview!['adminExcludedCount'] ?? excluded.length}申込には送信しません。'}'
          'テスト送信ではありません。',
    )) {
      return;
    }
    if (!mounted) return;
    setState(() => attempted = true);
    await run(() async {
      final result = await call('startConfirmedBroadcastDelivery', {
        'draft': draft,
        'operationId': operationId,
        'confirmation': preview!['confirmation'],
        'recipientsConfirmed': true,
      });
      selectedJob = result['jobId'] as String;
      await load();
      await readJob(selectedJob!);
    });
  }

  Future<void> readJob(String id) async {
    // Read every result page; do not silently hide recipients after the first 100.
    String? after;
    final items = <dynamic>[];
    Map<String, dynamic>? result;
    do {
      result = await call('getConfirmedBroadcastJob', {
        'jobId': id,
        if (after != null) 'after': after,
      });
      items.addAll(result['items'] as List);
      after = result['nextAfter'] as String?;
    } while (after != null);
    if (mounted) {
      setState(() {
        selectedJob = id;
        detail = {...result!, 'items': items};
      });
    }
  }

  Future<void> recover() async {
    final result = await call('getConfirmedBroadcastRecovery', {
      'jobId': selectedJob,
    });
    for (final r in result['recipients'] as List) {
      if (!mounted) return;
      final reason = TextEditingController();
      final approved = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('未送信宛先の再確認'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('${r['name']}\n${r['email']}\n${r['text']}'),
                TextField(
                  controller: reason,
                  decoration: const InputDecoration(labelText: '変更を確認した理由（必須）'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('保留'),
            ),
            FilledButton(
              onPressed: () {
                if (reason.text.trim().isNotEmpty) Navigator.pop(c, true);
              },
              child: const Text('この宛先を再確認'),
            ),
          ],
        ),
      );
      final reasonText = reason.text;
      reason.dispose();
      if (approved == true) {
        await call('confirmConfirmedBroadcastRecovery', {
          'jobId': selectedJob,
          'participantId': r['participantId'],
          'fingerprint': r['fingerprint'],
          'reason': reasonText,
        });
      }
    }
    await readJob(selectedJob!);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(preview != null && !attempted ? '送信内容・宛先の確認' : '一斉メール送信'),
      leading: preview != null && !attempted
          ? BackButton(onPressed: busy ? null : changed)
          : null,
    ),
    body: SingleChildScrollView(
      key: ValueKey(preview != null && !attempted),
      padding: const EdgeInsets.all(16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('有効な参加資格を持つ全申込へ1通ずつ送信します。日時の登録は不要です。自動送信はありません。'),
              if (error != null) SelectableText(error!),
              if (busy) const LinearProgressIndicator(),
              if (preview == null || attempted) ...[
                recipientPanel(),
                Text('メール作成', style: Theme.of(context).textTheme.titleLarge),
                TextField(
                  controller: subject,
                  enabled: !busy && !attempted,
                  decoration: const InputDecoration(labelText: '件名'),
                  onChanged: (_) => changed(),
                ),
                TextField(
                  controller: body,
                  enabled: !busy && !attempted,
                  minLines: 5,
                  maxLines: 12,
                  decoration: InputDecoration(
                    labelText: applicationLayout ? '本文（お申込内容より前）' : '本文',
                  ),
                  onChanged: (_) => changed(),
                ),
                CheckboxListTile(
                  key: const Key('broadcastApplicationLayout'),
                  value: applicationLayout,
                  title: const Text('原稿形式：本文の途中に＜お申込内容＞を差し込む'),
                  subtitle: const Text(
                    '前半本文 → ＜お申込内容＞（各申込の現在有効な参加プログラム・時間・人数を自動表示）→ 後半本文。開催情報・注意事項・問い合わせ先は本文に記載します。',
                  ),
                  onChanged: busy || attempted
                      ? null
                      : (v) {
                          applicationLayout = v!;
                          changed();
                        },
                ),
                if (applicationLayout)
                  TextField(
                    key: const Key('broadcastClosingBody'),
                    controller: closing,
                    enabled: !busy && !attempted,
                    minLines: 5,
                    maxLines: 20,
                    decoration: const InputDecoration(
                      labelText: '本文（お申込内容より後）',
                    ),
                    onChanged: (_) => changed(),
                  )
                else
                  CheckboxListTile(
                    value: details,
                    title: const Text('開催情報・参加内容・問い合わせ先を表示'),
                    onChanged: busy || attempted
                        ? null
                        : (v) {
                            details = v!;
                            changed();
                          },
                  ),
                CheckboxListTile(
                  value: qr,
                  title: const Text('既存QR・Web参加証リンクを表示'),
                  onChanged: busy || attempted
                      ? null
                      : (v) {
                          qr = v!;
                          changed();
                        },
                ),
                if (settings != null) ...[
                  if (savedInfo != null) Text(savedInfo!),
                  OutlinedButton(
                    key: const Key('broadcastSaveDraft'),
                    onPressed: busy || attempted || !draftReady
                        ? null
                        : () => run(saveDraft),
                    child: const Text('下書きを保存（送信しません）'),
                  ),
                  Text('送信操作', style: Theme.of(context).textTheme.titleLarge),
                  OutlinedButton(
                    onPressed:
                        busy || attempted || person == null || !draftReady
                        ? null
                        : () => showDialog<void>(
                            context: context,
                            builder: (_) => _BroadcastPreviewDialog(
                              recipients: sendRecipients,
                              render: (id) => call(
                                'previewConfirmedBroadcastMail',
                                {'draft': draft, 'participantId': id},
                              ),
                            ),
                          ),
                    child: const Text('メール内容をプレビュー'),
                  ),
                  OutlinedButton(
                    onPressed: busy || attempted || person == null
                        ? null
                        : () => Navigator.push(
                            context,
                            MaterialPageRoute<void>(
                              builder: (_) => TestMailPage(
                                eventId: widget.eventId,
                                service: service,
                                broadcastDraft: draft,
                                initialParticipantId: person,
                              ),
                            ),
                          ),
                    child: const Text('社内へテスト送信'),
                  ),
                  FilledButton(
                    onPressed:
                        busy || attempted || person == null || !draftReady
                        ? null
                        : () => run(() async {
                            final p = await call(
                              'previewConfirmedBroadcastMail',
                              {'draft': draft, 'participantId': person},
                            );
                            if (mounted) {
                              setState(() {
                                preview = p;
                                reviewed = false;
                              });
                            }
                          }),
                    child: const Text('一斉送信へ進む'),
                  ),
                ],
              ],
              if (preview != null) ...[
                Text('送信対象 ${preview!['targetCount']}申込'),
                if (excluded.isNotEmpty)
                  Text(
                    '除外指定 ${preview!['adminExcludedCount'] ?? excluded.length}申込（送信しません）',
                  ),
                if (preview!['targetCount'] != sendRecipients.length)
                  const Text('初期表示から対象人数が変わりました。以下の最新の宛先一覧・人数をご確認ください。'),
                SelectableText(
                  '件名：${subject.text}\n本文：${body.text}${applicationLayout ? '\n＜お申込内容＞（各申込ごとに自動表示）\n後半本文：${closing.text}' : ''}',
                ),
                for (final r in preview!['recipients'] as List)
                  ListTile(
                    title: Text('${r['name']} / ${r['email']}'),
                    subtitle: Text(
                      (r['programs'] as List)
                          .map(
                            (p) =>
                                '${p['name']} ${p['timeText'] ?? ''} ${p['plannedCount']}名',
                          )
                          .join('\n'),
                    ),
                  ),
                if (confirming)
                  const SizedBox(height: 700)
                else
                  MailHtmlPreview(
                    allowWithoutQr: true,
                    html: preview!['html'] as String,
                    qrPngBase64: preview!['qrPngBase64'] as String,
                  ),
                ExpansionTile(
                  title: const Text('テキスト版'),
                  children: [SelectableText(preview!['text'] as String)],
                ),
                CheckboxListTile(
                  value: reviewed,
                  title: const Text('宛先全員・件数・件名・本文を確認しました'),
                  onChanged: busy || attempted
                      ? null
                      : (v) => setState(() => reviewed = v!),
                ),
                FilledButton(
                  onPressed: busy || !reviewed || attempted ? null : start,
                  child: const Text('最終確認へ'),
                ),
              ],
              if (attempted) ...[
                const Text(
                  '送信開始を要求しました。通信エラー時も新しいメールを作らず、履歴を確認してください。同じ要求の再確認では重複送信しません。',
                ),
                OutlinedButton(
                  onPressed: busy ? null : start,
                  child: const Text('同じ送信要求の状態を確認・再開'),
                ),
              ],
              const Divider(),
              const Text('送信履歴・配送結果（旧リマインドを含む）'),
              TextButton(
                onPressed: busy
                    ? null
                    : () => run(() async {
                        await load();
                        if (selectedJob != null) await readJob(selectedJob!);
                      }),
                child: const Text('配送結果を更新'),
              ),
              for (final j in settings?['history'] as List? ?? [])
                ListTile(
                  title: Text(
                    '${j['type'] == 'reminder' ? '旧リマインド / ' : ''}${j['subject']}',
                  ),
                  subtitle: Text(
                    '${j['createdAt']} / 作成者 ${j['createdBy']}\n送信開始 ${j['startedAt'] ?? '未開始'}\n対象 ${j['targetCount']} / 済 ${j['sentCount']} / 失敗 ${j['failedCount']} / 不明 ${j['unknownCount']}${(j['excludedByAdminCount'] ?? 0) > 0 ? ' / 除外指定 ${j['excludedByAdminCount']}' : ''}',
                  ),
                  onTap: busy
                      ? null
                      : () => run(() => readJob(j['jobId'] as String)),
                ),
              if (detail != null) ...[
                if (detail!['job']['status'] == 'completed')
                  ManualDeliveryConfirmationButton(
                    key: ValueKey(selectedJob),
                    eventId: widget.eventId,
                    jobId: selectedJob!,
                  ),
                SelectableText(
                  '件名：${detail!['job']['subject'] ?? ''}\n本文：${detail!['job']['body'] ?? ''}\n${countsText(detail!['job']['counts'] as Map?)}',
                ),
                if (detail!['job']['dispatch']?['haltedReason'] != null)
                  const Text('配送を安全のため停止しました。各宛先の結果を確認してから再開してください。'),
                for (final i in detail!['items'] as List)
                  ListTile(
                    title: Text(
                      '${i['name']} / ${deliveryLabels[i['status']] ?? i['status']}',
                    ),
                    subtitle: Text(i['lastErrorCode'] as String? ?? ''),
                  ),
                if (selectedJob!.startsWith('broadcast-')) ...[
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => run(() async {
                            await call('resumeConfirmedBroadcastDelivery', {
                              'jobId': selectedJob,
                            });
                            await readJob(selectedJob!);
                          }),
                    child: const Text('このジョブの未送信分を続行'),
                  ),
                  TextButton(
                    onPressed: busy
                        ? null
                        : () async {
                            if (await confirm(
                              '失敗分だけ再開準備',
                              '送信済み・結果不明は再送しません。宛先・資格が変わった場合は再確認が必要です。',
                            )) {
                              await run(() async {
                                await call(
                                  'retryFailedConfirmedBroadcastMails',
                                  {'jobId': selectedJob},
                                );
                                await readJob(selectedJob!);
                              });
                            }
                          },
                    child: const Text('確実な送信失敗分を再開準備'),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => run(recover),
                    child: const Text('変更により停止した宛先を再確認'),
                  ),
                ],
                const Text('結果不明の宛先は自動再送しません。配送は画面を閉じてもサーバーで継続します。'),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}

/// Preview selection and responses never become delivery confirmation state.
class _BroadcastPreviewDialog extends StatefulWidget {
  const _BroadcastPreviewDialog({
    required this.recipients,
    required this.render,
  });
  final List recipients;
  final Future<Map<String, dynamic>> Function(String) render;
  @override
  State<_BroadcastPreviewDialog> createState() =>
      _BroadcastPreviewDialogState();
}

class _BroadcastPreviewDialogState extends State<_BroadcastPreviewDialog> {
  late String selected = widget.recipients.first['participantId'] as String;
  Map<String, dynamic>? result;
  String? error;
  int request = 0;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final current = ++request;
    setState(() {
      result = null;
      error = null;
    });
    try {
      final value = await widget.render(selected);
      if (mounted && current == request) setState(() => result = value);
    } catch (e) {
      if (mounted && current == request) setState(() => error = '$e');
    }
  }

  String get recipientEmail {
    // The broadcast preview returns recipients, not a top-level `to` field.
    // Use the fresh response rather than the list loaded when opening the page.
    for (final recipient in result?['recipients'] as List? ?? []) {
      if (recipient['participantId'] == selected) {
        final email = recipient['email'];
        if (email is String && email.trim().isNotEmpty) return email;
      }
    }
    return 'メールアドレスを取得できません';
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.all(16),
    title: const Text('メール内容をプレビュー'),
    content: SizedBox(
      width: 900,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('表示のみです。メールは送信されず、正式な送信対象も変わりません。'),
            DropdownButtonFormField<String>(
              initialValue: selected,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'プレビュー対象者'),
              items: [
                for (final r in widget.recipients)
                  DropdownMenuItem(
                    value: r['participantId'] as String,
                    child: Text(
                      '${r['name']} / ${r['email']}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (id) {
                if (id != null) {
                  selected = id;
                  load();
                }
              },
            ),
            const SizedBox(height: 12),
            if (error != null) ...[
              SelectableText(error!),
              TextButton(onPressed: load, child: const Text('再取得')),
            ] else if (result == null)
              const LinearProgressIndicator()
            else ...[
              SelectableText('宛先：$recipientEmail'),
              SelectableText('件名：${result!['subject']}'),
              for (final r in result!['recipients'] as List)
                if (r['participantId'] == selected)
                  for (final p in r['programs'] as List)
                    Text(
                      '${p['name']} ${p['timeText'] ?? ''} ${p['plannedCount']}名',
                    ),
              const SizedBox(height: 12),
              MailHtmlPreview(
                html: result!['html'] as String,
                qrPngBase64: result!['qrPngBase64'] as String,
                allowWithoutQr: true,
                height: 520,
              ),
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('閉じる'),
      ),
    ],
  );
}
