final _pending = <String, String>{};
String? readWalkIn(String key) => _pending[key];
void saveWalkIn(String key, String value) {
  _pending[key] = value;
}

void clearWalkIn(String key) {
  _pending.remove(key);
}
