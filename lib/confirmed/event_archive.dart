// イベントのアーカイブ・テストイベントの区分の、画面で共通の部品。
//
// ■ 状態の正本はサーバー。アーカイブ済みのイベントでは、変更系の操作をサーバーが必ず拒否する(画面の出し分けは案内のため)。
// ■ 区分は、サーバーが返す明示の値だけで決める(イベント名の文字列・開催日では判断しない)。

import 'package:flutter/material.dart';

/// サーバーが、アーカイブ済みのイベントへの変更を拒否したときの理由コード。
const eventArchivedCode = 'event-archived';
const eventArchivedMessage =
    'このイベントはアーカイブ済みのため、閲覧と出力だけができます。変更が必要な場合は、システム管理者がイベントを復元してください。';

/// イベント一覧の3つの区分。
enum EventCategory {
  normal('通常イベント', '通常'),
  archived('アーカイブ', 'アーカイブ'),
  test('テストイベント', 'テスト');

  const EventCategory(this.label, this.shortLabel);
  final String label;

  /// 切り替えボタンに出す短い名前(スマートフォン幅で折り返さない)。
  final String shortLabel;

  /// アーカイブ済みなら、テストイベントでもアーカイブに入る(復元すると元の一覧へ戻る)。
  static EventCategory of({required bool archived, required bool isTest}) =>
      archived
      ? EventCategory.archived
      : isTest
      ? EventCategory.test
      : EventCategory.normal;
}

/// 一覧の区分の切り替え。[counts]は区分ごとの件数。
class EventCategoryTabs extends StatelessWidget {
  const EventCategoryTabs({
    super.key,
    required this.selected,
    required this.counts,
    required this.onChanged,
  });
  final EventCategory selected;
  final Map<EventCategory, int> counts;
  final ValueChanged<EventCategory> onChanged;

  @override
  Widget build(BuildContext context) => SegmentedButton<EventCategory>(
    key: const Key('event-category-tabs'),
    showSelectedIcon: false,
    segments: [
      for (final c in EventCategory.values)
        ButtonSegment(
          value: c,
          label: Text('${c.shortLabel} ${counts[c] ?? 0}', softWrap: false),
        ),
    ],
    selected: {selected},
    onSelectionChanged: (s) => onChanged(s.single),
  );
}

/// アーカイブ済みのイベントを開いた画面に出す案内。
class ArchivedNotice extends StatelessWidget {
  const ArchivedNotice({super.key, this.text = eventArchivedMessage});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    key: const Key('archived-notice'),
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: const Color(0xfff3f4f6),
      border: Border.all(color: const Color(0xff9aa3ad)),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Icons.inventory_2_outlined, color: Color(0xff5c6670)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'アーカイブ済み（閲覧専用）',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 2),
              Text(text, style: const TextStyle(color: Color(0xff5c6670))),
            ],
          ),
        ),
      ],
    ),
  );
}
