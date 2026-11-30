// confirmed受付QRスキャナーの実カメラアダプタ(Web専用。dart:js_interop・package:webに依存する)。
//
// ■ 背景1(iPhone Safariで映像が真っ黒になる不具合の回避。Phase 11C-2):
//   package:mobile_scanner 7.4.2 のWeb実装は、生成する<video>要素に playsInline / muted を設定していない。
//   WebKit(iPhone上の全ブラウザに共通のエンジン)は、playsinlineの無い<video>の再生をネイティブのフルスクリーン再生へ
//   切り替えようとするため、getUserMedia自体は成功していても画面には何も描画されない(juliansteenbakker/mobile_scanner#1785)。
//   このアダプタはJM Quickが<video>要素を自前で生成し、
//     playsInline = true
//     muted = true
//     autoplay = true
//   を必ず明示したうえでgetUserMediaのstreamを直接アタッチすることで、この不具合を回避する。
//
// ■ 背景2(iPhone実機でBarcodeDetectorが使えない。Phase 11C-3):
//   SafariのBarcodeDetectorは実験的機能フラグの背後にあり既定では無効。BarcodeDetectorが無い場合は、
//   QR専用の軽量な純JSライブラリ jsQR(Apache-2.0。同一originの web/vendor/jsqr.min.js)へfallbackする。
//
// ■ 背景3(2026-11-29 本番受付で、スマートフォンのフリーズ・クラッシュが頻発。この版で対策):
//   旧実装は、QRを1件読むたびに <video>・<canvas>(カメラ解像度そのまま。1920×1080なら約8MB)・View Factoryの
//   登録を新しく作り、古いものはFactoryの登録から参照されたまま解放されなかった(iPhone Safariにはcanvasの合計メモリ上限がある)。
//   さらに、起動中にcloseされた場合に後から届いたstreamが止まらない、getUserMediaのタイムアウトが無い、
//   jsQRをメインスレッドで高解像度・反転解析つきで連続実行していた、jsQRの読み込みに一度失敗すると再試行しない、
//   画面ロック・アプリ切替からの復帰でカメラが止まったままになる、という問題があった。
//   この版では次のようにする。
//   - <video>・<canvas>・View Factoryは、ページ内で1つだけ作って使い回す(QRを何件読んでも増えない)。
//   - open中にcloseされたら、その後に届いたstreamも必ずstopする。getUserMedia・play()にはタイムアウトを設ける。
//   - 解析は中央の正方形を最大640pxへ縮小して行い、jsQRは反転解析を省略(dontInvert)してWeb Workerで実行する
//     (Workerが使えない・壊れたときだけメインスレッドで実行)。jsQRの読み込みは失敗しても再試行する。
//   - 映像が一定時間進まない・MediaStreamTrackが終了した場合は、呼び出し側へ通知して作り直してもらう。
//
// ■ カメラの終了(close)では、必ずMediaStreamTrackをstopする。
// ■ BarcodeDetectorが無いことだけではcamera全体をunsupportedにしない(jsQRへfallbackする)。
//   getUserMedia自体が使えない場合だけcamera unsupported/permissionDenied/genericとして扱う。
//   decoder(BarcodeDetector・jsQRのどちらも)が用意できない場合だけ、明確なエラー(generic)にする。
// ■ QRの内容・参加者ID・publicId・受付キーは、ログ(QrDiagnostics・console)へ出さない。

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'qr_scanner.dart' show QrCameraProblem;
import 'web_qr_camera_gateway.dart';

WebCameraGateway createWebCameraGateway() {
  QrDiagnostics.sink ??= (line) => web.console.info(line.toJS);
  return _BrowserCameraGateway();
}

/// ページの表示/非表示の変化(true=表示)。画面ロック・アプリ切替・タブ切替・iOSのページ退避(pagehide/pageshow)。
Stream<bool> pageVisibilityChanges() {
  late StreamController<bool> controller;
  JSFunction? onVisibility;
  JSFunction? onHide;
  JSFunction? onShow;
  controller = StreamController<bool>(
    onListen: () {
      onVisibility = ((web.Event _) => controller.add(
        web.document.visibilityState != 'hidden',
      )).toJS;
      onHide = ((web.Event _) => controller.add(false)).toJS;
      onShow = ((web.Event _) => controller.add(true)).toJS;
      web.document.addEventListener('visibilitychange', onVisibility);
      web.window.addEventListener('pagehide', onHide);
      web.window.addEventListener('pageshow', onShow);
    },
    onCancel: () {
      web.document.removeEventListener('visibilitychange', onVisibility);
      web.window.removeEventListener('pagehide', onHide);
      web.window.removeEventListener('pageshow', onShow);
    },
  );
  return controller.stream;
}

// ---- 調整値 ------------------------------------------------------------------------------------
const _openTimeout = Duration(seconds: 15); // getUserMedia(許可ダイアログの操作時間を含む)
const _playTimeout = Duration(seconds: 8);
const _decodeTimeout = Duration(seconds: 3);
const _stallLimit = Duration(seconds: 8); // 映像がこの時間進まなければフリーズとみなす
const _nativeInterval = Duration(milliseconds: 200);
const _jsQrInterval = Duration(milliseconds: 300);
const _maxDecodeEdge = 640; // 解析に使う画像の一辺の上限(px)

// ---- ページ内で1つだけ使う資源(QRを何件読んでも増えない) ------------------------------------------
const _viewType = 'jmq-confirmed-qr-camera';
bool _viewFactoryRegistered = false;

void _ensureViewFactory() {
  if (_viewFactoryRegistered) return;
  // Flutterが表示のたびにこのFactoryで入れ物(div)を作り、表示終了時にDOMから外す。
  // 映像の<video>は共有の1つを、表示中の入れ物へ付け替える(入れ物が増えても<video>は増えない)。
  ui_web.platformViewRegistry.registerViewFactory(
    _viewType,
    (int _) => web.HTMLDivElement()
      ..style.width = '100%'
      ..style.height = '100%'
      ..style.overflow = 'hidden'
      ..style.backgroundColor = 'black',
  );
  _viewFactoryRegistered = true;
}

web.HTMLVideoElement? _sharedVideoElement;
web.HTMLVideoElement get _sharedVideo =>
    _sharedVideoElement ??= web.HTMLVideoElement()
      ..autoplay = true
      ..muted = true
      ..playsInline = true
      ..controls = false
      ..setAttribute('playsinline', 'true')
      ..setAttribute('muted', 'true')
      ..style.width = '100%'
      ..style.height = '100%'
      ..style.objectFit = 'cover';

int _gatewaySequence = 0;

class _BrowserCameraGateway implements WebCameraGateway {
  _BrowserCameraGateway() : _id = ++_gatewaySequence;

  final int _id;
  web.MediaStream? _stream;
  _FrameDecoder? _decoder;
  Timer? _pollTimer;
  bool _closed = false;
  bool _running = false;
  bool _detectEnabled = true;
  bool _decoding = false;
  bool _interruptReported = false;
  web.HTMLElement? _host;
  void Function(String rawValue)? _onDetect;
  void Function(WebCameraInterruption reason)? _onInterrupted;
  final List<(web.MediaStreamTrack, JSFunction)> _trackListeners = [];
  double _lastVideoTime = -1;
  DateTime _lastProgress = DateTime.now();
  int _decodeErrors = 0;
  int _decodeCount = 0;
  int _decodeMicros = 0;

  @override
  Future<void> open({
    required void Function(String rawValue) onDetect,
    void Function(WebCameraInterruption reason)? onInterrupted,
  }) async {
    if (_closed) {
      throw const WebCameraException(
        QrCameraProblem.generic,
        reason: 'closed-before-open',
      );
    }
    _onDetect = onDetect;
    _onInterrupted = onInterrupted;
    final started = DateTime.now();
    QrDiagnostics.record('open-start', {'g': _id});

    // 1. カメラ(getUserMedia)。ここが唯一のcamera unsupported/permissionDenied判定点。
    final web.MediaStream stream;
    final pending = web.window.navigator.mediaDevices
        .getUserMedia(
          web.MediaStreamConstraints(
            video: {
              'facingMode': {'ideal': 'environment'},
              'width': {'ideal': 1280},
              'height': {'ideal': 720},
            }.jsify()!,
          ),
        )
        .toDart;
    try {
      stream = await pending.timeout(_openTimeout);
    } on TimeoutException {
      // 遅れて届いたstreamも必ず止める(カメラが使用中のまま残らないように)。
      unawaited(pending.then(_stopStream, onError: (Object _) {}));
      QrDiagnostics.record('open-timeout', {'g': _id});
      throw const WebCameraException(
        QrCameraProblem.generic,
        reason: 'getUserMedia-timeout',
      );
    } on Object catch (error) {
      final problem = _mapGetUserMediaError(error);
      QrDiagnostics.record('open-denied', {'g': _id, 'problem': problem.name});
      throw WebCameraException(problem, reason: 'getUserMedia');
    }
    if (_closed) {
      // 起動中に終了された(画面を閉じた・次の画面へ進んだ等)。取得したstreamはその場で止める。
      _stopStream(stream);
      QrDiagnostics.record('open-cancelled', {'g': _id});
      throw const WebCameraException(
        QrCameraProblem.generic,
        reason: 'closed-during-open',
      );
    }
    _stream = stream;
    for (final track in stream.getVideoTracks().toDart) {
      final listener = ((web.Event _) => _interrupt(
        WebCameraInterruption.trackEnded,
      )).toJS;
      track.addEventListener('ended', listener);
      _trackListeners.add((track, listener));
    }

    try {
      // 2. decoderを決める(BarcodeDetector → 無ければjsQR)。カメラの取得とは独立した判断。
      _decoder = await _resolveFrameDecoder();
      if (_closed) {
        throw const WebCameraException(
          QrCameraProblem.generic,
          reason: 'closed-during-open',
        );
      }

      // 3. 共有の<video>へstreamをアタッチして再生する(playsInline/muted/autoplayは生成時に明示済み)。
      final video = _sharedVideo;
      video.srcObject = stream;
      final host = _host;
      if (host != null) host.append(video);
      await video.play().toDart.timeout(_playTimeout);
      if (_closed) {
        throw const WebCameraException(
          QrCameraProblem.generic,
          reason: 'closed-during-open',
        );
      }

      _running = true;
      _lastProgress = DateTime.now();
      _lastVideoTime = -1;
      _pollTimer = Timer.periodic(_decoder!.interval, (_) => _tick());
      final settings = stream
          .getVideoTracks()
          .toDart
          .firstOrNull
          ?.getSettings();
      QrDiagnostics.record('open-ok', {
        'g': _id,
        'ms': DateTime.now().difference(started).inMilliseconds,
        'decoder': _decoder?.label,
        'w': settings?.width,
        'h': settings?.height,
      });
    } on WebCameraException {
      await close();
      rethrow;
    } on TimeoutException {
      await close();
      QrDiagnostics.record('play-timeout', {'g': _id});
      throw const WebCameraException(
        QrCameraProblem.generic,
        reason: 'play-timeout',
      );
    } on Object catch (error) {
      // ここまでで取得済みのstreamは、他の失敗経路と同じくcloseで確実に解放する。
      await close();
      throw WebCameraException(_mapGetUserMediaError(error), reason: 'start');
    }
  }

  void _tick() {
    if (_closed || !_running || !_detectEnabled || _decoding) return;
    if (web.document.hidden) return;
    final decoder = _decoder;
    final video = _sharedVideo;
    if (decoder == null) return;

    // フリーズ検知: 表示中なのに映像の時刻が一定時間進まない。
    final now = DateTime.now();
    final host = _host;
    final time = video.currentTime;
    if (video.readyState >= 2 && time != _lastVideoTime) {
      _lastVideoTime = time;
      _lastProgress = now;
    } else if (host != null &&
        host.isConnected &&
        now.difference(_lastProgress) > _stallLimit) {
      _interrupt(WebCameraInterruption.stalled);
      return;
    }
    if (video.readyState < 2) return;

    _decoding = true;
    final watch = Stopwatch()..start();
    decoder
        .decodeFrame(video)
        .timeout(_decodeTimeout)
        .then(
          (value) {
            _decodeCount += 1;
            _decodeMicros += watch.elapsedMicroseconds;
            if (_decodeCount % 200 == 0) {
              QrDiagnostics.record('decode-stats', {
                'g': _id,
                'n': _decodeCount,
                'avgMs': (_decodeMicros / _decodeCount / 1000).toStringAsFixed(
                  1,
                ),
                'errors': _decodeErrors,
              });
            }
            if (_closed || !_detectEnabled) return;
            if (value != null && value.isNotEmpty) _onDetect?.call(value);
          },
          onError: (Object error) {
            // 1フレームのdecode失敗(ピンボケ・映像未準備・Worker応答遅れ)は無視して、次のtickで再試行する。
            _decodeErrors += 1;
            if (_decodeErrors % 20 == 1) {
              QrDiagnostics.record('decode-error', {
                'g': _id,
                'errors': _decodeErrors,
                'kind': error is TimeoutException ? 'timeout' : 'error',
              });
            }
          },
        )
        .whenComplete(() => _decoding = false);
  }

  void _interrupt(WebCameraInterruption reason) {
    if (_closed || _interruptReported) return;
    _interruptReported = true;
    QrDiagnostics.record('interrupted', {'g': _id, 'reason': reason.name});
    _onInterrupted?.call(reason);
  }

  @override
  void setDetecting(bool enabled) {
    if (_detectEnabled == enabled) return;
    _detectEnabled = enabled;
    // 再開直後にフリーズと誤判定しないよう、基準時刻を取り直す。
    _lastProgress = DateTime.now();
    _lastVideoTime = -1;
  }

  void _attach(web.HTMLElement host) {
    if (_closed) return;
    _host = host;
    final video = _sharedVideo;
    host.append(video); // 以前の入れ物から移動する(複製しない)
    _lastProgress = DateTime.now();
    // DOMから外れていた<video>は一時停止しているので、再生を再開する(mutedのため自動再生が許可される)。
    if (_running) {
      unawaited(
        video.play().toDart.then<void>(
          (_) {},
          onError: (Object _) {
            QrDiagnostics.record('replay-failed', {'g': _id});
          },
        ),
      );
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _running = false;
    _pollTimer?.cancel();
    _pollTimer = null;
    _decoder = null;
    _onDetect = null;
    _onInterrupted = null;
    for (final (track, listener) in _trackListeners) {
      track.removeEventListener('ended', listener);
    }
    _trackListeners.clear();
    // カメラの使用中表示が残らないよう、MediaStreamTrackを必ずstopする。
    final stream = _stream;
    _stream = null;
    if (stream != null) {
      for (final track in stream.getTracks().toDart) {
        track.stop();
      }
      // 共有の<video>が、まだこのstreamを表示している場合だけ外す(次のカメラの表示を消さない)。
      final video = _sharedVideoElement;
      if (video != null &&
          video.srcObject != null &&
          video.srcObject!.strictEquals(stream).toDart) {
        video.pause();
        video.srcObject = null;
        video.remove();
      }
    }
    _host = null;
    QrDiagnostics.record('close', {'g': _id, 'decodes': _decodeCount});
  }

  @override
  Widget buildPreview() {
    _ensureViewFactory();
    return HtmlElementView(
      viewType: _viewType,
      onPlatformViewCreated: (int viewId) {
        // Factoryが返したdiv(Web実行時はDOM要素そのもの)。
        _attach(
          ui_web.platformViewRegistry.getViewById(viewId) as web.HTMLElement,
        );
      },
    );
  }
}

void _stopStream(web.MediaStream stream) {
  for (final track in stream.getTracks().toDart) {
    track.stop();
  }
}

// エラーをObjectとして受け取りtoString()の内容(DOMExceptionのname)を調べる(型キャストに依存しない)。
QrCameraProblem _mapGetUserMediaError(Object error) {
  final message = error.toString();
  if (message.contains('NotAllowedError') ||
      message.contains('SecurityError')) {
    return QrCameraProblem.permissionDenied;
  }
  if (message.contains('NotFoundError') ||
      message.contains('NotSupportedError') ||
      message.contains('OverconstrainedError')) {
    return QrCameraProblem.unsupported;
  }
  return QrCameraProblem.generic;
}

// ---- decoder(1フレームからQR文字列を取り出すだけ。カメラの取得・表示・解放には関与しない) --------------

abstract class _FrameDecoder {
  /// 解析の間隔。
  Duration get interval;

  /// 障害調査用の種類名。
  String get label;

  /// 1フレームをdecodeする。見つからなければnull。
  Future<String?> decodeFrame(web.HTMLVideoElement video);
}

/// BarcodeDetectorが使えればそれを使い、使えなければjsQR(Web Worker優先。同一origin配信・外部CDN不要)へfallbackする。
/// どちらも用意できない場合だけ、明確なエラー(generic)として報告する。
Future<_FrameDecoder> _resolveFrameDecoder() async {
  if (await _isBarcodeDetectorSupported()) {
    return _BarcodeDetectorFrameDecoder.shared;
  }
  try {
    if (await _QrWorker.obtainReady() != null) return _JsQrFrameDecoder();
    await _ensureJsQrLoaded();
    return _JsQrFrameDecoder();
  } on Object {
    QrDiagnostics.record('decoder-unavailable');
    throw const WebCameraException(
      QrCameraProblem.generic,
      reason: 'decoder-unavailable',
    );
  }
}

/// 標準BarcodeDetector(Shape Detection API)によるdecoder(ネイティブ実装のため軽い)。
class _BarcodeDetectorFrameDecoder implements _FrameDecoder {
  _BarcodeDetectorFrameDecoder._();
  static final shared = _BarcodeDetectorFrameDecoder._();

  @override
  Duration get interval => _nativeInterval;

  @override
  String get label => 'native';

  final _NativeBarcodeDetector _detector = _NativeBarcodeDetector.withOptions(
    _BarcodeDetectorInit(formats: ['qr_code'.toJS].toJS),
  );

  @override
  Future<String?> decodeFrame(web.HTMLVideoElement video) async {
    final results = await _detector.detect(video).toDart;
    for (final barcode in results.toDart) {
      final value = barcode.rawValue;
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }
}

// 解析用の<canvas>はページ内で1つだけ(大きさが変わるときだけ作り直す。iPhoneのcanvasメモリ上限対策)。
web.HTMLCanvasElement? _frameCanvas;
web.CanvasRenderingContext2D? _frameContext;

/// 映像の中央の正方形を、一辺[_maxDecodeEdge]px以下へ縮小して取り出す。映像が未準備ならnull。
web.ImageData? _grabFrame(web.HTMLVideoElement video) {
  final width = video.videoWidth;
  final height = video.videoHeight;
  if (width <= 0 || height <= 0) return null;
  final side = math.min(width, height);
  final edge = math.min(side, _maxDecodeEdge);
  var canvas = _frameCanvas;
  var context = _frameContext;
  if (canvas == null || context == null) {
    canvas = web.HTMLCanvasElement();
    // 毎回の読み出し(getImageData)を前提にした描画先にする(GPUからの読み戻しを避ける)。
    context =
        canvas.getContext('2d', {'willReadFrequently': true}.jsify())
            as web.CanvasRenderingContext2D;
    _frameCanvas = canvas;
    _frameContext = context;
  }
  if (canvas.width != edge || canvas.height != edge) {
    canvas
      ..width = edge
      ..height = edge;
  }
  context.drawImage(
    video,
    (width - side) / 2,
    (height - side) / 2,
    side,
    side,
    0,
    0,
    edge,
    edge,
  );
  return context.getImageData(0, 0, edge, edge);
}

/// jsQR(https://github.com/cozmo/jsQR。Apache-2.0)によるdecoder。Web Workerで解析し(画面の操作を止めない)、
/// Workerが使えない・応答しない場合だけメインスレッドで解析する。
class _JsQrFrameDecoder implements _FrameDecoder {
  @override
  Duration get interval => _jsQrInterval;

  @override
  String get label => _QrWorker.usable ? 'jsqr-worker' : 'jsqr-main';

  @override
  Future<String?> decodeFrame(web.HTMLVideoElement video) async {
    final frame = _grabFrame(video);
    if (frame == null) return null;
    final worker = _QrWorker.current;
    if (worker != null) {
      try {
        return await worker.decode(frame);
      } on Object {
        // 応答しないWorkerは捨て、メインスレッドへ切り替える(次のフレームから)。
        worker.recordFailure();
        return null;
      }
    }
    await _ensureJsQrLoaded();
    final result = _callJsQr(
      frame.data,
      frame.width,
      frame.height,
      _JsQrOptions(inversionAttempts: 'dontInvert'),
    );
    return result?.data;
  }
}

/// jsQRを動かすWeb Worker(web/vendor/jmq_qr_worker.js)。ページ内で1つだけ。
class _QrWorker {
  _QrWorker._(this._worker) {
    _worker.onmessage = ((web.MessageEvent event) => _onMessage(event)).toJS;
    _worker.onerror = ((web.Event _) {
      QrDiagnostics.record('worker-error');
      _disable();
    }).toJS;
  }

  static _QrWorker? _instance;
  static bool _disabled = false;
  static const _maxFailures = 3;

  static bool get usable => _instance != null && !_disabled;
  static _QrWorker? get current => usable ? _instance : null;

  final web.Worker _worker;
  final Completer<bool> _ready = Completer<bool>();
  final Map<int, Completer<String?>> _pending = {};
  int _sequence = 0;
  int _failures = 0;

  /// 準備のできたWorkerを返す。作れない・解析ライブラリを読み込めない場合はnull(メインスレッドで解析する)。
  static Future<_QrWorker?> obtainReady() async {
    if (_disabled) return null;
    try {
      final worker = _instance ??= _QrWorker._(
        web.Worker(
          '${web.window.location.origin}/vendor/jmq_qr_worker.js'.toJS,
        ),
      );
      final ok = await worker._ready.future.timeout(
        const Duration(seconds: 10),
      );
      if (!ok) {
        _disable();
        return null;
      }
      return worker;
    } on Object {
      QrDiagnostics.record('worker-unavailable');
      _disable();
      return null;
    }
  }

  static void _disable() {
    _disabled = true;
    final worker = _instance;
    _instance = null;
    if (worker == null) return;
    worker._worker.terminate();
    if (!worker._ready.isCompleted) worker._ready.complete(false);
    for (final pending in worker._pending.values) {
      if (!pending.isCompleted) pending.complete(null);
    }
    worker._pending.clear();
  }

  void _onMessage(web.MessageEvent event) {
    final data = event.data;
    if (data == null || !data.isA<JSObject>()) return;
    final message = data as _WorkerMessage;
    if (message.type == 'ready') {
      if (!_ready.isCompleted) _ready.complete(message.ok == true);
      return;
    }
    if (message.type == 'result') {
      final id = message.id;
      final pending = id == null ? null : _pending.remove(id);
      if (pending != null && !pending.isCompleted) {
        pending.complete(message.text);
      }
    }
  }

  Future<String?> decode(web.ImageData frame) {
    final id = ++_sequence;
    final completer = Completer<String?>();
    _pending[id] = completer;
    final buffer = (frame.data as JSObject).getProperty<JSArrayBuffer>(
      'buffer'.toJS,
    );
    // 画像のバッファは複製せずWorkerへ移す(transfer)。
    _worker.postMessage(
      _DecodeRequest(
        type: 'decode',
        id: id,
        width: frame.width,
        height: frame.height,
        buffer: buffer,
      ),
      [buffer].toJS,
    );
    return completer.future.timeout(
      _decodeTimeout,
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException('worker');
      },
    );
  }

  void recordFailure() {
    _failures += 1;
    if (_failures >= _maxFailures) {
      QrDiagnostics.record('worker-disabled', {'failures': _failures});
      _disable();
    }
  }
}

@JS()
extension type _DecodeRequest._(JSObject _) implements JSObject {
  external factory _DecodeRequest({
    required String type,
    required int id,
    required int width,
    required int height,
    required JSArrayBuffer buffer,
  });
}

@JS()
extension type _WorkerMessage._(JSObject _) implements JSObject {
  external String? get type;
  external bool? get ok;
  external int? get id;
  external String? get text;
}

Future<bool> _isBarcodeDetectorSupported() async {
  try {
    if (!globalContext.has('BarcodeDetector')) return false;
    final formats = await _NativeBarcodeDetector.getSupportedFormats().toDart;
    return formats.toDart.any((f) => f.toDart == 'qr_code');
  } on Object {
    return false;
  }
}

// ---- jsQRの読み込み(メインスレッド用。同一origin配信。Workerが使えるときは読み込まない) --------------

bool _jsQrLoaded = false;
Future<void>? _jsQrLoading;

/// web/vendor/jsqr.min.js(このアプリのHostingと同一origin。外部CDNは使わない)を、必要になった時だけ読み込む。
/// 読み込みに失敗した場合は、少し待って最大3回まで読み直す(一度の通信失敗で使えなくならないように)。
Future<void> _ensureJsQrLoaded() {
  if (_jsQrLoaded) return Future<void>.value();
  return _jsQrLoading ??= () async {
    try {
      for (var attempt = 1; ; attempt++) {
        try {
          await _loadJsQrScript().timeout(const Duration(seconds: 10));
          if (!globalContext.has('jsQR')) throw StateError('jsQR missing');
          _jsQrLoaded = true;
          QrDiagnostics.record('jsqr-loaded', {'attempt': attempt});
          return;
        } on Object {
          QrDiagnostics.record('jsqr-load-failed', {'attempt': attempt});
          if (attempt >= 3) rethrow;
          await Future<void>.delayed(Duration(milliseconds: 500 * attempt));
        }
      }
    } finally {
      // 失敗した場合は、次回の呼び出しで最初から読み直せるようにする。
      _jsQrLoading = null;
    }
  }();
}

Future<void> _loadJsQrScript() {
  final completer = Completer<void>();
  final script = web.HTMLScriptElement()
    ..src = '${web.window.location.origin}/vendor/jsqr.min.js';
  script.onload = ((JSAny _) {
    if (!completer.isCompleted) completer.complete();
  }).toJS;
  script.onerror = ((JSAny _) {
    script.remove(); // 失敗した<script>は残さない
    if (!completer.isCompleted) {
      completer.completeError(StateError('jsqr.min.jsを読み込めませんでした。'));
    }
  }).toJS;
  web.document.head!.append(script);
  return completer.future;
}

/// JSの`BarcodeDetector`(Shape Detection API)への最小限のバインディング。
@JS('BarcodeDetector')
extension type _NativeBarcodeDetector._(JSObject _) implements JSObject {
  external factory _NativeBarcodeDetector.withOptions(
    _BarcodeDetectorInit options,
  );

  external static JSPromise<JSArray<JSString>> getSupportedFormats();

  external JSPromise<JSArray<_DetectedBarcode>> detect(
    web.HTMLVideoElement videoElement,
  );
}

@JS()
extension type _BarcodeDetectorInit._(JSObject _) implements JSObject {
  external factory _BarcodeDetectorInit({required JSArray<JSString> formats});
}

@JS()
extension type _DetectedBarcode(JSObject _) implements JSObject {
  external String? get rawValue;
}

/// jsQR(web/vendor/jsqr.min.js)への最小限のバインディング。読み込み前に呼ぶと実行時エラーになる
/// (必ず[_ensureJsQrLoaded]を先に完了させる)。
@JS('jsQR')
external _JsQrResult? _callJsQr(
  JSUint8ClampedArray data,
  int width,
  int height,
  _JsQrOptions options,
);

@JS()
extension type _JsQrOptions._(JSObject _) implements JSObject {
  external factory _JsQrOptions({required String inversionAttempts});
}

@JS()
extension type _JsQrResult._(JSObject _) implements JSObject {
  external String? get data;
}
