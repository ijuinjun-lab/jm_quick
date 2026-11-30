// JM Quick 受付QRの解析専用Web Worker(画面の操作を止めないよう、jsQRをメインスレッドの外で実行する)。
// 受け取るのは縮小済みの画像(RGBA)だけで、結果のQR文字列を返すだけ。保存・送信・ログ出力はしない。
// jsQR本体は同じフォルダの jsqr.min.js(同一origin配信。外部CDNは使わない)。
'use strict';
var ready = false;
try {
  importScripts('jsqr.min.js');
  ready = typeof self.jsQR === 'function';
} catch (error) {
  ready = false;
}
self.postMessage({type: 'ready', ok: ready});
self.onmessage = function (event) {
  var message = event.data || {};
  if (message.type !== 'decode') return;
  var text = null;
  if (ready) {
    try {
      // 受付QRは白地に黒。反転した画像の解析(inversionAttempts)は省略して負荷を半分にする。
      var result = self.jsQR(new Uint8ClampedArray(message.buffer), message.width, message.height, {inversionAttempts: 'dontInvert'});
      text = result && typeof result.data === 'string' ? result.data : null;
    } catch (error) {
      text = null;
    }
  }
  self.postMessage({type: 'result', id: message.id, text: text});
};
