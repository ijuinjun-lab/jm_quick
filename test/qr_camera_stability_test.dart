// 2026-11-29 本番受付で発生したQR読み取り時のフリーズ・クラッシュへの対策の検証(改修A)。
// 実カメラは使わず、[WebCameraGateway]のfakeで、カメラの一生([QrCameraController])と受付画面の通信中の制御を確かめる。
// 実機(iPhone Safari/Chrome・Android Chrome)でしか確認できない項目は、ここでは確認済みとしない(docsの実機手順で確認する)。
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jm_quick/confirmed/qr_scanner.dart';
import 'package:jm_quick/confirmed/qr_scanner_page.dart';
import 'package:jm_quick/confirmed/reception_page.dart';
import 'package:jm_quick/confirmed/reception_service.dart';
import 'package:jm_quick/confirmed/web_qr_camera.dart';

import 'confirmed_pass_reception_test.dart' show FakeReceptionService, rp;
import 'qr_scanner_test.dart' show FakeCameraGateway;

const _host = 'app.example.invalid';
String _qr(String participantId) =>
    'https://$_host/reception?eventId=ev1&participantId=$participantId&publicId=pub_abc0123456789012345678';

class _Harness {
  _Harness({
    this.idleRelease = const Duration(seconds: 60),
    this.maxAutoRestarts = 3,
  });
  final Duration idleRelease;
  final int maxAutoRestarts;
  final gateways = <FakeCameraGateway>[];
  final visibility = StreamController<bool>();
  late final controller = QrCameraController(
    gatewayFactory: () {
      final gateway = FakeCameraGateway();
      gateways.add(gateway);
      return gateway;
    },
    visibilityChanges: visibility.stream,
    idleRelease: idleRelease,
    maxAutoRestarts: maxAutoRestarts,
  );
  int get openGateways =>
      gateways.where((g) => g.openCalls > g.closeCalls).length;
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  setUp(QrDiagnostics.reset);

  group('QrCameraController(カメラの一生)', () {
    test('起動中にdisposeされたら、遅れて完了したカメラもすぐ閉じる(起動と終了の競合)', () async {
      final h = _Harness();
      final gate = Completer<void>();
      final gateway = FakeCameraGateway()..openGate = gate;
      final controller = QrCameraController(
        gatewayFactory: () => gateway,
        visibilityChanges: const Stream<bool>.empty(),
      )..start();
      await _settle();
      expect(gateway.openCalls, 1);
      controller.dispose();
      gate.complete();
      await _settle();
      expect(gateway.closeCalls, greaterThanOrEqualTo(1));
      expect(controller.previewGateway, isNull);
      h.controller.dispose();
    });

    test('startを何度呼んでも、同時に開くカメラは1つだけ', () async {
      final h = _Harness();
      h.controller
        ..start()
        ..start()
        ..start();
      await _settle();
      expect(h.gateways, hasLength(1));
      expect(h.controller.status, QrCameraStatus.running);
      h.controller.dispose();
      await _settle();
      expect(h.openGateways, 0);
    });

    test('500回連続の読み取り(受付画面との往復)でも、カメラは作り直さず1つのまま', () async {
      final h = _Harness();
      final detected = <String>[];
      h.controller
        ..onDetected = detected.add
        ..start();
      await _settle();
      for (var i = 0; i < 500; i++) {
        h.gateways.single.onDetect!(_qr('p$i'));
        h.controller.pauseDetection();
        // 受付画面の間は解析しない(検出しても渡さない)
        h.gateways.single.onDetect!(_qr('ignored$i'));
        h.controller.resumeDetection();
      }
      expect(detected, hasLength(500));
      expect(detected.any((v) => v.contains('ignored')), isFalse);
      expect(h.gateways, hasLength(1));
      expect(h.gateways.single.openCalls, 1);
      expect(h.gateways.single.closeCalls, 0);
      h.controller.dispose();
      await _settle();
      expect(h.gateways.single.closeCalls, 1);
    });

    test('同じQRを続けて検出しても、短時間の2回目以降は渡さない', () async {
      final h = _Harness();
      final detected = <String>[];
      h.controller
        ..onDetected = detected.add
        ..start();
      await _settle();
      for (var i = 0; i < 10; i++) {
        h.gateways.single.onDetect!(_qr('same'));
      }
      expect(detected, hasLength(1));
      h.controller.dispose();
    });

    testWidgets('受付画面のまま一定時間たつとカメラを解放し、次のQRへ戻ると起動し直す', (tester) async {
      {
        final h = _Harness(idleRelease: const Duration(seconds: 60));
        h.controller.start();
        await tester.pump();
        h.controller.pauseDetection();
        await tester.pump(const Duration(seconds: 59));
        expect(h.gateways.single.closeCalls, 0);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(h.gateways.single.closeCalls, 1);
        expect(h.controller.status, QrCameraStatus.suspended);
        h.controller.resumeDetection();
        await tester.pump();
        expect(h.gateways, hasLength(2));
        expect(h.controller.status, QrCameraStatus.running);
        h.controller.dispose();
        await tester.pump();
        expect(h.openGateways, 0);
      }
    });

    testWidgets('画面ロック・アプリ切替(非表示)で解放し、表示に戻ると自動で起動し直す', (tester) async {
      {
        final h = _Harness();
        h.controller.start();
        await tester.pump();
        h.visibility.add(false);
        await tester.pump();
        expect(h.gateways.first.closeCalls, 1);
        expect(h.controller.status, QrCameraStatus.suspended);
        h.visibility.add(true);
        await tester.pump();
        expect(h.gateways, hasLength(2));
        expect(h.controller.status, QrCameraStatus.running);
        expect(h.openGateways, 1);
        h.controller.dispose();
        await tester.pump();
      }
    });

    testWidgets('映像のフリーズ・カメラ停止は自動で作り直し、上限を超えたら「再試行」を出す', (tester) async {
      {
        final h = _Harness(maxAutoRestarts: 2);
        h.controller.start();
        await tester.pump();
        for (var i = 0; i < 2; i++) {
          h.gateways.last.onInterrupted!(WebCameraInterruption.stalled);
          await tester.pump(const Duration(seconds: 2));
          await tester.pump();
          expect(h.controller.status, QrCameraStatus.running);
        }
        expect(h.gateways, hasLength(3));
        h.gateways.last.onInterrupted!(WebCameraInterruption.trackEnded);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(h.controller.status, QrCameraStatus.failed);
        expect(h.controller.problem, QrCameraProblem.generic);
        expect(h.openGateways, 0);
        h.controller.retry();
        await tester.pump();
        expect(h.controller.status, QrCameraStatus.running);
        expect(h.openGateways, 1);
        h.controller.dispose();
        await tester.pump();
      }
    });

    testWidgets('古いカメラからの遅れた中断通知は無視する(作り直し後のカメラを止めない)', (tester) async {
      {
        final h = _Harness();
        h.controller.start();
        await tester.pump();
        final first = h.gateways.first;
        h.controller.retry();
        await tester.pump();
        first.onInterrupted!(WebCameraInterruption.trackEnded);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(h.gateways, hasLength(2));
        expect(h.controller.status, QrCameraStatus.running);
        h.controller.dispose();
        await tester.pump();
      }
    });

    test('権限拒否は失敗表示になり、自動では起動し直さない', () async {
      final gateway = FakeCameraGateway(
        openError: const WebCameraException(QrCameraProblem.permissionDenied),
      );
      final controller = QrCameraController(
        gatewayFactory: () => gateway,
        visibilityChanges: const Stream<bool>.empty(),
      )..start();
      await _settle();
      expect(controller.status, QrCameraStatus.failed);
      expect(controller.problem, QrCameraProblem.permissionDenied);
      controller.resumeDetection();
      await _settle();
      expect(gateway.openCalls, 1);
      controller.dispose();
    });

    test('動作記録には、QRの内容・参加者ID・publicIdを残さない', () async {
      final h = _Harness();
      h.controller
        ..onDetected = (_) {}
        ..start();
      await _settle();
      h.gateways.single.onDetect!(_qr('secretParticipant'));
      h.controller.dispose();
      await _settle();
      final log = QrDiagnostics.entries.join('\n');
      expect(log.contains('secretParticipant'), isFalse);
      expect(log.contains('pub_'), isFalse);
    });
  });

  group('ConfirmedScanReceptionFlow(実カメラ経路: カメラを維持したまま受付画面と往復する)', () {
    testWidgets('受付画面の間は解析を止め、次のQRで同じカメラの解析を再開する', (tester) async {
      final h = _Harness();
      final opened = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: ConfirmedScanReceptionFlow(
            initialEventId: 'ev1',
            expectedHost: _host,
            cameraController: h.controller,
            receptionBuilder:
                ({
                  required eventId,
                  required participantId,
                  required publicId,
                  required onScanNext,
                }) {
                  opened.add(participantId);
                  return Scaffold(
                    body: TextButton(
                      onPressed: onScanNext,
                      child: const Text('next'),
                    ),
                  );
                },
          ),
        ),
      );
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        h.gateways.single.onDetect!(_qr('p$i'));
        await tester.pump();
        expect(h.gateways.single.detecting, isFalse);
        h.gateways.single.onDetect!(_qr('during$i')); // 受付画面の間の検出は無視
        await tester.tap(find.text('next'));
        await tester.pump();
        expect(h.gateways.single.detecting, isTrue);
      }
      expect(opened, [for (var i = 0; i < 30; i++) 'p$i']);
      expect(h.gateways, hasLength(1));
      expect(h.gateways.single.openCalls, 1);
      await tester.pumpWidget(const SizedBox());
      h.controller.dispose();
    });

    testWidgets('カメラが起動できない場合は案内と「再試行」を表示し、アプリは落ちない', (tester) async {
      final gateway = FakeCameraGateway(
        openError: const WebCameraException(QrCameraProblem.generic),
      );
      final controller = QrCameraController(
        gatewayFactory: () => gateway,
        visibilityChanges: const Stream<bool>.empty(),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ConfirmedScanReceptionFlow(
            initialEventId: 'ev1',
            expectedHost: _host,
            cameraController: controller,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const Key('scanner-camera-error')), findsOneWidget);
      expect(find.byKey(const Key('scanner-camera-retry')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
  });

  group('受付画面(通信中の制御・結果不明時の確認・注意表示)', () {
    Widget page(ReceptionService service, {VoidCallback? onScanNext}) =>
        MaterialApp(
          home: ConfirmedReceptionPage(
            service: service,
            eventId: 'ev1',
            participantId: 'p1',
            publicId: 'pub_abc0123456789012345678',
            onScanNext: onScanNext ?? () {},
          ),
        );

    testWidgets('受付の通信中は「次のQRを読み取る」「最新の状態に更新」を押せない', (tester) async {
      final service = _SlowService(programs: [rp('a', '譲渡会', 2)]);
      await tester.pumpWidget(page(service));
      await tester.pumpAndSettle();
      await tester.tap(find.text('受付する'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('受付する'),
        ),
      );
      await tester.pump();
      final next = tester.widget<ButtonStyleButton>(
        find.byKey(const Key('scan-next')),
      );
      expect(find.text('通信中です…'), findsOneWidget);
      expect(next.onPressed, isNull);
      expect(find.byKey(const Key('reception-in-flight')), findsOneWidget);
      service.release.complete();
      await tester.pumpAndSettle();
      expect(find.text('次のQRを読み取る'), findsOneWidget);
      expect(find.text('受付済み'), findsOneWidget);
    });

    testWidgets('通信が途切れて結果不明なら、自動で再送せず最新状態を確かめる(受付できていた場合)', (tester) async {
      final service = _UncertainService(
        programs: [rp('a', '譲渡会', 2)],
        committed: true,
      );
      await tester.pumpWidget(page(service));
      await tester.pumpAndSettle();
      await tester.tap(find.text('受付する'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('受付する'),
        ),
      );
      await tester.pumpAndSettle();
      expect(service.checkInCalls, 1);
      expect(find.text('通信が途切れましたが、受付は完了しています。'), findsOneWidget);
      expect(find.text('受付済み'), findsOneWidget);
    });

    testWidgets('通信が途切れて結果不明なら、受付できていない場合はそのように案内する', (tester) async {
      final service = _UncertainService(
        programs: [rp('a', '譲渡会', 2)],
        committed: false,
      );
      await tester.pumpWidget(page(service));
      await tester.pumpAndSettle();
      await tester.tap(find.text('受付する'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('受付する'),
        ),
      );
      await tester.pumpAndSettle();
      expect(service.checkInCalls, 1);
      expect(find.text('受付は完了していません。もう一度「受付する」を押してください。'), findsOneWidget);
      expect(find.text('未受付'), findsOneWidget);
    });

    testWidgets('予定人数を超える人数は注意を表示するが、受付はできる', (tester) async {
      final service = FakeReceptionService(programs: [rp('a', '譲渡会', 2)]);
      await tester.pumpWidget(page(service));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '3');
      await tester.pump();
      expect(find.byKey(const Key('reception-over-planned')), findsOneWidget);
      await tester.tap(find.text('受付する'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('予定人数(2名)を超えています'),
        ),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('受付する'),
        ),
      );
      await tester.pumpAndSettle();
      expect(service.checkIns, hasLength(1));
    });

    test('参加時間の注意: 時間内は出さず、時間外・開場前は出す。読めない表記では出さない', () {
      DateTime jst(int h, int m) => DateTime.utc(2026, 11, 29, h - 9, m);
      expect(timeWindowNotice('10:30-11:10', jst(10, 45)), isNull);
      expect(timeWindowNotice('10:30-11:10', jst(10, 0)), isNull); // 30分前から受付可
      expect(timeWindowNotice('10:30-11:10', jst(9, 59)), isNotNull);
      expect(timeWindowNotice('10:30-11:10', jst(11, 11)), isNotNull);
      expect(timeWindowNotice('13:00～14:00（開場12:00）', jst(11, 40)), isNull);
      expect(timeWindowNotice('13:00～14:00（開場12:00）', jst(11, 29)), isNotNull);
      expect(timeWindowNotice('15:30~16:10', jst(16, 0)), isNull);
      expect(timeWindowNotice('全日', jst(16, 0)), isNull);
      expect(timeWindowNotice(null, jst(16, 0)), isNull);
    });
  });

  group('静的検査(実カメラアダプタの資源管理)', () {
    final source = File(
      'lib/confirmed/web_qr_camera_web.dart',
    ).readAsStringSync();

    test('View Factoryの登録は1回だけ(QRを読むたびに登録しない)', () {
      expect(RegExp(r'registerViewFactory\(').allMatches(source), hasLength(1));
      expect(source.contains('if (_viewFactoryRegistered) return;'), isTrue);
      final open = source.substring(
        source.indexOf('Future<void> open({'),
        source.indexOf('void _tick()'),
      );
      expect(open.contains('registerViewFactory'), isFalse);
      expect(open.contains('HTMLVideoElement()'), isFalse);
      expect(open.contains('HTMLCanvasElement()'), isFalse);
    });

    test('解析は縮小した画像で行い、jsQRは反転解析を省略する。Worker優先', () {
      expect(source.contains('_maxDecodeEdge = 640'), isTrue);
      expect(source.contains("'willReadFrequently': true"), isTrue);
      expect(source.contains("inversionAttempts: 'dontInvert'"), isTrue);
      final worker = File('web/vendor/jmq_qr_worker.js').readAsStringSync();
      expect(worker.contains("importScripts('jsqr.min.js')"), isTrue);
      expect(worker.contains("inversionAttempts: 'dontInvert'"), isTrue);
      for (final forbidden in [
        'fetch(',
        'XMLHttpRequest',
        'console.',
        'localStorage',
        'indexedDB',
      ]) {
        expect(worker.contains(forbidden), isFalse, reason: forbidden);
      }
    });

    test('起動中に終了された場合・タイムアウトした場合も、取得したstreamを止める', () {
      expect(source.contains('pending.then(_stopStream'), isTrue);
      expect(source.contains('_stopStream(stream);'), isTrue);
      expect(source.contains('.timeout(_openTimeout)'), isTrue);
      expect(source.contains('.timeout(_playTimeout)'), isTrue);
    });

    test('jsQRの読み込みに失敗しても、次回は読み直せる(失敗を記憶しない)', () {
      expect(source.contains('_jsQrLoading = null;'), isTrue);
      expect(source.contains('attempt >= 3'), isTrue);
    });

    test('close()はタイマー・イベントリスナー・DOM参照を解放する', () {
      final close = source.substring(
        source.indexOf('Future<void> close() async {'),
      );
      for (final required in [
        '_pollTimer?.cancel()',
        "removeEventListener('ended'",
        'track.stop()',
        'video.remove()',
        '_host = null',
      ]) {
        expect(close.contains(required), isTrue, reason: required);
      }
    });
  });
}

class _SlowService extends FakeReceptionService {
  _SlowService({required super.programs});
  final release = Completer<void>();

  @override
  Future<CheckInResult> checkIn({
    required String eventId,
    required String participantId,
    required String publicId,
    required String programId,
    required int attendedCount,
  }) async {
    await release.future;
    return super.checkIn(
      eventId: eventId,
      participantId: participantId,
      publicId: publicId,
      programId: programId,
      attendedCount: attendedCount,
    );
  }
}

/// 受付の応答が届かない(結果不明)。[committed]ならサーバーでは受付済みになっている。
class _UncertainService extends FakeReceptionService {
  _UncertainService({required super.programs, required this.committed});
  final bool committed;
  int checkInCalls = 0;

  @override
  Future<CheckInResult> checkIn({
    required String eventId,
    required String participantId,
    required String publicId,
    required String programId,
    required int attendedCount,
  }) async {
    checkInCalls++;
    if (committed) {
      programs = [
        for (final p in programs)
          p.programId == programId
              ? rp(
                  p.programId,
                  p.name,
                  p.plannedCount,
                  checkedIn: true,
                  attended: attendedCount,
                )
              : p,
      ];
    }
    throw receptionTransportFailure;
  }
}
