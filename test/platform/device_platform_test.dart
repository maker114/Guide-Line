import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:guideline/platform/device_platform.dart';

void main() {
  test('只有 Windows 构建算电脑端', () {
    expect(DevicePlatform.isDesktop, Platform.isWindows);
    expect(
      DevicePlatform.uiPlatform,
      Platform.isWindows
          ? DeviceUiPlatform.desktop
          : DeviceUiPlatform.mobile,
    );
  });
}
