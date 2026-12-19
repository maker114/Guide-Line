import 'dart:io';

/// 界面取词时对设备类别的判断。
///
/// 只有 Windows 构建算电脑端。Android 即使宽屏进了桌面外壳，也仍然是手机，
/// 不应该把“这台手机”改掉。界面与控制器不要自己写 `Platform.isWindows`，
/// 统一看这里；测试通过 `AppController` 的 `isDesktopOverride` 钉死两种取值。
class DevicePlatform {
  const DevicePlatform._();

  static bool get isDesktop => Platform.isWindows;
}
