import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// One storage configuration for the PIN, activation and biometric settings.
const credentialStorage = FlutterSecureStorage(
  aOptions: AndroidOptions(
    keyCipherAlgorithm:
        KeyCipherAlgorithm.RSA_ECB_OAEPwithSHA_256andMGF1Padding,
    storageCipherAlgorithm: StorageCipherAlgorithm.AES_GCM_NoPadding,
    migrateOnAlgorithmChange: false,
    resetOnError: false,
  ),
);
