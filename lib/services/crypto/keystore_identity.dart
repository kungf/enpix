import 'dart:convert';

/// Stable identity fields of a password-wrapped recovery keystore payload.
///
/// `vault_id` is stable across password changes; legacy payloads without it
/// fall back to comparing the password-wrapped salt + Master Key blobs.
class KeystoreIdentity {
  const KeystoreIdentity({
    this.vaultId,
    this.salt,
    this.wrappedMasterKey,
    this.malformed = false,
  });

  factory KeystoreIdentity.fromPayload(List<int> payload) {
    try {
      final decoded = jsonDecode(utf8.decode(payload, allowMalformed: false));
      if (decoded is! Map<String, dynamic>) {
        return const KeystoreIdentity(malformed: true);
      }
      final vaultIdRaw = decoded['vault_id'];
      final saltRaw = decoded['salt'];
      final wrappedRaw = decoded['wrapped_master_key'];
      return KeystoreIdentity(
        vaultId: vaultIdRaw is String && vaultIdRaw.trim().isNotEmpty
            ? vaultIdRaw.trim()
            : null,
        salt: saltRaw is String && saltRaw.isNotEmpty ? saltRaw : null,
        wrappedMasterKey:
            wrappedRaw is String && wrappedRaw.isNotEmpty ? wrappedRaw : null,
      );
    } on FormatException {
      return const KeystoreIdentity(malformed: true);
    }
  }

  final String? vaultId;
  final String? salt;
  final String? wrappedMasterKey;
  final bool malformed;

  /// Whether both payloads describe the same vault. Requires a stable
  /// `vault_id` match when both carry one; otherwise compares the wrapped
  /// key material exactly.
  bool matches(KeystoreIdentity other) {
    if (malformed || other.malformed) return false;
    final localSalt = salt;
    final localWrapped = wrappedMasterKey;
    final otherSalt = other.salt;
    final otherWrapped = other.wrappedMasterKey;
    if (localSalt == null ||
        localWrapped == null ||
        otherSalt == null ||
        otherWrapped == null) {
      return false;
    }
    if (vaultId != null && other.vaultId != null) {
      return vaultId == other.vaultId;
    }
    return localSalt == otherSalt && localWrapped == otherWrapped;
  }
}
