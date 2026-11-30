// confirmed受付QRスキャナーのカメラ制御。実装はWeb専用(dart:js_interop・package:webを使う
// web_qr_camera_web.dart)で、VM実行時(flutter test / flutter analyze)は web_qr_camera_stub.dart が使われる
// (conditional import。dart.library.js_interopは、dart2js/dartdevc/dart2wasmなどのWebターゲットでのみtrue)。
//
// 責務: [WebCameraGateway]を使ってカメラを開始・終了し、検出した文字列をそのまま渡すだけ。
// QRの検証・別event判定・重複scan防止・受付画面への接続は、呼び出し側(qr_scanner_page.dart)の責務。
//
// ■ [QrCameraController] がカメラの一生を1か所で管理する(2026-11-29 本番受付のフリーズ・クラッシュ対策)。
//   - 開始・終了の競合: 処理ごとにセッション番号を付け、古いセッションの結果(遅れて届いた起動完了・検出・中断)は捨てる。
//     新しいカメラは、前のカメラの終了処理が終わってから起動する(2つのカメラを同時に開かない)。
//   - 受付画面を表示している間は、カメラを止めずに解析だけを止める(次のQRへすぐ戻れる。毎回の起動をしない)。
//     受付画面のまま[idleRelease]経過したら、カメラを解放する(次のQRへ戻ったときに起動し直す)。
//   - 画面ロック・アプリ切替・タブ切替でページが非表示になったら解放し、表示に戻ったら自動で起動し直す。
//   - 映像のフリーズ・カメラの停止を検知したら、自動で作り直す([maxAutoRestarts]回まで。超えたら「再試行」を表示)。

import 'dart:async';

import 'package:flutter/material.dart';

import 'qr_scanner.dart' show QrCameraProblem;
import 'web_qr_camera_gateway.dart';
import 'web_qr_camera_stub.dart'
    if (dart.library.js_interop) 'web_qr_camera_web.dart'
    as impl;

export 'web_qr_camera_gateway.dart'
    show
        QrDiagnostics,
        WebCameraException,
        WebCameraGateway,
        WebCameraInterruption;

typedef WebCameraGatewayFactory = WebCameraGateway Function();

enum QrCameraStatus {
  /// 起動中(初回・自動復旧・再開)。
  starting,

  /// 映像を表示中(解析中または解析を一時停止中)。
  running,

  /// カメラを解放している(ページ非表示・受付画面のまま一定時間経過)。再開すると起動し直す。
  suspended,

  /// 起動できない([QrCameraController.problem]を表示し、利用者の「再試行」を待つ)。
  failed,
}

class QrCameraController extends ChangeNotifier {
  QrCameraController({
    WebCameraGatewayFactory? gatewayFactory,
    Stream<bool>? visibilityChanges,
    this.idleRelease = const Duration(seconds: 60),
    this.maxAutoRestarts = 3,
    this.duplicateWindow = const Duration(milliseconds: 1500),
  }) : _factory = gatewayFactory ?? impl.createWebCameraGateway {
    _visibility = (visibilityChanges ?? impl.pageVisibilityChanges()).listen(
      _onVisibility,
    );
  }

  final WebCameraGatewayFactory _factory;

  /// 解析を止めたまま(受付画面のまま)この時間が過ぎたら、カメラを解放する。
  final Duration idleRelease;

  /// フリーズ・カメラ停止からの自動復旧の上限(連続)。QRを1件検出するとリセットする。
  final int maxAutoRestarts;

  /// 同じ文字列を続けて検出したときに、この時間内の2回目以降を渡さない(拒否メッセージの連続表示を防ぐ)。
  final Duration duplicateWindow;

  StreamSubscription<bool>? _visibility;
  WebCameraGateway? _gateway;
  Future<void> _closing = Future<void>.value();
  int _session = 0;
  bool _disposed = false;
  bool _wanted = false; // 利用者がカメラを使う画面にいる(start済みでdisposeされていない)
  bool _detecting = true;
  bool _pageVisible = true;
  int _autoRestarts = 0;
  Timer? _idleTimer;
  Timer? _restartTimer;
  String? _lastValue;
  DateTime? _lastValueAt;

  void Function(String rawValue)? _onDetected;

  QrCameraStatus _status = QrCameraStatus.suspended;
  QrCameraProblem? _problem;

  QrCameraStatus get status => _status;
  QrCameraProblem? get problem => _problem;
  bool get detecting => _detecting;

  /// 表示中のカメラ(映像を出せる状態のときだけ)。
  WebCameraGateway? get previewGateway =>
      _status == QrCameraStatus.running ? _gateway : null;

  /// 検出した文字列の渡し先(画面側が設定する)。
  set onDetected(void Function(String rawValue)? callback) =>
      _onDetected = callback;

  /// カメラを使い始める(何度呼んでも1つしか起動しない)。
  void start() {
    if (_disposed) return;
    _wanted = true;
    if (_gateway == null && _status != QrCameraStatus.failed) {
      unawaited(_open());
    }
  }

  /// 「再試行」。失敗状態からでも起動し直す。
  void retry() {
    if (_disposed) return;
    _wanted = true;
    _autoRestarts = 0;
    unawaited(_release().then((_) => _open()));
  }

  /// QRの解析だけを止める(受付画面へ進むとき)。カメラは[idleRelease]の間は維持する。
  void pauseDetection() {
    if (_disposed) return;
    _detecting = false;
    _gateway?.setDetecting(false);
    _idleTimer?.cancel();
    _idleTimer = Timer(idleRelease, () {
      if (_detecting || _disposed) return;
      QrDiagnostics.record('idle-release');
      unawaited(_release());
      _setStatus(QrCameraStatus.suspended);
    });
  }

  /// QRの解析を再開する(「次のQRを読み取る」)。カメラを解放していた場合は起動し直す。
  void resumeDetection() {
    if (_disposed) return;
    _detecting = true;
    _lastValue = null;
    _idleTimer?.cancel();
    _wanted = true;
    final gateway = _gateway;
    if (gateway != null) {
      gateway.setDetecting(true);
    } else if (_status != QrCameraStatus.failed && _pageVisible) {
      unawaited(_open());
    }
  }

  Future<void> _open() async {
    if (_disposed || !_wanted || _gateway != null) return;
    final session = ++_session;
    _restartTimer?.cancel();
    _setStatus(QrCameraStatus.starting);
    // 前のカメラの終了を待ってから起動する(同時に2つのカメラを開かない)。
    await _closing;
    if (session != _session || _disposed) return;
    final gateway = _factory();
    _gateway = gateway;
    try {
      await gateway.open(
        onDetect: (value) {
          if (session == _session && !_disposed && _detecting) _emit(value);
        },
        onInterrupted: (reason) {
          if (session == _session && !_disposed) _onInterrupted(reason);
        },
      );
      if (session != _session || _disposed) {
        // 起動中に終了・作り直しが決まっていた。今起動したカメラはすぐ閉じる。
        unawaited(gateway.close());
        return;
      }
      gateway.setDetecting(_detecting);
      _problem = null;
      _setStatus(QrCameraStatus.running);
      if (!_detecting) pauseDetection(); // 解析停止中に起動した場合も、解放のタイマーを動かす
    } on WebCameraException catch (error) {
      _onOpenFailed(session, gateway, error.problem);
    } on Object {
      _onOpenFailed(session, gateway, QrCameraProblem.generic);
    }
  }

  void _onOpenFailed(
    int session,
    WebCameraGateway gateway,
    QrCameraProblem problem,
  ) {
    if (identical(_gateway, gateway)) _gateway = null;
    unawaited(gateway.close());
    if (session != _session || _disposed) return; // 古いセッションの失敗は表示しない
    _problem = problem;
    _setStatus(QrCameraStatus.failed);
  }

  void _emit(String value) {
    final now = DateTime.now();
    final last = _lastValueAt;
    if (value == _lastValue &&
        last != null &&
        now.difference(last) < duplicateWindow) {
      return;
    }
    _lastValue = value;
    _lastValueAt = now;
    _autoRestarts = 0; // 正常に読めている
    _onDetected?.call(value);
  }

  void _onInterrupted(WebCameraInterruption reason) {
    unawaited(_release());
    if (!_pageVisible) {
      _setStatus(QrCameraStatus.suspended);
      return;
    }
    if (_autoRestarts >= maxAutoRestarts) {
      QrDiagnostics.record('auto-restart-exhausted', {'reason': reason.name});
      _problem = QrCameraProblem.generic;
      _setStatus(QrCameraStatus.failed);
      return;
    }
    _autoRestarts += 1;
    QrDiagnostics.record('auto-restart', {
      'reason': reason.name,
      'n': _autoRestarts,
    });
    _setStatus(QrCameraStatus.starting);
    _restartTimer?.cancel();
    _restartTimer = Timer(Duration(milliseconds: 300 * _autoRestarts), () {
      if (!_disposed && _pageVisible) unawaited(_open());
    });
  }

  void _onVisibility(bool visible) {
    if (_disposed || visible == _pageVisible) return;
    _pageVisible = visible;
    QrDiagnostics.record(visible ? 'page-visible' : 'page-hidden');
    if (!visible) {
      // 画面ロック・アプリ切替。カメラはOSに止められることが多いため、こちらから確実に解放する。
      unawaited(_release());
      if (_status != QrCameraStatus.failed) {
        _setStatus(QrCameraStatus.suspended);
      }
      return;
    }
    if (_wanted && _detecting && _status != QrCameraStatus.failed) {
      _autoRestarts = 0;
      unawaited(_open());
    }
  }

  /// 現在のカメラを閉じる(完了は[_closing]で待てる)。進行中の起動は、セッション番号の更新で無効になる。
  Future<void> _release() {
    _session++;
    _restartTimer?.cancel();
    final gateway = _gateway;
    _gateway = null;
    if (gateway == null) return _closing;
    final previous = _closing;
    _closing = previous.then((_) => gateway.close()).catchError((Object _) {});
    return _closing;
  }

  void _setStatus(QrCameraStatus status) {
    if (_disposed) return;
    _status = status;
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _wanted = false;
    _idleTimer?.cancel();
    _restartTimer?.cancel();
    unawaited(_visibility?.cancel());
    _visibility = null;
    _onDetected = null;
    unawaited(_release());
    super.dispose();
  }
}

/// [QrCameraController]の映像を表示する。起動中・一時停止中は黒地に案内、失敗時は[errorBuilder]を表示する。
class QrCameraPreview extends StatelessWidget {
  const QrCameraPreview({
    super.key,
    required this.controller,
    required this.errorBuilder,
  });

  final QrCameraController controller;
  final Widget Function(BuildContext context, QrCameraProblem problem)
  errorBuilder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final problem = controller.problem;
      if (controller.status == QrCameraStatus.failed && problem != null) {
        return errorBuilder(context, problem);
      }
      final gateway = controller.previewGateway;
      if (gateway != null) {
        return KeyedSubtree(
          key: ObjectKey(gateway),
          child: gateway.buildPreview(),
        );
      }
      return const Center(
        key: Key('scanner-camera-starting'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(
                color: Colors.white70,
                strokeWidth: 3,
              ),
            ),
            SizedBox(height: 12),
            Text('カメラを準備しています…', style: TextStyle(color: Colors.white70)),
          ],
        ),
      );
    },
  );
}

/// カメラを起動し、検出した文字列をそのまま[onDetected]へ渡す単体のWidget。起動できない場合は[onProblem]を呼ぶ
/// (UI表示は呼び出し側。ここでは判定・表示を行わない)。自分専用の[QrCameraController]を持ち、破棄時に必ず閉じる。
class WebQrCameraView extends StatefulWidget {
  const WebQrCameraView({
    super.key,
    required this.onDetected,
    required this.onProblem,
    WebCameraGatewayFactory? gatewayFactory,
  }) : _gatewayFactory = gatewayFactory;

  final void Function(String rawValue) onDetected;
  final void Function(QrCameraProblem problem) onProblem;

  /// テスト用。既定は実カメラ(Web)、非Web(VM)では常にunsupportedを返すgateway。
  final WebCameraGatewayFactory? _gatewayFactory;

  @override
  State<WebQrCameraView> createState() => _WebQrCameraViewState();
}

class _WebQrCameraViewState extends State<WebQrCameraView> {
  late final QrCameraController _controller = QrCameraController(
    gatewayFactory: widget._gatewayFactory,
    visibilityChanges: widget._gatewayFactory == null
        ? null
        : const Stream<bool>.empty(),
  );
  QrCameraStatus? _reported;

  @override
  void initState() {
    super.initState();
    _controller
      ..onDetected = (value) {
        if (mounted) widget.onDetected(value);
      }
      ..addListener(_onChange)
      ..start();
  }

  void _onChange() {
    if (!mounted) return;
    final status = _controller.status;
    final problem = _controller.problem;
    if (status == QrCameraStatus.failed &&
        problem != null &&
        _reported != status) {
      widget.onProblem(problem);
    }
    _reported = status;
    setState(() {});
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_onChange)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gateway = _controller.previewGateway;
    return gateway == null ? const SizedBox.shrink() : gateway.buildPreview();
  }
}
