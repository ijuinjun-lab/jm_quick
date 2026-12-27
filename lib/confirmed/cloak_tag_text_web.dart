import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'cloak_tag_text.dart' show CloakTextBitmap;

/// 白地に黒の1行を描く。
CloakTextBitmap renderCloakText(String text) {
  const font =
      '700 64px "Hiragino Sans","Hiragino Kaku Gothic ProN","Yu Gothic","Meiryo","Noto Sans CJK JP","Noto Sans JP",sans-serif';
  final canvas = web.HTMLCanvasElement();
  final context = canvas.getContext('2d')! as web.CanvasRenderingContext2D;
  context.font = font;
  final width = (context.measureText(text).width.ceil() + 8).clamp(8, 8000);
  const height = 88;
  canvas
    ..width = width
    ..height = height;
  // 大きさを変えると描画の設定が初期化されるため、もう一度設定する
  context
    ..fillStyle = '#fff'.toJS
    ..fillRect(0, 0, width, height)
    ..fillStyle = '#000'.toJS
    ..font = font
    ..textBaseline = 'middle'
    ..fillText(text, 4, height / 2 + 2, width - 8);
  final rgba = context.getImageData(0, 0, width, height).data.toDart;
  final gray = Uint8List(width * height);
  for (var i = 0; i < gray.length; i++) {
    gray[i] = rgba[i * 4];
  }
  return (width: width, height: height, gray: gray);
}
