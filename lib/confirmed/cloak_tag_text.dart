// 番号札PDFの日本語の文字を画像にする。Webでは端末のフォントで描く(PDFにフォントを埋め込まず、通信もしない)。
import 'dart:typed_data';

export 'cloak_tag_text_stub.dart'
    if (dart.library.js_interop) 'cloak_tag_text_web.dart';

/// 1画素1バイト(0=黒、255=白)。
typedef CloakTextBitmap = ({int width, int height, Uint8List gray});
