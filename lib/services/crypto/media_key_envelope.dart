import 'dart:typed_data';

import 'package:enpix/services/crypto/crypto_service.dart';

/// Authenticated format marker for wrapped media keys written by current
/// clients. Legacy objects wrap a raw 32-byte DEK.
///
/// Because the marker lives inside the master-key-wrapped plaintext, an S3
/// provider cannot strip `x-amz-meta-encmeta` from a new object and make the
/// reader fall back to attacker-controlled plaintext metadata.
const int kMediaKeyEnvelopeVersion = 2;

const int _mediaDekLength = 32;
const int _envelopedDekLength = _mediaDekLength + 1;

class UnwrappedMediaKey {
  const UnwrappedMediaKey({required this.dek, required this.isVersioned});

  /// Caller owns this buffer and must zero it with [CryptoService.secureFree].
  final Uint8List dek;

  /// True when the wrapped key carried the versioned format marker.
  final bool isVersioned;
}

/// Wraps [dek] with the versioned media-key envelope under [masterKey].
Future<Uint8List> wrapMediaDek(
  CryptoService crypto,
  Uint8List dek,
  Uint8List masterKey,
) async {
  if (dek.length != _mediaDekLength) {
    throw ArgumentError.value(dek.length, 'dek', 'DEK must be 32 bytes');
  }
  final payload = Uint8List(_envelopedDekLength);
  payload[0] = kMediaKeyEnvelopeVersion;
  payload.setAll(1, dek);
  try {
    return await crypto.wrapKey(payload, masterKey);
  } finally {
    crypto.secureFree(payload);
  }
}

/// Unwraps a legacy (raw DEK) or versioned media key.
///
/// Throws [FormatException] for unknown formats and crypto exceptions for a
/// wrong master key or tampered wrapped key.
Future<UnwrappedMediaKey> unwrapMediaDek(
  CryptoService crypto,
  Uint8List wrapped,
  Uint8List masterKey,
) async {
  final raw = await crypto.unwrapKey(wrapped, masterKey);
  if (raw.length == _mediaDekLength) {
    return UnwrappedMediaKey(dek: raw, isVersioned: false);
  }
  if (raw.length == _envelopedDekLength && raw[0] == kMediaKeyEnvelopeVersion) {
    final dek = Uint8List.fromList(raw.sublist(1));
    crypto.secureFree(raw);
    return UnwrappedMediaKey(dek: dek, isVersioned: true);
  }
  crypto.secureFree(raw);
  throw const FormatException('Unsupported wrapped media key format');
}

/// Base64 convenience wrapper for S3 metadata values.
Future<UnwrappedMediaKey> unwrapMediaDekFromBase64(
  CryptoService crypto,
  String wrappedB64,
  Uint8List masterKey,
) {
  final wrapped = CryptoService.b64Decode(wrappedB64);
  return unwrapMediaDek(crypto, wrapped, masterKey);
}
