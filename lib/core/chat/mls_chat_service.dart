import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../auth/auth_service.dart';
import '../crypto/mls_key_package_service.dart';
import '../crypto/mls_secure_storage.dart';
import '../crypto/mls_service.dart';

/// MLS session + send/receive за един conversation.
class MlsChatService {
  MlsChatService._();
  static final instance = MlsChatService._();

  static final _db = Supabase.instance.client;

  String? get _myId => AuthService.currentUser?.id;

  Future<void> _ensureIdentityLoaded() async {
    if (MlsService.instance.isIdentityLoaded) return;

    try {
      final loaded = await MlsService.instance.loadIdentityFromStorage();
      if (loaded != null) return;
    } catch (e) {
      debugPrint('Criptivo: loadIdentity failed: $e');
    }

    final user = AuthService.currentUser;
    if (user == null) {
      throw StateError('Не си влязъл.');
    }

    try {
      await MlsService.instance.createIdentity(user.id);
      debugPrint('Criptivo: identity created on demand for ${user.id}');
    } catch (e) {
      throw StateError(
        'MLS identity не можа да се зареди или създаде. '
        'Рестартирай приложението. ($e)',
      );
    }
  }

  Future<bool> _tryLoadGroup(String conversationId) async {
    final existing = await MlsSecureStorage.loadGroupState(conversationId);
    if (existing == null || existing.isEmpty) return false;

    try {
      await MlsService.instance.ensureGroupLoaded(conversationId);
      return true;
    } catch (e) {
      debugPrint('Criptivo: group state corrupted, clearing: $e');
      await MlsSecureStorage.clearGroupState(conversationId);
      return false;
    }
  }

  Future<void> recoverFromCorruptedGroupState({
    required String conversationId,
    required String otherUserId,
  }) async {
    debugPrint(
      'Criptivo: recovering corrupted group state for $conversationId',
    );
    await MlsSecureStorage.clearGroupState(conversationId);
    await ensureSession(
      conversationId: conversationId,
      otherUserId: otherUserId,
    );
  }

  Future<void> ensureMlsSessionAsInitiator({
    required String conversationId,
    required String otherUserId,
  }) async {
    if (await _tryLoadGroup(conversationId)) return;

    await _ensureIdentityLoaded();

    final kp = await MlsKeyPackageService.instance.claimKeyPackage(otherUserId);
    if (kp == null) {
      throw StateError(
        'Няма наличен KeyPackage за този потребител. '
        'Другият трябва да е влязъл поне веднъж (C3 pool).',
      );
    }

    final dm = await MlsService.instance.createDm(
      conversationId: conversationId,
      theirKeyPackageB64: kp,
    );

    await _db
        .from('conversations')
        .update({'crypto_version': 'mls'})
        .eq('id', conversationId);

    await _db.from('messages').insert({
      'conversation_id': conversationId,
      'sender_id': _myId,
      'ciphertext': dm.welcomeB64,
      'nonce': '',
      'crypto_version': 'mls',
      'message_type': 'mls_welcome',
      'is_deleted': false,
    });

    await _db.from('messages').insert({
      'conversation_id': conversationId,
      'sender_id': _myId,
      'ciphertext': dm.commitB64,
      'nonce': '',
      'crypto_version': 'mls',
      'message_type': 'mls_commit',
      'is_deleted': false,
    });

    debugPrint('Criptivo: MLS session created $conversationId');
  }

  Future<bool> ensureMlsSessionAsResponder({
    required String conversationId,
  }) async {
    if (await _tryLoadGroup(conversationId)) return true;

    await _ensureIdentityLoaded();

    final welcomeRow = await _db
        .from('messages')
        .select('id, ciphertext')
        .eq('conversation_id', conversationId)
        .eq('message_type', 'mls_welcome')
        .order('created_at')
        .limit(1)
        .maybeSingle();

    if (welcomeRow == null) {
      return false;
    }

    try {
      await MlsService.instance.joinDm(
        conversationId: conversationId,
        welcomeB64: welcomeRow['ciphertext'] as String,
      );
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('No matching key package') ||
          msg.contains('StagedWelcome')) {
        debugPrint(
          'Criptivo: Welcome не е валиден за текущата identity, ще се създаде нова сесия',
        );
        return false;
      }
      debugPrint('Criptivo: joinDm failed: $e');
      return false;
    }

    final commits = await _db
        .from('messages')
        .select('ciphertext')
        .eq('conversation_id', conversationId)
        .eq('message_type', 'mls_commit')
        .order('created_at');

    for (final row in commits) {
      try {
        await MlsService.instance.process(
          conversationId: conversationId,
          messageB64: row['ciphertext'] as String,
        );
      } catch (e) {
        debugPrint('Criptivo: commit process skip: $e');
      }
    }

    debugPrint('Criptivo: MLS session joined $conversationId');
    return true;
  }

  Future<void> ensureSession({
    required String conversationId,
    required String otherUserId,
  }) async {
    final myId = _myId;
    if (myId == null) throw StateError('Не си влязъл.');

    final conv = await _db
        .from('conversations')
        .select('crypto_version, participant_1, participant_2')
        .eq('id', conversationId)
        .maybeSingle();

    if (conv == null) throw StateError('Разговорът не съществува.');

    if (await _tryLoadGroup(conversationId)) return;

    final joined = await ensureMlsSessionAsResponder(
      conversationId: conversationId,
    );
    if (joined) return;

    await ensureMlsSessionAsInitiator(
      conversationId: conversationId,
      otherUserId: otherUserId,
    );
  }

  Future<Map<String, dynamic>> sendMlsMessage({
    required String conversationId,
    required String plaintext,
  }) async {
    final myId = _myId;
    if (myId == null) throw StateError('Не си влязъл.');

    await _ensureIdentityLoaded();

    try {
      await MlsService.instance.ensureGroupLoaded(conversationId);
    } catch (_) {}

    final enc = await MlsService.instance.encrypt(
      conversationId: conversationId,
      plaintext: plaintext,
    );

    final inserted = await _db
        .from('messages')
        .insert({
          'conversation_id': conversationId,
          'sender_id': myId,
          'ciphertext': enc.ciphertextB64,
          'nonce': '',
          'crypto_version': 'mls',
          'message_type': 'mls_application',
          'is_deleted': false,
        })
        .select(
          'id, sender_id, ciphertext, nonce, created_at, read_at, expires_at, crypto_version, message_type',
        )
        .single();

    await _db
        .from('conversations')
        .update({
          'last_message_at': DateTime.now().toUtc().toIso8601String(),
          'crypto_version': 'mls',
        })
        .eq('id', conversationId);

    return Map<String, dynamic>.from(inserted);
  }

  Future<String?> decryptRow(Map<String, dynamic> row) async {
    final type = row['message_type'] as String? ?? 'text';
    final version = row['crypto_version'] as String? ?? 'x25519';

    if (version != 'mls') return null;

    if (type == 'mls_welcome' || type == 'mls_commit') {
      return null;
    }

    final conversationId = row['conversation_id'] as String?;
    final cid = conversationId ?? row['_conversation_id'] as String?;
    if (cid == null) return null;

    await _ensureIdentityLoaded();

    // Винаги се опитвай да възстановиш сесията преди decrypt
    try {
      final otherUserId = await _getOtherUserId(cid);
      if (otherUserId != null) {
        await ensureSession(conversationId: cid, otherUserId: otherUserId);
      }
    } catch (e) {
      debugPrint('Criptivo: ensureSession before decrypt failed: $e');
    }

    try {
      try {
        await MlsService.instance.ensureGroupLoaded(cid);
      } catch (_) {}

      final result = await MlsService.instance.process(
        conversationId: cid,
        messageB64: row['ciphertext'] as String,
      );

      if (result is MlsApplicationMessage) {
        return result.plaintext;
      }

      return null;
    } on MlsServiceException catch (e) {
      final msg = e.toString();
      if (msg.contains('forward secrecy') ||
          msg.contains('too old') ||
          msg.contains('signature failed') ||
          msg.contains('Group not found') ||
          msg.contains('No saved MLS group') ||
          msg.contains('Message group ID differs') ||
          msg.contains('MAC') ||
          msg.contains('authentication') ||
          msg.contains('автентикация')) {
        return null;
      }
      debugPrint('decryptRow error: $e');
      return null;
    } catch (e) {
      debugPrint('decryptRow unexpected error: $e');
      return null;
    }
  }

  Future<String?> _getOtherUserId(String conversationId) async {
    final myId = _myId;
    if (myId == null) return null;

    final conv = await _db
        .from('conversations')
        .select('participant_1, participant_2')
        .eq('id', conversationId)
        .maybeSingle();

    if (conv == null) return null;

    final p1 = conv['participant_1'] as String?;
    final p2 = conv['participant_2'] as String?;

    if (p1 == myId) return p2;
    if (p2 == myId) return p1;
    return null;
  }
}
