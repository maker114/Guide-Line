import '../../shared/copy/ui_copy.dart';

/// 手机端（Android）的界面用词：保留迁移前的“这台手机 / 手机 / 这台设备”。
class MobileUiCopy extends UiCopy {
  const MobileUiCopy();

  static const MobileUiCopy instance = MobileUiCopy();

  @override
  String get thisDevice => '这台手机';

  @override
  String get anotherDevice => '另一台手机';

  @override
  String get exportStayedDeviceName => '手机';

  @override
  String get serverDeviceName => '这台设备';
}
