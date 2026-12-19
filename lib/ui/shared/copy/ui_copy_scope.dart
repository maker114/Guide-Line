import 'package:flutter/widgets.dart';

import 'ui_copy.dart';

export 'ui_copy.dart';

/// 把当前端的设备用词交给整棵界面树（含 Navigator 推开的页面与弹窗）。
class UiCopyScope extends InheritedWidget {
  const UiCopyScope({super.key, required this.copy, required super.child});

  final UiCopy copy;

  static UiCopy of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<UiCopyScope>();
    assert(scope != null, '界面根必须包一层 UiCopyScope（GuidelineApp 会按平台注入）');
    return scope!.copy;
  }

  @override
  bool updateShouldNotify(UiCopyScope oldWidget) => copy != oldWidget.copy;
}
