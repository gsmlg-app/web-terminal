import 'package:flutter/services.dart';

/// Service for managing desktop application window operations via the runner's
/// native method channel.
class WindowService {
  static const MethodChannel channel = MethodChannel(
    'app.gsmlg.webterminal/window',
  );

  Future<void> activate() async {
    try {
      await channel.invokeMethod<void>('activate');
    } on MissingPluginException {
      // Unsupported platform or test environment without runner channel.
    }
  }

  Future<void> createWindow() async {
    // TODO: Implement window creation
    // final executable = Platform.resolvedExecutable;
    // await Process.start(executable, [], mode: ProcessStartMode.detached);
  }

  Future<void> setTitle(String title) async {
    try {
      await channel.invokeMethod<void>('setTitle', title);
    } on MissingPluginException {
      // Unsupported platform or test environment without runner channel.
    }
  }
}
