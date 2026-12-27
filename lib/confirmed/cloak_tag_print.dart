// クローク番号札の印刷用PDF(A4)と、QRのPNG。ブラウザ上で作り、サーバーには保存しない。
//
// ■ 1行が1組。左が「預かり品取付用」、右が「お客様控え」。番号は同じで、QRは用途ごとに違う。1ページ5組。
// ■ QRは画像ではなく図形で描く(印刷しても輪郭がぼけない)。番号はPDF標準のフォント、日本語は端末のフォントを画像にしたもの。
// ■ QRの内容はサーバーが返した文字列をそのまま使う。同じ番号札は、何度作っても同じQRになる。

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'cloak_tag.dart' show CloakTagUse;
import 'cloak_tag_text.dart';

typedef CloakPrintTag = ({String tagNumber, String itemUrl, String stubUrl});

extension CloakPrintTagUse on CloakPrintTag {
  String url(CloakTagUse use) => switch (use) {
    CloakTagUse.item => itemUrl,
    CloakTagUse.stub => stubUrl,
  };
}

/// QR画像のファイル名(拡張子なし)。画像だけでは見分けられないため、必ず用途を入れる。
String cloakTagFileName(String tagNumber, CloakTagUse use) =>
    '${tagNumber}_${use.label}';

const cloakTagsPerPage = 5;
const _quiet = 4; // QRの周囲に必要な余白(4モジュール)

QrImage _qr(String data) => QrImage(
  QrCode.fromData(data: data, errorCorrectLevel: QrErrorCorrectLevel.M),
);

/// QRだけのPNG(白黒。1モジュール[scale]画素、余白つき)。
Uint8List buildCloakTagPng(String url, {int scale = 10}) {
  final qr = _qr(url);
  final size = (qr.moduleCount + _quiet * 2) * scale;
  final stride = (size + 7) ~/ 8 + 1; // 行の先頭にフィルター種別(0)が1バイト
  final raw = Uint8List(stride * size);
  for (var y = 0; y < size; y++) {
    final row = y ~/ scale - _quiet;
    for (var x = 0; x < size; x++) {
      final col = x ~/ scale - _quiet;
      final dark =
          row >= 0 &&
          col >= 0 &&
          row < qr.moduleCount &&
          col < qr.moduleCount &&
          qr.isDark(row, col);
      if (!dark) raw[y * stride + 1 + (x >> 3)] |= 0x80 >> (x & 7);
    }
  }
  final out = BytesBuilder()
    ..add([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  List<int> u32(int v) => [v >> 24 & 255, v >> 16 & 255, v >> 8 & 255, v & 255];
  void chunk(String type, List<int> data) {
    final body = [...ascii.encode(type), ...data];
    out
      ..add(u32(data.length))
      ..add(body)
      ..add(u32(getCrc32(body)));
  }

  chunk('IHDR', [...u32(size), ...u32(size), 1, 0, 0, 0, 0]);
  chunk('IDAT', const ZLibEncoder().encode(raw));
  chunk('IEND', const []);
  return out.takeBytes();
}

/// 番号ごとのPNGをまとめたZIP(ファイル名は「001_お客様控え.png」など)。
Future<Uint8List> buildCloakTagZip(List<CloakPrintTag> tags) async {
  final archive = Archive();
  for (final (index, t) in tags.indexed) {
    if (index % 20 == 0) await Future<void>.delayed(Duration.zero);
    for (final use in CloakTagUse.values) {
      final png = buildCloakTagPng(t.url(use));
      archive.addFile(
        ArchiveFile(
          '${cloakTagFileName(t.tagNumber, use)}.png',
          png.length,
          png,
        ),
      );
    }
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

const _mm = 72 / 25.4;
const _pageWidth = 210 * _mm, _pageHeight = 297 * _mm;
const _margin = 10 * _mm;
const _cardWidth = 95 * _mm, _cardHeight = 277 / cloakTagsPerPage * _mm;
const _bar = 9 * _mm; // 上の帯
const _qrSide = 40 * _mm;

String _n(double v) => v.toStringAsFixed(3);

/// 印刷用PDF。[eventName]は控えの持ち主が見分けるための表示で、QRには入らない。
Future<Uint8List> buildCloakTagPdf({
  required String eventName,
  required List<CloakPrintTag> tags,
  CloakTextBitmap Function(String text) renderText = renderCloakText,
}) async {
  final pdf = _Pdf();
  final itemLabel = pdf.text(
    renderText('${CloakTagUse.item.label}（品物に付ける）'),
    inverted: true,
  );
  final stubLabel = pdf.text(renderText('${CloakTagUse.stub.label}（返却時に必要です）'));
  final heading = pdf.text(renderText('クローク 管理番号'));
  final event = pdf.text(renderText(eventName.isEmpty ? ' ' : eventName));
  final font = pdf.add(
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>',
  );
  final pagesId = pdf.reserve();
  final pages = <int>[];

  for (var start = 0; start < tags.length; start += cloakTagsPerPage) {
    await Future<void>.delayed(Duration.zero); // 枚数が多くても画面を止めない
    final group = tags.skip(start).take(cloakTagsPerPage).toList();
    final content = StringBuffer();
    final objects = StringBuffer(
      '/L1 ${itemLabel.id} 0 R /L2 ${stubLabel.id} 0 R /L3 ${heading.id} 0 R /L4 ${event.id} 0 R',
    );
    // 切り取り線
    final bottom = _pageHeight - _margin - _cardHeight * group.length;
    content.write('q 0.6 G 0.5 w [4 3] 0 d ');
    for (var i = 0; i <= group.length; i++) {
      final y = _n(_pageHeight - _margin - _cardHeight * i);
      content.write('${_n(_margin)} $y m ${_n(_pageWidth - _margin)} $y l S ');
    }
    for (var i = 0; i <= 2; i++) {
      final x = _n(_margin + _cardWidth * i);
      content.write('$x ${_n(bottom)} m $x ${_n(_pageHeight - _margin)} l S ');
    }
    content.writeln('Q');
    for (final (row, t) in group.indexed) {
      for (final use in CloakTagUse.values) {
        objects.write(' /Q$row${use.name} ${pdf.qr(t.url(use))} 0 R');
      }
      final y = _pageHeight - _margin - _cardHeight * (row + 1);
      _card(
        content,
        _margin,
        y,
        row,
        t,
        CloakTagUse.item,
        itemLabel,
        heading,
        event,
      );
      _card(
        content,
        _margin + _cardWidth,
        y,
        row,
        t,
        CloakTagUse.stub,
        stubLabel,
        heading,
        event,
      );
    }
    final stream = pdf.stream('', latin1.encode(content.toString()));
    pages.add(
      pdf.add(
        '<< /Type /Page /Parent $pagesId 0 R /MediaBox [0 0 ${_n(_pageWidth)} ${_n(_pageHeight)}] '
        '/Resources << /Font << /F1 $font 0 R >> /XObject << $objects >> >> /Contents $stream 0 R >>',
      ),
    );
  }
  pdf.set(
    pagesId,
    '<< /Type /Pages /Count ${pages.length} /Kids [${pages.map((p) => '$p 0 R').join(' ')}] >>',
  );
  // 印刷時に「実際のサイズ」を既定にする(縮小されるとQRが小さくなるため)
  return pdf.finish(
    pdf.add(
      '<< /Type /Catalog /Pages $pagesId 0 R /ViewerPreferences << /PrintScaling /None >> >>',
    ),
  );
}

void _card(
  StringBuffer out,
  double x,
  double y,
  int row,
  CloakPrintTag tag,
  CloakTagUse use,
  ({int id, double ratio}) label,
  ({int id, double ratio}) heading,
  ({int id, double ratio}) event,
) {
  const pad = 3 * _mm;
  final item = use == CloakTagUse.item;
  void image(
    String name,
    double ratio, {
    required double left,
    required double bottom,
    required double maxWidth,
    required double height,
  }) {
    final w = min(maxWidth, height * ratio);
    final h = w / ratio;
    out.writeln(
      'q ${_n(w)} 0 0 ${_n(h)} ${_n(left)} ${_n(bottom + (height - h) / 2)} cm /$name Do Q',
    );
  }

  // 帯: 預かり品取付用は黒地に白、お客様控えは白地に黒(ひと目で区別する)
  final top = y + _cardHeight - _bar - 1.5 * _mm;
  final rect =
      '${_n(x + pad)} ${_n(top)} ${_n(_cardWidth - pad * 2)} ${_n(_bar)} re';
  out.writeln(item ? 'q 0 g $rect f Q' : 'q 0 G 1 w $rect S Q');
  image(
    item ? 'L1' : 'L2',
    label.ratio,
    left: x + pad + 2 * _mm,
    bottom: top + 1.2 * _mm,
    maxWidth: _cardWidth - pad * 2 - 4 * _mm,
    height: _bar - 2.4 * _mm,
  );
  final qrBottom = top - _qrSide;
  out.writeln(
    'q ${_n(_qrSide)} 0 0 ${_n(_qrSide)} ${_n(x + pad)} ${_n(qrBottom)} cm /Q$row${use.name} Do Q',
  );
  final left = x + pad + _qrSide + 1 * _mm;
  final width = x + _cardWidth - pad - left;
  image(
    'L3',
    heading.ratio,
    left: left,
    bottom: top - 8 * _mm,
    maxWidth: width,
    height: 5 * _mm,
  );
  final size = min(76.0, width / (tag.tagNumber.length * 0.556));
  out.writeln(
    'BT /F1 ${_n(size)} Tf 0 g ${_n(left + (width - size * 0.556 * tag.tagNumber.length) / 2)} '
    '${_n(qrBottom + 11 * _mm)} Td (${tag.tagNumber}) Tj ET',
  );
  image(
    'L4',
    event.ratio,
    left: x + pad + 1 * _mm,
    bottom: y + 0.7 * _mm,
    maxWidth: _cardWidth - pad * 2 - 2 * _mm,
    height: 3.8 * _mm,
  );
}

/// 必要な機能だけの、小さなPDFの書き出し。
class _Pdf {
  final _objects = <List<int>>[];

  int reserve() {
    _objects.add(const []);
    return _objects.length;
  }

  void set(int id, String body) => _objects[id - 1] = latin1.encode(body);

  int add(String body) {
    final id = reserve();
    set(id, body);
    return id;
  }

  int stream(String dictionary, List<int> data) {
    final packed = const ZLibEncoder().encode(data);
    _objects.add([
      ...latin1.encode(
        '<< $dictionary /Filter /FlateDecode /Length ${packed.length} >>\nstream\n',
      ),
      ...packed,
      ...latin1.encode('\nendstream'),
    ]);
    return _objects.length;
  }

  ({int id, double ratio}) text(CloakTextBitmap b, {bool inverted = false}) => (
    id: stream(
      '/Type /XObject /Subtype /Image /Width ${b.width} /Height ${b.height} '
      '/ColorSpace /DeviceGray /BitsPerComponent 8${inverted ? ' /Decode [1 0]' : ''}',
      b.gray,
    ),
    ratio: b.width / b.height,
  );

  /// 余白を含めて1×1の大きさのQR。横に続く黒を1つの長方形にまとめる。
  int qr(String data) {
    final qr = _qr(data);
    final total = qr.moduleCount + _quiet * 2;
    final out = StringBuffer('0 g ');
    for (var row = 0; row < qr.moduleCount; row++) {
      for (var col = 0; col < qr.moduleCount; col++) {
        if (!qr.isDark(row, col)) continue;
        final from = col;
        while (col + 1 < qr.moduleCount && qr.isDark(row, col + 1)) {
          col++;
        }
        // 行の境目に白い線が出ないよう、わずかに重ねる
        out.write(
          '${from + _quiet} ${total - _quiet - row - 1} ${col - from + 1} 1.03 re ',
        );
      }
    }
    out.write('f');
    return stream(
      '/Type /XObject /Subtype /Form /BBox [0 0 $total $total] '
      '/Matrix [${1 / total} 0 0 ${1 / total} 0 0]',
      latin1.encode(out.toString()),
    );
  }

  Uint8List finish(int catalog) {
    final out = BytesBuilder()
      ..add(latin1.encode('%PDF-1.6\n%'))
      ..add([0xE2, 0xE3, 0xCF, 0xD3, 0x0A]);
    final offsets = <int>[];
    for (final (index, body) in _objects.indexed) {
      offsets.add(out.length);
      out
        ..add(latin1.encode('${index + 1} 0 obj\n'))
        ..add(body)
        ..add(latin1.encode('\nendobj\n'));
    }
    final xref = out.length;
    out.add(
      latin1.encode(
        'xref\n0 ${_objects.length + 1}\n0000000000 65535 f \n'
        '${offsets.map((o) => '${'$o'.padLeft(10, '0')} 00000 n \n').join()}'
        'trailer\n<< /Size ${_objects.length + 1} /Root $catalog 0 R >>\nstartxref\n$xref\n%%EOF\n',
      ),
    );
    return out.takeBytes();
  }
}
