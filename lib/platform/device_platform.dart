import 'dart:io';

/// 两端各自持有界面的一套运行时归属。
///
/// 只有 Windows 构建算电脑端；Android 无论窗口多宽都仍是手机端。
/// 这里只给出平台事实，界面根与文案由 `main.dart` 按这个事实选取。
enum DeviceUiPlatform { desktop, mobile }

/// 平台能力的唯一入口。
///
/// 界面与控制器不要自己写 `Platform.isWindows`；统一看这里。
class DevicePlatform {
  const DevicePlatform._();

  static bool get isDesktop => Platform.isWindows;

  static DeviceUiPlatform get uiPlatform =>
      isDesktop ? DeviceUiPlatform.desktop : DeviceUiPlatform.mobile;
}
