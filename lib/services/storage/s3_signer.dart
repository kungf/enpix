import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import '../../domain/entities/storage_config.dart';

/// Builds AWS Signature V4 headers for S3 requests using a given addressing
/// host (endpoint host for path-style, bucket.endpoint host otherwise).
class S3Signer {
  const S3Signer._();

  /// Signs a request whose [encodedPath] and [canonicalQuery] are already
  /// RFC 3986 percent-encoded with [encodePath] / [canonicalizeQueryParams].
  static Options sign({
    required StorageConfig config,
    required String method,
    required String encodedPath,
    String canonicalQuery = '',
    required String host,
    Map<String, String>? headers,
    String? payloadHash,
  }) {
    final now = DateTime.now().toUtc();
    final amzDate = _fmt(now);
    final dateStamp =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
    const service = 's3';
    final region = config.region.isNotEmpty ? config.region : 'default';
    final contentSha256 = payloadHash ?? 'UNSIGNED-PAYLOAD';

    // Canonical headers: lower-case names, sorted lexicographically by the
    // lower-case name (SigV4 canonical ordering).
    final signedHdrs = <String, String>{'host': host};
    if (headers != null) {
      for (final entry in headers.entries) {
        signedHdrs[entry.key.toLowerCase()] = entry.value;
      }
    }
    signedHdrs['x-amz-content-sha256'] = contentSha256;
    signedHdrs['x-amz-date'] = amzDate;

    final sortedKeys = signedHdrs.keys.toList()..sort();
    final canonicalHeaders =
        sortedKeys.map((k) => '$k:${signedHdrs[k]!.trim()}').join('\n');
    final signedHeadersStr = sortedKeys.join(';');

    final canonicalRequest = [
      method,
      encodedPath,
      canonicalQuery,
      '$canonicalHeaders\n',
      signedHeadersStr,
      contentSha256,
    ].join('\n');

    // String to sign
    const algorithm = 'AWS4-HMAC-SHA256';
    final credentialScope = '$dateStamp/$region/$service/aws4_request';
    final stringToSign = [
      algorithm,
      amzDate,
      credentialScope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');

    // Signing key
    final kDate = Hmac(sha256, utf8.encode('AWS4${config.secretKey}'))
        .convert(utf8.encode(dateStamp))
        .bytes;
    final kRegion = Hmac(sha256, kDate).convert(utf8.encode(region)).bytes;
    final kService = Hmac(sha256, kRegion).convert(utf8.encode(service)).bytes;
    final signingKey =
        Hmac(sha256, kService).convert(utf8.encode('aws4_request')).bytes;

    // Signature
    final signature =
        Hmac(sha256, signingKey).convert(utf8.encode(stringToSign)).toString();

    // Authorization header
    final authHeader =
        '$algorithm Credential=${config.accessKey}/$credentialScope, SignedHeaders=$signedHeadersStr, Signature=$signature';

    return Options(
      method: method,
      headers: {
        ...signedHdrs,
        'Authorization': authHeader,
        if (!signedHdrs.containsKey('content-type'))
          'Content-Type': 'application/octet-stream',
      },
    );
  }

  /// RFC 3986 percent-encoding required by SigV4. [encodeSlash] should be
  /// false only when encoding an entire path at once (not for segments).
  static String uriEncode(String input, {bool encodeSlash = true}) {
    final bytes = utf8.encode(input);
    final buffer = StringBuffer();
    for (final byte in bytes) {
      final isUnreserved = (byte >= 0x41 && byte <= 0x5A) ||
          (byte >= 0x61 && byte <= 0x7A) ||
          (byte >= 0x30 && byte <= 0x39) ||
          byte == 0x2D || // -
          byte == 0x2E || // .
          byte == 0x5F || // _
          byte == 0x7E; // ~
      if (isUnreserved || (!encodeSlash && byte == 0x2F)) {
        buffer.writeCharCode(byte);
      } else {
        buffer
          ..write('%')
          ..write(byte.toRadixString(16).toUpperCase().padLeft(2, '0'));
      }
    }
    return buffer.toString();
  }

  /// Encode a logical path (leading `/`, `/` separators) segment by segment.
  static String encodePath(String logicalPath) {
    return logicalPath.split('/').map(uriEncode).join('/');
  }

  /// Canonical SigV4 query from raw key/value parameters: RFC 3986 encoded
  /// keys and values, sorted by encoded key then encoded value.
  static String canonicalizeQueryParams(Map<String, String> params) {
    final encoded = params.entries
        .map((e) => (key: uriEncode(e.key), value: uriEncode(e.value)))
        .toList()
      ..sort((a, b) {
        final byKey = a.key.compareTo(b.key);
        return byKey != 0 ? byKey : a.value.compareTo(b.value);
      });
    return encoded.map((e) => '${e.key}=${e.value}').join('&');
  }

  /// Canonical SigV4 query from an unencoded query string. Bare flags such
  /// as `uploads` are normalized to `uploads=`.
  static String canonicalizeQuery(String query) {
    final params = <String, String>{};
    for (final pair in query.split('&')) {
      if (pair.isEmpty) continue;
      final eqIdx = pair.indexOf('=');
      final key = eqIdx >= 0 ? pair.substring(0, eqIdx) : pair;
      final value = eqIdx >= 0 ? pair.substring(eqIdx + 1) : '';
      params[key] = value;
    }
    return canonicalizeQueryParams(params);
  }

  static String _fmt(DateTime dt) {
    return '${dt.year}${dt.month.toString().padLeft(2, '0')}${dt.day.toString().padLeft(2, '0')}'
        'T${dt.hour.toString().padLeft(2, '0')}${dt.minute.toString().padLeft(2, '0')}${dt.second.toString().padLeft(2, '0')}Z';
  }
}
