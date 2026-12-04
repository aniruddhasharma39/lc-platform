import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:image_picker/image_picker.dart';

/// Wraps [ImagePicker.pickImage] so returning from the native Android Camera
/// (especially after pressing Back without taking a photo) always forces a
/// clean frame repaint and recovers lost data if the Activity was restarted.
class SafeImagePicker {
  SafeImagePicker._();

  static final ImagePicker _defaultPicker = ImagePicker();

  static Future<XFile?> pickImage({
    ImagePicker? picker,
    required ImageSource source,
    int? imageQuality,
    double? maxWidth,
    double? maxHeight,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool delayBeforeLaunch = false,
  }) async {
    if (delayBeforeLaunch) {
      await Future.delayed(const Duration(milliseconds: 160));
    }

    final activePicker = picker ?? _defaultPicker;
    try {
      XFile? file = await activePicker.pickImage(
        source: source,
        imageQuality: imageQuality,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
        preferredCameraDevice: preferredCameraDevice,
      );

      if (file == null && !kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        try {
          final lost = await activePicker.retrieveLostData();
          if (!lost.isEmpty && lost.file != null) {
            file = lost.file;
          }
        } catch (_) {}
      }

      return file;
    } finally {
      WidgetsBinding.instance.ensureVisualUpdate();
      WidgetsBinding.instance.scheduleFrame();
    }
  }
}
