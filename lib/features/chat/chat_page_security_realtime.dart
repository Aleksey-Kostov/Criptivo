part of 'chat_page.dart';

extension _ChatPageSecurityRealtime on _ChatPageState {
  Future<void> _showSafetyNumber() async {
    final theirKey = _theirPublicKey;

    if (theirKey == null || theirKey.isEmpty) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Липсва public key на събеседника')),
      );
      return;
    }

    final myPublicKey = await KeyManager.getPublicKeyBase64();

    if (!mounted) return;

    if (myPublicKey == null || myPublicKey.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Липсва твоят public key')));
      return;
    }

    try {
      final number = await SafetyNumber.generate(
        myPublicKeyBase64: myPublicKey,
        theirPublicKeyBase64: theirKey,
      );

      final formatted = SafetyNumber.format(number);

      if (!mounted) return;

      if (_theirPublicKey != theirKey) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Ключът на събеседника се промени. Опитай отново.'),
          ),
        );
        return;
      }

      showModalBottomSheet<void>(
        context: context,
        backgroundColor: CriptivoColors.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        isScrollControlled: true,
        builder: (sheetContext) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: CriptivoColors.neon.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 20),
                const Text(
                  'Safety Number',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: CriptivoColors.neon,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'с $_otherName',
                  style: const TextStyle(
                    color: CriptivoColors.textSecondary,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 20),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: CriptivoColors.surfaceLight,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: CriptivoColors.neon.withValues(alpha: 0.2),
                    ),
                  ),
                  child: const Text(
                    'Сравни този номер с номера на другия човек '
                    '(на живо, по телефона или лично). '
                    'Съвпадението помага да потвърдите, че използвате '
                    'едни и същи публични ключове. Само показването на '
                    'номера не потвърждава самоличността.',
                    style: TextStyle(
                      color: CriptivoColors.textSecondary,
                      fontSize: 13,
                      height: 1.45,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 24),
                SelectableText(
                  formatted,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 17,
                    letterSpacing: 1.1,
                    height: 1.55,
                    color: CriptivoColors.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: formatted));

                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Safety Number копиран'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('Копирай номера'),
                  ),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => Navigator.pop(sheetContext),
                  child: const Text('Затвори'),
                ),
              ],
            ),
          );
        },
      );
    } catch (e) {
      debugPrint('Safety Number generation failed: $e');

      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Safety Number не можа да бъде генериран.'),
        ),
      );
    }
  }

  // ── Realtime + Polling ───────────────────────

  void _subscribeToMessages() {
    _channel?.unsubscribe();

    _channel = Supabase.instance.client
        .channel('messages:${widget.conversationId}')
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'messages',
          callback: (payload) async {
            final row = Map<String, dynamic>.from(payload.newRecord);

            if (row.isEmpty) return;
            if (row['conversation_id'] != widget.conversationId) return;

            final id = row['id'];
            final senderId = row['sender_id'];

            if (id == null || senderId == null) return;

            final expectedPeerId = _otherUserId;
            if (expectedPeerId == null || senderId != expectedPeerId) return;

            if (_messages.any((m) => m['id'] == id)) return;

            final myId = AuthService.currentUser?.id;
            if (myId == null || senderId == myId) return;

            final ciphertext = row['ciphertext'];
            final nonce = row['nonce'];
            final version = row['crypto_version'] as String? ?? 'x25519';
            final type = row['message_type'] as String? ?? 'text';

            if (ciphertext is! String || ciphertext.isEmpty) {
              debugPrint('Ignoring message with invalid payload: $id');
              return;
            }

            // MLS control messages: process, don't show in UI
            if (version == 'mls' &&
                (type == 'mls_welcome' || type == 'mls_commit')) {
              try {
                final oid = _otherUserId;
                if (oid != null && oid.isNotEmpty) {
                  await MlsChatService.instance.ensureSession(
                    conversationId: widget.conversationId,
                    otherUserId: oid,
                  );
                }
                if (type == 'mls_commit') {
                  await MlsService.instance.process(
                    conversationId: widget.conversationId,
                    messageB64: ciphertext,
                  );
                }
              } catch (e) {
                debugPrint('MLS control message handling: $e');
              }
              return;
            }

            if (version != 'mls') {
              if (nonce is! String || nonce.isEmpty) {
                debugPrint('Ignoring message with invalid nonce: $id');
                return;
              }
            }

            // Преди декриптиране на MLS application съобщение осигури сесията
            if (version == 'mls' && type == 'mls_application') {
              try {
                final oid = _otherUserId;
                if (oid != null && oid.isNotEmpty) {
                  await MlsChatService.instance.ensureSession(
                    conversationId: widget.conversationId,
                    otherUserId: oid,
                  );
                }
              } catch (e) {
                debugPrint('Failed to ensure session before decrypt: $e');
              }
            }

            String plaintext;
            final idStr = id.toString();

            // Кеш (памет + диск)
            final cached = await _getCachedPlaintext(idStr);
            if (cached != null) {
              plaintext = cached;
            } else {
              try {
                await _refreshTheirPublicKey();

                if (!mounted) return;

                final theirKey = _theirPublicKey;

                if (theirKey == null || theirKey.isEmpty) {
                  plaintext = '[липсва ключ]';
                } else {
                  final p = await ChatService.decryptMessage(
                    conversationId: widget.conversationId,
                    row: row,
                    theirPublicKeyBase64: theirKey,
                  );
                  plaintext = p ?? '';
                  if (plaintext.isEmpty) plaintext = '[празно съобщение]';
                  if (!mounted) return;
                  if (_theirPublicKey != theirKey) return;

                  if (plaintext.isNotEmpty && !plaintext.startsWith('[')) {
                    await _cachePlaintext(idStr, plaintext);
                  }
                }
              } catch (e) {
                final msg = e.toString();
                if (msg.contains('Message group ID differs') &&
                    !_recoveryAttempted) {
                  _recoveryAttempted = true;
                  final oid = _otherUserId;
                  if (oid != null && oid.isNotEmpty) {
                    try {
                      await MlsChatService.instance
                          .recoverFromCorruptedGroupState(
                            conversationId: widget.conversationId,
                            otherUserId: oid,
                          );
                      plaintext = '[сесията е възстановена — опитай отново]';
                    } catch (recoveryError) {
                      debugPrint('Recovery failed: $recoveryError');
                      plaintext = '[не може да се декриптира]';
                    }
                  } else {
                    plaintext = '[не може да се декриптира]';
                  }
                } else if (msg.contains('Message group ID differs')) {
                  plaintext = '[не може да се декриптира]';
                } else if (msg.contains('forward secrecy') ||
                    msg.contains('too old') ||
                    msg.contains('Generation is too old') ||
                    msg.contains('signature failed') ||
                    msg.contains('Verifying the signature failed')) {
                  plaintext = '[старо съобщение]';
                  await _cachePlaintext(idStr, plaintext);
                } else {
                  plaintext = '[не може да се декриптира]';
                  if (!msg.contains('Group not found')) {
                    debugPrint('Realtime decrypt error: $e');
                  }
                }
              }
            }

            if (!mounted) return;
            if (_messages.any((m) => m['id'] == id)) return;

            final msg = _messageFromPlaintext(row, plaintext, false);

            _safeSetState(() => _messages.add(msg));

            await _rememberPreview(
              plaintext: plaintext,
              isMe: false,
              messageId: idStr,
              createdAt: row['created_at'],
            );

            if (!mounted) return;

            _scrollHelper.onIncomingMessage();

            try {
              await ChatService.markMessagesAsRead(widget.conversationId);
            } catch (e) {
              debugPrint('Mark incoming message as read failed: $e');
            }
          },
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'messages',
          callback: (payload) {
            final row = Map<String, dynamic>.from(payload.newRecord);

            if (row['conversation_id'] != widget.conversationId) return;

            final id = row['id'];
            final readAt = row['read_at'];

            if (id == null || readAt == null) return;

            final i = _messages.indexWhere((m) => m['id'] == id);

            if (i == -1 || !mounted) return;

            _safeSetState(() {
              _messages[i] = {..._messages[i], 'read_at': readAt};
            });
          },
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'message_reactions',
          callback: (payload) async {
            final row = payload.newRecord.isNotEmpty
                ? payload.newRecord
                : payload.oldRecord;

            final messageId = row['message_id'] as String?;

            if (messageId == null) return;
            if (!_messages.any((m) => m['id'] == messageId)) return;

            try {
              await _refreshReactionsForMessage(messageId);
            } catch (e) {
              debugPrint('Realtime reaction refresh failed: $e');
            }
          },
        )
        .subscribe((status, [err]) {
          debugPrint('Realtime status: $status err: $err');
        });
  }

  void _startPollFallback() {
    _pollTimer?.cancel();

    _pollTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      if (!mounted) return;

      if (!_loading && !_sending && !_uploadingMedia) {
        _loadMessagesQuiet();
      }
    });
  }

  Future<String> _decryptRow(Map<String, dynamic> row, String theirKey) async {
    final version = row['crypto_version'] as String? ?? 'x25519';
    final type = row['message_type'] as String? ?? 'text';

    if (version == 'mls' && (type == 'mls_welcome' || type == 'mls_commit')) {
      return '';
    }

    final p = await ChatService.decryptMessage(
      conversationId: widget.conversationId,
      row: row,
      theirPublicKeyBase64: theirKey,
    );
    return p ?? '';
  }

  Future<void> _loadMessagesQuiet() async {
    try {
      if (_theirPublicKey == null || _theirPublicKey!.isEmpty) {
        await _refreshTheirPublicKey();
      }

      if (!mounted) return;

      final theirKey = _theirPublicKey;
      if (theirKey == null || theirKey.isEmpty) return;

      final rows = await ChatService.getMessages(widget.conversationId);
      final myId = AuthService.currentUser?.id;
      final decrypted = <Map<String, dynamic>>[];

      for (final row in rows) {
        if (!mounted) return;

        final id = row['id']?.toString();
        final version = row['crypto_version'] as String? ?? 'x25519';
        final type = row['message_type'] as String? ?? 'text';

        if (version == 'mls' &&
            (type == 'mls_welcome' || type == 'mls_commit')) {
          continue;
        }

        final isMe = row['sender_id'] == myId;
        String plaintext;

        // Използвай кеш ако има
        if (id != null) {
          final cached = await _getCachedPlaintext(id);
          if (cached != null) {
            plaintext = cached;
          } else {
            try {
              plaintext = await _decryptRow(row, theirKey);
              if (plaintext.isEmpty) plaintext = '[празно съобщение]';
              if (plaintext.isNotEmpty && !plaintext.startsWith('[')) {
                await _cachePlaintext(id, plaintext);
              }
            } catch (e) {
              final msg = e.toString();
              if (msg.contains('Message group ID differs') &&
                  !_recoveryAttempted) {
                _recoveryAttempted = true;
                final oid = _otherUserId;
                if (oid != null && oid.isNotEmpty) {
                  try {
                    await MlsChatService.instance
                        .recoverFromCorruptedGroupState(
                          conversationId: widget.conversationId,
                          otherUserId: oid,
                        );
                    plaintext = '[сесията е възстановена]';
                  } catch (recoveryError) {
                    debugPrint('Quiet recovery failed: $recoveryError');
                    plaintext = '[не може да се декриптира]';
                  }
                } else {
                  plaintext = '[не може да се декриптира]';
                }
              } else if (msg.contains('Message group ID differs')) {
                plaintext = '[не може да се декриптира]';
              } else if (msg.contains('forward secrecy') ||
                  msg.contains('too old') ||
                  msg.contains('Generation is too old') ||
                  msg.contains('signature failed') ||
                  msg.contains('Verifying the signature failed')) {
                plaintext = '[старо съобщение]';
                await _cachePlaintext(id, plaintext);
              } else {
                plaintext = '[не може да се декриптира]';
                if (!msg.contains('Group not found')) {
                  debugPrint('Quiet poll decrypt error: $e');
                }
              }
            }
          }
        } else {
          plaintext = '[невалидно id]';
        }

        decrypted.add(_messageFromPlaintext(row, plaintext, isMe));
      }

      if (!mounted) return;

      if (_theirPublicKey != theirKey) return;

      await _attachReactions(decrypted);

      if (!mounted) return;

      final grew = decrypted.length > _messages.length;
      final changed =
          decrypted.length != _messages.length || !_sameReadState(decrypted);

      if (changed) {
        _safeSetState(() => _messages = decrypted);

        if (decrypted.isNotEmpty) {
          final last = decrypted.last;

          await _rememberPreview(
            plaintext:
                last['plaintext_raw'] as String? ??
                last['text'] as String? ??
                '',
            isMe: last['is_me'] == true,
            messageId: last['id']?.toString(),
            createdAt: last['created_at'],
          );
        }

        if (!mounted) return;

        if (grew) {
          _scrollHelper.onIncomingMessage();
        }
      }
    } catch (e) {
      debugPrint('Poll error: $e');
    }
  }

  bool _sameReadState(List<Map<String, dynamic>> next) {
    if (next.length != _messages.length) return false;

    for (var i = 0; i < next.length; i++) {
      if (next[i]['id'] != _messages[i]['id']) return false;
      if (next[i]['read_at'] != _messages[i]['read_at']) return false;
    }

    return true;
  }

  Future<void> _loadMessages() async {
    if (!mounted) return;

    _safeSetState(() {
      _loading = true;
      _error = null;
    });

    try {
      if (_theirPublicKey == null || _theirPublicKey!.isEmpty) {
        await _refreshTheirPublicKey();
      }

      if (!mounted) return;

      final theirKey = _theirPublicKey;
      if (theirKey == null || theirKey.isEmpty) {
        throw StateError('The peer public key is unavailable.');
      }

      final rows = await ChatService.getMessages(widget.conversationId);
      final myId = AuthService.currentUser?.id;
      final decrypted = <Map<String, dynamic>>[];

      for (final row in rows) {
        if (!mounted) return;

        final id = row['id']?.toString();
        final version = row['crypto_version'] as String? ?? 'x25519';
        final type = row['message_type'] as String? ?? 'text';

        if (version == 'mls' &&
            (type == 'mls_welcome' || type == 'mls_commit')) {
          continue;
        }

        final isMe = row['sender_id'] == myId;
        String plaintext;

        if (id != null) {
          final cached = await _getCachedPlaintext(id);
          if (cached != null) {
            plaintext = cached;
          } else {
            try {
              plaintext = await _decryptRow(row, theirKey);
              if (plaintext.isEmpty) plaintext = '[празно съобщение]';
              if (plaintext.isNotEmpty && !plaintext.startsWith('[')) {
                await _cachePlaintext(id, plaintext);
              }
            } catch (e) {
              final msg = e.toString();
              if (msg.contains('Message group ID differs') &&
                  !_recoveryAttempted) {
                _recoveryAttempted = true;
                final oid = _otherUserId;
                if (oid != null && oid.isNotEmpty) {
                  try {
                    await MlsChatService.instance
                        .recoverFromCorruptedGroupState(
                          conversationId: widget.conversationId,
                          otherUserId: oid,
                        );
                    plaintext = '[сесията е възстановена]';
                  } catch (recoveryError) {
                    debugPrint('Load recovery failed: $recoveryError');
                    plaintext = '[не може да се декриптира]';
                  }
                } else {
                  plaintext = '[не може да се декриптира]';
                }
              } else if (msg.contains('Message group ID differs')) {
                plaintext = '[не може да се декриптира]';
              } else if (msg.contains('forward secrecy') ||
                  msg.contains('too old') ||
                  msg.contains('signature failed') ||
                  msg.contains('Verifying the signature failed')) {
                plaintext = '[старо съобщение]';
                await _cachePlaintext(id, plaintext);
              } else {
                plaintext = '[не може да се декриптира]';
                if (!msg.contains('Group not found')) {
                  debugPrint('Decrypt error: $e');
                }
              }
            }
          }
        } else {
          plaintext = '[невалидно id]';
        }

        decrypted.add(_messageFromPlaintext(row, plaintext, isMe));
      }

      if (!mounted) return;

      if (_theirPublicKey != theirKey) {
        throw StateError(
          'The peer public key changed while messages were loading.',
        );
      }

      await _attachReactions(decrypted);

      if (!mounted) return;

      _safeSetState(() {
        _messages = decrypted;
        _loading = false;
      });

      if (decrypted.isNotEmpty) {
        final last = decrypted.last;
        final raw =
            last['plaintext_raw'] as String? ?? last['text'] as String? ?? '';

        await _rememberPreview(
          plaintext: raw,
          isMe: last['is_me'] == true,
          messageId: last['id']?.toString(),
          createdAt: last['created_at'],
        );
      }

      if (!mounted) return;

      _scrollHelper.scrollToBottom();
    } catch (e) {
      if (!mounted) return;

      _safeSetState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }
}
