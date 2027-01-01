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

  /// Увери се, че MLS identity е заредена в Rust runtime.
  /// Ако няма в storage — опитва да създаде нова.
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

  /// Безопасно зареждане на group. Ако state-ът е повреден — изчиства го.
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

  /// Изчиства повредения group state и се опитва да възстанови сесията.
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

  /// Alice: claim KP → createDm → запис welcome като системно съобщение.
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

  /// Bob: намира welcome, joinDm, process commit ако има.
  Future<void> ensureMlsSessionAsResponder({
    required String conversationId,
  }) async {
    if (await _tryLoadGroup(conversationId)) return;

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
      throw StateError('Няма MLS Welcome за този разговор.');
    }

    try {
      await MlsService.instance.joinDm(
        conversationId: conversationId,
        welcomeB64: welcomeRow['ciphertext'] as String,
      );
    } catch (e) {
      debugPrint('Criptivo: joinDm failed: $e');
      throw StateError('Неуспешно възстановяване на MLS сесията.');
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
  }

  /// При отваряне на чат: local state → join ако има welcome → иначе create.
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

    final welcomeRow = await _db
        .from('messages')
        .select('id')
        .eq('conversation_id', conversationId)
        .eq('message_type', 'mls_welcome')
        .order('created_at')
        .limit(1)
        .maybeSingle();

    if (welcomeRow != null) {
      await ensureMlsSessionAsResponder(conversationId: conversationId);
      return;
    }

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

    // Опитай да заредиш групата. Ако не успее — ensureSession ще я създаде/възстанови.
    try {
      await MlsService.instance.ensureGroupLoaded(conversationId);
    } catch (_) {
      // Group не е заредена — нека ensureSession се погрижи
    }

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

  /// Decrypt един ред. Връща plaintext или null за welcome/commit / грешка.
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

    try {
      // Опитай да заредиш групата, ако не е заредена
      try {
        await MlsService.instance.ensureGroupLoaded(cid);
      } catch (_) {
        // Игнорираме — process ще хвърли ако няма group
      }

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
          msg.contains('Message group ID differs')) {
        return null;
      }
      debugPrint('decryptRow error: $e');
      return null;
    } catch (e) {
      debugPrint('decryptRow unexpected error: $e');
      return null;
    }
  }
}
