import 'dart:math';
import 'broadcast_options.dart';
import 'manual_delivery_confirmation.dart';
import 'package:flutter/material.dart';
import 'event_archive.dart';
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
    'sent': '送信受付済み（配信サービスが受け付けました。相手への到着とは別です）',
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
  // 改修G: 送信対象の条件・形式・送信元。改修H: 予約
  final options = BroadcastOptions();
  Map<String, dynamic>? audienceTargets; // 条件・除外を反映した、サーバーが確定した宛先一覧
  List schedules = const [];
  Map<String, dynamic>? editing; // 変更中の予約 {scheduleId, revision}
  DateTime? scheduleDate;
  TimeOfDay? scheduleTime;
  String targetMode = 'fixed';
  String scheduleOperationId = _newId();
  static String _newId() => List.generate(
    32,
    (_) => Random.secure().nextInt(16).toRadixString(16),
  ).join();
  /// アーカイブ済み。予約・送信の履歴だけを表示する。
  bool get archived => settings?['eventArchived'] == true;
  Map<String, dynamic> get draft => {
    'subject': subject.text,
    'body': body.text,
    'includeDetails': applicationLayout || details,
    'includeQr': options.format == 'text' ? false : qr,
    if (applicationLayout) 'closingBody': closing.text,
    if (excluded.isNotEmpty)
      'excludedParticipantIds': excluded.toList()..sort(),
    ...options.draftFields,
  };
  List get allRecipients => settings?['recipients'] as List? ?? [];
  List get sendRecipients =>
      audienceTargets?['recipients'] as List? ??
      allRecipients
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
    options.dispose();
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
    final booked = await call('listConfirmedBroadcastSchedules');
    if (!mounted) return;
    schedules = booked['schedules'] as List? ?? const [];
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
    if (!archived) await refreshTargets();
  }

  /// 条件・除外を反映した宛先一覧をサーバーで確定する(送信・書込みはしない)。
  Future<void> refreshTargets() async {
    // 件名・本文が空のうちは、原稿の検証を通すための仮の文面で数える(数えるだけ。保存も送信もしない)
    final probe = {
      ...draft,
      if (subject.text.trim().isEmpty) 'subject': '対象者の確認',
      if (body.text.trim().isEmpty) 'body': '対象者の確認',
    };
    if (applicationLayout && closing.text.trim().isEmpty) {
      probe['closingBody'] = '対象者の確認';
    }
    final value = await call('listConfirmedBroadcastTargets', {'draft': probe});
    if (!mounted) return;
    setState(() {
      audienceTargets = value;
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
    options.apply(saved);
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
    changed();
    run(refreshTargets);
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

  DateTime? get scheduledAt => scheduleDate == null || scheduleTime == null
      ? null
      : fromJst(scheduleDate!, scheduleTime!);

  Widget scheduleSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        editing == null ? '日時を指定して予約' : '予約を変更',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const Text('予約した時刻に、サーバーが自動で送信します(このPCやブラウザを閉じていても送られます)。日時は日本時間です。'),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          OutlinedButton.icon(
            key: const Key('broadcastScheduleDate'),
            icon: const Icon(Icons.calendar_month),
            label: Text(
              scheduleDate == null
                  ? '日付を選ぶ'
                  : '${scheduleDate!.year}/${scheduleDate!.month}/${scheduleDate!.day}',
            ),
            onPressed: busy || attempted
                ? null
                : () async {
                    final jstNow = DateTime.now().toUtc().add(
                      const Duration(hours: 9),
                    );
                    final d = await showDatePicker(
                      context: context,
                      initialDate: scheduleDate ?? jstNow,
                      firstDate: DateTime(
                        jstNow.year,
                        jstNow.month,
                        jstNow.day,
                      ),
                      lastDate: jstNow.add(const Duration(days: 365)),
                    );
                    if (d != null) setState(() => scheduleDate = d);
                  },
          ),
          OutlinedButton.icon(
            key: const Key('broadcastScheduleTime'),
            icon: const Icon(Icons.schedule),
            label: Text(
              scheduleTime == null ? '時刻を選ぶ' : scheduleTime!.format(context),
            ),
            onPressed: busy || attempted
                ? null
                : () async {
                    final t = await showTimePicker(
                      context: context,
                      initialTime:
                          scheduleTime ?? const TimeOfDay(hour: 9, minute: 0),
                    );
                    if (t != null) setState(() => scheduleTime = t);
                  },
          ),
          if (scheduledAt != null)
            Text(
              '送信予定：${jstLabel(scheduledAt!)}（日本時間）',
              key: const Key('broadcastScheduleLabel'),
            ),
        ],
      ),
      RadioGroup<String>(
        groupValue: targetMode,
        onChanged: (v) => setState(() => targetMode = v ?? 'fixed'),
        child: const Column(
          children: [
            RadioListTile<String>(
              value: 'fixed',
              title: Text('対象者を今の内容で固定する'),
              subtitle: Text('お礼メールなど。送信時に対象者が変わっていたら、送らずにお知らせします。'),
            ),
            RadioListTile<String>(
              value: 'atSend',
              title: Text('送信時点の参加資格・条件で対象者を決める'),
              subtitle: Text('リマインドなど。キャンセル・追加当選を送信時に反映します。'),
            ),
          ],
        ),
      ),
      FilledButton(
        key: const Key('broadcastScheduleSubmit'),
        onPressed: busy || !reviewed || attempted || scheduledAt == null
            ? null
            : submitSchedule,
        child: Text(editing == null ? 'この内容で予約する' : '予約をこの内容に変更する'),
      ),
    ],
  );

  Future<void> submitSchedule() async {
    final at = scheduledAt!;
    if (!await confirm(
      editing == null ? '予約送信' : '予約の変更',
      '${jstLabel(at)}（日本時間）に、${preview!['targetCount']}申込（予約時点）へ「${subject.text}」を送信する予約を${editing == null ? '確定' : '変更'}します。',
    )) {
      return;
    }
    await run(() async {
      final common = {
        'draft': draft,
        'sendAt': at.toIso8601String(),
        'targetMode': targetMode,
        'confirmation': preview!['confirmation'],
        'recipientsConfirmed': true,
      };
      if (editing == null) {
        await call('createConfirmedBroadcastSchedule', {
          ...common,
          'operationId': scheduleOperationId,
        });
      } else {
        await call('updateConfirmedBroadcastSchedule', {
          ...common,
          'scheduleId': editing!['scheduleId'],
          'expectedRevision': editing!['revision'],
        });
      }
      scheduleOperationId = _newId();
      editing = null;
      changed();
      await load();
    });
  }

  Widget scheduleList() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('予約一覧', style: Theme.of(context).textTheme.titleLarge),
      if (schedules.isEmpty) const Text('予約はありません。'),
      for (final sc in schedules)
        Card(
          key: Key('schedule-${sc['scheduleId']}'),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${jstLabel(DateTime.parse(sc['sendAt'] as String))}（日本時間） / ${scheduleStatusLabels[sc['status']] ?? sc['status']}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                Text('件名：${sc['subject']}'),
                Text(
                  '${sc['targetMode'] == 'fixed' ? '対象者を予約時に固定' : '送信時点で対象者を決める'} / 予約時の対象 ${sc['targetCountAtApproval']}申込 / 第${sc['revision']}版',
                ),
                if (sc['failureCode'] != null)
                  Text(
                    scheduleFailureLabels[sc['failureCode']] ??
                        '${sc['failureCode']}',
                    style: const TextStyle(color: Color(0xffb42318)),
                  ),
                Wrap(
                  spacing: 8,
                  children: [
                    if (!archived && [
                      'scheduled',
                      'missed',
                      'failed',
                    ].contains(sc['status']))
                      TextButton(
                        onPressed: busy || attempted
                            ? null
                            : () => setState(() {
                                applyDraft(sc['draft'] as Map);
                                editing = {
                                  'scheduleId': sc['scheduleId'],
                                  'revision': sc['revision'],
                                };
                                targetMode = sc['targetMode'] as String;
                                final at = DateTime.parse(
                                  sc['sendAt'] as String,
                                ).toUtc().add(const Duration(hours: 9));
                                scheduleDate = DateTime(
                                  at.year,
                                  at.month,
                                  at.day,
                                );
                                scheduleTime = TimeOfDay(
                                  hour: at.hour,
                                  minute: at.minute,
                                );
                                changed();
                                run(refreshTargets);
                              }),
                        child: const Text('内容・日時を変更'),
                      ),
                    if (!archived && [
                      'scheduled',
                      'missed',
                      'failed',
                    ].contains(sc['status']))
                      TextButton(
                        onPressed: busy
                            ? null
                            : () async {
                                if (await confirm(
                                  '予約の取消',
                                  '「${sc['subject']}」の予約を取り消します。送信は行いません。',
                                )) {
                                  await run(() async {
                                    await call(
                                      'cancelConfirmedBroadcastSchedule',
                                      {
                                        'scheduleId': sc['scheduleId'],
                                        'expectedRevision': sc['revision'],
                                      },
                                    );
                                    await load();
                                  });
                                }
                              },
                        child: const Text('予約を取り消す'),
                      ),
                    if (!archived &&
                        ['scheduled', 'missed'].contains(sc['status']))
                      TextButton(
                        onPressed: busy
                            ? null
                            : () async {
                                if (await confirm(
                                  '今すぐ送信',
                                  '予約した内容で、今すぐ正式に送信します(予約時に固定した対象者が変わっていれば送りません)。テスト送信ではありません。',
                                )) {
                                  await run(() async {
                                    await call(
                                      'sendConfirmedBroadcastScheduleNow',
                                      {
                                        'scheduleId': sc['scheduleId'],
                                        'expectedRevision': sc['revision'],
                                      },
                                    );
                                    await load();
                                  });
                                }
                              },
                        child: const Text('今すぐ送信'),
                      ),
                    if (sc['jobId'] != null)
                      TextButton(
                        onPressed: busy
                            ? null
                            : () => run(() => readJob(sc['jobId'] as String)),
                        child: const Text('送信結果を見る'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      if (editing != null)
        TextButton(
          onPressed: busy ? null : () => setState(() => editing = null),
          child: const Text('予約の変更をやめる'),
        ),
    ],
  );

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
              if (archived) const ArchivedNotice() else const Text(
                '有効な参加資格を持つ申込へ1通ずつ送信します。条件での絞り込み(実来場者のみ等)と、日時を指定した予約送信ができます。',
              ),
              if (error != null) SelectableText(error!),
              if (busy) const LinearProgressIndicator(),
              if (!archived && (preview == null || attempted)) ...[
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
                  value: options.format == 'text' ? false : qr,
                  title: const Text('既存QR・Web参加証リンクを表示'),
                  onChanged: busy || attempted || options.format == 'text'
                      ? null
                      : (v) {
                          qr = v!;
                          changed();
                        },
                ),
                const SizedBox(height: 16),
                BroadcastOptionsPanel(
                  options: options,
                  settings: settings,
                  enabled: !busy && !attempted,
                  onChanged: () {
                    if (options.format == 'text') qr = false;
                    changed();
                    run(refreshTargets);
                  },
                ),
                if (audienceTargets != null)
                  Text(
                    '条件・除外を反映した送信予定：${audienceTargets!['targetCount']}申込'
                    '（メール未登録${audienceTargets!["missingEmailCount"] ?? 0}件は送信対象外）'
                    '${(audienceTargets!['testExcludedCount'] ?? 0) > 0 ? '（社内テスト参加者${audienceTargets!['testExcludedCount']}申込を除く）' : ''}'
                    '${(audienceTargets!['audienceExcludedCount'] ?? 0) > 0 ? '（条件に当てはまらない${audienceTargets!['audienceExcludedCount']}申込を除く）' : ''}',
                    key: const Key('broadcastAudienceCount'),
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                const SizedBox(height: 12),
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
              if (!archived && preview != null) ...[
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
                  onPressed: busy || !reviewed || attempted || editing != null
                      ? null
                      : start,
                  child: const Text('最終確認へ'),
                ),
                const Text('「最終確認へ」は今すぐ送信します。日時を指定する場合は、下の「日時を指定して予約」を使います。'),
                const SizedBox(height: 16),
                scheduleSection(),
              ],
              if (!archived && attempted) ...[
                const Text(
                  '送信開始を要求しました。通信エラー時も新しいメールを作らず、履歴を確認してください。同じ要求の再確認では重複送信しません。',
                ),
                OutlinedButton(
                  onPressed: busy ? null : start,
                  child: const Text('同じ送信要求の状態を確認・再開'),
                ),
              ],
              const Divider(),
              scheduleList(),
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
                if (!archived && detail!['job']['status'] == 'completed')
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
                if (!archived && selectedJob!.startsWith('broadcast-')) ...[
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
