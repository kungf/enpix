import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/services/onboarding/onboarding_service.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;
  late OnboardingService service;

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
    service = OnboardingService(storage);
  });

  test('isCompleted is false by default', () async {
    expect(await service.isCompleted(), isFalse);
  });

  test('complete persists the flag', () async {
    await service.complete();

    expect(backing[OnboardingService.completedKey], 'true');
    expect(await service.isCompleted(), isTrue);
  });

  test('reset clears the flag', () async {
    await service.complete();
    await service.reset();

    expect(await service.isCompleted(), isFalse);
    expect(backing.containsKey(OnboardingService.completedKey), isFalse);
  });
}
