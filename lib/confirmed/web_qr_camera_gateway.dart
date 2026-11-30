// confirmed受付QRスキャナーの、カメラ実装を差し替え可能にするための抽象(プラットフォームに依存しない)。
// 実装(Web専用の実カメラ)は web_qr_camera_web.dart、テスト・非Web環境向けの代替は web_qr_camera_stub.dart。
// このファイル自体はdart:js_interop等のWeb専用APIに依存しないため、flutter test(VM)でも安全に読み込める。

import 'package:flutter/widgets.dart';

import 'qr_scanner.dart' show QrCameraProblem;

/// 稼働中のカメラが、利用者の操作なしに使えなくなった理由(自動復旧のきっかけ)。
enum WebCameraInterruption {
  /// MediaStreamTrackが終了した(画面ロック・他アプリによるカメラ使用・OSによる停止など)。
  trackEnded,

  /// 映像が一定時間進まない(フリーズ)。
  stalled,
}

/// 1回分のカメラ利用(open〜close)を表す。[QrCameraController]から使われる。
abstract class WebCameraGateway {
  /// カメラを起動し、QRを検出するたびに[onDetect]を呼ぶ(検証・重複scan防止は呼び出し側の責務。ここでは生の文字列を渡すだけ)。
  /// 起動後にカメラが使えなくなった場合は[onInterrupted]を1回だけ呼ぶ(呼び出し側がcloseして作り直す)。
  /// 起動できない場合は[WebCameraException]を投げる。起動中に[close]された場合も例外で終わり、取得済みの資源は解放される。
  Future<void> open({
    required void Function(String rawValue) onDetect,
    void Function(WebCameraInterruption reason)? onInterrupted,
  });

  /// QRの解析だけを止める/再開する(カメラ映像は維持する)。受付画面を表示している間の負荷を下げるために使う。
  void setDetecting(bool enabled);

  /// カメラを終了する。MediaStreamTrack・タイマー・イベントリスナー・DOMへの参照を必ず解放する。
  /// 何度呼んでも安全(open前・open中・close後の再呼び出しでも例外を投げない)。
  Future<void> close();

  /// カメラ映像の表示に使うWidget([open]が成功した後にだけ呼ばれる想定)。何度作り直してもよい。
  Widget buildPreview();
}

/// [WebCameraGateway.open]が失敗したときの例外。[problem]はUI表示用に分類済み。
class WebCameraException implements Exception {
  const WebCameraException(this.problem, {this.reason});
  final QrCameraProblem problem;

  /// 障害調査用の理由コード(個人情報・QRの内容は含まない)。
  final String? reason;

  @override
  String toString() =>
      'WebCameraException(${problem.name}${reason == null ? '' : ', $reason'})';
}

/// QRカメラの障害調査用ログ(端末のメモリ上だけ。直近[capacity]件)。
/// 記録するのはイベント名と数値・理由コードだけで、QRの内容・参加者ID・publicId・受付キーは記録しない。
class QrDiagnostics {
  QrDiagnostics._();
  static const capacity = 80;
  static final List<String> _entries = [];
  static final Map<String, int> _counters = {};

  /// Web実装がブラウザのconsoleへ出力するために設定する(VMでは何もしない)。
  static void Function(String line)? sink;

  static void record(String event, [Map<String, Object?> data = const {}]) {
    _counters[event] = (_counters[event] ?? 0) + 1;
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final time =
        '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.${now.millisecond.toString().padLeft(3, '0')}';
    final detail = data.entries.map((e) => '${e.key}=${e.value}').join(' ');
    final line = detail.isEmpty ? '$time $event' : '$time $event $detail';
    _entries.add(line);
    if (_entries.length > capacity) _entries.removeAt(0);
    sink?.call('[jmq-camera] $line');
  }

  static List<String> get entries => List.unmodifiable(_entries);
  static Map<String, int> get counters => Map.unmodifiable(_counters);

  /// テスト用。
  static void reset() {
    _entries.clear();
    _counters.clear();
  }
}
