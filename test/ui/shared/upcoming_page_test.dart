import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guideline/app/app_controller.dart';
import 'package:guideline/core/models/enums.dart';
import 'package:guideline/core/models/task.dart';
import 'package:guideline/ui/shared/pages/more/task_calendar_page.dart';
import 'package:guideline/ui/shared/pages/more/task_grouping.dart';
import 'package:guideline/ui/shared/pages/more/upcoming_page.dart';
import 'package:guideline/ui/shared/widgets/color_picker.dart';
import 'package:guideline/ui/shared/widgets/format.dart';

/// 「接下来的任务」（实机反馈：由原来的「到期」改过来）：
///   · 列表 = 「全部任务」的**按紧迫度分组**，但只列未完成 ——
///     已搁置 / 已完成不出现；
///   · 右上角一个「日历」按钮，打开按月排的任务日历；
///   · 日历上每个有任务的日期画一圈圆环，颜色 = 所属**事件标识色**，
///     一天有几条任务就分成几段；点一天能看到那天的任务。
void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('guideline_upcoming_test');
  });

  tearDown(() async {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<AppController> boot() async {
    return AppController.bootstrap(dataDirectoryOverride: tempDir);
  }

  Future<void> openUpcoming(WidgetTester tester, AppController app) async {
    await tester.pumpWidget(MaterialApp(home: UpcomingTasksPage(app: app)));
    await tester.pumpAndSettle();
  }

  Future<void> openCalendar(WidgetTester tester, AppController app) async {
    await openUpcoming(tester, app);
    await tester.tap(find.text('日历'));
    await tester.pumpAndSettle();
  }

  /// 把某一天所在的月份翻出来。
  ///
  /// 日历**只画当月**，而「今天 + N 天」一旦跨月就落在下一个月里 ——
  /// 不翻页那一格根本不存在。这条以前是按"测试当天恰好不在月末"过的，
  /// 每个月的月末都会假红一次（2026-09-29 实测：`今天 + 2` = 10-01，找不到格子）。
  Future<void> gotoMonthOf(WidgetTester tester, String date) async {
    final target = DateTime.parse(date);
    for (var i = 0; i < 3; i += 1) {
      if (find
          .text('${target.year} 年 ${target.month} 月')
          .evaluate()
          .isNotEmpty) {
        return;
      }
      await tester.tap(find.byTooltip('下个月'));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('按紧迫度分组，只列未完成：已搁置与已完成不出现', (tester) async {
    final app = await boot();
    final event = app.ws.createEvent(name: '一件事');
    app.run(
      () => app.ws.createTask(
        eventId: event.id,
        title: '逾期的',
        dueAt: dateOffset(-2),
      ),
    );
    app.run(
      () => app.ws.createTask(
        eventId: event.id,
        title: '今天的',
        dueAt: dateOffset(0),
      ),
    );
    app.run(() => app.ws.createTask(eventId: event.id, title: '没排期的'));
    final done = app.ws.createTask(
      eventId: event.id,
      title: '做完了',
      dueAt: dateOffset(-1),
    );
    final ignored = app.ws.createTask(
      eventId: event.id,
      title: '搁置了',
      dueAt: dateOffset(-1),
    );
    app.run(() => app.ws.setTaskStatus(done.id, NodeStatus.done));
    app.run(() => app.ws.setTaskStatus(ignored.id, NodeStatus.ignored));

    await openUpcoming(tester, app);

    // 分档依次是：已逾期 → 今天 → 没有到期日
    //
    // ⚠️ 「今天」必须**限定在分组头里**找：2026-10-03 起，到期日是今天的任务行
    // 自己也显示「今天」（不再摆 `2026-10-03 08:30`），裸 `find.text('今天')`
    // 会同时命中分组头与那一行。`已逾期` 不会撞 —— 任务行那一侧说的是
    // 「逾期」/「逾期 N 天」，与分组头的标签不是同一个词。
    final overdueY = tester.getRect(find.text('已逾期')).top;
    final todayY = tester
        .getRect(
          find.descendant(
            of: find.byType(TaskGroupHeader),
            matching: find.text('今天'),
          ),
        )
        .top;
    final noneY = tester.getRect(find.text('没有到期日')).top;
    expect(overdueY, lessThan(todayY));
    expect(todayY, lessThan(noneY));

    expect(find.text('逾期的'), findsOneWidget);
    expect(find.text('今天的'), findsOneWidget);
    expect(find.text('没排期的'), findsOneWidget);
    expect(find.text('做完了'), findsNothing, reason: '已完成不出现');
    expect(find.text('搁置了'), findsNothing, reason: '已搁置不出现');
    expect(find.text('已完成 / 已搁置'), findsNothing, reason: '连分组头都不该有');
  });

  testWidgets('已搁置事件下的任务**照样列出**（这一页不是催办，是"我还欠着什么"）', (tester) async {
    // 实机反馈踩到的坑：原来这里跳过了"已搁置的事件"下的任务（从「到期」继承
    // 过来的规则），结果 9 条未完成的任务全被藏掉、整页空空如也。
    // 那条规则只在**催办**的地方生效（逾期角标 / 启动横幅）。
    final app = await boot();
    final dropped = app.ws.createEvent(name: '先不做了');
    app.run(
      () => app.ws.createTask(
        eventId: dropped.id,
        title: '搁置线里的任务',
        dueAt: dateOffset(-1),
      ),
    );
    app.run(() => app.ws.setEventStatus(dropped.id, NodeStatus.ignored));

    await openUpcoming(tester, app);

    expect(find.text('搁置线里的任务'), findsOneWidget);
    expect(find.textContaining('接下来没有待办'), findsNothing);
    // 但"催办"那一侧仍然排除它（Q19 的唯一出处 `overdueTasks()`）
    expect(app.ws.overdueTasks(), isEmpty);
    expect(app.overdueCount, 0);
    // 它不落在「已逾期」那一组里（否则组的行数会比横幅说的多），单独一档
    expect(find.text('已逾期'), findsNothing);
    expect(find.text('未计入逾期'), findsOneWidget);
    expect(find.text('1 条'), findsOneWidget, reason: '那一档就它一条');
    expect(find.text('0 条'), findsNothing, reason: '「已逾期」那一组不存在，就不该有 0 条的分组头');
  });

  testWidgets('空的时候把"为什么空"说清楚（逐条对上筛选口径）', (tester) async {
    final app = await boot();
    final live = app.ws.createEvent(name: '还开着的线');
    final done = app.ws.createTask(eventId: live.id, title: '做完了');
    final ignored = app.ws.createTask(eventId: live.id, title: '搁置了');
    app.run(() => app.ws.setTaskStatus(done.id, NodeStatus.done));
    app.run(() => app.ws.setTaskStatus(ignored.id, NodeStatus.ignored));

    await openUpcoming(tester, app);

    // 只留逐条对得上的数字，"这一页只列…"那句说明已删
    expect(find.textContaining('共 2 条任务'), findsOneWidget);
    expect(find.textContaining('已完成 1 条'), findsOneWidget);
    expect(find.textContaining('已搁置 1 条'), findsOneWidget);
    expect(find.textContaining('这一页只列'), findsNothing);
  });

  testWidgets('「日历」按钮打开任务日历，点一天能看到那天的任务', (tester) async {
    final app = await boot();
    final event = app.ws.createEvent(name: '一件事');
    app.run(
      () => app.ws.createTask(
        eventId: event.id,
        title: '那天的任务',
        dueAt: dateOffset(2),
      ),
    );

    await openCalendar(tester, app);

    expect(find.text('日历'), findsOneWidget);
    final date = dateOffset(2);
    // 「+2 天」可能已经跨月：先把那一格所在的月份翻出来再找
    await gotoMonthOf(tester, date);
    expect(find.byKey(calendarDayKey(date)), findsOneWidget);

    await tester.tap(find.byKey(calendarDayKey(date)));
    await tester.pumpAndSettle();

    expect(
      find.textContaining(monthDayLabel(date)),
      findsOneWidget,
      reason: '下面列出这一天的日期',
    );
    expect(find.text('那天的任务'), findsOneWidget);
  });

  testWidgets('带时刻的截止时间（2026-10-03 08:30）也要落在 10-03 那一格上', (tester) async {
    // 2026-10-02 的坑：日历原来用 `task.dueAt == date` 整串比较，
    // 而 `'2026-10-03 08:30' != '2026-10-03'` ⇒ 设了钟点的任务
    // **从日历上整条消失**（不报错、不提示）。这里守的就是"取日那一段"。
    final app = await boot();
    final event = app.ws.createEvent(name: '一件事');
    final date = dateOffset(2);
    app.run(
      () => app.ws.createTask(
        eventId: event.id,
        title: '带时刻的任务',
        dueAt: '$date 08:30',
      ),
    );

    await openCalendar(tester, app);
    await gotoMonthOf(tester, date);
    expect(find.byKey(calendarDayKey(date)), findsOneWidget);

    await tester.tap(find.byKey(calendarDayKey(date)));
    await tester.pumpAndSettle();

    expect(
      find.text('带时刻的任务'),
      findsOneWidget,
      reason: '带 HH:mm 的值必须照样出现在那一天里',
    );
  });

  testWidgets('日历只标"还开着"的任务；没排期的单独提示', (tester) async {
    final app = await boot();
    final event = app.ws.createEvent(name: '一件事');
    final done = app.ws.createTask(
      eventId: event.id,
      title: '做完的',
      dueAt: dateOffset(1),
    );
    app.run(() => app.ws.setTaskStatus(done.id, NodeStatus.done));
    app.run(() => app.ws.createTask(eventId: event.id, title: '没排期'));

    await openCalendar(tester, app);

    // 关键断言必须看**渲染结果**（T-4）：原来这里在本地调 `taskMarksByDate(openTasks())`
    // 重算一遍 —— 那等于用生产函数自证，日历有没有真的接上 `openTasks()` 无人验证。
    // 改成数圆环：那天只有一条"已完成"，所以那一格不该有环。
    final rings = tester.widgetList<DayRing>(find.byType(DayRing));
    final withRing = rings.where((r) => r.colors.isNotEmpty).length;
    expect(withRing, 0, reason: '已完成的任务不画环（日历真的按"还开着"过滤了）');

    expect(find.textContaining('另有 1 条没排期'), findsOneWidget);
  });

  group('日期 → 圆环颜色（纯函数）', () {
    const fallback = Color(0xFF111111);

    testWidgets('一天一条任务：一段色；两条：两段', (tester) async {
      final app = await boot();
      final first = app.ws.createEvent(name: '甲');
      final second = app.ws.createEvent(name: '乙');
      app.run(() => app.ws.setEventColor(first.id, '#78d2ca'));
      app.run(() => app.ws.setEventColor(second.id, '#a85780'));
      final t1 = app.ws.createTask(
        eventId: first.id,
        title: '甲的任务',
        dueAt: '2026-09-28',
      );
      final t2 = app.ws.createTask(
        eventId: second.id,
        title: '乙的任务',
        dueAt: '2026-09-28',
      );

      final marks = taskMarksByDate(
        <Task>[t1, t2],
        (task) => app.ws.findEvent(task.eventId)?.color,
        fallback,
      );

      expect(marks['2026-09-28']!.length, 2, reason: '两条任务 = 两段弧（各占一半）');
      expect(marks['2026-09-28']!.first, colorOfHex('#78d2ca'));
      expect(marks['2026-09-28']!.last, colorOfHex('#a85780'));
    });

    testWidgets('事件没设色：退回中性灰；同一天三条就是三段', (tester) async {
      final app = await boot();
      final event = app.ws.createEvent(name: '没色的');
      app.run(() => app.ws.setEventColor(event.id, null));
      final tasks = <Task>[
        app.ws.createTask(eventId: event.id, title: '一', dueAt: '2026-09-28'),
        app.ws.createTask(eventId: event.id, title: '二', dueAt: '2026-09-28'),
        app.ws.createTask(eventId: event.id, title: '三', dueAt: '2026-09-28'),
        app.ws.createTask(eventId: event.id, title: '没排期'),
      ];

      final marks = taskMarksByDate(
        tasks,
        (task) => app.ws.findEvent(task.eventId)?.color,
        fallback,
      );

      expect(marks['2026-09-28']!.length, 3);
      expect(marks['2026-09-28']!.every((c) => c == fallback), isTrue);
      expect(marks.keys, <String>['2026-09-28'], reason: '没排期的不进日历');
    });

    testWidgets('带钟点的截止时间与纯日期归到同一格（2026-10-03 修）', (tester) async {
      final app = await boot();
      final event = app.ws.createEvent(name: '带钟点的');
      app.run(() => app.ws.setEventColor(event.id, '#78d2ca'));
      final dated = app.ws.createTask(
        eventId: event.id,
        title: '纯日期',
        dueAt: '2026-09-28',
      );
      final timed = app.ws.createTask(
        eventId: event.id,
        title: '带钟点',
        dueAt: '2026-09-28 08:30',
      );

      final marks = taskMarksByDate(
        <Task>[dated, timed],
        (task) => app.ws.findEvent(task.eventId)?.color,
        fallback,
      );

      expect(marks.keys, <String>[
        '2026-09-28',
      ], reason: '拿整串（2026-09-28 08:30）当键的话格子那一格永远查不到 —— 任务连圆环都没有');
      expect(marks['2026-09-28']!.length, 2, reason: '两条任务就是两段弧');
    });
  });

  group('日历格子本身', () {
    testWidgets('有任务的那天画圆环，没有的不画', (tester) async {
      final app = await boot();
      final event = app.ws.createEvent(name: '一件事');
      app.run(() => app.ws.setEventColor(event.id, '#78d2ca'));
      app.run(
        () => app.ws.createTask(
          eventId: event.id,
          title: '那天的',
          dueAt: dateOffset(0),
        ),
      );

      await openCalendar(tester, app);

      final rings = tester.widgetList<DayRing>(find.byType(DayRing));
      final withRing = rings.where((r) => r.colors.isNotEmpty).length;
      expect(withRing, 1, reason: '只有今天那一格有环');
    });

    testWidgets('设了钟点的那一天照样画圆环（防"纯函数对了、格子没接上"）', (tester) async {
      final app = await boot();
      final event = app.ws.createEvent(name: '一件事');
      app.run(
        () => app.ws.createTask(
          eventId: event.id,
          title: '带钟点的',
          dueAt: '${dateOffset(0)} 08:30',
        ),
      );

      await openCalendar(tester, app);

      final rings = tester.widgetList<DayRing>(find.byType(DayRing));
      expect(
        rings.where((r) => r.colors.isNotEmpty).length,
        1,
        reason: '带钟点的那条也要在它那一天画上环',
      );
    });
  });
}
