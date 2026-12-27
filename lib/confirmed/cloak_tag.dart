// クローク番号札のQRの判定(純粋関数)。形式の正本は functions/confirmed/cloak_tags.js:
//   {アプリのURL}/cloak-tag?e={eventId}&n={管理番号}&u={用途}&k={照合コード}
// ここでの判定は案内のため。発行済みか・用途が正しいか・改ざんされていないかは、サーバーが照合コードで検証する。

import 'qr_scanner.dart';

/// 番号札の用途。1つの番号に2枚あり、番号は同じでQRは違う。
enum CloakTagUse {
  item('預かり品取付用'),
  stub('お客様控え');

  const CloakTagUse(this.label);
  final String label;
}

/// 番号札1枚。[code]は、QRで読んだ場合だけ入る(手入力ではnull)。
typedef CloakTag = ({String tagNumber, String? code});

sealed class CloakScan {
  const CloakScan();
}

class CloakPersonScan extends CloakScan {
  const CloakPersonScan(this.qr);
  final ScannedReceptionQr qr;
}

class CloakTagScan extends CloakScan {
  const CloakTagScan(this.eventId, this.use, this.tag);
  final String eventId;
  final CloakTagUse use;
  final CloakTag tag;
}

/// 参加者のQRでも番号札のQRでもない(または壊れている)。
class CloakUnknownScan extends CloakScan {
  const CloakUnknownScan();
}

CloakScan parseCloakScan(String raw, {String? expectedHost}) {
  final person = parseReceptionQrPayload(raw, expectedHost: expectedHost).value;
  if (person != null) return CloakPersonScan(person);
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      !(uri.isScheme('https') || uri.isScheme('http')) ||
      uri.path != '/cloak-tag' ||
      (expectedHost != null &&
          uri.host.toLowerCase() != expectedHost.toLowerCase())) {
    return const CloakUnknownScan();
  }
  final Map<String, String> q;
  try {
    q = uri.queryParameters;
  } on FormatException {
    return const CloakUnknownScan();
  }
  final event = q['e'] ?? '', number = q['n'] ?? '', code = q['k'] ?? '';
  final use = CloakTagUse.values.asNameMap()[q['u']];
  if (event.isEmpty ||
      use == null ||
      !RegExp(r'^\d{3,4}$').hasMatch(number) ||
      code.isEmpty ||
      code.length > 100) {
    return const CloakUnknownScan();
  }
  return CloakTagScan(event, use, (tagNumber: number, code: code));
}

/// 番号札の表記(3桁以上)。数字でなければそのまま返す(サーバーが拒否する)。
String cloakTagLabel(String text) {
  final t = String.fromCharCodes(
    text.trim().runes.map((c) => c >= 0xff10 && c <= 0xff19 ? c - 0xfee0 : c),
  );
  return RegExp(r'^\d+$').hasMatch(t)
      ? t.replaceFirst(RegExp(r'^0+(?=\d)'), '').padLeft(3, '0')
      : t;
}
