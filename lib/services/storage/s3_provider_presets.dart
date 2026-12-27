import 'dart:convert';

import 'package:flutter/services.dart';

const String kS3ProvidersAssetPath = 'assets/presets/s3_providers.json';

/// One S3-compatible provider preset loaded from the bundled JSON catalog.
class S3ProviderPreset {
  final String id;
  final String name;
  final String endpointUrl;
  final String region;
  final bool usePathStyle;
  final String description;
  final String setupHint;

  const S3ProviderPreset({
    required this.id,
    required this.name,
    required this.endpointUrl,
    required this.region,
    required this.usePathStyle,
    this.description = '',
    this.setupHint = '',
  });

  factory S3ProviderPreset.fromJson(Map<String, dynamic> json) {
    String requireString(String key) {
      final value = json[key];
      if (value is! String || value.trim().isEmpty) {
        throw FormatException('Invalid provider preset field: $key');
      }
      return value.trim();
    }

    final usePathStyle = json['use_path_style'];
    if (usePathStyle is! bool) {
      throw const FormatException(
        'Invalid provider preset field: use_path_style',
      );
    }
    return S3ProviderPreset(
      id: requireString('id'),
      name: requireString('name'),
      endpointUrl: requireString('endpoint_url'),
      region: requireString('region'),
      usePathStyle: usePathStyle,
      description: json['description'] is String
          ? (json['description'] as String).trim()
          : '',
      setupHint: json['setup_hint'] is String
          ? (json['setup_hint'] as String).trim()
          : '',
    );
  }

  bool get hasRegionPlaceholder => endpointUrl.contains('{region}');

  /// Fill the region placeholder using [region] or the preset default.
  String resolveEndpoint({String? region}) {
    final effective =
        region == null || region.trim().isEmpty ? this.region : region.trim();
    return endpointUrl.replaceAll('{region}', effective);
  }

  S3ProviderMatch? matchEndpoint(String endpoint) {
    final normalized = endpoint.trim().replaceAll(RegExp(r'/+$'), '');
    if (normalized.isEmpty) return null;
    final escaped = RegExp.escape(endpointUrl);
    final placeholder = RegExp.escape('{region}');
    final pattern = escaped.replaceAll(placeholder, r'([A-Za-z0-9-]+)');
    final regex = RegExp('^$pattern\$', caseSensitive: false);
    final match = regex.firstMatch(normalized);
    if (match == null) return null;
    return S3ProviderMatch(
      preset: this,
      region: match.groupCount >= 1 ? match.group(1) : null,
    );
  }
}

class S3ProviderMatch {
  const S3ProviderMatch({required this.preset, this.region});

  final S3ProviderPreset preset;
  final String? region;
}

class S3ProviderCatalog {
  final List<S3ProviderPreset> providers;

  S3ProviderCatalog(List<S3ProviderPreset> providers)
      : providers = List.unmodifiable(providers);

  factory S3ProviderCatalog.fromJsonString(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException catch (e) {
      throw FormatException('Invalid provider presets JSON: ${e.message}');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException(
        'Invalid provider presets: root must be an object',
      );
    }
    final list = decoded['providers'];
    if (list is! List || list.isEmpty) {
      throw const FormatException(
        'Invalid provider presets: providers must be a non-empty list',
      );
    }
    final parsed = <S3ProviderPreset>[];
    for (final item in list) {
      if (item is! Map<String, dynamic>) {
        throw const FormatException(
          'Invalid provider presets: entry must be an object',
        );
      }
      parsed.add(S3ProviderPreset.fromJson(item));
    }
    return S3ProviderCatalog(parsed);
  }

  static Future<S3ProviderCatalog> load({AssetBundle? bundle}) async {
    final raw = await (bundle ?? rootBundle).loadString(kS3ProvidersAssetPath);
    return S3ProviderCatalog.fromJsonString(raw);
  }

  S3ProviderMatch? matchEndpoint(String endpoint) {
    for (final preset in providers) {
      final match = preset.matchEndpoint(endpoint);
      if (match != null) return match;
    }
    return null;
  }

  S3ProviderPreset? byId(String? id) {
    if (id == null) return null;
    for (final preset in providers) {
      if (preset.id == id) return preset;
    }
    return null;
  }
}

/// Validate a user-entered S3 endpoint: HTTPS (except localhost MinIO HTTP)
/// and no unresolved preset placeholders.
String? validateS3Endpoint(String endpoint) {
  final trimmed = endpoint.trim();
  if (trimmed.contains('{') || trimmed.contains('}')) {
    return '请先替换 Endpoint 中的占位符（如 {region}）';
  }
  if (trimmed.contains(RegExp(r'\s'))) return 'Endpoint 格式不正确';
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      !uri.hasScheme ||
      uri.host.isEmpty ||
      uri.host.contains('%') ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    return 'Endpoint 格式不正确';
  }
  final isLocal =
      uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';
  if (uri.scheme != 'https' && !(uri.scheme == 'http' && isLocal)) {
    return 'Endpoint 必须使用 HTTPS（本地 MinIO 可使用 HTTP）';
  }
  return null;
}

/// Validate a user-entered Region: DNS-label-like regions only.
String? validateS3Region(String region) {
  final trimmed = region.trim();
  if (trimmed.isEmpty) return null;
  if (!RegExp(r'^[A-Za-z0-9-]+$').hasMatch(trimmed)) {
    return 'Region 格式不正确（仅支持字母、数字和 -）';
  }
  return null;
}

/// Validate endpoint + bucket against the chosen addressing style. Virtual
/// hosted style cannot prefix a bucket onto an IPv6 literal, and a dotted
/// bucket name adds an extra DNS label that breaks wildcard TLS certificates.
String? validateS3BucketForAddressing({
  required String bucket,
  required bool usePathStyle,
  String? endpoint,
}) {
  if (usePathStyle) return null;
  if (endpoint != null) {
    final host = Uri.tryParse(endpoint.trim())?.host;
    if (host != null && host.contains(':')) {
      return 'IPv6 Endpoint 不支持虚拟主机访问，请开启 Path-style';
    }
  }
  if (bucket.contains('.')) {
    return 'Bucket 名称包含 "." 时虚拟主机 HTTPS 证书可能不匹配，请开启 Path-style 或使用其他 Bucket 名';
  }
  return null;
}
