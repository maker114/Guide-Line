import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:guideline/app/app_controller.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('guideline_device_wording');
  });

  tearDown(() async {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('电脑端称“这台电脑”，也不把另一台设备叫成手机', () async {
    final app = await AppController.bootstrap(
      dataDirectoryOverride: tempDir,
      isDesktopOverride: true,
    );

    expect(app.thisDevice, '这台电脑');
    expect(app.anotherDevice, '另一台设备');
    app.dispose();
  });

  test('手机端保持原来的说法', () async {
    final app = await AppController.bootstrap(
      dataDirectoryOverride: tempDir,
      isDesktopOverride: false,
    );

    expect(app.thisDevice, '这台手机');
    expect(app.anotherDevice, '另一台手机');
    app.dispose();
  });
}
