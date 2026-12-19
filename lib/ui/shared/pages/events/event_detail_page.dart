import 'package:flutter/material.dart';

import '../../../../app/app_controller.dart';
import '../../../../core/models/enums.dart';
import '../../../../core/models/event.dart';
import '../../../../core/models/project_item.dart';
import '../../../../core/models/task.dart';
import '../../theme/shape_tokens.dart';
import '../../widgets/animated_collapse.dart';
import '../../widgets/color_picker.dart';
import '../../widgets/dialogs.dart';
import '../../widgets/due_label.dart';
import '../../widgets/format.dart';
import '../../widgets/inline_editor.dart';
import '../../widgets/keyboard_dismiss_guard.dart';
import '../../widgets/labels.dart';
import '../../widgets/line_check_mark.dart';
import '../../widgets/status_selector.dart';
import '../../widgets/task_status_button.dart';
import 'fold_toggle_row.dart';
import 'task_actions.dart';
import 'task_fold.dart';

/// 展开 / 收起箭头的旋转时长（与项目页、事件页同一个节奏）。
const Duration _foldDuration = Duration(milliseconds: 180);

/// 详情页里**任务线那一段**的 key（测试用；界面上看不见）。
///
/// 为什么需要它：这一页除了任务线，顶上那张卡里也有文字，任务线的断言收在
/// 这个 key 里就不用担心别处也出现同名字样（`find.descendant(of: find.byKey(eventDetailLineKey), …)`）。
const Key eventDetailLineKey = Key('event-detail-line');

/// **待办行**的 key 前缀（测试用；界面上看不见）：`taskChecklistRowKeyPrefix + 条目 id`。
///
/// 与 [eventDetailLineKey] 同一个理由，但这里要**按条目定位**：待办行的文字
/// 与任务行、子任务行都可能重名（比如同时有一条待办和一条子任务都叫"写测试"），
/// 按键找行才不会在那种数据上误判。事件详情页与任务行（`TaskTile`）**共用**这个前缀 ——
/// 同一个前缀在两处都只有一行，语义是"这条待办的那一行"。
const String taskChecklistRowKeyPrefix = 'task-check-';

/// 事件详情：**一条任务线的可视化**。
///
/// 渲染规则（ADR-036 / ADR-053）：
///   · `standard` —— 独立节点框，沿链路**纵向串联**（框间有连线，表示"接着做"）；
///   · `subtask`  —— 渲染在父节点**框内**并缩进（叶子，无子节点）。
///
/// 这里删掉过「支路 / 分叉点 / 合流点」那一整套渲染（以及支撑它的走向边）：
/// 一条线就是一件事的脉络，节点一个接一个往下走 —— 不用先学一套图的概念。
/// 老文件里若还有 `parallel` 之类的历史类型，同样**按子任务的样子渲染**。
///
/// 新建与重命名都是**页面内直接输入**：主线在任务线末尾，子任务在各自的框内，
/// 重命名就在那一行原地改。只有"必须有副作用提示"的动作（到期 / 移动 / 归档 / 删除）
/// 才用底部面板问一句。
///
/// **事件名不在这里改**（标题栏已经写着事件名了，正文再放一遍是重复 ——
/// 与项目详情页同一条裁定）：改名收在标题右侧的 ⋮ 里，点「重命名」之后
/// **标题栏原地变成输入框**。
///
/// 顶上那张卡只回答"这条线走到哪了"（进度 + 三态）。**没有**"最近到期 / 接下来
/// 做什么"这一类摘要：做过一版（叫「时间与任务」）并装到真机，实机反馈"不好看"，
/// 整块撤掉了（见 CHANGELOG 1.5.0）。
class EventDetailPage extends StatefulWidget {
  const EventDetailPage({super.key, required this.app, required this.eventId});

  final AppController app;
  final String eventId;

  @override
  State<EventDetailPage> createState() => _EventDetailPageState();
}

class _EventDetailPageState extends State<EventDetailPage> {
  AppController get app => widget.app;

  String get eventId => widget.eventId;

  /// 标题栏是否处于"改名字"状态（与项目详情页同一套做法）。
  bool _renaming = false;

  final TextEditingController _titleController = TextEditingController();

  final FocusNode _titleFocus = FocusNode();

  /// 正在原地重命名的任务 id
  String? _renamingTaskId;

  /// 正在为哪个任务录子任务
  String? _subtaskParentId;

  /// 正在为哪个任务录"插在它后面"的新任务（没有则为 `null`）
  String? _insertAfterTaskId;

  /// 正在为哪个任务**录一条待办**（没有则为 `null`）。
  ///
  /// 待办与子任务一样走"页内输入行"，但入口在**任务动作面板**里（2026-10-11
  /// 用户口径）：任务框里不再常驻一行「加一条待办」——那一行在实机截图里
  /// 比三条待办本身还显眼，把细则区压成了"一个输入框加几条字"。
  String? _checklistParentId;

  /// 是否把**自动收起的已完成节点**全部展开（临时状态，不进偏好）。
  ///
  /// 自动收起规则本身见 `task_fold.dart`；这里只负责"我需要时能再看回来"
  /// （实机反馈：折是折对了，可是想看的时候没地方点）。
  bool _showAllFolded = false;

  @override
  void dispose() {
    _titleController.dispose();
    _titleFocus.dispose();
    super.dispose();
  }

  /// 进改名态：**全选原名**，长名字不用先删一遍（与项目详情页一致）。
  void _startRename(Event event) {
    _titleController
      ..text = event.name
      ..selection = TextSelection(
        baseOffset: 0,
        extentOffset: event.name.length,
      );
    setState(() => _renaming = true);
  }

  void _cancelRename() => setState(() => _renaming = false);

  /// 提交改名。**空名字不提交、保持原名** —— 与 `InlineTextField` 同一条约定
  /// （必填项被清空时不能把标题清没）。
  void _commitRename(Event event) {
    final next = _titleController.text.trim();
    setState(() => _renaming = false);
    if (next.isEmpty || next == event.name) return;
    final error = app.run(() => app.ws.updateEvent(event.id, name: next));
    if (error != null) _toast(error, error: true);
  }

  void _createTask({
    required String title,
    String? parentTaskId,
    TaskType type = TaskType.standard,
  }) {
    final error = app.run(
      () => app.ws.createTask(
        eventId: eventId,
        title: title,
        parentTaskId: parentTaskId,
        type: type,
      ),
    );
    if (error != null) {
      _toast(error, error: true);
      return;
    }
    // 挂完子节点就把那个框内的输入收起来，免得一屏挂着好几个输入框
    if (parentTaskId != null) {
      setState(() => _subtaskParentId = null);
    }
  }

  /// 在某个主线节点**后面**插一条新任务（2026-10-03）。
  ///
  /// 与链尾那个「新建主线任务」是同一件事的两个落点：那里排到链尾，这里插在
  /// 指定节点之后（位置由数据层取中点，见 `Workspace._orderAfter`）。
  ///
  /// 建完**把输入行收起来**：`InlineComposer` 提交后会保持展开继续录，而这一路
  /// 的锚点是不动的 —— 接着敲第二条会又插在同一个锚点后面，也就是跑到第一条前面。
  void _createTaskAfter(String anchorTaskId, String title) {
    final error = app.run(
      () => app.ws.createTask(
        eventId: eventId,
        title: title,
        afterTaskId: anchorTaskId,
      ),
    );
    if (error != null) {
      _toast(error, error: true);
      return;
    }
    setState(() => _insertAfterTaskId = null);
  }

  void _toast(String message, {bool error = false}) {
    if (!mounted) return;
    showToast(context, message, error: error);
  }

  // ---------------------------------------------------------------- 待办清单
  //
  // 四个动作都只动**那一条任务**的 `checklist`（契约 §3.4.2）：
  //   · 勾完所有待办**不会**把任务变成已完成 —— 判定只认子任务与主线节点；
  //   · 待办没勾完也**不阻塞**任务，所以这里不碰 `isTaskBlocked` 那条路；
  //   · 失败一律走同一句吐司（`app.run` 返回值就是给人看的那句话）。
  //
  // 录入这条路（`beginChecklistItem` → 框内输入行 → `endChecklistItem`）与
  // 「新建子任务」是同一个模式，两个 id 各自独立：一屏里不会有两条同时开着。

  void _createTaskChecklistItem(String taskId, String text) {
    final error = app.run(() => app.ws.addTaskChecklistItem(taskId, text));
    if (error != null) _toast(error, error: true);
  }

  void _updateTaskChecklistItemText(String taskId, String itemId, String text) {
    final error = app.run(
      () => app.ws.updateTaskChecklistItemText(taskId, itemId, text),
    );
    if (error != null) _toast(error, error: true);
  }

  void _setTaskChecklistItemDone(String taskId, String itemId, bool done) {
    final error = app.run(
      () => app.ws.setTaskChecklistItemDone(taskId, itemId, done),
    );
    if (error != null) _toast(error, error: true);
  }

  void _removeTaskChecklistItem(String taskId, String itemId) {
    final error = app.run(() => app.ws.removeTaskChecklistItem(taskId, itemId));
    if (error != null) _toast(error, error: true);
  }

  /// 这个事件下**已归档的主线节点**有几个（只在任务线为空时用来解释"为什么空"）。
  int _archivedMainLineCount() => app.ws.liveTasks
      .where((t) => t.eventId == eventId && t.parentId == null && t.archived)
      .length;

  /// 这个任务是否还有未处理的直接子任务（决定状态按钮显不显示锁形）。
  ///
  /// 与任务线里那个「下级 d/t」**同一套取数**（Q18）：两处都排除已归档的子任务 ——
  /// 以前这里自己筛一遍、`_summarize` 数的是另一次取数，同一个框里"能不能勾"
  /// 与"下级 1/3"能对不上。
  bool _blocked(Task task) => app.ws.isTaskBlocked(task.id);

  /// 下面几个是给同文件里的私有子控件用的：`setState` 是 protected，
  /// 子控件不能直接调，所以在这里开几个语义明确的入口。

  /// 交给三个子控件的**会话值对象**（2026-10-01 解 host 死结）。
  ///
  /// 改之前：`_TaskBox` / `_TaskLine` / `_EventHeader` 各自持有一个
  /// `final _EventDetailPageState host;`，然后直接读**父 State 的私有成员**
  /// （`host._subtaskParentId`、`host._renamingTaskId`、`host._blocked(...)`）。
  /// 那让父 State 的私有字段事实上成了子控件的 API：改个字段名编译器不会提醒它们，
  /// 而这三个控件**永远抽不到别的文件**（`_EventDetailPageState` 是文件私有的）
  /// —— 这个文件的行数只能涨。
  ///
  /// 现在它们只依赖这个值对象：`app` / `eventId` 是只读的，两个"正在进行中"
  /// 的状态和几个动作从这里拿。**子控件仍然不自己 `setState`**（那是 protected），
  /// 动作回到父 State 里执行 —— 但依赖的方向从"抓着父 State"变成了"收一个值对象"。
  late final _EventDetailSession session = _EventDetailSession(
    app: () => app,
    eventId: () => eventId,
    renamingTaskId: () => _renamingTaskId,
    subtaskParentId: () => _subtaskParentId,
    insertAfterTaskId: () => _insertAfterTaskId,
    isBlocked: _blocked,
    isInMainLine: isInMainLine,
    beginRename: beginRename,
    endRename: endRename,
    beginSubtask: beginSubtask,
    beginInsertAfter: beginInsertAfter,
    moveInLine: moveInLine,
    createTask: _createTask,
    createTaskAfter: _createTaskAfter,
    createTaskChecklistItem: _createTaskChecklistItem,
    updateTaskChecklistItemText: _updateTaskChecklistItemText,
    setTaskChecklistItemDone: _setTaskChecklistItemDone,
    removeTaskChecklistItem: _removeTaskChecklistItem,
    addingChecklistTo: () => _checklistParentId,
    beginChecklistItem: beginChecklistItem,
    endChecklistItem: endChecklistItem,
  );

  void beginRename(String taskId) => setState(() => _renamingTaskId = taskId);

  void endRename() => setState(() => _renamingTaskId = null);

  void beginSubtask(String taskId) => setState(() => _subtaskParentId = taskId);

  void beginInsertAfter(String taskId) =>
      setState(() => _insertAfterTaskId = taskId);

  /// 动作面板里点了「添加待办」：把那一行的输入框展开。
  void beginChecklistItem(String taskId) =>
      setState(() => _checklistParentId = taskId);

  /// 录完 / 取消：把输入行收起来（提交与取消**都走这里**，行为一致）。
  void endChecklistItem() => setState(() => _checklistParentId = null);

  /// 这条任务是不是**链上的节点**（parent_task_id == null）。
  bool isInMainLine(Task task) => task.parentId == null;

  /// 把某个主线节点在链上挪一格（上移 / 下移）。
  ///
  /// 任务线是一条链，顺序就是 `order`；分叉 / 合流那套已经删掉了（见 `Task`），
  /// 所以"调整先后"只剩下这一件事。
  void moveInLine(String taskId, {required bool up}) {
    final error = app.run(() => app.ws.moveTaskWithinLine(taskId, up: up));
    if (error != null) _toast(error, error: true);
  }

  /// 选事件标识色（`null` = 取消，`''` = 明确不要颜色）。
  Future<void> _pickColor(BuildContext context, Event event) async {
    final picked = await pickEventColor(
      context,
      current: event.color,
      // 与项目那一侧同一个口径：每支色被几个项目 / 分类 / 事件占着
      usage: app.ws.markerColorUsage(),
    );
    if (picked == null || !context.mounted) return;
    _setColor(context, event, picked.isEmpty ? null : picked);
  }

  void _setColor(BuildContext context, Event event, String? value) {
    final error = app.run(() => app.ws.setEventColor(event.id, value));
    if (error != null && context.mounted) {
      showToast(context, error, error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final ws = app.ws;
        final event = ws.findEvent(eventId);
        if (event == null || event.deleted) {
          return Scaffold(
            appBar: AppBar(title: const Text('事件')),
            body: const Center(child: Text('这个事件已被删除')),
          );
        }

        final mainLine = ws.mainLineOf(eventId);
        // 「已完成的老节点自动收起」：只留**当前节点的上一个节点**
        // （实机反馈：做完的任务一多，任务线就长得看不清现在做到哪了）
        final autoFoldedIds = autoFoldedMainLineIds(
          mainLine,
          // 用户手动展开过的**不折**（显式选择优先于自动规则）
          userExpanded: (id) =>
              app.isExpanded(id, defaultExpanded: false) &&
              app.ws.prefs.expandedIds.contains(id),
        );
        // 用户按了"展开"就全画出来：自动收起是默认视图，不是不可逾越的规则
        final foldedIds = _showAllFolded ? const <String>{} : autoFoldedIds;

        return Scaffold(
          appBar: AppBar(
            // 改名态：标题栏**原地变成输入框**（与项目详情页同一套交互）
            title: _renaming
                // 键盘收起 = **按「保存」处理**（ADR-087）：与项目详情页那个改名框
                // 同一套语义 —— 就地确认式的改名，收键盘就是"改好了"。
                ? KeyboardDismissGuard(
                    isFocused: () => _titleFocus.hasFocus && _renaming,
                    onKeyboardDismissed: () => _commitRename(event),
                    child: TextField(
                      controller: _titleController,
                      focusNode: _titleFocus,
                      autofocus: true,
                      textInputAction: TextInputAction.done,
                      style: Theme.of(context).textTheme.titleLarge,
                      decoration: const InputDecoration(
                        isDense: true,
                        hintText: '事件名',
                        border: InputBorder.none,
                      ),
                      onSubmitted: (_) => _commitRename(event),
                    ),
                  )
                // 平时：标题旁立一根事件标识色的竖条（与项目详情页同一个控件、同一套系统）
                : Row(
                    children: <Widget>[
                      ProjectColorBar(color: event.color, height: 22),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          event.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
            actions: _renaming
                ? <Widget>[
                    IconButton(
                      tooltip: '取消',
                      icon: const Icon(Icons.close),
                      onPressed: _cancelRename,
                    ),
                    IconButton(
                      tooltip: '保存',
                      icon: const Icon(Icons.check),
                      onPressed: () => _commitRename(event),
                    ),
                  ]
                : <Widget>[
                    // 标识色入口：与项目详情页那个调色板图标一致
                    IconButton(
                      tooltip: event.color == null
                          ? '标识色：点一下选'
                          : '标识色 ${event.color}，长按可清除',
                      icon: Icon(
                        Icons.palette_outlined,
                        color:
                            colorOfHex(event.color) ??
                            Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () => _pickColor(context, event),
                      onLongPress: event.color == null
                          ? null
                          : () => _setColor(context, event, null),
                    ),
                    PopupMenuButton<String>(
                      tooltip: '更多',
                      onSelected: (value) async {
                        switch (value) {
                          case 'rename':
                            _startRename(event);
                            break;
                          case 'archive':
                            final error = app.run(
                              () => ws.setEventArchived(eventId, true),
                            );
                            if (!context.mounted) return;
                            if (error != null) {
                              showToast(context, error, error: true);
                              return;
                            }
                            showToast(context, '已归档，整条任务线一起归档');
                            Navigator.of(context).maybePop();
                            break;
                          case 'delete':
                            await _deleteEvent(context, event);
                            break;
                        }
                      },
                      itemBuilder: (_) => const <PopupMenuEntry<String>>[
                        // 事件名只在标题栏改（正文不再摆一份，见类文档）
                        PopupMenuItem<String>(
                          value: 'rename',
                          child: Text('重命名'),
                        ),
                        PopupMenuItem<String>(
                          value: 'archive',
                          child: Text('归档整条任务线'),
                        ),
                        PopupMenuItem<String>(
                          value: 'delete',
                          child: Text('删除整条任务线'),
                        ),
                      ],
                    ),
                  ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
            children: <Widget>[
              // 事件自身的状态与进度
              _EventHeader(session: session, event: event),
              const SizedBox(height: 12),
              if (mainLine.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 4, 12),
                  child: Text(
                    // 「空了」有两种（Q18）：新事件确实没任务，和节点全被归档了。
                    // 已归档节点不再画在任务线上，所以后者必须说清去哪找回。
                    _archivedMainLineCount() > 0
                        ? '这条线的 ${_archivedMainLineCount()} 个主线节点都已归档，'
                              '去「归档区 → 已归档」取消归档'
                        : '还没有主线任务',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                )
              else ...<Widget>[
                // 折叠开关放在任务线最上面：被收起来的节点就在它下面
                if (autoFoldedIds.isNotEmpty)
                  FoldToggleRow(
                    hiddenCount: autoFoldedIds.length,
                    expanded: _showAllFolded,
                    onTap: () =>
                        setState(() => _showAllFolded = !_showAllFolded),
                  ),
                // 任务线整体挂一个 key（`eventDetailLineKey`）：界面测试要能
                // "只看任务线"地断言 —— 上面那张卡里的「接下来」会把当前节点的
                // 标题再写一遍，按全屏 count 去数就会数出两个。
                Column(
                  key: eventDetailLineKey,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (var i = 0; i < mainLine.length; i += 1)
                      // 被自动收起的已完成老节点：不画它、也不画它前面那条连线
                      if (!foldedIds.contains(mainLine[i].id)) ...<Widget>[
                        // 相邻节点之间画一道连线，表示"接着做"
                        if (i > 0 && !foldedIds.contains(mainLine[i - 1].id))
                          const _VerticalConnector(),
                        // 每个节点框按 id 认身份：展开 / 收起自动收起的节点时，后面的框
                        // 会整体往上挪，按位置错配就会把它们行内的动画重放一遍（实机反馈）
                        KeyedSubtree(
                          key: ValueKey<String>('node-${mainLine[i].id}'),
                          child: _TaskBox(session: session, task: mainLine[i]),
                        ),
                        // 「插在它后面」的输入行就地长在这个节点下方（2026-10-03）：
                        // 与链尾那个「新建主线任务」同一套 `InlineComposer`，
                        // 只是落点由 `order` 决定，不再只能排到链尾。
                        AnimatedCollapse(
                          expanded: _insertAfterTaskId == mainLine[i].id,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: InlineComposer(
                              label: '插在它后面',
                              hint: '任务名',
                              leading: Icons.playlist_add,
                              dense: true,
                              onCreate: (title) =>
                                  _createTaskAfter(mainLine[i].id, title),
                            ),
                          ),
                        ),
                      ],
                  ],
                ),
              ],
              const SizedBox(height: 16),
              Card(
                margin: EdgeInsets.zero,
                child: InlineComposer(
                  label: '新建主线任务',
                  hint: '任务名',
                  onCreate: (title) => _createTask(title: title),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _deleteEvent(BuildContext context, Event event) async {
    // 确认框与任务数都走共享实现（`task_actions.dart` 的 `confirmDeleteEvent`）：
    // 这里原来自己弹一遍，文案与列表页逐字相同、任务数却用内联的
    // `allTasks.where(eventId 匹配 && !deleted)` 另算一遍 ——
    // 与 cascade 的 `eventDeletionTaskIds` 当时恰好等价，属"等爆耦合"。
    if (!await confirmDeleteEvent(context, app, event)) return;
    if (!context.mounted) return;
    final error = app.run(() => app.ws.deleteEvent(event.id));
    if (!context.mounted) return;
    if (error != null) {
      showToast(context, error, error: true);
      return;
    }
    Navigator.of(context).maybePop();
  }
}

/// 事件自身：三态 + 主线完成情况。
///
/// **没有名字字段**：名字在标题栏（改名走标题栏的 ⋮ →「重命名」），
/// 正文再放一遍只是把同一句话写两次。
///
/// 也**没有**"最近到期 / 接下来做什么"：那一版（「时间与任务」）做完实机反馈不满意，
/// 整块撤掉了（见 CHANGELOG 1.5.0）。卡里只留"这条线走到哪了"。
/// 三个子控件（页头 / 任务框 / 任务行）与父 State 之间的**唯一接口**。
///
/// 它存在的理由写在 `_EventDetailPageState.session` 的文档里：在那之前子控件
/// 各自持有父 State 并直接读它的私有成员，于是"父 State 的私有字段"成了子控件的
/// API、而子控件永远抽不出这个文件。
///
/// 三个"正在进行中"的状态（[renamingTaskId] / [subtaskParentId] /
/// [insertAfterTaskId]）是**取值函数**而不是字段：父 State 每次 `setState` 都重建
/// 子树，所以子控件每次 build 都要拿到**当前**的值 —— 存一份快照会在
/// rename / 加子任务 / 插节点之后停在旧值上。
class _EventDetailSession {
  const _EventDetailSession({
    required this.app,
    required this.eventId,
    required this.renamingTaskId,
    required this.subtaskParentId,
    required this.insertAfterTaskId,
    required this.isBlocked,
    required this.isInMainLine,
    required this.beginRename,
    required this.endRename,
    required this.beginSubtask,
    required this.beginInsertAfter,
    required this.moveInLine,
    required this.createTask,
    required this.createTaskAfter,
    required this.createTaskChecklistItem,
    required this.updateTaskChecklistItemText,
    required this.setTaskChecklistItemDone,
    required this.removeTaskChecklistItem,
    required this.addingChecklistTo,
    required this.beginChecklistItem,
    required this.endChecklistItem,
  });

  /// 控制器。与下面两个状态一样是**取值函数**，不是字段（2026-10-01 核验改）。
  ///
  /// 我第一版写成 `final AppController app`，由 `late final session = ...` 传进来，
  /// 于是它在 session 创建那一刻被**定死**；而旧代码是每帧读 `host.app`。
  /// 核验指出这是我自己新埋的坑，而且与我给两个状态用取值函数的理由**自相矛盾**
  /// —— 同一个"别存快照"的道理对 `app` 一样成立。今天那 5 个构造点都是从
  /// `MaterialPageRoute` 捕获的稳定值，所以触发不到；但没理由留这个不一致。
  final AppController Function() app;

  /// 这条事件的 id。同上，取当前值。
  final String Function() eventId;

  /// 正在原地重命名的任务 id（没有则为 `null`）。
  final String? Function() renamingTaskId;

  /// 正在为哪个任务录子任务（没有则为 `null`）。
  final String? Function() subtaskParentId;

  /// 正在为哪个主线节点录"插在它后面"的新任务（没有则为 `null`）。
  final String? Function() insertAfterTaskId;

  /// 这条任务还有未处理的直接子任务 → 状态按钮显示锁形。
  final bool Function(Task) isBlocked;

  /// 这条任务是不是链上的节点（`parent_task_id == null`）。
  final bool Function(Task) isInMainLine;

  final void Function(String taskId) beginRename;
  final void Function() endRename;
  final void Function(String taskId) beginSubtask;
  final void Function(String taskId) beginInsertAfter;
  final void Function(String taskId, {required bool up}) moveInLine;

  /// 新建任务（子任务在框内录，主线插在某条之后也走这里）。签名照
  /// `_EventDetailPageState._createTask`。
  final void Function({
    required String title,
    String? parentTaskId,
    TaskType type,
  })
  createTask;

  /// 在某个主线节点后面插一条新任务。签名照
  /// `_EventDetailPageState._createTaskAfter`。
  final void Function(String anchorTaskId, String title) createTaskAfter;

  /// 待办清单的四个动作（签名照 `_EventDetailPageState._checklist*`）。
  ///
  /// 它们**只动那一条任务的 `checklist`**：不碰任务状态、不碰子任务、
  /// 也不触发"已完成父节点退回"。见 `WorkspaceTaskChecklist` 的类文档。
  final void Function(String taskId, String text) createTaskChecklistItem;
  final void Function(String taskId, String itemId, String text)
  updateTaskChecklistItemText;
  final void Function(String taskId, String itemId, bool done)
  setTaskChecklistItemDone;
  final void Function(String taskId, String itemId) removeTaskChecklistItem;

  /// 正在为哪个任务录待办（没有则为 `null`）。
  ///
  /// 与 [subtaskParentId] 同一个套路：入口在动作面板，落到任务框里的一行输入。
  final String? Function() addingChecklistTo;

  final void Function(String taskId) beginChecklistItem;
  final void Function() endChecklistItem;
}

/// 事件详情页头（进度 / 标识色 / 搁置 / 归档那一行）。
///
class _EventHeader extends StatelessWidget {
  const _EventHeader({required this.session, required this.event});

  final _EventDetailSession session;
  final Event event;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final app = session.app();
    // 进度**只认一个算法**（与事件列表卡头共用 `checkEventCompletion`）：
    // 分子含"已搁置"、分母排除"已归档"（Q17）
    final completion = app.ws.checkEventCompletion(event.id);
    final done = completion.judgedChildCount - completion.unfinishedCount;

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              completion.judgedChildCount == 0
                  ? '主线还没有可判定的任务'
                  : '主线 $done/${completion.judgedChildCount} 已完成'
                        '${completion.canComplete ? '，可以标记事件完成了' : ''}',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            // 与项目详情页同一个控件：胶囊里套小胶囊、无分割线
            StatusPillSelector<NodeStatus>(
              values: NodeStatus.values,
              selected: event.status,
              labelOf: nodeStatusLabel,
              onSelected: (status) {
                final error = app.run(
                  () => app.ws.setEventStatus(event.id, status),
                );
                if (error != null) showToast(context, error, error: true);
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 主线框之间的连线（表示"接着做这件事"）。
class _VerticalConnector extends StatelessWidget {
  const _VerticalConnector();

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.outlineVariant;
    return SizedBox(
      height: 28,
      child: Align(
        alignment: Alignment.centerLeft,
        child: Padding(
          padding: const EdgeInsets.only(left: 30),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(width: 2, height: 10, color: color),
              Icon(Icons.arrow_drop_down, size: 18, color: color),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一个任务节点框：自身 + 框内的下级任务。
///
/// 框内的行**不区分类型**：新数据里只会有 `subtask`；老数据里可能还有 `parallel`
/// （已废除的框内并列），同样按子任务的样子排在框里 —— 信息不丢，也不再为它
/// 维护一套并排渲染。
class _TaskBox extends StatelessWidget {
  const _TaskBox({required this.session, required this.task});

  final _EventDetailSession session;
  final Task task;

  @override
  Widget build(BuildContext context) {
    final app = session.app();
    final eventId = session.eventId();
    // 框内的下级：新数据只有子任务；老数据里的 `parallel` 也排在这儿
    final children = app.ws.subtasksOf(task.id, eventId: eventId);
    final theme = Theme.of(context);
    final addingSubtask = session.subtaskParentId() == task.id;
    final isDone = task.status != NodeStatus.pending;

    // 已完成（含已搁置）的任务**默认折叠**下级：减少视觉噪音。
    // 但**不改变顺序** —— 主线是一条链，把已完成的挪到末尾会破坏"接着做"的语义，
    // 所以这里是就地缩成一行，而不是重新分组。
    final expanded = app.isExpanded(task.id, defaultExpanded: !isDone);
    final hasChildren = children.isNotEmpty;
    // 待办清单（契约 §3.4.2）：任务内部的细则，与子任务是两回事。
    // **没有待办、或有没勾完的待办 ⇒ 默认展开**，默认值只问一件事：
    // "这里还有没有活要干"。注意"一条都没有"也算展开 —— 否则新任务里
    // 那一行「加一条待办」会被自己收起来，第一条细则根本没地方加
    // （`task_checklist_test` 里那条用例就是冲这个来的）。
    // 用户显式点过的话以他的选择为准（`isExpanded` 的语义，见 `UiPrefs`）。
    final checklist = app.ws.taskChecklistOf(task.id);
    final checklistOpen = app.isExpanded(
      'checklist-${task.id}',
      // 默认值只问一件事："这条任务下面还有没有没做完的细则"。
      //   · 有没勾完的 ⇒ 展开（要看的就是它）；
      //   · 一条都没有 ⇒ 也展开 —— 那一行「加一条待办」就在展开区里，
      //     收起来等于"新任务永远加不上第一条细则"
      //     （`task_checklist_test` 的"就地录入"那条用例抓的就是这个）；
      //   · 全勾完了 ⇒ 收起，只在摘要行留一个「待办 3/3」。
      defaultExpanded: checklist.isEmpty || checklist.any((item) => !item.done),
    );
    final accent = isDone
        ? theme.colorScheme.outlineVariant
        : theme.colorScheme.primary;

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      // 主任务框描一圈主题色：与框内那些"没有描边"的子任务行区分开。
      // 形状取 `shape_tokens` 的卡片档，不再就地写 `circular(12)`（《界面规范》§2）。
      shape: AppShapes.card.copyWith(
        side: BorderSide(color: accent, width: isDone ? 1 : 1.4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _TaskLine(
            session: session,
            task: task,
            indent: 0,
            childSummary: _summarize(children),
            blocked: session.isBlocked(task),
            collapsible: hasChildren,
            expanded: expanded,
            onToggle: () => app.setExpanded(task.id, expanded: !expanded),
          ),
          if (hasChildren && !expanded)
            _CollapsedChildrenHint(
              count: children.length,
              onTap: () => app.setExpanded(task.id, expanded: true),
            ),
          // 待办清单排在下级**之前**：它是这条任务自己的细则，先细则、后下级。
          _TaskChecklist(
            session: session,
            task: task,
            items: checklist,
            expanded: checklistOpen,
            onToggle: () => app.setExpanded(
              'checklist-${task.id}',
              expanded: !checklistOpen,
            ),
            // 正在录待办时**不受折叠状态影响**：已完成的任务默认是折叠的，
            // 如果这里再串上 `checklistOpen`，「添加待办」就会什么都不发生 ——
            // 与子任务那处同一条教训（见下面 `addingSubtask` 的注释）。
            adding: session.addingChecklistTo() == task.id,
          ),
          // 子任务列表**长出来**而不是啪地出现（2026-09-28 实机反馈：
          // 给所有展开 / 收起动作加动画）
          AnimatedCollapse(
            expanded: expanded,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (final child in children)
                  KeyedSubtree(
                    key: ValueKey<String>('child-${child.id}'),
                    child: _TaskLine(
                      session: session,
                      task: child,
                      indent: 1,
                      blocked: session.isBlocked(child),
                    ),
                  ),
              ],
            ),
          ),
          // 正在录下级时**不受折叠状态影响**：已完成 / 已搁置的任务默认是折叠的，
          // 如果这里再串上 `expanded`，「点新建子任务」就会什么都不发生 ——
          // 用户只会觉得"这个功能坏了"（实测复现过一次）。
          Padding(
            padding: const EdgeInsets.only(left: 20),
            child: AnimatedCollapse(
              expanded: addingSubtask,
              child: InlineComposer(
                label: '新建子任务',
                hint: '子任务名',
                leading: Icons.subdirectory_arrow_right,
                dense: true,
                onCreate: (title) => session.createTask(
                  title: title,
                  parentTaskId: task.id,
                  type: TaskType.subtask,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  static String? _summarize(List<Task> children) {
    if (children.isEmpty) return null;
    // 分子只数 `done`，分母是这里拿到的**未归档**子任务（Q18）——
    // 与 [Workspace.isTaskBlocked] / 状态按钮上的"锁"用的是同一批子任务。
    // `ignored`（已搁置）刻意不算"完成"：它只是"不做了"，行内有图标区分，
    // 而"能不能勾"要等它显式变成 done。
    final done = children.where((c) => c.status == NodeStatus.done).length;
    return '下级 $done/${children.length}';
  }
}

/// 折叠起来的下级摘要（已完成的任务默认是折叠的）。
class _CollapsedChildrenHint extends StatelessWidget {
  const _CollapsedChildrenHint({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 12, 10),
        child: Row(
          children: <Widget>[
            Icon(Icons.unfold_more, size: 14, color: theme.colorScheme.outline),
            const SizedBox(width: 4),
            Text(
              '已折叠 $count 个下级',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 任务框里的**待办清单**（契约 §3.4.2）。
///
/// 与子任务的分工（这是整块功能的重点）：
///   · **没有从属符** —— 这里刻意不画子任务那套"短竖线 + `subdirectory_arrow_right`"。
///     待办不是从属的节点，它只是这条任务的细则；层级只靠**缩进 + 浅底**表示；
///   · **圆形勾选** —— 项目实现清单是方形 `Checkbox`、下级清单是圆形，
///     这里也用圆形：它勾的是"我自己这条任务下面的细则"；
///   · **勾选不改任务状态** —— 勾完所有待办**不会**把任务变成已完成，
///     这是数据层的边界（`WorkspaceTaskChecklist`），界面不越权去补一个"自动完成"。
///
/// 折叠与摘要：有未勾完的待办时默认展开（由调用方给 `expanded` 的默认值），
/// 收起时留一行「待办 d/t」——**与任务行那行「下级 d/t」同一套写法**。
/// 待办本来就空时**不留摘要行**（空清单没有进度可写）。
///
/// 录入：**这一块自己不常驻输入行**，只有 [adding] 为真（动作面板里点了
/// 「添加待办」）时才在末行长出一个输入框 —— 见 `_ChecklistComposer` 的注释。
class _TaskChecklist extends StatelessWidget {
  const _TaskChecklist({
    required this.session,
    required this.task,
    required this.items,
    required this.expanded,
    required this.onToggle,
    required this.adding,
  });

  final _EventDetailSession session;
  final Task task;
  final List<ProjectItem> items;
  final bool expanded;
  final VoidCallback onToggle;

  /// 正在给这条任务录一条待办（`_checklistParentId == task.id`）。
  final bool adding;

  /// 待办自己没有到期日，**继承宿主任务**：任务逾期即待办逾期。
  ///
  /// 走的是与任务行、列表页、逾期横幅**同一把尺子** `isTaskRowOverdue`
  /// （未完成 + 未归档事件 + 过了那个时间点），所以不会出现"任务红了、
  /// 它下面的待办不红"这种两套说法。日期本身不重复写在每一行上：
  /// 待办行再挂一遍同一个日期，同一屏里就有五个一样的日期。
  bool _overdue(BuildContext context, AppController app) => isTaskRowOverdue(
    task.dueAt,
    pending: task.status == NodeStatus.pending,
    muted: app.ws.isEventMutedForDue(task.eventId),
  );

  @override
  Widget build(BuildContext context) {
    final app = session.app();
    final overdue = _overdue(context, app);
    final done = items.where((item) => item.done).length;
    // 摘要只在"有东西可摘要"时出现（空清单给 null，整行不画）
    final summary = items.isEmpty ? null : '待办 $done/${items.length}';

    return Padding(
      // **整块缩进一档**（左 28 / 右 16）：`Padding` 是"往内缩"，之前写成 `left: 40`
      // 时这一块比卡片还宽，直接压在卡片边框外面（截图里左边多出一截）。
      // 缩进由**里面**再分三级：标题图标 36、勾选圈 60、条目文字 86，
      // 而子任务行的文字在 113 —— 四档从外到内排开，"谁挂在谁下面"一眼看得出来。
      //
      // **没有底色**（2026-10-11 用户口径："若无必要，不要搞这个浅灰色的底"）：
      // 层级只靠缩进表达。这一条踩过三次，记在这里免得再来一次 ——
      //   · `surfaceContainerHighest@35%` 叠在卡片底 `surfaceContainerLow` 上：
      //     这两档在本主题里是**同一个值**（`app_theme.dart` 的 `_neutralize`
      //     把 surface 家族统一成中性灰，截图取色卡片底与"块底"都是 `#f3f3f3`），
      //     等于没画；
      //   · 换成不透明的 `surfaceContainerHighest`，仍然没画出来；
      //   · 最后用 `onSurface@4.5%` 的遮罩**确实画出来了**（取色 `#eaeaea`），
      //     但用户看着不好看 —— 所以这条路整条撤掉。
      //
      // 上下留白**收到最小**（2026-10-11 用户口径："待办有点靠下了，不够紧凑"）：
      // 实机逐行量过 —— 任务行内容到 816、第一条待办从 1022 才开始，中间 206px
      // 全是空的，其中"摘要行下方 → 条目"那一段就占 55px。现在 top 2 / bottom 2。
      padding: const EdgeInsets.only(left: 28, right: 16, top: 2, bottom: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (summary != null)
            _ChecklistHeader(
              summary: summary,
              expanded: expanded,
              overdue: overdue,
              onToggle: onToggle,
            ),
          // 条目区**单独一层**收起壳，录入行在它外面 —— 正在录待办时
          // 不能被"全勾完 ⇒ 默认收起"那条规则收走（收了就等于点了没反应）。
          AnimatedCollapse(
            expanded: expanded || adding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (final item in items)
                  KeyedSubtree(
                    key: ValueKey<String>(
                      '$taskChecklistRowKeyPrefix${item.id}',
                    ),
                    child: _TaskChecklistRow(
                      session: session,
                      task: task,
                      item: item,
                      overdue: overdue,
                    ),
                  ),
                // 录入行**平时不画**（2026-10-11 用户口径）：入口是任务动作面板里的
                // 「添加待办」，点完才在这里展开输入框 —— 确认（非空才真的加）
                // 与取消都把它收回去。
                if (adding)
                  _ChecklistComposer(
                    taskId: task.id,
                    onCreate: session.createTaskChecklistItem,
                    onDone: session.endChecklistItem,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 待办区的标题行：`⌄ 待办 0/3`，点它收起 / 展开。
///
/// 它**没有自己的底色**：这一块整体都靠缩进与字号分层（见 `_TaskChecklist` 的注释）。
class _ChecklistHeader extends StatelessWidget {
  const _ChecklistHeader({
    required this.summary,
    required this.expanded,
    required this.overdue,
    required this.onToggle,
  });

  final String summary;
  final bool expanded;
  final bool overdue;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      // 点这一行收起 / 展开（与"已折叠 N 个下级"同一套习惯）
      onTap: onToggle,
      child: Padding(
        // **摘要与任务标题、日期同一条竖线**（2026-10-11 修"收起时很不协调"）：
        //   · 图标与条目勾选圈共用 36 宽的那一槽（图标居中 ⇒ 落在 14+18 = 32，
        //     勾选圈落在 14+6 = 20，两者竖着看是"一列标记"）；
        //   · 摘要文字接在槽位之后 ⇒ 与任务标题、到期日同一条左缘。
        // 之前给的是 22/8 的固定间距，摘要正好落在标题与条目**中间**那一档，
        // 收起时就成了一行"不靠左也不靠右"的字，截图里看着最刺眼的就是它。
        // 上下 4：摘要与条目是一件事的两行，中间不留空档。
        padding: const EdgeInsets.fromLTRB(14, 4, 12, 4),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 36,
              child: Icon(
                expanded ? Icons.expand_less : Icons.expand_more,
                size: 16,
                color: theme.colorScheme.outline,
              ),
            ),
            Text(
              summary,
              style: theme.textTheme.labelMedium?.copyWith(
                color: overdue
                    ? theme.colorScheme.error
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 待办区的**录入行**：点任务动作面板里的「添加待办」才在这里长出来。
///
/// 为什么不直接用 `InlineComposer`：它收起时是一个整行 `ListTile` ——
/// 加号 24、上下内边距按列表项给，**比它上面那几条待办本身还重**。实机截图里
/// 那一行"+"抢在三条细则前面，读起来像这页的主按钮。
///
/// **连着一路录**（2026-10-15 用户要求）：按确认键建出一条之后输入框**不收起**，
/// 清空接着录下一条；退出只有三条路 —— **点空白处 / 点叉号 / 收起键盘**。
/// 从前每建一条就收一次（`onDone` 在提交里被调），录五条要点五次「添加待办」。
class _ChecklistComposer extends StatefulWidget {
  const _ChecklistComposer({
    required this.taskId,
    required this.onCreate,
    required this.onDone,
  });

  final String taskId;
  final void Function(String taskId, String text) onCreate;

  /// 收起这一行（**取消 / 收键盘 / 点空白**走它）。父 State 据此清掉"正在录待办"的 id。
  ///
  /// ⚠️ **提交那条路不再走它**：建完一条要继续录（见类注释）。
  final VoidCallback onDone;

  @override
  State<_ChecklistComposer> createState() => _ChecklistComposerState();
}

class _ChecklistComposerState extends State<_ChecklistComposer> {
  void _done() {
    if (!mounted) return;
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    // 键盘顶上来时把这一行抬到键盘之上：输入行贴着屏幕底、又被键盘盖住的话，
    // 用户根本看不见自己在打什么（`InlineComposer` 那边也做同一件事）。
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return TapRegion(
      // **点这一小块之外**就收起来（用户列出的三个退出条件之一）。
      //
      // 为什么用 `onTapOutside` 而不是 `onTap`：它按"渲染对象"判内外，
      // 所以点输入框自己的内边距、点它两个按钮都不算"外面"，
      // 而点这一块以外的任何地方（别人一行、卡片、页面留白）都算。
      onTapOutside: (_) => _done(),
      child: Padding(
        // 与待办行同一档左内边距：输入的文字与上面的条目对齐
        padding: EdgeInsets.only(
          left: 22,
          right: 12,
          bottom: keyboard > 0 ? keyboard : 0,
        ),
        child: InlineTextField(
          value: '',
          hint: '这条任务里的一个步骤',
          maxLines: 2,
          showEditIcon: false,
          autofocus: true,
          // 建完一条**留在编辑态**、清空接着录（见类注释）
          submitKeepsEditing: true,
          padding: const EdgeInsets.symmetric(vertical: 4),
          onSubmitted: (text) {
            // **空的什么都不加**：空提交已经在 `InlineTextField` 里走成"收起"，
            // 不会走到这里；这里再兜一道，语义写在明面上。
            final trimmed = text.trim();
            if (trimmed.isNotEmpty) widget.onCreate(widget.taskId, trimmed);
          },
          // 点取消 / 收键盘：收起这一行（同一个出口）
          onEditClosed: _done,
        ),
      ),
    );
  }
}

/// 一行待办：圆形勾选 + 文字。点勾选切换完成，点文字**就地改名**，长按出删除。
///
/// 长按才出操作，是照项目清单那一套（点这一行本身就是改名，再挂一个小图标
/// 只是多一个看不出区别的记号，2026-09-28 实机反馈）。
class _TaskChecklistRow extends StatelessWidget {
  const _TaskChecklistRow({
    required this.session,
    required this.task,
    required this.item,
    required this.overdue,
  });

  final _EventDetailSession session;
  final Task task;
  final ProjectItem item;
  final bool overdue;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onLongPress: () => _showActions(context),
      child: Padding(
        // 行距收到 1（2026-10-11 再一次收紧）：按钮 24 高 + 上下各 1 ⇒ 一行约 26dp，
        // 三行待办不再把任务框撑长。第一版是 4 + 34 高的按钮，一行占掉 113px。
        //
        // 2026-10-16 实机复测（用户："待办之间间距太高了"）：一行占到 **50dp**，
        // 而这一行的内容（20dp 的字 + 上下各 1）只有 22dp。多出来的 28dp 全在
        // 那颗按钮上 —— `IconButton` 的 `tapTargetSize` 默认是
        // `MaterialTapTargetSize.padded`，它会**无视 `constraints`** 把命中区撑到
        // 48dp（Material 的最小触摸目标）。所以只留 `constraints` 是不够的，
        // 必须同时把 `tapTargetSize` 换成 `shrinkWrap` 才真的按 24 报尺寸。
        //
        // 代价说清楚：命中区因此只有 24dp（低于 Material 建议的 48dp）。
        // 这一条是**刻意的**（用户要的就是更紧凑），而且它旁边整行还能长按出操作面板，
        // 勾选不是这条路上唯一的落点。
        padding: const EdgeInsets.fromLTRB(22, 1, 12, 1),
        child: Row(
          children: <Widget>[
            // 待办行**不给状态按钮**（那是三态、还带锁），只给两态勾选：
            // 点它 = 勾上 / 取消，与项目清单的勾选框同一套手感。
            //
            // 按钮压到 24×24（记号 18）：它只勾一条细则，掂量与待办的字号相称；
            // 任务行那颗 22 的完成钮仍是全页最"重"的一颗，主次不会颠倒。
            //
            // 记号本身是「一条直线勾上时下折成对勾」（2026-10-15）：原来那个
            // 空心圆 / 实心圆换成了 `LineCheckMark`。
            //
            // ⚠️ **为什么不能只给 `constraints`**（2026-10-16 实机量出来的）：
            // `IconButton` 有一条压不过去的最小触摸目标 —— Material 3 里它会自己把
            // 命中区撑到 48dp 高，`constraints` 与 `iconSize` 都管不了它
            // （同名的 `tapTargetSize` 构造参数在当前 Flutter 版本上已经不存在）。
            // 量出来的代价：一行待办因此排到 **50dp**，而这一行的内容只有 22dp，
            // 用户看到的就是"待办之间间距太高了"（他的原话）。
            //
            // 收紧的口子在**样式层**：`IconButton.styleFrom(tapTargetSize: shrinkWrap)`
            // 把高度交给 `constraints`，而**宽度仍然走默认的 40**
            // （与 `iconSize: 18` 配出来的默认宽度一致）—— 这一行的文字左缘
            // 正是靠那 40 撑出来的，跟着一起收会把这行的缩进弄丢
            // （实测：文字从 113 掉到 98，比子任务还靠左）。
            Tooltip(
              message: item.done ? '取消勾选' : '勾上',
              child: IconButton(
                iconSize: lineCheckMarkSize,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 40, minHeight: 24),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: LineCheckMark(
                  key: lineCheckMarkKey(item.id),
                  checked: item.done,
                ),
                onPressed: () => session.setTaskChecklistItemDone(
                  task.id,
                  item.id,
                  !item.done,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: InlineTextField(
                value: item.text,
                hint: '这条任务里的一个步骤',
                maxLines: 2,
                showEditIcon: false,
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                textStyle: item.done
                    ? theme.textTheme.bodyMedium?.copyWith(
                        decoration: TextDecoration.lineThrough,
                        color: theme.colorScheme.outline,
                      )
                    : theme.textTheme.bodyMedium?.copyWith(
                        color: overdue ? theme.colorScheme.error : null,
                      ),
                onSubmitted: (text) =>
                    session.updateTaskChecklistItemText(task.id, item.id, text),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 长按：只放删除。
  ///
  /// **改名不在这里**：点这一行的文字本身就是改名（`InlineTextField`），
  /// 再挂一个"重命名"只是把同一件事说两遍 —— 项目清单那边也把行尾那支小铅笔
  /// 删掉过（2026-09-28 实机反馈）。要不要能改、改成什么，都由那一行自己回答。
  ///
  /// **删除不弹二次确认**：待办是轻量内容，误删重打一句就好，弹确认反而烦
  /// （与项目清单同一条口径）。
  Future<void> _showActions(BuildContext context) async {
    final value = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                item.text,
                style: Theme.of(sheetContext).textTheme.titleMedium,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除这条待办'),
              subtitle: const Text('点这一行的文字可以直接改；删除不弹二次确认'),
              onTap: () => Navigator.of(sheetContext).pop('delete'),
            ),
          ],
        ),
      ),
    );
    if (value == null || !context.mounted) return;
    if (value == 'delete') session.removeTaskChecklistItem(task.id, item.id);
  }
}

/// 一行任务（框标题行或框内子任务行）。
class _TaskLine extends StatelessWidget {
  const _TaskLine({
    required this.session,
    required this.task,
    required this.indent,
    this.childSummary,
    this.blocked = false,
    this.collapsible = false,
    this.expanded = true,
    this.onToggle,
  });

  final _EventDetailSession session;
  final Task task;
  final int indent;
  final String? childSummary;

  /// 还有未处理的直接子任务 → 状态按钮显示锁形（灵感 14）
  final bool blocked;

  /// 有下级可折叠时才显示展开/收起按钮
  final bool collapsible;
  final bool expanded;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final app = session.app();
    final theme = Theme.of(context);
    // 逾期高亮与列表页、横幅**同一把尺子**：判据收在 `isTaskRowOverdue` 一处
    // （`isOverdue` + 状态 + **事件是否已搁置**）。这里原先漏了最后那条，
    // 于是同一条任务在详情页是红的、在列表和横幅里不算逾期（2026-10-03 修）。
    final overdue = isTaskRowOverdue(
      task.dueAt,
      pending: task.status == NodeStatus.pending,
      muted: app.ws.isEventMutedForDue(task.eventId),
    );
    final done = task.status == NodeStatus.done;
    final summary = childSummary;
    // 到期日走全应用统一口径（`dueLabelOf`）：默认"绝对日期 + 剩余天数"，
    // 只有宽度真的放不下时才退成相对日。有下级汇总时那一行还要放
    // 「下级 x/y」，1.6 倍字体下会顶到行尾，所以余量多留一点。
    // 预留 = 行里固定的那一份 + 「下级 x/y」**实测**的宽度。
    // 原先这里拍的是 `summary == null ? 200 : 300` —— 于是只要有子任务，
    // 那一行的到期日就一律被截成短句（用户实机反馈"有子任务的就不显示完整日期"，
    // 2026-10-04 量过之后改成按实际宽度加）。
    final due = dueLabelOf(
      context,
      task.dueAt,
      reservedWidth: summary == null
          ? dueRowReservedWidth
          : dueRowReservedWidth + labelWidthOf(context, summary) + 8,
    );

    // 层级区分：主任务是 titleSmall（更大更重），子任务降到 bodySmall 并缩进
    final baseStyle = indent > 0
        ? theme.textTheme.bodySmall
        : theme.textTheme.titleSmall;
    final titleStyle = done
        ? baseStyle?.copyWith(
            decoration: TextDecoration.lineThrough,
            color: theme.colorScheme.outline,
          )
        : baseStyle;

    if (session.renamingTaskId() == task.id) {
      return Padding(
        padding: EdgeInsets.only(left: 12.0 + indent * 20, right: 12),
        child: InlineTextField(
          value: task.title,
          autofocus: true,
          hint: '任务名',
          textStyle: theme.textTheme.bodyMedium,
          onSubmitted: (title) =>
              app.run(() => app.ws.updateTask(task.id, title: title)),
          onEditClosed: session.endRename,
        ),
      );
    }

    final tile = ListTile(
      dense: indent > 0,
      // 子任务行铺一层浅底。**不能**改用外面包 DecoratedBox 的做法：
      // ListTile 的墨迹是画在最近的 Material 上的，中间夹一个有底色的 DecoratedBox
      // 会让水波纹看不见，Flutter 会直接断言报错（这里踩过一次）。
      tileColor: indent > 0
          ? theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.35)
          : null,
      // 行尾按 12 留边（原来顶到 0）：那一列是**到期日图标**，贴着行尾在实机上
      // 看着像要掉出屏幕（实机反馈"贴得太边了"，先让 6 还不够，再加到 12）。
      // 这个数还与顶部卡片里「时间与任务」的右缘对齐（那边是卡片 12 + 行 4 − 4）。
      contentPadding: EdgeInsets.only(left: 4.0 + indent * 20, right: 12),
      leading: TaskStatusButton(app: app, task: task, blocked: blocked),
      // 子任务行有缩进 + 三道前缀（竖线/箭头/间距）约 23dp 的固定开销，
      // 1.6 倍字体下标题的"文字本身宽度 + 固定开销"会差出 2dp。
      // 用 ClipRect 兜住这点像素级溢出：被裁的只有省略号右侧的空白，
      // 而 `TextOverflow.ellipsis` 保证文字本身仍然完整可读。
      title: Row(
        children: <Widget>[
          if (indent > 0) ...<Widget>[
            // 一道短竖线，配合缩进与浅底，把子任务明确"挂"在主任务下面
            Container(
              width: 2,
              height: 14,
              color: theme.colorScheme.primary.withValues(alpha: 0.4),
            ),
            const SizedBox(width: 5),
            Icon(
              Icons.subdirectory_arrow_right,
              size: 14,
              color: theme.colorScheme.outline,
            ),
            const SizedBox(width: 2),
          ],
          Expanded(
            child: Text(
              task.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: titleStyle,
            ),
          ),
          // 展开/收起留在标题行（它只跟"这行有没有下级"有关）
          if (collapsible)
            IconButton(
              tooltip: expanded ? '收起下级' : '展开下级',
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              // 箭头**转过去**而不是换图标（与项目页 / 事件页同一个节奏）：
              // `expand_more` 朝下，展开时翻 180° 变成朝上
              icon: AnimatedRotation(
                turns: expanded ? 0.5 : 0,
                duration: _foldDuration,
                curve: Curves.easeOutCubic,
                child: const Icon(Icons.expand_more),
              ),
              onPressed: onToggle,
            ),
        ],
      ),
      // **不能用 SingleChildScrollView 包副标题**：ListTile 量高度时会给
      // `maxWidth: Infinity`，横向滚动视图在那种约束下会让里面的 RenderParagraph
      // 拿不到宽度而炸在布局里。用 ellipsis，宽度由父级分配，安全。
      //
      // ⚠️ 日期那一段**不许用 `Flexible`**（2026-10-06 修）：它原来是
      // `Flexible(Text(due))`，而「下级 x/y」也是 `Flexible` —— 两个 flex: 1
      // 的兄弟在空间不够时**各分一半**，于是日期只剩半行可写、被省略号从中间切断
      // （真机上是 `2026-10-05（昨…`）。那比"退成短句"难看得多，而且**调预留宽度
      // 救不了它**（预留只管"该不该显示全称"，管不了排版怎么分宽度）。
      // 现在日期按自然宽度排（`dueLabelOf` 已经保证它单独放得下），
      // 只有「下级 x/y」用 `Expanded` 去吃剩下的、必要时自己省略。
      subtitle: (due.isEmpty && summary == null)
          ? null
          : Row(
              children: <Widget>[
                if (due.isNotEmpty) ...<Widget>[
                  Icon(
                    Icons.event,
                    size: 13,
                    color: overdue
                        ? theme.colorScheme.error
                        : theme.colorScheme.outline,
                  ),
                  const SizedBox(width: 3),
                  Text(
                    due,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: overdue ? theme.colorScheme.error : null,
                    ),
                  ),
                ],
                if (due.isNotEmpty && summary != null)
                  const SizedBox(width: 10),
                if (summary != null)
                  Expanded(
                    child: Text(
                      summary,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
              ],
            ),
      // 行内只留**一个图标**（按实机反馈，去掉行尾的三个点）：
      //   · 日期图标 —— 点一下设 / 改到期日，**长按清除**。
      // 其余动作（新建子任务 / 重命名 / 上下挪一格 / 移到其它事件 / 归档 / 删除）
      // 由**点这一行**弹出的动作面板承接，所以不需要再有一个"更多"菜单。
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 压到 30×30 是有意的：默认 48×48 的按钮几个就把标题挤没了
          // 日期**由这一颗按钮承担**（2026-09-28 实机反馈："事件详情页中改到期日
          // 由按钮实现，删去下拉菜单中的那个"）：点它弹 `pickDateSheet`
          // （日历 + 底部「清除日期」），所以"设 / 改 / 清"三件事都在这一个落点上，
          // 动作面板里**不再重复一份**日期项。
          // 长按清除那条路早已取消（提示与动作曾经是同一个手势，等于没有提示）。
          _TaskIcon(
            tooltip: task.dueAt == null ? '设到期日' : '到期 ${task.dueAt}，点一下改或清',
            icon: task.dueAt == null
                ? Icons.event_outlined
                : Icons.event_available_outlined,
            color: overdue
                ? theme.colorScheme.error
                : theme.colorScheme.onSurfaceVariant,
            clearable: task.dueAt != null,
            onTap: () => _run(context, 'due'),
          ),
        ],
      ),
      onTap: () => _showActions(context),
    );

    if (indent == 0) return tile;
    return tile;
  }

  Future<void> _run(BuildContext context, String value) async {
    final app = session.app();
    switch (value) {
      // 新建与重命名不再弹对话框，改为把"页内输入框"在这一行附近展开
      case 'sub':
        session.beginSubtask(task.id);
        break;
      case 'checklist':
        // 与「新建子任务」同一个套路：把输入行在框内展开（这里就在待办区末尾）。
        session.beginChecklistItem(task.id);
        break;
      case 'rename':
        session.beginRename(task.id);
        break;
      case 'moveUp':
        _moveInLine(context, up: true);
        break;
      case 'moveDown':
        _moveInLine(context, up: false);
        break;
      case 'insertAfter':
        session.beginInsertAfter(task.id);
        break;
      case 'due':
        await setTaskDueAction(context, app, task);
        break;
      case 'parent':
        await changeTaskParentAction(context, app, task);
        break;
      case 'move':
        await moveTaskToEventAction(context, app, task);
        break;
      case 'archive':
        await archiveTaskAction(context, app, task, archived: true);
        break;
      case 'unarchive':
        await archiveTaskAction(context, app, task, archived: false);
        break;
      case 'delete':
        await deleteTaskAction(context, app, task);
        break;
    }
  }

  /// 在链上挪一格。**已经在两端时要说一句**（Q27）——
  /// 静默的空操作在用户那边等于"这个按钮坏了"。
  void _moveInLine(BuildContext context, {required bool up}) {
    if (!session.app().ws.canMoveTaskWithinLine(task.id, up: up)) {
      showToast(context, up ? '已经是最前面了' : '已经到最后了');
      return;
    }
    session.moveInLine(task.id, up: up);
  }

  Future<void> _showActions(BuildContext context) async {
    final value = await showModalBottomSheet<String>(
      context: context,
      // 任务的动作项会随类型变化（最多 7 项），固定高度的弹层在高分屏 / 大字体下会溢出，
      // 所以这里让弹层可以长高，同时内部用可滚动的 ListView 兜底。
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                task.title,
                style: Theme.of(sheetContext).textTheme.titleMedium,
              ),
            ),
            for (final action in taskActions(
              task,
              inLine: session.isInMainLine(task),
            ))
              ListTile(
                leading: Icon(action.icon),
                title: Text(action.label),
                onTap: () => Navigator.of(sheetContext).pop(action.value),
              ),
          ],
        ),
      ),
    );
    if (value == null || !context.mounted) return;
    await _run(context, value);
  }
}

/// 一条任务可用的动作（弹出菜单与底部面板共用同一份）。
class TaskAction {
  const TaskAction(this.value, this.label, this.icon);

  final String value;
  final String label;
  final IconData icon;
}

/// 任务行上的一个小图标按钮：**有值时右下角带个小叉**（表示"这一项是设过的"）。
///
/// 与项目详情页的日期图标是同一套观感（那里叫 `_ClearableIcon`）——
/// "有没有值"在两处保持一致，不然用户得分别记。
///
/// **不再有长按**（2026-09-27）：清除挪进了日期面板的「清除日期」，
/// 长按这条路连同它的 tooltip 一起取消 —— 提示与动作曾经是同一个手势，
/// 等于用户永远看不到那句提示。
class _TaskIcon extends StatelessWidget {
  const _TaskIcon({
    required this.tooltip,
    required this.icon,
    required this.color,
    required this.clearable,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final Color color;
  final bool clearable;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Icon(icon, size: 20, color: color),
              if (clearable)
                Positioned(
                  right: -3,
                  bottom: -3,
                  child: Container(
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surface,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.close,
                      size: 10,
                      color: theme.colorScheme.outline,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一条任务在动作面板里能做的事。
///
/// [inLine] 为真表示这条任务在**主线上**（`parent_task_id == null`）：
/// 只有链上的节点才谈得上"往上 / 往下挪一格"。子任务不参与顺序。
///
/// 「接后续任务…」「新建后续节点」「断开后续…」三个入口已经删掉 ——
/// 它们服务的是分叉 / 合流那套建模，现在一条线就是一条链。
/// 加节点有两条路：链尾那个「新建主线任务」，与这里的「在后面插一条主线任务」
/// （2026-10-03，ADR-096）；先后顺序仍然用上移 / 下移调。
List<TaskAction> taskActions(Task task, {bool inLine = false}) {
  final actions = <TaskAction>[];
  if (task.taskType != TaskType.subtask) {
    actions.add(
      const TaskAction('sub', '新建子任务', Icons.subdirectory_arrow_right),
    );
  }
  // 待办：**入口在这里**（2026-10-11 用户口径），任务框里不再常驻一行
  // 「加一条待办」—— 那一行在实机截图里比三条待办本身还显眼。
  // 子任务也是"框里的下级"，两项挨着放，正好把"两种下级"摆在同一处比较。
  actions.add(const TaskAction('checklist', '添加待办', Icons.checklist_outlined));
  actions.add(const TaskAction('rename', '重命名', Icons.edit_outlined));
  if (inLine) {
    actions.add(const TaskAction('moveUp', '往上挪一格', Icons.arrow_upward));
    actions.add(const TaskAction('moveDown', '往下挪一格', Icons.arrow_downward));
    // 「插在它后面」（2026-10-03 / ADR-096）：从前加节点只有链尾一条路，
    // 想插在中间就得先建到末尾、再一格格往上挪。落点改由数据层取中点决定。
    actions.add(
      const TaskAction('insertAfter', '在后面插一条主线任务', Icons.playlist_add),
    );
  }
  // 到期日**不在这里**（2026-09-28 实机反馈：由行内那颗按钮实现，
  // 删去下拉菜单中的那个）。理由：面板里再放一份就是两个入口做同一件事，
  // 而日期那颗图标本来就常驻在行尾、还带"有值"的小叉提示。
  // 归属：提到主线 / 挂到某个节点下（Q27）。与「移到其它事件…」是两件事 ——
  // 一个改"属于哪条线"，一个改"挂在线上的哪一层"。
  actions.add(const TaskAction('parent', '改归属…', Icons.account_tree_outlined));
  actions.add(const TaskAction('move', '移到其它事件…', Icons.swap_horiz));
  actions.add(
    task.archived
        ? const TaskAction('unarchive', '取消归档', Icons.unarchive_outlined)
        : const TaskAction('archive', '归档该任务及其子任务。', Icons.archive_outlined),
  );
  actions.add(const TaskAction('delete', '删除该任务及其子任务。', Icons.delete_outline));
  return actions;
}
