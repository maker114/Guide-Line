import '../json/canonical.dart';
import '../models/reminder.dart';

/// 界面偏好（**不是数据**）：折叠状态、外观、上次打开的页签等。
///
/// 单独成文件的原因：这类改动很频繁（点一下折叠就变），
/// 不值得为它重写整份数据文件；而且这些偏好丢了也无所谓，损坏时直接重置。
class UiPrefs {
  const UiPrefs({
    this.collapsedIds = const <String>{},
    this.expandedIds = const <String>{},
    this.lastTabIndex = 0,
    this.compactTaskView = false,
    this.lastExportedAt,
    this.themeId = defaultThemeId,
    this.themeMode = defaultThemeMode,
    this.backgroundImagePath,
    this.backgroundOpacity = defaultBackgroundOpacity,
    this.backgroundBlur = 0,
    this.backgroundSeedHex,
    this.aiBaseUrl = defaultAiBaseUrl,
    this.aiModel = defaultAiModel,
    this.aiEnabled = true,
    this.emptyBoxSeed,
    this.githubBackupEnabled = false,
    this.githubBackupOwner = '',
    this.githubBackupRepo = '',
    this.githubBackupBranch = defaultGithubBranch,
    this.githubBackupPath = defaultGithubBackupPath,
    this.serverSyncEnabled = false,
    this.serverSyncBaseUrl = '',
    this.serverSyncFingerprint = '',
    this.reminderEnabled = false,
    this.reminderLeads = ReminderLead.defaults,
    this.reminderCatchUpShown = const <String>{},
    this.dailyDigestEnabled = false,
    this.dailyDigestShown = const <String>{},
    this.categoryIds = const <String>{},
  });

  /// **已经补发过**的提醒档，键是 `任务 id|到期值`。
  ///
  /// 为什么要落盘：补发去重原先只存在 `AppController` 的内存里
  /// （`_catchUpShown`），而**每次重开 App 都是一个新控制器** ⇒ 同一个"错过窗口"
  /// 会被反复补发。用户 2026-10-06 实机反馈："当一件事情的截止日期进入一个小时
  /// 之内时，每当我打开一次软件就会弹一次通知" —— 就是「提前 1 小时」那一档的
  /// 触发时刻在这段时间里**已经过去了**，于是每次冷启动都判它"错过了"、都补一次。
  ///
  /// 键里带 `dueAt`：任务一改期，键就变了，于是**改期后允许重新补发一次** ——
  /// 与从前的语义一致，只是不再重复。
  ///
  /// 与 [reminderLeads] 同一条口径：绑的是**这一台设备的通知行为**，
  /// 所以不进导出、不进备份（`ui_prefs.json` 本来就不进）。丢了只会多补发一次。
  final Set<String> reminderCatchUpShown;

  static const UiPrefs empty = UiPrefs();

  /// 默认主题 id（与 `lib/ui/shared/theme/app_theme.dart` 里的预设表对应）。
  ///
  /// 这里放一个字面量而不是 import 主题表：core 层是纯 Dart，不认识 Flutter 的 `Color`。
  static const String defaultThemeId = 'default';

  /// 深色 / 亮色的三种取法：**跟系统 / 只要亮色 / 只要深色**。
  ///
  /// 存字符串而不是 Dart `enum`：这个字段进出的是**偏好文件**（`ui_prefs.json`），
  /// 契约上它与 `themeId` 同一档 —— 都是"面向上层的一段标识"，不是数据层枚举。
  /// 界面侧在 `main.dart` 里把它翻成 `ThemeMode`，core 层不认识 Flutter。
  static const String themeModeSystem = 'system';
  static const String themeModeLight = 'light';
  static const String themeModeDark = 'dark';

  /// 三种取法的全集（界面按它排选项，免得两边各写一份）。
  static const List<String> themeModes = <String>[
    themeModeSystem,
    themeModeLight,
    themeModeDark,
  ];

  /// 默认：**跟随系统**。
  ///
  /// 选它当默认值是为了老偏好文件：主题模式是新加的字段，老文件里没有这个键，
  /// 读进来必须落到与从前**完全一样**的行为上（从前没给 `MaterialApp.themeMode`，
  /// 那就是跟系统）。
  static const String defaultThemeMode = themeModeSystem;

  /// 背景图默认不透明度：够看出图，又不影响读正文。
  static const double defaultBackgroundOpacity = 0.30;

  /// AI 接口地址默认值。
  ///
  /// 与 `AiConfig.defaultBaseUrl` 是同一个值，但这里再写一份字面量：
  /// **core 不认识平台层**，而这份是"偏好文件里存什么"的默认值。
  static const String defaultAiBaseUrl = 'https://api.deepseek.com';

  /// AI 模型默认名。
  ///
  /// 是 `deepseek-flash` 而不是 `deepseek-v4.1-flash` ——
  /// 官方发布说明写的是"将模型名称更改为 `deepseek-flash`"。
  static const String defaultAiModel = 'deepseek-flash';

  /// GitHub 备份同步的默认分支。
  ///
  /// 与 `GitHubBackupConfig.defaultBranch` 是同一个值，但这里再写一份字面量：
  /// **core 的偏好文件不认识平台层**（与 [defaultAiBaseUrl] 同一条理由）。
  static const String defaultGithubBranch = 'main';

  /// GitHub 备份同步的默认远程路径。
  ///
  /// 与 `GitHubBackupConfig.defaultPath` 同值同理由。
  static const String defaultGithubBackupPath = 'backups/guideline-latest.json.gz';

  /// 已折叠的节点 id（项目树 / 任务线共用）
  final Set<String> collapsedIds;

  /// **被显式展开过**的节点 id。
  ///
  /// 为什么需要两个集合：折叠的"默认值"是算出来的 ——
  /// 未完成的默认展开、已完成的默认收起（所以「已完成任务自动折叠」不需要
  /// 在状态变化时去改偏好）。但用户手动展开一个已完成任务后，这个选择必须留得住，
  /// 否则它下次又会自己缩回去。显式展开优先于显式收起，两者都没有才用默认值。
  final Set<String> expandedIds;

  /// 上次停留的底部页签
  final int lastTabIndex;

  /// 任务线是否使用紧凑模式（手机上默认更紧凑）
  final bool compactTaskView;

  /// 上次成功导出的时间戳；`null` 表示从未导出。
  ///
  /// 没有云端时导出是唯一的"离开这台手机"的通道，所以要能提醒用户该导出了。
  final int? lastExportedAt;

  /// 主题 id；`follow-background` 表示"跟随背景图取色"。
  final String themeId;

  /// 深色 / 亮色怎么取；取值为 [themeModes] 之一。
  ///
  /// 与 [themeId] 是两个互不相干的维度：那个决定**用哪套配色**，
  /// 这个决定**用它的亮色还是深色**。四个组合都成立。
  final String themeMode;

  /// 背景图在应用私有目录里的路径；`null` 表示没有背景图。
  final String? backgroundImagePath;

  /// 背景图不透明度 0..1。
  final double backgroundOpacity;

  /// 背景图模糊半径（逻辑像素），0 表示不模糊。
  final double backgroundBlur;

  /// 从背景图取到的主色（`#RRGGBB`，小写）。
  ///
  /// 存下来是为了**不必每次启动都重新解码图片**（"跟随背景图"主题要同步拿到颜色）。
  final String? backgroundSeedHex;

  /// AI 接口地址（**非敏感**）。**apiKey 不在这里** ——
  /// 那个走 `flutter_secure_storage`，因为这个文件会进滚动备份与整库导出。
  final String aiBaseUrl;

  /// AI 模型名（**非敏感**，允许自定义以兼容其它 OpenAI 兼容端点）。
  final String aiModel;

  /// AI 整理功能的**总开关**（默认开）。
  ///
  /// 关掉之后，界面上凡是"AI 整理"的入口都不再出现（清单里的那一条、以及
  /// 相关提示），但**已经填好的地址 / 模型 / Key 一个都不清**：
  /// 开关只决定"显不显示"，不决定"记不记得住"。`apiKey` 本来就在安全存储里，
  /// 与这个字段无关。
  final bool aiEnabled;

  /// 灵感箱空态那句轮换文案的**抽签种子**（`null` = 还没抽过）。
  ///
  /// 「随机展示」选的是**每次启动抽一次、本次会话固定**（ADR-084）：
  /// 抽签结果存进偏好，所以同一个会话里切页签 / 重建 / 返回都不会变，
  /// 下次启动才重抽。存种子而不是存那一句话 —— 文案表改了之后老偏好
  /// 会自然落到新表上，不会留着一句已经从代码里删掉的话。
  final int? emptyBoxSeed;

  /// GitHub 备份同步的**总开关**（默认**关**）。
  ///
  /// 与 [aiEnabled] 同一条口径：开关只决定"显不显示 / 能不能用"，
  /// 不决定"记不记得住" —— 关掉不清 owner / repo / Token，也不删远程那份。
  /// 默认关是因为它会把**整份数据**发到手机之外，而 AI 只发一个项目的清单。
  final bool githubBackupEnabled;

  /// GitHub 仓库所有者（**非敏感**）。
  ///
  /// Token **不在这里** —— 那个走 `flutter_secure_storage`，
  /// 因为这个文件会进滚动备份与整库导出（与 [aiBaseUrl] 同一条理由）。
  final String githubBackupOwner;

  /// GitHub 仓库名（**非敏感**）。
  final String githubBackupRepo;

  /// GitHub 分支名（**非敏感**）。
  final String githubBackupBranch;

  /// 远程文件路径（**非敏感**）。
  final String githubBackupPath;

  /// 「服务器同步」的**总开关**（默认**关**）。
  ///
  /// 与 [githubBackupEnabled] 同一条口径：关掉不清地址 / 指纹 / Token，
  /// 也不删服务器上那份。两条管线各自一个开关，**互不隶属** ——
  /// 有人只想留 GitHub、有人只想用自建服务器，共用一个开关就只能二选一。
  final bool serverSyncEnabled;

  /// 自建同步服务的地址（**非敏感**），形如 `https://host:8443`。
  final String serverSyncBaseUrl;

  /// 服务端证书的 SHA-256 指纹（**非敏感**，64 位十六进制）。
  ///
  /// 它不是密码：指纹公开也不影响安全，泄露的只是"这台服务器用什么证书"。
  final String serverSyncFingerprint;

  /// 提醒功能的**总开关**（默认**关**，用户 2026-10-03 定）。
  ///
  /// 默认关的两个理由：
  ///   1. 与 README「没有账号、没有服务器、**没有推送**」那句既有承诺一致 ——
  ///      装完就自己弹东西，是用户没答应过的事；
  ///   2. 开着才需要申请系统通知权限，而默认开就意味着装完第一件事就是弹权限框。
  ///
  /// 关掉只停"排期"，**不清** [reminderLeads] 里配好的两档 ——
  /// 与 [aiEnabled] / [githubBackupEnabled] 同一条口径。
  final bool reminderEnabled;

  /// 两档提前量，**长度恒为 [ReminderLead.slotCount]**（缺键 / 坏值 / 多写都会
  /// 被 [ReminderLead.normalize] 整成两档）。
  ///
  /// 为什么与"界面偏好"放一起：它绑的是**这一台设备的通知行为**，
  /// 所以按现状口径它**不进导出、不进备份**（`ui_prefs.json` 本来就不进），
  /// 换台设备带过去只会得到一个"开着但没权限"的假象。
  final List<ReminderLead> reminderLeads;

  /// 「今日事」那条零点汇总的开关（**默认关**，2026-10-15）。
  ///
  /// 它和 [reminderEnabled] 是**两个开关**，不是一条链上的主从：
  ///   · 总开关管的是"到点之前提醒我"（ADR-097 那两档）；
  ///   · 这一条管的是"每天零点摘要一句今天有哪些事到期"，**固定零点、没有提前量**。
  ///
  /// 为什么必须分开：两件事的取舍方向相反 —— 会有人要"到期前提醒我，
  /// 但别每天零点吵我"，也会有人只要后面这一条。共用一个开关时，
  /// 这两种人都只能二选一。
  ///
  /// 默认关的理由与 [reminderEnabled] 同一条：装完就自己弹东西，是用户没答应过的事。
  final bool dailyDigestEnabled;

  /// **已经弹过**「今日事」的日期（键是 `"YYYY-MM-DD"`，即那条汇总额度的日期）。
  ///
  /// 为什么按日期记账、而不是像 [reminderCatchUpShown] 那样按"任务 + 到期值"记：
  /// 这条汇总是**一天一条**，键就是那一天；记下之后，同一天里无论重开几次 App、
  /// 无论排期重算多少遍，都只弹那一次。
  ///
  /// 键就是日期 ⇒ 这套集合**自己会随天数增长**，所以每次重排都会把不是今天的
  /// 那些键清掉（见 `AppController._refreshRemindersOnce`）——
  /// 与 [reminderCatchUpShown] 那套"顺手清过期键"同一个做法。
  final Set<String> dailyDigestShown;

  /// **被明确转成分类**的项目 id（2026-10-15）。
  ///
  /// 为什么要这么一份东西：角色判据（Q2 / ADR-069）是**有下级 = 分类**，
  /// 而"把一个目标转成分类"这件事在它**还没有第一条下级**时无从表达 ——
  /// 那份"总纲领 + 下级列表"的版式会立刻退回目标版式，等于按下去没反应。
  /// 这一份记的就是用户那次明确的意图。
  ///
  /// **为什么落在偏好里、而不是数据契约里**：它决定的只有"这一页怎么摆"
  /// （见《界面规范》口径）——
  ///   · 契约里加一个 `kind` 字段，等于同一件事有两个真源
  ///     （字段说分类、实际没下级），而这个仓库一贯的口径是**角色靠推导**；
  ///   · 加字段还要动 `knownKeys` / `extra` 兼容与"老文件读入→写出逐字节一致"，
  ///     为一件纯展示的事付这个代价不划算。
  ///
  /// 代价说清楚：它**不进导出、不进备份**（`ui_prefs.json` 本来就不进），
  /// 所以换台设备导入数据之后，一个"还没有下级的空分类"会显示成目标 ——
  /// 有下级之后角色自己就回来了（这也是不给它做迁移的原因）。
  ///
  /// 这一条整体记在 **ADR-100**。
  final Set<String> categoryIds;

  bool get hasBackground => backgroundImagePath != null && backgroundImagePath!.isNotEmpty;

  /// 节点是否展开：显式展开 > 显式收起 > [defaultExpanded]。
  bool isExpanded(String id, {bool defaultExpanded = true}) {
    if (expandedIds.contains(id)) return true;
    if (collapsedIds.contains(id)) return false;
    return defaultExpanded;
  }

  /// 记录一次显式展开 / 收起，并把该 id 从另一个集合里清掉（两者互斥）。
  UiPrefs withExpanded(String id, {required bool expanded}) {
    final collapsed = Set<String>.from(collapsedIds);
    final expandedSet = Set<String>.from(expandedIds);
    if (expanded) {
      expandedSet.add(id);
      collapsed.remove(id);
    } else {
      collapsed.add(id);
      expandedSet.remove(id);
    }
    return copyWith(collapsedIds: collapsed, expandedIds: expandedSet);
  }

  UiPrefs copyWith({
    Set<String>? collapsedIds,
    Set<String>? expandedIds,
    int? lastTabIndex,
    bool? compactTaskView,
    Object? lastExportedAt = _unset,
    String? themeId,
    String? themeMode,
    Object? backgroundImagePath = _unset,
    double? backgroundOpacity,
    double? backgroundBlur,
    Object? backgroundSeedHex = _unset,
    String? aiBaseUrl,
    String? aiModel,
    bool? aiEnabled,
    Object? emptyBoxSeed = _unset,
    bool? githubBackupEnabled,
    String? githubBackupOwner,
    String? githubBackupRepo,
    String? githubBackupBranch,
    String? githubBackupPath,
    bool? serverSyncEnabled,
    String? serverSyncBaseUrl,
    String? serverSyncFingerprint,
    bool? reminderEnabled,
    List<ReminderLead>? reminderLeads,
    Set<String>? reminderCatchUpShown,
    bool? dailyDigestEnabled,
    Set<String>? dailyDigestShown,
    Set<String>? categoryIds,
  }) =>
      UiPrefs(
        collapsedIds: collapsedIds ?? this.collapsedIds,
        expandedIds: expandedIds ?? this.expandedIds,
        lastTabIndex: lastTabIndex ?? this.lastTabIndex,
        compactTaskView: compactTaskView ?? this.compactTaskView,
        lastExportedAt:
            lastExportedAt == _unset ? this.lastExportedAt : lastExportedAt as int?,
        themeId: themeId ?? this.themeId,
        themeMode: themeMode ?? this.themeMode,
        backgroundImagePath: backgroundImagePath == _unset
            ? this.backgroundImagePath
            : backgroundImagePath as String?,
        backgroundOpacity: backgroundOpacity ?? this.backgroundOpacity,
        backgroundBlur: backgroundBlur ?? this.backgroundBlur,
        backgroundSeedHex: backgroundSeedHex == _unset
            ? this.backgroundSeedHex
            : backgroundSeedHex as String?,
        aiBaseUrl: aiBaseUrl ?? this.aiBaseUrl,
        aiModel: aiModel ?? this.aiModel,
        aiEnabled: aiEnabled ?? this.aiEnabled,
        emptyBoxSeed:
            emptyBoxSeed == _unset ? this.emptyBoxSeed : emptyBoxSeed as int?,
        githubBackupEnabled: githubBackupEnabled ?? this.githubBackupEnabled,
        githubBackupOwner: githubBackupOwner ?? this.githubBackupOwner,
        githubBackupRepo: githubBackupRepo ?? this.githubBackupRepo,
        githubBackupBranch: githubBackupBranch ?? this.githubBackupBranch,
        githubBackupPath: githubBackupPath ?? this.githubBackupPath,
        serverSyncEnabled: serverSyncEnabled ?? this.serverSyncEnabled,
        serverSyncBaseUrl: serverSyncBaseUrl ?? this.serverSyncBaseUrl,
        serverSyncFingerprint:
            serverSyncFingerprint ?? this.serverSyncFingerprint,
        reminderEnabled: reminderEnabled ?? this.reminderEnabled,
        reminderLeads: reminderLeads ?? this.reminderLeads,
        reminderCatchUpShown: reminderCatchUpShown ?? this.reminderCatchUpShown,
        dailyDigestEnabled: dailyDigestEnabled ?? this.dailyDigestEnabled,
        dailyDigestShown: dailyDigestShown ?? this.dailyDigestShown,
        categoryIds: categoryIds ?? this.categoryIds,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'collapsedIds': collapsedIds.toList(growable: false)..sort(),
        'expandedIds': expandedIds.toList(growable: false)..sort(),
        'lastTabIndex': lastTabIndex,
        'compactTaskView': compactTaskView,
        'lastExportedAt': lastExportedAt,
        'themeId': themeId,
        'themeMode': themeMode,
        'backgroundImagePath': backgroundImagePath,
        'backgroundOpacity': backgroundOpacity,
        'backgroundBlur': backgroundBlur,
        'backgroundSeedHex': backgroundSeedHex,
        'aiBaseUrl': aiBaseUrl,
        'aiModel': aiModel,
        'aiEnabled': aiEnabled,
        'emptyBoxSeed': emptyBoxSeed,
        'githubBackupEnabled': githubBackupEnabled,
        'githubBackupOwner': githubBackupOwner,
        'githubBackupRepo': githubBackupRepo,
        'githubBackupBranch': githubBackupBranch,
        'githubBackupPath': githubBackupPath,
        'serverSyncEnabled': serverSyncEnabled,
        'serverSyncBaseUrl': serverSyncBaseUrl,
        'serverSyncFingerprint': serverSyncFingerprint,
        'reminderEnabled': reminderEnabled,
        'reminderLeads': reminderLeads
            .map((lead) => lead.toJson())
            .toList(growable: false),
        // 排序后再落盘：`Set` 的迭代顺序不稳定，不排序会让"同样的内容"写出不同的字节，
        // 于是每次重排提醒都白白重写一遍偏好文件（`collapsedIds` 那两处同理）。
        'reminderCatchUpShown':
            reminderCatchUpShown.toList(growable: false)..sort(),
        'dailyDigestEnabled': dailyDigestEnabled,
        // 与 `reminderCatchUpShown` 同一条理由：先排序再落盘，
        // 否则"内容没变"也会写出不同的字节，白重写一遍偏好文件。
        'dailyDigestShown': dailyDigestShown.toList(growable: false)..sort(),
        // 同一条理由：排序后再落盘
        'categoryIds': categoryIds.toList(growable: false)..sort(),
      };

  static UiPrefs fromJson(Map<String, dynamic> json) {
    final collapsed = _readIdSet(json['collapsedIds']);
    final expanded = _readIdSet(json['expandedIds']);
    final themeId = json['themeId'];
    final backgroundPath = json['backgroundImagePath'];
    return UiPrefs(
      collapsedIds: collapsed,
      expandedIds: expanded,
      lastTabIndex: json['lastTabIndex'] is int ? json['lastTabIndex'] as int : 0,
      compactTaskView: json['compactTaskView'] == true,
      lastExportedAt: json['lastExportedAt'] is int ? json['lastExportedAt'] as int : null,
      themeId: themeId is String && themeId.isNotEmpty ? themeId : defaultThemeId,
      // 坏值 / 老文件里没有这个键 → 收回"跟随系统"，与从前的行为一致
      themeMode: _readThemeMode(json['themeMode']),
      backgroundImagePath:
          backgroundPath is String && backgroundPath.isNotEmpty ? backgroundPath : null,
      backgroundOpacity: _readUnitDouble(json['backgroundOpacity'], defaultBackgroundOpacity),
      backgroundBlur: _readNonNegativeDouble(json['backgroundBlur'], 0),
      backgroundSeedHex: _readHex(json['backgroundSeedHex']),
      // 坏值（空串 / 非字符串）收回默认值，与其它偏好字段同一套口径
      aiBaseUrl: _readNonEmpty(json['aiBaseUrl'], defaultAiBaseUrl),
      aiModel: _readNonEmpty(json['aiModel'], defaultAiModel),
      // 老偏好文件里没有这个键 → 保持默认开（加了开关不该把功能悄悄关掉）
      aiEnabled: json['aiEnabled'] != false,
      // 老偏好文件里没有这个键 → `null`，界面首帧自己抽一次
      emptyBoxSeed: json['emptyBoxSeed'] is int ? json['emptyBoxSeed'] as int : null,
      // GitHub 备份同步：与 AI 那几项同一套"坏值 / 缺键静默回默认"的口径。
      // 开关刻意**缺键即关**：它会把整份数据发到手机之外，不该继承一个"默认开"。
      githubBackupEnabled: json['githubBackupEnabled'] == true,
      githubBackupOwner: _readTrimmed(json['githubBackupOwner']),
      githubBackupRepo: _readTrimmed(json['githubBackupRepo']),
      githubBackupBranch: _readNonEmpty(json['githubBackupBranch'], defaultGithubBranch),
      githubBackupPath: _readNonEmpty(json['githubBackupPath'], defaultGithubBackupPath),
      // 服务器同步：与上面几项同一套口径。开关**缺键即关**；
      // 地址与指纹允许为空（那就是"还没配"），坏值静默收回空串。
      serverSyncEnabled: json['serverSyncEnabled'] == true,
      serverSyncBaseUrl: _readTrimmed(json['serverSyncBaseUrl']),
      serverSyncFingerprint: _readTrimmed(json['serverSyncFingerprint']),
      // 提醒：开关**缺键即关**（与 githubBackupEnabled 同一条口径 ——
      // 老偏好文件里没有它，不该因此凭空开始弹通知）；
      // 两档缺键则取默认的 60 / 10 分钟，这样用户一打开开关就有可用的默认，
      // 而不是先看到两格空白。
      reminderEnabled: json['reminderEnabled'] == true,
      reminderLeads: ReminderLead.normalize(json['reminderLeads']),
      // 缺键 ⇒ 空集（老偏好文件里没有它）：**不会**因此少补发什么，
      // 只是这一档还没被补发过而已，下一次重排照常补一次。
      // 与其它集合字段同一套"坏值只丢那一项"的读法（复用 `_readIdSet`）。
      reminderCatchUpShown: _readIdSet(json['reminderCatchUpShown']),
      // 「今日事」：开关**缺键即关**（与上面两条同一条口径 ——
      // 老偏好文件里没有它，不该因此凭空开始每天零点弹一条）；
      // 已弹过的日期缺键则是空集：那一天还没弹过而已，下一次重排照常弹一次。
      dailyDigestEnabled: json['dailyDigestEnabled'] == true,
      dailyDigestShown: _readIdSet(json['dailyDigestShown']),
      // 缺键 ⇒ 空集：老偏好文件里没有它，那所有项目就照旧按"有没有下级"判角色
      // （这正是加它之前的行为，不需要迁移）。
      // 这一份**不清过期键**：一个项目有没有被转成分类，跟"今天几号"无关；
      // 项目删掉之后留一个不存在的 id 也无害（查找一律按 id 比对）。
      categoryIds: _readIdSet(json['categoryIds']),
    );
  }

  /// 读一个"允许为空串"的文本偏好（空串是有意义的值：还没填）。
  static String _readTrimmed(Object? value) => value is String ? value.trim() : '';

  /// 读主题模式：只认 [themeModes] 里那三个字面量，别的（含缺键、类型不对）一律
  /// 收回默认值。与其它偏好字段同一套"坏值不抛、静默回默认"的口径。
  static String _readThemeMode(Object? value) =>
      value is String && themeModes.contains(value) ? value : defaultThemeMode;

  static String _readNonEmpty(Object? value, String fallback) {
    if (value is! String) return fallback;
    final trimmed = value.trim();
    return trimmed.isEmpty ? fallback : trimmed;
  }

  static String? _readHex(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    if (trimmed.length != 7 || !trimmed.startsWith('#')) return null;
    return trimmed.toLowerCase();
  }

  static Set<String> _readIdSet(Object? raw) {
    final out = <String>{};
    if (raw is List) {
      for (final item in raw) {
        if (item is String && item.isNotEmpty) out.add(item);
      }
    }
    return out;
  }

  static double _readUnitDouble(Object? value, double fallback) {
    if (value is! num) return fallback;
    final v = value.toDouble();
    if (v.isNaN) return fallback;
    return v.clamp(0.0, 1.0);
  }

  static double _readNonNegativeDouble(Object? value, double fallback) {
    if (value is! num) return fallback;
    final v = value.toDouble();
    if (v.isNaN || v < 0) return fallback;
    return v;
  }

  String toCanonicalText() => Canonical.documentText(toJson());
}

const Object _unset = Object();
