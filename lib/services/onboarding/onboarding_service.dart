import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Persists whether the first-run onboarding wizard has been completed.
///
/// Stored in Keychain alongside credentials so it follows the same
/// lifecycle as the rest of the app's persistent state.
class OnboardingService {
  static const completedKey = 'onboarding_completed_v1';

  final FlutterSecureStorage _storage;

  OnboardingService(this._storage);

  Future<bool> isCompleted() async {
    return await _storage.read(key: completedKey) == 'true';
  }

  Future<void> complete() async {
    await _storage.write(key: completedKey, value: 'true');
  }

  Future<void> reset() async {
    await _storage.delete(key: completedKey);
  }
}
