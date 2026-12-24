import 'package:photo_manager/photo_manager.dart';

/// Requests access to the device photo library.
abstract interface class PhotoPermissionService {
  /// Prompts the OS permission dialog when needed.
  /// Returns true when Enpix can read the photo library.
  Future<bool> request();

  /// Opens the OS app settings page (for permanently denied permission).
  Future<void> openSettings();
}

/// Production implementation backed by `photo_manager`.
class PhotoManagerPermissionService implements PhotoPermissionService {
  @override
  Future<bool> request() async {
    final state = await PhotoManager.requestPermissionExtend();
    return state.isAuth || state.hasAccess;
  }

  @override
  Future<void> openSettings() async {
    await PhotoManager.openSetting();
  }
}
