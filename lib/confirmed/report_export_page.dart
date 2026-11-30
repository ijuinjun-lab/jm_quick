// 名簿・実績報告書のExcel出力(改修F。イベント管理者以上)。最終実績(getConfirmedAttendanceReport)と主催者向け集計
// (getConfirmedMonitorReport)を読み取り、ブラウザ上でExcelを作って保存する。データは変更しない。サーバーにファイルを残さない。
//   ① プログラム別実来場者名簿 ② 全実来場者名簿 ③ 未来場者名簿(個人情報を含む)
//   ④ 最終来場実績報告書 ⑤ 主催者向け実績報告書(個人情報を含まない)

import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/download_service.dart';
import '../widgets/common.dart';
import 'attendance_report_service.dart';
import 'monitor_report_xlsx.dart';
import 'monitor_service.dart';
import 'reception_service.dart';
import 'roster_xlsx.dart';
import 'xlsx_workbook.dart' show xlsxMimeType;

const _muted = Color(0xff5c6670);

typedef BytesSaver = void Function(Uint8List bytes, String fileName);

class ReportExportPage extends StatefulWidget {
  const ReportExportPage({
    super.key,
    required this.eventId,
    required this.eventName,
    required this.reportService,
    required this.monitorService,
    BytesSaver? save,
    DateTime Function()? clock,
  }) : _save = save,
       _clock = clock;

  final String eventId;
  final String eventName;
  final AttendanceReportService reportService;
  final MonitorAdminService monitorService;
  final BytesSaver? _save;
  final DateTime Function()? _clock;

  @override
  State<ReportExportPage> createState() => _ReportExportPageState();
}

class _ReportExportPageState extends State<ReportExportPage> {
  RosterData? _data;
  bool _loading = false;
  String? _busy;
  String? _error;

  DateTime get _now => (widget._clock ?? DateTime.now)();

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
      final report = await widget.reportService.getReport(widget.eventId);
      if (mounted) setState(() => _data = RosterData.from(report));
    } on ReceptionException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is Exception
              ? e.toString()
              : '読み込めませんでした。もう一度お試しください。',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _save(Uint8List bytes, String fileName) {
    final save = widget._save;
    if (save != null) return save(bytes, fileName);
    downloadBytes(bytes, fileName, mimeType: xlsxMimeType);
  }

  Future<void> _export(String key, Future<void> Function() run) async {
    setState(() {
      _busy = key;
      _error = null;
    });
    try {
      await run();
    } on ReceptionException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Excelを作成できませんでした。もう一度お試しください。');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return PageFrame(
      title: '名簿・実績報告書(Excel)',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.eventName,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 6),
          const Text(
            '最新の受付実績から作ります。社内テスト参加者・取り消された参加資格・取り消された受付は含みません。データは変更されません。',
            style: TextStyle(color: _muted),
          ),
          const SizedBox(height: 12),
          if (_loading) const LinearProgressIndicator(),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                _error!,
                key: const Key('report-export-error'),
                style: const TextStyle(color: Color(0xffb42318)),
              ),
            ),
          if (data != null) ...[
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '有効申込件数 ${data.people.length}件　実来場申込件数 ${data.attendees.length}件　未来場申込件数 ${data.absentees.length}件',
                      key: const Key('report-export-counts'),
                    ),
                    Text(
                      '実来場人数(延べ) ${data.people.fold<int>(0, (n, p) => n + p.attendedTotal)}名　'
                      '除外：社内テスト参加者 ${data.excludedTests}件・その他 ${data.excludedOther}件',
                      style: const TextStyle(color: _muted),
                    ),
                  ],
                ),
              ),
            ),
            if (data.report.testCandidateIds.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  '社内テストの可能性がある申込が${data.report.testCandidateIds.length}件あります(氏名・申込番号などからの目安。自動では除外しません)。'
                  '社内テストの場合は、「参加者検索・QR表示」で「社内テスト参加者として扱う」を指定してから出力してください。',
                  key: const Key('report-export-test-candidates'),
                  style: const TextStyle(
                    color: Color(0xffb54708),
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            const SizedBox(height: 16),
            const Text(
              '個人情報を含む名簿',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            _button('roster-program', '① プログラム別実来場者名簿', () async {
              _save(
                buildProgramAttendeeRoster(data, _now),
                rosterFileName('プログラム別実来場者名簿', data.report.eventName, _now),
              );
            }),
            _button('roster-all', '② 全実来場者名簿', () async {
              _save(
                buildAllAttendeeRoster(data, _now),
                rosterFileName('全実来場者名簿', data.report.eventName, _now),
              );
            }),
            _button('roster-absent', '③ 未来場者名簿', () async {
              _save(
                buildAbsenteeRoster(data, _now),
                rosterFileName('未来場者名簿', data.report.eventName, _now),
              );
            }),
            const SizedBox(height: 16),
            const Text(
              '個人情報を含まない報告書',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            _button('report-final', '④ 最終来場実績報告書', () async {
              _save(
                buildFinalAttendanceReport(data, _now),
                rosterFileName('最終来場実績報告書', data.report.eventName, _now),
              );
            }),
            _button('report-organizer', '⑤ 主催者向け実績報告書', () async {
              final result = await widget.monitorService.report(widget.eventId);
              final summary = result.summary;
              if (summary == null) {
                throw const ReceptionException('集計を取得できませんでした。');
              }
              _save(
                buildMonitorReportXlsx(
                  eventName: result.eventName,
                  dateText: result.dateText,
                  updatedAt: result.updatedAt,
                  summary: summary,
                ),
                monitorReportFileName(result.eventName, result.updatedAt),
              );
            }),
            const SizedBox(height: 12),
            TextButton(
              onPressed: _loading ? null : _load,
              child: const Text('最新の実績を読み直す'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _button(String key, String label, Future<void> Function() run) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: OutlinedButton.icon(
          key: Key(key),
          onPressed: _busy != null ? null : () => _export(key, run),
          icon: _busy == key
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.download),
          label: Align(alignment: Alignment.centerLeft, child: Text(label)),
        ),
      );
}
