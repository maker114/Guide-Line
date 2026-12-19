import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/app_controller.dart';
import '../../../platform/window_chrome.dart';
import '../../shared/copy/ui_copy_scope.dart';
import '../../shared/pages/events/event_detail_page.dart';
import '../../shared/pages/events/event_tab.dart';
import '../../shared/pages/inspiration/inspiration_tab.dart';
import '../../shared/pages/more/all_tasks_page.dart';
import '../../shared/pages/more/archive_page.dart';
import '../../shared/pages/more/more_tab.dart';
import '../../shared/pages/more/search_page.dart';
import '../../shared/pages/more/upcoming_page.dart';
import '../../shared/pages/projects/project_tab.dart';
import '../../shared/shell/shell_banners.dart';
import '../../shared/widgets/auto_sync_panels.dart';
import '../../shared/widgets/sync_status_indicator.dart';
import '../state/desktop_ui_copy.dart';

/// 侧栏的八项。顺序就是栏里的顺序。
///
/// 与手机那四个 Tab 的关系：
///   · 灵感 / 项目 / 事件 三项**就是**手机的前三个 Tab；
///   · 手机第四个「更多」在桌面**拆成了五项**（今天到期 / 全部任务 / 搜索 / 归档区 /
///     设置）—— 手机上用一个列表装下这些入口，是因为底栏一格就那么大；
///     桌面上侧栏竖向空间够，每一项都值得自己一格，少点一次。
enum _NavItem {
  inspiration('灵感', Icons.edit_note_outlined, Icons.edit_note),
  projects('项目', Icons.account_tree_outlined, Icons.account_tree),
  events('事件', Icons.timeline_outlined, Icons.timeline),
  upcoming('今天 / 本周', Icons.event_available_outlined, Icons.event_available),
  allTasks('全部任务', Icons.checklist_outlined, Icons.checklist),
  search('搜索', Icons.search_outlined, Icons.search),
  archive('归档区', Icons.inventory_2_outlined, Icons.inventory_2),
  settings('设置', Icons.settings_outlined, Icons.settings);

  const _NavItem(this.label, this.icon, this.selectedIcon);

  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

/// 电脑端外壳（ADR-094 第 ④ 条的"后续那一轮"）：**侧栏 + 一条整体标题栏 + 内容区**。
///
/// ## 为什么是照《归档电脑端》的样子**重搭**，而不是把它的 UI 搬过来
///
/// `archive/desktop-v1` 里那套 `board1_page` / `board2_page` / `projects_view` /
/// `inspiration_panel` 是**按旧契约写的**（四文档信封、旧 `AppController`、
/// `ws.run` / `exportTo` / `previewImport` 那些签名）。搬过来要接的调用面约 15 处，
/// 而现版这四页已经多长出 AI 整理成正文、交接说明、GitHub 备份、归档三档合流等
/// 二十来项能力 —— 照搬等于把这些能力删掉重写一遍。
///
/// 所以这里取的是它的**形**：侧栏一项一格、顶部一条整体标题栏、正文占满剩下
/// 全部宽度与高度；页面本身**一律用现在的**（`ProjectTab` / `EventTab` / …），
/// 业务规则一行不动，`AppController` 一行不改。
///
/// ## 侧栏为什么是 `NavigationRail` 而不是自绘
///
/// 手机底栏自绘，是因为 `NavigationBar` 的选中指示器框尺寸写死（见
/// `app_shell.dart` 顶部那大段注释）。`NavigationRail` 没这个问题：它的选中指示
/// 跟着行高走、图标与文字都是 Material 自己的规矩，而且右键菜单、高对比度、
/// 键盘上下键这一套它是免费给的 —— 桌面上"用键盘干活"是常态，
/// 为一个能自己控制的形状把它全部丢掉不划算。
class DesktopShell extends StatefulWidget {
  const DesktopShell({super.key, required this.app});

  final AppController app;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell>
    with WidgetsBindingObserver {
  _NavItem _selected = _NavItem.projects;

  /// 到期清理提示关掉没有（与手机外壳同一口径：关掉就是本次运行不再出现）。
  ///
  /// 2026-10-29 起这句提示只报「已处理的灵感」那一档；回收站到期清理不再提示
  /// （用户口径："回收站已经清除的条目不要弹提示"）。
  bool _retentionNoticeClosed = false;

  /// 电脑端作为独立的 UI 根后，开机的自动同步与“点通知回到任务”
  /// 也由这一层自己起。原先它们挂在 AppShell 外层，电脑外壳只是共用；
  /// 按平台选根后不能再等人替它起跑。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.app.addListener(_openPendingReminderTask);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _openPendingReminderTask(),
    );
    unawaited(widget.app.startupSyncCheck());
    unawaited(widget.app.startServerAutoSync());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    widget.app.setServerAutoSyncForeground(
      state == AppLifecycleState.resumed || state == AppLifecycleState.inactive,
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.app.removeListener(_openPendingReminderTask);
    super.dispose();
  }

  void _openPendingReminderTask() {
    if (!mounted || widget.app.pendingReminderTaskId == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final taskId = widget.app.takePendingReminderTaskId();
      if (taskId == null) return;
      final task = widget.app.ws.findTask(taskId);
      if (task == null || task.deleted) return;
      unawaited(
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                EventDetailPage(app: widget.app, eventId: task.eventId),
          ),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    return UiCopyScope(
      copy: DesktopUiCopy.instance,
      child: AutoSyncPanels(
        app: app,
        shellContext: context,
        child: ListenableBuilder(
          listenable: app,
          builder: (context, _) {
            return Scaffold(
              body: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  NavigationRail(
                    extended: true,
                    // 210 这个宽度是照归档电脑端那套抄的（`desktop_shell.dart` 里
                    // 同一行 `minExtendedWidth: 210`）：够写下"今天 / 本周"这种
                    // 两段式标签而不换行。
                    minExtendedWidth: 210,
                    selectedIndex: _NavItem.values.indexOf(_selected),
                    onDestinationSelected: (index) {
                      setState(() => _selected = _NavItem.values[index]);
                    },
                    destinations: <NavigationRailDestination>[
                      for (final item in _NavItem.values)
                        NavigationRailDestination(
                          icon: Icon(item.icon),
                          selectedIcon: Icon(item.selectedIcon),
                          label: Text(item.label),
                        ),
                    ],
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _header(context, app),
                        if (app.startupWarnings.isNotEmpty)
                          ShellWarningBanner(
                            messages: app.startupWarnings,
                            onTap: () => showDataIncident(context, app),
                          ),
                        if (app.retentionNotice != null &&
                            !_retentionNoticeClosed)
                          ShellWarningBanner(
                            messages: <String>[app.retentionNotice!],
                            onDismiss: () =>
                                setState(() => _retentionNoticeClosed = true),
                          ),
                        if (app.overdueCount > 0)
                          ShellDueBanner(count: app.overdueCount, app: app),
                        // 内容区：八页都建出来、靠 `IndexedStack` 切换。
                        //
                        // 为什么不用 `PageView`（手机那套）：桌面上没有"左右滑一页"
                        // 这个手势，而 `PageView` 会按当前宽度把**相邻页**也建出来，
                        // 白建一半。`IndexedStack` 只显示一个、其余留在树上，
                        // 于是每页的滚动位置、展开状态、输入到一半的残句都还在 ——
                        // 手机那边靠 `_KeepAlivePage` 拿到的正是这个效果。
                        Expanded(
                          child: IndexedStack(
                            index: _NavItem.values.indexOf(_selected),
                            children: <Widget>[
                              InspirationTab(app: app),
                              ProjectTab(app: app),
                              EventTab(app: app),
                              UpcomingTasksPage(app: app, embedded: true),
                              AllTasksPage(app: app, embedded: true),
                              SearchPage(app: app, embedded: true),
                              ArchivePage(app: app, embedded: true),
                              MoreTab(app: app),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// 顶部那条整体标题栏：当前栏目标题 + 同步指示器 + 关于。
  ///
  /// 与手机外壳的标题栏同一个职责，但不跟着翻页动画走（桌面上页面不滑动，
  /// 没有"连续页位置"这个数可跟）。栏目标题**不重复画在正文里** ——
  /// 嵌进来的那几页因此都关掉了自己的 `AppBar`（`embedded: true`）。
  Widget _header(BuildContext context, AppController app) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
      child: Row(
        children: <Widget>[
          // 标题左侧这块空白兼作拖动区：原生不再把整条顶部当标题栏，
          // 否则顶部的按钮与文字会点不动。
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: WindowChrome.supported
                  ? (_) => WindowChrome.startDragging()
                  : null,
              onDoubleTap: WindowChrome.supported
                  ? () => WindowChrome.maximizeRestore()
                  : null,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _selected.label,
                  style: theme.textTheme.headlineSmall,
                ),
              ),
            ),
          ),
          SyncStatusIndicator(
            state: app.autoSync,
            onShowReason: () => showAutoSyncReason(context, app.autoSync),
          ),
          if (app.serverAutoSync.isVisible) ...<Widget>[
            Icon(
              Icons.dns_outlined,
              size: 14,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            SyncStatusIndicator(
              state: app.serverAutoSync,
              onShowReason: () =>
                  showAutoSyncReason(context, app.serverAutoSync),
            ),
          ],
          TextButton(
            onPressed: () => showAboutApp(context, app),
            child: const Text('关于'),
          ),
          // 原生标题栏收掉之后，这三个按钮就是窗口的唯一出口（另有 Alt+Space
          // 与任务栏）。只在 Windows 上出现 —— 那条通道也只有 Windows 有。
          if (WindowChrome.supported) ...<Widget>[
            _WindowButton(
              icon: Icons.remove,
              tooltip: '最小化',
              onPressed: () => WindowChrome.minimize(),
            ),
            _WindowButton(
              icon: Icons.crop_square,
              tooltip: '最大化 / 还原',
              onPressed: () => WindowChrome.maximizeRestore(),
            ),
            _WindowButton(
              icon: Icons.close,
              tooltip: '关闭',
              onPressed: () => WindowChrome.close(),
            ),
          ],
        ],
      ),
    );
  }
}

/// 标题栏右侧的窗口按钮：比普通 `IconButton` 窄一档，三个并排也不抢标题的位置。
class _WindowButton extends StatelessWidget {
  const _WindowButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    icon: Icon(icon, size: 18),
    tooltip: tooltip,
    visualDensity: VisualDensity.compact,
    style: IconButton.styleFrom(
      minimumSize: const Size(36, 32),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    onPressed: onPressed,
  );
}
