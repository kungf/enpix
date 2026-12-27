import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../core/errors/storage_exception.dart';
import 's3_service.dart';

enum S3CheckState { passed, failed, skipped }

/// Outcome of one individual permission probe in [S3ConnectionDiagnostics].
class S3ConnectionCheck {
  const S3ConnectionCheck({
    required this.id,
    required this.label,
    required this.state,
    this.detail = '',
  });

  final String id;
  final String label;
  final S3CheckState state;
  final String detail;

  bool get passed => state == S3CheckState.passed;
  bool get failed => state == S3CheckState.failed;
  bool get skipped => state == S3CheckState.skipped;
}

/// Per-check connection report returned by [S3Service.diagnoseConnection].
class S3ConnectionReport {
  S3ConnectionReport(List<S3ConnectionCheck> checks)
      : checks = List.unmodifiable(checks);

  final List<S3ConnectionCheck> checks;

  bool get allOk =>
      checks.isNotEmpty && checks.every((c) => c.state == S3CheckState.passed);

  Iterable<S3ConnectionCheck> get failedChecks =>
      checks.where((c) => c.state == S3CheckState.failed);

  String get failureSummary {
    final parts = failedChecks
        .map(
          (c) => c.detail.isEmpty ? c.label : '${c.label}（${c.detail}）',
        )
        .toList();
    if (parts.isEmpty) return '连接测试未通过';
    return '连接测试失败：${parts.join('；')}';
  }
}

/// Runs independent S3 permission checks so the UI can show which permission
/// is missing instead of stopping at the first failure.
class S3ConnectionDiagnostics {
  const S3ConnectionDiagnostics(this._s3);

  final S3Service _s3;

  // Keep probes under enpix/ so a least-privilege policy that only grants
  // enpix/* object access can still pass the connection diagnostics. A
  // per-run suffix prevents concurrent devices from deleting each other's
  // probe object mid-check.
  static const _probePrefix = 'enpix/.sys/.connection-test';
  static final Uint8List _testData = Uint8List.fromList([1, 2, 3, 4]);

  Future<S3ConnectionReport> run() async {
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}-${Random().nextInt(1 << 32)}';
    final testKey = '$_probePrefix-$nonce';
    final multipartKey = '$_probePrefix-multipart-$nonce';
    final checks = <S3ConnectionCheck>[];

    try {
      await _s3.headBucket();
      checks.add(_passed('head_bucket', 'HEAD Bucket 连接'));
    } on Exception catch (e) {
      checks.add(_failed('head_bucket', 'HEAD Bucket 连接', e));
      for (final spec in const [
        ('list', 'LIST 列出对象'),
        ('put', 'PUT 上传对象'),
        ('head_object', 'HEAD 查询对象'),
        ('get', 'GET 读取对象'),
        ('delete', 'DELETE 删除对象'),
        ('multipart', 'Multipart 初始化/上传分片/中止'),
      ]) {
        checks.add(
          S3ConnectionCheck(
            id: spec.$1,
            label: spec.$2,
            state: S3CheckState.skipped,
            detail: '未执行：基础连接失败',
          ),
        );
      }
      return S3ConnectionReport(checks);
    }

    try {
      await _s3.listBucketProbe();
      checks.add(_passed('list', 'LIST 列出对象'));
    } on Exception catch (e) {
      checks.add(_failed('list', 'LIST 列出对象', e));
    }

    var putOk = false;
    try {
      await _s3.putObject(
        testKey,
        _testData,
        contentType: 'application/octet-stream',
      );
      putOk = true;
      checks.add(_passed('put', 'PUT 上传对象'));
    } on Exception catch (e) {
      checks.add(_failed('put', 'PUT 上传对象', e));
    }

    if (putOk) {
      try {
        final head = await _s3.headObjectInfo(testKey);
        if (head.contentLength != null &&
            head.contentLength != _testData.length) {
          checks.add(
            const S3ConnectionCheck(
              id: 'head_object',
              label: 'HEAD 查询对象',
              state: S3CheckState.failed,
              detail: '对象大小不一致',
            ),
          );
        } else {
          checks.add(_passed('head_object', 'HEAD 查询对象'));
        }
      } on Exception catch (e) {
        checks.add(_failed('head_object', 'HEAD 查询对象', e));
      }

      try {
        final bytes = await _s3.getObject(testKey);
        if (!_sameBytes(bytes, _testData)) {
          checks.add(
            const S3ConnectionCheck(
              id: 'get',
              label: 'GET 读取对象',
              state: S3CheckState.failed,
              detail: '读取内容与写入不一致',
            ),
          );
        } else {
          checks.add(_passed('get', 'GET 读取对象'));
        }
      } on Exception catch (e) {
        checks.add(_failed('get', 'GET 读取对象', e));
      }

      try {
        await _s3.deleteObject(testKey);
        checks.add(_passed('delete', 'DELETE 删除对象'));
      } on Exception catch (e) {
        checks.add(_failed('delete', 'DELETE 删除对象', e));
      }
    } else {
      for (final spec in const [
        ('head_object', 'HEAD 查询对象'),
        ('get', 'GET 读取对象'),
        ('delete', 'DELETE 删除对象'),
      ]) {
        checks.add(
          S3ConnectionCheck(
            id: spec.$1,
            label: spec.$2,
            state: S3CheckState.skipped,
            detail: '未执行：PUT 上传失败',
          ),
        );
      }
    }

    String? uploadId;
    try {
      uploadId = await _s3.initiateMultipartUpload(
        multipartKey,
        contentType: 'application/octet-stream',
      );
      await _s3.uploadPart(multipartKey, uploadId, 1, _testData);
      await _s3.abortMultipartUpload(multipartKey, uploadId);
      uploadId = null;
      checks.add(_passed('multipart', 'Multipart 初始化/上传分片/中止'));
    } on Exception catch (e) {
      final id = uploadId;
      if (id != null) {
        try {
          await _s3.abortMultipartUpload(multipartKey, id);
        } on Exception {
          // Best-effort cleanup; the permission failure is already recorded.
        }
      }
      checks.add(_failed('multipart', 'Multipart 初始化/上传分片/中止', e));
    }

    return S3ConnectionReport(checks);
  }

  S3ConnectionCheck _passed(String id, String label) => S3ConnectionCheck(
        id: id,
        label: label,
        state: S3CheckState.passed,
      );

  S3ConnectionCheck _failed(String id, String label, Object error) =>
      S3ConnectionCheck(
        id: id,
        label: label,
        state: S3CheckState.failed,
        detail: _describeError(error),
      );

  static String _describeError(Object error) {
    if (error is StorageException) {
      final cause = error.cause;
      if (cause is DioException) {
        final status = cause.response?.statusCode;
        if (status == 401) return '凭证无效（HTTP 401）';
        if (status == 403) return '权限不足（HTTP 403）';
        if (status == 404) return '不存在（HTTP 404）';
        if (status != null) return '请求失败（HTTP $status）';
        return '网络连接失败';
      }
      return error.message;
    }
    return error.toString();
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
