import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/services/device_service.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

void main() {
  const generatedId = '3f0c2a4e-9b1d-4c7a-8e2f-1234567890ab';
  final uuidV4 = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  late Map<String, String> backing;
  late _FakeSecureStorage storage;

  setUp(() {
    backing = {};
    storage = _FakeSecureStorage();
    when(() => storage.read(key: any(named: 'key'))).thenAnswer(
      (inv) async => backing[inv.namedArguments[#key] as String],
    );
    when(
      () => storage.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenAnswer((inv) async {
      backing[inv.namedArguments[#key] as String] =
          inv.namedArguments[#value] as String;
    });
    when(() => storage.delete(key: any(named: 'key'))).thenAnswer(
      (inv) async => backing.remove(inv.namedArguments[#key] as String),
    );
  });

  test('generates and persists an opaque UUID path id', () async {
    var generatorCalls = 0;
    final service = DeviceService(
      storage: storage,
      idGenerator: () {
        generatorCalls++;
        return generatedId;
      },
    );

    final id = await service.getDevicePathId();

    expect(id, generatedId);
    expect(generatorCalls, 1);
    expect(backing['device_path_id_v2'], generatedId);
  });

  test('default generator produces a random UUID v4, not the device name',
      () async {
    final service = DeviceService(storage: storage);

    final id = await service.getDevicePathId();

    expect(uuidV4.hasMatch(id), isTrue);
    expect(id, isNot(contains('iphone')));
    expect(backing['device_path_id_v2'], id);
  });

  test('reuses a persisted valid UUID path id', () async {
    backing['device_path_id_v2'] = generatedId;
    var generatorCalls = 0;
    final service = DeviceService(
      storage: storage,
      idGenerator: () {
        generatorCalls++;
        return '00000000-0000-4000-8000-000000000000';
      },
    );

    expect(await service.getDevicePathId(), generatedId);
    expect(generatorCalls, 0);
  });

  test('replaces legacy path ids, keeps them for dedupe, and cleans PII',
      () async {
    backing['device_path_id'] = 'wyang-iphone8';
    backing['device_name'] = 'wyang 的 iPhone 8';
    final service = DeviceService(
      storage: storage,
      idGenerator: () => generatedId,
    );

    expect(await service.getDevicePathId(), generatedId);
    expect(backing['device_path_id_v2'], generatedId);
    expect(backing.containsKey('device_path_id'), isFalse);
    expect(backing.containsKey('device_name'), isFalse);
    expect(await service.getLegacyDevicePathIds(), ['wyang-iphone8']);
    expect(backing['legacy_device_path_ids_v1'], '["wyang-iphone8"]');
    // Cached after the first call; no repeated generation.
    expect(await service.getDevicePathId(), generatedId);
  });

  test('fresh installs have no legacy device path ids', () async {
    final service = DeviceService(
      storage: storage,
      idGenerator: () => generatedId,
    );

    await service.getDevicePathId();

    expect(await service.getLegacyDevicePathIds(), isEmpty);
    expect(backing.containsKey('legacy_device_path_ids_v1'), isFalse);
  });

  test('ignores corrupt or unsafe legacy device path id lists', () async {
    backing['legacy_device_path_ids_v1'] = 'not json';
    final service = DeviceService(storage: storage);
    expect(await service.getLegacyDevicePathIds(), isEmpty);

    backing['legacy_device_path_ids_v1'] =
        '["wyang-iphone8","../escape","bad/id",123]';
    final second = DeviceService(storage: storage);
    expect(await second.getLegacyDevicePathIds(), ['wyang-iphone8']);
  });

  test('overwrites an invalid v2 path id', () async {
    backing['device_path_id_v2'] = 'not-a-uuid';
    final service = DeviceService(
      storage: storage,
      idGenerator: () => generatedId,
    );

    expect(await service.getDevicePathId(), generatedId);
    expect(backing['device_path_id_v2'], generatedId);
  });

  test('concurrent callers share one generated path id', () async {
    final gate = Completer<void>();
    when(() => storage.read(key: 'device_path_id_v2')).thenAnswer((_) async {
      await gate.future;
      return null;
    });
    var generatorCalls = 0;
    final service = DeviceService(
      storage: storage,
      idGenerator: () {
        generatorCalls++;
        return generatorCalls == 1
            ? generatedId
            : '7b1e2c3d-4f5a-4b6c-9d7e-8f9a0b1c2d3e';
      },
    );

    final first = service.getDevicePathId();
    final second = service.getDevicePathId();
    gate.complete();
    final ids = await Future.wait([first, second]);

    expect(ids, [generatedId, generatedId]);
    expect(generatorCalls, 1);
    expect(backing['device_path_id_v2'], generatedId);
  });
}
