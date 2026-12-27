import 'dart:typed_data';

import 'cloak_tag_text.dart' show CloakTextBitmap;

/// Web以外(自動テスト)では文字を描かず、同じ大きさの枠だけを返す。
CloakTextBitmap renderCloakText(String text) {
  const height = 88;
  final width = text.length * 64 + 8;
  return (
    width: width,
    height: height,
    gray: Uint8List(width * height)..fillRange(0, width * height, 128),
  );
}
