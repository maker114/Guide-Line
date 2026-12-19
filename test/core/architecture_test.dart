import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 架构边界测试（ADR-024；界面按端分层见 ADR-109）。
///
/// 用**源码扫描**代替额外 lint 依赖，零成本守住四条边界：
///   1. `lib/core` 不得依赖 Flutter（保证核心逻辑可纯 Dart 测试）；
///   2. `lib/core` / `lib/features` 不得出现平台判断（`Platform.isX`）；
///   3. 依赖方向：core 不依赖 features / ui / platform；features 不依赖 ui；
///   4. 不得出现云端 SDK（单机版已无云端，这条防止将来误加）。
void main() {
  final files = _dartFiles(Directory('lib'));

  test('扫描到了源码文件（防止路径写错导致测试空转）', () {
    expect(files.length, greaterThan(10));
  });

  test('分层识别正确（防止规则空转 —— 这里曾经出过 bug）', () {
    expect(_layerOf(File('lib/core/store/app_storage.dart')), 'core');
    expect(_layerOf(File('lib/features/workspace.dart')), 'features');
    expect(_layerOf(File('lib/ui/mobile/shell/app_shell.dart')), 'ui');
    expect(_layerOf(File('lib/platform/data_directory.dart')), 'platform');
    expect(_layerOf(File('lib/main.dart')), 'root');

    // 每条分层规则都必须真的扫到了文件
    expect(_inLayer(files, 'core'), isNotEmpty);
    expect(_inLayer(files, 'features'), isNotEmpty);
    expect(_inLayer(files, 'ui'), isNotEmpty);
    expect(_inLayer(files, 'platform'), isNotEmpty);
  });

  test('lib/core 不得 import Flutter', () {
    final offenders = <String>[];
    for (final file in _inLayer(files, 'core')) {
      for (final line in _imports(file)) {
        if (line.contains('package:flutter/')) {
          offenders.add('${_rel(file)} → $line');
        }
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: 'core 必须保持纯 Dart：\n${offenders.join('\n')}',
    );
  });

  test('只有 platform 层可以出现 Platform.isX', () {
    final offenders = <String>[];
    final pattern = RegExp(r'Platform\.is[A-Z]\w*');
    for (final file in files) {
      if (_layerOf(file) == 'platform') continue;
      if (pattern.hasMatch(file.readAsStringSync())) offenders.add(_rel(file));
    }
    expect(
      offenders,
      isEmpty,
      reason: '界面与共享逻辑只能消费 platform 暴露的能力，不自己判断系统：\n${offenders.join('\n')}',
    );
  });

  test('app 不直接依赖界面，也不读取界面平台开关', () {
    final offenders = <String>[];
    for (final file in _inLayer(files, 'app')) {
      for (final line in _imports(file)) {
        if (line.contains('/ui/') || line.contains('device_platform.dart')) {
          offenders.add('${_rel(file)} → $line');
        }
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: '共享应用层不持有界面或“当前是哪一端界面”的判断：\n${offenders.join('\n')}',
    );
  });

  test('两端界面互不 import', () {
    final offenders = <String>[];
    for (final file in _inLayer(files, 'ui')) {
      final path = _rel(file);
      final isDesktop = path.startsWith('lib/ui/desktop/');
      final isMobile = path.startsWith('lib/ui/mobile/');
      if (!isDesktop && !isMobile) continue;
      final forbidden = isDesktop
          ? RegExp(r'''['"](?:[^'"]*/)?mobile/''')
          : RegExp(r'''['"](?:[^'"]*/)?desktop/''');
      for (final line in _imports(file)) {
        if (forbidden.hasMatch(line)) offenders.add('$path → $line');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: '电脑端与手机端各自演进，只可共同依赖 shared 或下层：\n${offenders.join('\n')}',
    );
  });

  test('ui/shared 不反向依赖任一端的界面', () {
    final offenders = <String>[];
    for (final file in _inLayer(files, 'ui')) {
      final path = _rel(file);
      if (!path.startsWith('lib/ui/shared/')) continue;
      for (final line in _imports(file)) {
        if (RegExp(r'''['"](?:[^'"]*/)?(?:desktop|mobile)/''').hasMatch(line)) {
          offenders.add('$path → $line');
        }
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: '共享界面不能依赖某一端的专属壳或用词：\n${offenders.join('\n')}',
    );
  });

  test('依赖方向：core 不依赖 features / ui / platform', () {
    final offenders = <String>[];
    for (final file in _inLayer(files, 'core')) {
      for (final line in _imports(file)) {
        if (line.contains('/features/') ||
            line.contains('/ui/') ||
            line.contains('/platform/')) {
          offenders.add('${_rel(file)} → $line');
        }
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: 'core 是最底层，不能反向依赖：\n${offenders.join('\n')}',
    );
  });

  test('依赖方向：features 不依赖 ui', () {
    final offenders = <String>[];
    for (final file in _inLayer(files, 'features')) {
      for (final line in _imports(file)) {
        if (line.contains('/ui/')) offenders.add('${_rel(file)} → $line');
      }
    }
    expect(offenders, isEmpty, reason: '业务层不应知道界面存在：\n${offenders.join('\n')}');
  });

  test('单机版不得出现云端 SDK', () {
    final offenders = <String>[];
    for (final file in files) {
      for (final line in _imports(file)) {
        if (line.contains('cloudbase') || line.contains('leancloud')) {
          offenders.add('${_rel(file)} → $line');
        }
      }
    }
    expect(offenders, isEmpty, reason: '同步/云端已随归档搁置：\n${offenders.join('\n')}');
  });
}

List<File> _dartFiles(Directory dir) {
  if (!dir.existsSync()) return <File>[];
  final out = <File>[];
  for (final entity in dir.listSync(recursive: true)) {
    if (entity is File && entity.path.endsWith('.dart')) out.add(entity);
  }
  out.sort((a, b) => a.path.compareTo(b.path));
  return out;
}

Iterable<File> _inLayer(List<File> files, String layer) =>
    files.where((f) => _layerOf(f) == layer);

String _layerOf(File file) {
  final normalized = file.path.replaceAll(r'\', '/');
  for (final layer in <String>['core', 'features', 'ui', 'platform']) {
    // 同时兼容 `lib/core/...` 与 `/lib/core/...` 两种写法 ——
    // 早先只判断带前导斜杠的形式，导致所有分层规则**空转**（永远通过）
    if (normalized.startsWith('lib/$layer/') ||
        normalized.contains('/lib/$layer/')) {
      return layer;
    }
  }
  return 'root';
}

String _rel(File file) => file.path.replaceAll(r'\', '/');

List<String> _imports(File file) => file
    .readAsLinesSync()
    .where((line) => line.trimLeft().startsWith('import '))
    .toList(growable: false);
