import 'dart:convert';
import 'dart:typed_data';

import 'package:logging/logging.dart';

import '../crypto/credential_service.dart';
import '../crypto/crypto_service.dart';
import '../crypto/media_key_envelope.dart';
import '../storage/s3_service.dart';

/// Uploads an encrypted error report to the S3 debug directory.
///
/// The report is encrypted with a random DEK wrapped under the Master Key;
/// no plaintext metadata or filename hash is written. Only the user holding
/// the Master Key can decrypt it. Throws on failure — callers handle errors.
class BackupErrorReporter {
  BackupErrorReporter({
    required S3Service s3,
    required CredentialService credService,
    required CryptoService crypto,
  })  : _s3 = s3,
        _credService = credService,
        _crypto = crypto;

  final S3Service _s3;
  final CredentialService _credService;
  final CryptoService _crypto;
  final Logger _log = Logger('BackupErrorReporter');

  Future<void> upload({
    required List<String> errors,
    required int completed,
    required int failed,
    required int skipped,
  }) async {
    if (!_s3.isConfigured) {
      throw StateError('S3 未配置，无法上传错误报告');
    }
    final sessionKey = _credService.sessionMasterKey;
    if (sessionKey == null || !_credService.isSessionActive) {
      throw StateError('会话已锁定，请先解锁');
    }
    // Snapshot the live session buffer — SessionLock zeroes it in place on
    // endSession() while this upload awaits crypto.
    final masterKey = Uint8List.fromList(sessionKey);
    try {
      final now = DateTime.now();
      final ts =
          '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
          '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}'
          '_${now.millisecond.toString().padLeft(3, '0')}';
      final fileName = 'backup_errors_$ts.enc';
      final key = _s3.makeDebugKey(fileName);

      _log.info('Uploading encrypted error report to: $key');

      final report = {
        'v': 1,
        'timestamp': now.toIso8601String(),
        'completed': completed,
        'failed': failed,
        'skipped': skipped,
        'errors': errors,
      };
      final reportBytes = Uint8List.fromList(utf8.encode(jsonEncode(report)));
      try {
        final dek = _crypto.generateDek();
        final Uint8List encrypted;
        final Uint8List wrappedDek;
        try {
          encrypted = await _crypto.encrypt(
            reportBytes,
            dek,
            _crypto.generateNonce(),
          );
          wrappedDek = await wrapMediaDek(_crypto, dek, masterKey);
        } finally {
          _crypto.secureFree(dek);
        }

        await _s3.putObject(
          key,
          encrypted,
          metadata: {'dek': CryptoService.b64Encode(wrappedDek)},
          contentType: 'application/octet-stream',
        );
        _log.info('Encrypted error report uploaded successfully: $key');
      } finally {
        _crypto.secureFree(reportBytes);
      }
    } finally {
      _crypto.secureFree(masterKey);
    }
  }
}
