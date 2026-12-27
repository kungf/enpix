import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/services/ttl/ttl_config.dart';
import 'package:enpix/services/ttl/ttl_engine.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

class _MockStorage extends Mock implements FlutterSecureStorage {}

class _MockTracker extends Mock implements UploadTracker {}

void main() {
  late _MockStorage storage;
  late _MockTracker tracker;
  late Map<String, String> writes;

  setUp(() {
    storage = _MockStorage();
    tracker = _MockTracker();
    writes = {};
    when(() => storage.read(key: any(named: 'key')))
        .thenAnswer((inv) async => writes[inv.namedArguments[#key] as String]);
    when(
      () => storage.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenAnswer((inv) async {
      writes[inv.namedArguments[#key] as String] =
          inv.namedArguments[#value] as String;
    });
  });

  test('persists legacy enabled config as disabled version 2', () async {
    writes['ttl_config'] = jsonEncode({
      'timeEnabled': true,
      'timeDays': 7,
      'sizeEnabled': true,
      'sizeGb': 50,
    });
    final engine = TtlEngine(tracker, storage: storage);

    await engine.ensureLoaded();

    expect(engine.config.isEnabled, isFalse);
    final saved = jsonDecode(writes['ttl_config']!) as Map<String, dynamic>;
    expect(saved['v'], kTtlConfigVersion);
    expect(saved['timeEnabled'], isFalse);
    expect(saved['sizeEnabled'], isFalse);
    expect(saved['timeDays'], 7);
    expect(saved['sizeGb'], 50);
  });

  test('time cleanup consults verified asset ids and stops when empty',
      () async {
    writes['ttl_config'] = jsonEncode({
      'v': kTtlConfigVersion,
      'timeEnabled': true,
      'timeDays': 7,
      'sizeEnabled': false,
      'sizeGb': 50,
    });
    when(() => tracker.verifiedAssetIds)
        .thenAnswer((_) async => const <String>{});
    final engine = TtlEngine(tracker, storage: storage);

    final deleted = await engine.run();

    expect(deleted, 0);
    verify(() => tracker.verifiedAssetIds).called(1);
  });
}
