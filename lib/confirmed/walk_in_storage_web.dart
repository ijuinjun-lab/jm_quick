import 'package:web/web.dart' as web;

// 未確定操作だけをタブ内に保存。再読込で同一操作を復元し、成功時に削除する。
String? readWalkIn(String key) => web.window.sessionStorage.getItem(key);
void saveWalkIn(String key, String value) =>
    web.window.sessionStorage.setItem(key, value);
void clearWalkIn(String key) => web.window.sessionStorage.removeItem(key);
