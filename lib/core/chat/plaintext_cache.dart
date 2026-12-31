import 'package:shared_preferences/shared_preferences.dart';

/// Персистентен кеш на декриптирани plaintexts.
/// Ключ: conversationId + messageId
class PlaintextCache {
  PlaintextCache._();
  static final instance = PlaintextCache._();

  static const _prefix = 'pt_';

  String _key(String conversationId, String messageId) =>
      '$_prefix${conversationId}_$messageId';

  Future<String?> get(String conversationId, String messageId) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_key(conversationId, messageId));
  }

  Future<void> set(
    String conversationId,
    String messageId,
    String plaintext,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key(conversationId, messageId), plaintext);
  }

  Future<void> clearConversation(String conversationId) async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys();
    final toRemove = keys.where(
      (k) => k.startsWith('$_prefix${conversationId}_'),
    );
    for (final k in toRemove) {
      await prefs.remove(k);
    }
  }
}
