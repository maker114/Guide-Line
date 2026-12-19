import '../../shared/copy/ui_copy.dart';

/// 电脑端（Windows）的界面用词：称本机为“这台电脑”，不假定另一台也是电脑。
class DesktopUiCopy extends UiCopy {
  const DesktopUiCopy();

  static const DesktopUiCopy instance = DesktopUiCopy();

  @override
  String get thisDevice => '这台电脑';

  @override
  String get anotherDevice => '另一台设备';

  @override
  String get exportStayedDeviceName => '这台电脑';

  @override
  String get serverDeviceName => '这台电脑';
}
