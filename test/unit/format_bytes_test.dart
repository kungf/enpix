import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/presentation/shared/utils/format_bytes.dart';

void main() {
  test('formats bytes below 1 KB without a unit prefix', () {
    expect(formatBytes(0), '0 B');
    expect(formatBytes(512), '512 B');
    expect(formatBytes(-5), '0 B');
  });

  test('formats KB, MB, GB, and TB with one decimal', () {
    expect(formatBytes(1536), '1.5 KB');
    expect(formatBytes(5 * 1024 * 1024), '5.0 MB');
    expect(formatBytes(2 * 1024 * 1024 * 1024), '2.0 GB');
    expect(formatBytes(1024 * 1024 * 1024 * 1024), '1.0 TB');
  });
}
