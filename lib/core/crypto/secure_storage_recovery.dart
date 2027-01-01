import 'dart:io';

import 'package:flutter/foundation.dart';

/// Възстановяване на повредено flutter_secure_storage (основно на Windows).
class SecureStorageRecovery {
  static Future<void> tryRecover() async {
    if (!Platform.isWindows) return;

    try {
      final appData = Platform.environment['APPDATA'];
      if (appData == null) return;

      final file = File(
        '$appData\\com.example\\criptivo\\flutter_secure_storage.dat',
      );
      if (await file.exists()) {
        await file.delete();
        debugPrint('Criptivo: deleted corrupt flutter_secure_storage.dat');
      }
    } catch (e) {
      debugPrint('Criptivo: secure storage recovery failed: $e');
    }
  }
}
