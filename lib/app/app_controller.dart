import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../core/ids.dart';
import '../core/json/store_file.dart';
import '../core/models/ai_config.dart';
import '../core/models/entity.dart';
import '../core/models/github_backup_config.dart';
import '../core/models/project.dart';
import '../core/models/reminder.dart';
import '../core/models/server_backup_config.dart';
import '../core/models/task.dart';
import '../core/rules/archive_zone.dart';
import '../core/rules/reminder_schedule.dart';
import '../core/store/app_paths.dart';
import '../core/store/app_storage.dart';
import '../core/store/export_codec.dart';
import '../core/store/github_sync.dart';
import '../core/store/store_diff.dart';
import '../features/workspace.dart';
import '../platform/ai_client.dart';
import '../platform/data_directory.dart';
import '../platform/data_transfer_platform.dart';
import '../platform/github_backup_client.dart';
import '../platform/notification_service.dart';
import '../platform/server_backup_client.dart';
import 'auto_sync_state.dart';

/// 分享动作的可注入钩子（真机走 [DataTransferPlatform.shareFile]）。
///
/// 留这个口子的原因很具体：`share_plus` 在纯 Dart 测试里没有实现，而
/// 「没分享出去就不算导出」这条语义**恰恰只有在"分享被取消"那条分支上才验得出来**。
typedef ShareFileHook = Future<bool> Function(
  String path, {
  required String text,
  required String subject,
});

/// 一次「导出并分享」走到了哪一步。
///
/// 共享动作只返回结局与事实（文件名 / 错误），不拼“这台电脑 / 手机”这类
/// 按端而变的句子；具体说法由各端 `UiCopy` 决定。
enum ExportShareStatus { shared, stayedLocal, failed }

class ExportShareOutcome {
  const ExportShareOutcome._(this.status, {this.fileName, this.error});

  const ExportShareOutcome.shared(String fileName)
    : this._(ExportShareStatus.shared, fileName: fileName);

  const ExportShareOutcome.stayedLocal(String fileName)
    : this._(ExportShareStatus.stayedLocal, fileName: fileName);

  const ExportShareOutcome.failed(String error)
    : this._(ExportShareStatus.failed, error: error);

  final ExportShareStatus status;
  final String? fileName;
  final String? error;

  bool get ok => status != ExportShareStatus.failed;
}

/// 应用装配与动作门面（**单机形态**）。
///
/// 职责：
///   · 启动时加载本地数据（含损坏隔离与「从备份自动恢复」的告警）；
///   · 把 `Workspace` 的业务动作包一层错误处理（`RuleViolation` → 可读文案）；
///   · 暴露数据目录、备份列表等设置页需要的信息。
///
/// **状态管理**：只有一个数据源 + 一个控制器，`ChangeNotifier` + `ListenableBuilder`
/// 已经足够，且零额外依赖。
class AppController extends ChangeNotifier {
  AppController({
    required this.storage,
    required this.workspace,
    required this.dataDirectory,
    required List<String> startupWarnings,
    this.quarantinedPaths = const <String>[],
    this.recoveredFromBackupPath,
    AiTextGenerator? aiGenerator,
    AiCredentialStore? credentialStore,
    ShareFileHook? shareFile,
    GitHubBackupGateway? gitHubGateway,
    GitHubCredentialStore? gitHubCredentials,
    ServerBackupGateway? serverGateway,
    ServerCredentialStore? serverCredentials,
    bool? remindersSupportedOverride,
  }) : startupWarnings = List<String>.unmodifiable(startupWarnings),
       ai = aiGenerator ?? const HttpAiTextGenerator(),
       credentials = credentialStore ?? const SecureAiCredentialStore(),
       shareFile = shareFile ?? _defaultShareFile,
       gitHub = gitHubGateway ?? HttpGitHubBackupGateway(),
       gitHubStore = gitHubCredentials ?? const SecureGitHubCredentialStore(),
       server = serverGateway ?? HttpServerBackupGateway(),
       serverStore = serverCredentials ?? const SecureServerCredentialStore(),
       // 默认看平台（电脑端不做提醒）；测试里可以覆盖 —— 与上面那几个注入点
       // 同一套做法。不覆盖的话，UI 用例跑在宿主机上永远只能看到
       // "电脑端不做提醒"那一句，开关与两档根本没机会被点到。
       remindersSupported =
           remindersSupportedOverride ?? NotificationService.instance.supported;

  /// 从磁盘装配（唯一入口）。
  static Future<AppController> bootstrap({
    Directory? dataDirectoryOverride,
    AiTextGenerator? aiGenerator,
    AiCredentialStore? credentialStore,
    ShareFileHook? shareFile,
    GitHubBackupGateway? gitHubGateway,
    GitHubCredentialStore? gitHubCredentials,
    ServerBackupGateway? serverGateway,
    ServerCredentialStore? serverCredentials,
    bool? remindersSupportedOverride,
  }) async {
    final dir = await DataDirectory.resolve(override: dataDirectoryOverride);
    final storage = AppStorage(AppPaths(dir));
    final report = storage.load();
    final workspace = Workspace.fromLoad(storage, report);
    final controller = AppController(
      storage: storage,
      workspace: workspace,
      dataDirectory: dir,
      startupWarnings: buildWarnings(report),
      quarantinedPaths: report.quarantinedPaths,
      recoveredFromBackupPath: report.recoveredFromBackup,
      aiGenerator: aiGenerator,
      credentialStore: credentialStore,
      shareFile: shareFile,
      gitHubGateway: gitHubGateway,
      gitHubCredentials: gitHubCredentials,
      serverGateway: serverGateway,
      serverCredentials: serverCredentials,
      remindersSupportedOverride: remindersSupportedOverride,
    ).._loadBackgroundBytes();
    // 两条同步只能开一条：旧版本可能两条都开着，这里按"最近成功同步过的那条"收口。
    controller._normalizeSyncPipelines();
    // 灵感箱空态那句轮换文案**每次启动重抽**（ADR-084）。落进偏好是为了
    // "同一次运行里不再变" —— 界面只读它，不自己抽。
    controller.rollEmptyBoxLine();
    // 有事故时**不动磁盘**：清理过期墓碑会写盘，而"载入过程中发现问题"这一刻
    // 最不该再往盘上写东西（P0-3）。数据没问题的正常路径照旧清理。
    if (!report.hasProblems && !report.storeLockedByNewerSchema) {
      controller._purgeExpiredTrash();
    }
    controller._remindExportAfterIncident(report);
    // 本地提醒（ADR-097）：接上"点通知回到那条任务"的回调，并按当前数据排一遍。
    // 不 await —— 排期不该拖慢启动；它失败也只记在 `reminderError` 里。
    unawaited(controller.startReminders());
    return controller;
  }

  static Future<bool> _defaultShareFile(
    String path, {
    required String text,
    required String subject,
  }) => DataTransferPlatform.shareFile(path, text: text, subject: subject);

  /// 有没有推开的编辑页（自动拉取要避开它：那一下会整份重载工作区）。
  ///
  /// 由 [editSessionObserver] 维护；与 `storage.editedSinceSessionStart`
  /// 不是一回事 —— 那个记"写过盘没有"，这个记"用户手上有没有一页还没退"。
  bool _editingPageOpen = false;

  /// 编辑会话的**路由观察者**：推开一个页面 = 一段编辑会话的开始，回到外壳 = 结束。
  ///
  /// 为什么用观察者而不是在每个编辑页里埋点：编辑面散在项目详情 / 事件详情 / 任务线 /
  /// 合并编辑器等多个页面（分属不同批次、不同文件），逐页埋点必然会漏；
  /// 而"进页面 → 离开"这件事对所有页面都是同一个形状，观察者是唯一不会漏的那一处。
  ///
  /// 只认 `PageRoute`：`showDialog` / 底部面板 / 弹出菜单走的是 `PopupRoute`，
  /// 它们不是"编辑页面"，不该打断或重置会话。
  ///
  /// 回到外壳这一下同时是**自动同步的触发点**（handoff #87c57e）：先落盘，再看要不要
  /// 自动上传 —— 两件事都在 [autoSyncAfterHome] 里，顺序也在那儿，别在这里拆开。
  late final NavigatorObserver editSessionObserver = _EditSessionObserver(
    onEnter: () {
      storage.beginEditSession();
      _editingPageOpen = true;
    },
    // 回到外壳这一下同时干三件事，顺序别拆：先落盘（endEditSession 在
    // autoSyncAfterHome 里），再看要不要自动上传，最后把提醒排期对齐一遍。
    // 提醒挂在这里是**兜底**：万一将来有哪条编辑路径没经过 `run`，回到外壳也会补上。
    onLeave: () {
      _editingPageOpen = false;
      unawaited(autoSyncAfterHome());
      // 服务器有更新但刚才正在输入 / 在编辑页里，被挡下了：现在补看一次。
      if (_serverSyncDeferred) {
        _serverSyncDeferred = false;
        unawaited(serverAutoSyncNow());
      }
      unawaited(refreshReminders());
    },
  );

  /// 启动时清一次**过期的**回收站墓碑（只留 `trashRetentionDays` 天）
  /// 与**过期的**已处理灵感（只留 `processedRetentionDays` 天）。
  ///
  /// 失败**不打断启动**：清理是"维护动作"，写盘失败时下次启动会再试一次，
  /// 比在启动路径上抛异常（用户看到白屏）合理得多。清理条数记在
  /// [lastTrashPurgedCount] / [lastProcessedPurgedCount] 里供用例与排查
  /// （回收站那一段从 2026-10-29 起不再报给用户，见 [retentionNotice]）。
  void _purgeExpiredTrash() {
    try {
      lastTrashPurgedCount = workspace.purgeExpiredTrash();
    } on FileSystemException {
      lastTrashPurgedCount = 0;
    }
    try {
      lastProcessedPurgedCount = workspace.purgeExpiredInspirations();
    } on FileSystemException {
      lastProcessedPurgedCount = 0;
    }
  }

  /// 上次启动清理掉了几条过期墓碑（0 = 没清）。
  int lastTrashPurgedCount = 0;

  /// 上次启动清理掉了几条**过期的已处理灵感**（0 = 没清）。
  ///
  /// 与 [lastTrashPurgedCount] **分开记**：两者清的是不同的东西（墓碑 vs 丢弃 / 合并的灵感），
  /// 合成一个数会让"到底少的是什么"说不清。
  int lastProcessedPurgedCount = 0;

  /// 启动清理的**如实告知**：清了多少条「已处理的灵感」；一条没清时返回 `null`。
  ///
  /// 为什么放在控制器里而不是两个外壳各拼一遍：手机与电脑两套外壳，
  /// 一模一样的句子写两处必然会漂（这个仓库已经在别处踩过）。
  ///
  /// **回收站那一段不在这里报**（用户 2026-10-29："回收站已经清除的条目不要弹提示"，
  /// 见 ADR-102）：墓碑到期在启动时被清掉，是"回收站本来就会自己变短"的既有行为，
  /// 不必每次启动再念一句。条数仍然记在 [lastTrashPurgedCount] 里供用例与排查。
  String? get retentionNotice {
    if (lastProcessedPurgedCount <= 0) return null;
    return '已处理的灵感有 $lastProcessedPurgedCount 条已超过 $processedRetentionDays 天，已自动清除';
  }

  /// 本次启动被隔离保留的损坏文件（**完整路径**，界面只显示文件名）。
  final List<String> quarantinedPaths;

  /// 本次启动是用哪一份备份恢复的（`null` = 没发生恢复）。
  final String? recoveredFromBackupPath;

  /// 这次启动有没有发生过数据事故（损坏 / 隔离 / 自动恢复）。
  bool get hasDataIncident =>
      quarantinedPaths.isNotEmpty || recoveredFromBackupPath != null;

  /// 恢复来源的**文件名**（告警条上要说的就是"从哪一份恢复的"）。
  String? get recoveredFromBackupFileName => recoveredFromBackupPath == null
      ? null
      : _fileNameOf(recoveredFromBackupPath!);

  /// 隔离文件的**文件名**列表（完整路径太长，界面上给名字 + 目录）。
  List<String> get quarantinedFileNames => <String>[
    for (final path in quarantinedPaths) _fileNameOf(path),
  ];

  /// 告警条点开后逐条显示的明细。
  List<String> get dataIncidentLines {
    final lines = <String>[];
    final from = recoveredFromBackupFileName;
    if (from != null) lines.add('已从备份恢复：$from');
    for (final name in quarantinedFileNames) {
      lines.add('损坏的原文件已隔离保留：$name');
    }
    if (lines.isEmpty) {
      lines.add('主数据文件读入时发现异常，已按《数据契约》的容错口径降级处理');
    }
    return lines;
  }

  /// 数据事故之后**重新拉响导出提醒**。
  ///
  /// 没有云端时导出是数据离开这台手机的唯一通道；刚发生过损坏或自动恢复，
  /// 说明本地这一份已经不能全信 —— 这时界面上若还写着"上次导出很新，不用导"，
  /// 等于把最该导出的一次轻轻放过。做法是把 `lastExportedAt` 清回"从未导出"。
  void _remindExportAfterIncident(LoadReport report) {
    if (!report.hasProblems) return;
    workspace.updatePrefs(prefs.copyWith(lastExportedAt: null));
  }

  final AppStorage storage;

  /// 恢复备份后会整体替换（UI 每次重建都读 `ws`，因此替换是安全的）
  Workspace workspace;

  final Directory dataDirectory;

  final List<String> startupWarnings;

  /// AI 联网实现（默认走 HTTP；测试注入假实现）
  final AiTextGenerator ai;

  /// `apiKey` 的保管处（默认 `flutter_secure_storage`）
  final AiCredentialStore credentials;

  /// 把文件交给系统分享面板的动作（默认走平台通道；用例注入假实现）。
  final ShareFileHook shareFile;

  /// GitHub 备份同步的联网实现（默认走 Contents API；测试注入假实现）。
  final GitHubBackupGateway gitHub;

  /// GitHub Token 的保管处（与 AI 的 `apiKey` **分开存**，两者的权限量级不同）。
  final GitHubCredentialStore gitHubStore;

  /// 「服务器同步」的联网实现（默认 HTTPS + 证书固定；测试注入假实现）。
  final ServerBackupGateway server;

  /// 服务器 Token 的保管处（与 GitHub 的 Token 分开存）。
  final ServerCredentialStore serverStore;

  Workspace get ws => workspace;

  UiPrefs get prefs => workspace.prefs;

  int get projectCount => workspace.liveProjects.length;

  /// 任务总数：**排除已归档** —— 「更多 → 全部任务」页头那个「共 N 条（含子任务）」
  /// 用的就是它，入口副标题与页内数字必须是同一个数（Q20）。
  ///
  /// ⚠️ **这个口径与 [projectCount] 不同，两者不要相加。**
  /// 2026-10-01 清掉两个零调用的 getter（`eventCount` / `inspirationCount`）时
  /// 顺手把这件事写清楚 —— 此前它们四个并排放在一起，看着像"一套计数"，
  /// 实际上：
  ///
  /// | 计数 | 口径 |
  /// |---|---|
  /// | [projectCount] | 未删除，**含已归档** |
  /// | [taskCount] | 未删除，**排除已归档**（与「全部任务」页头一致） |
  /// | `export_page.dart` 的 `_currentCounts` | 未删除，**含已归档** —— 导出是把盘上活记录备走，已归档也要备 |
  /// | [searchableCount] | 未归档（灵感还只算待处理的），能搜到的那批 |
  ///
  /// 两个已删的 getter 是**零调用点**的：生产代码里没有任何地方读过它们
  /// （只有上面那段注释提到），留着只会让人以为"这四个是一组的"。
  int get taskCount => workspace.liveTasks.where((t) => !t.archived).length;

  /// 归档区总数（Q20）。归档区现在是**三档**：已归档 / 已处理的灵感 / 回收站，
  /// 「更多」页入口副标题写的就是这三档的名字，所以这个数必须等于**点进去能看到的条数之和**。
  ///
  /// 为什么还要加 `inspirationsHiddenByArchivedProjects`：`ArchiveZone.totalCount`
  /// 数的是「已归档 + 已丢弃 + 已合并 + 回收站」四路，而「因所属项目归档而看不见」的那些
  /// 待处理灵感属于「已处理的灵感」那一档、却不在前面四路里 —— 不加它就少算一档。
  int get archiveCount =>
      workspace.archiveZone.totalCount +
      workspace.inspirationsHiddenByArchivedProjects;

  /// **已逾期**：口径与算法**只有一处** —— `Workspace.overdueTasks()`（Q19）。
  ///
  /// 外壳的逾期横幅、底部「更多」的角标、以及落点页面「接下来的任务」里
  /// 「已逾期」那一组，三处调的是同一个函数，报的自然是同一个数。
  int get overdueCount => workspace.overdueTasks().length;

  /// **能搜到的东西有几条**（Q20）——「更多」入口那个「N 条内容可搜」用的就是它。
  ///
  /// 以前这里自己加了一遍 `projectCount + taskCount + …` 之类的和：那几个 getter
  /// **口径各不相同**（见下），而搜索实际只搜未归档的（灵感还只搜待处理的），
  /// 于是那句话写着"（不含已归档）"、数字却是含归档算出来的。
  /// 现在入口与搜索页调的是 `Workspace.searchableContentCount` 同一个口径。
  int get searchableCount => workspace.searchableContentCount;

  /// 备份列表。**带缓存**（Q-4）：[AppStorage.listBackups] 要解析每一份备份才能报出条数，
  /// 而界面（「更多」页 + 备份页）在每次重建时都会读它 —— 一条通知就重解析十几份文件。
  /// 缓存用 `backupsRevision` 判新旧：轮转一次就换一茬，所以只在真的变了时才重算。
  List<BackupEntry> get backups {
    if (_backupsCacheRevision != storage.backupsRevision) {
      _backupsCache = storage.listBackups();
      _backupsCacheRevision = storage.backupsRevision;
    }
    return _backupsCache;
  }

  List<BackupEntry> _backupsCache = const <BackupEntry>[];
  int _backupsCacheRevision = -1;

  int? get lastExportedAt => workspace.lastExportedAt;

  /// **本机这一份的内容指纹**（7 位）—— GitHub 页点阵屏**下排**读它。
  ///
  /// 是**现算**的、不是记账里的旧值：下排要回答的是"我此刻这份是哪一版"，
  /// 拿上次同步时记下的旧指纹会让"本地又改过了"这件事在屏上完全看不出来。
  /// 上排放的是云端提交码（记账里的 `commitSha`），两者职责不同。
  String get localContentSha => workspace.localContentSha();

  /// 记账里**缺本机指纹**时把它补上（只补这一个键，别的一个字节不动）。
  ///
  /// 公开是给「检查更新」用的：它在"两边没有差别"那条分支上也能证明内容相同，
  /// 而那条分支是用户卡住时最可能点到的地方。**它是只读维护，不是同步** ——
  /// 不改 `syncedAt`、不写云端、不动数据。
  ///
  /// ## 为什么需要它
  ///
  /// `localSha` 是 2.3.0 才加的字段，而 **`analyzeSync` 判成 `noChange` 时
  /// 几条早退路径都不写记账** —— 那些路径恰恰是"两边内容确实是同一份"的证明。
  /// 于是老记账的 `localSha` 永远补不上，点阵屏上排永远空着（用户在真机上撞到了：
  /// 提示说"还没有数，同步成功过一次之后才会记下来"，可他点了推送却依然没有 ——
  /// 因为推送被正确地判定成"不需要推送"，而那条路不写记账）。
  ///
  /// ## 为什么在这里写是安全的
  ///
  /// 只在**已经判定两边内容相同**的路径上调用。所以"本机此刻的指纹"就等于
  /// "云端那一份的指纹"，记下来是**陈述一个已知事实**，不是猜。
  ///
  /// 三样东西故意不动：`syncedAt`（不是一次新的同步）、`recordCount`、
  /// `commitSha`/`remoteSha`（云端那一次提交没变）。所以补记之后
  /// 「上次同步」那行读起来照旧，只是点阵屏上排有了数。
  void rememberLocalShaIfMissing() {
    final record = storage.readSyncRecord();
    if (record == null || record.localSha.isNotEmpty) return;
    storage.writeSyncRecord(
      record.copyWith(localSha: workspace.localContentSha()),
    );
    notifyListeners();
  }

  /// 把「本机提交码」对齐到**刚刚读到的那一次云端提交**。
  ///
  /// 为什么必须有它（2026-10-02 用户："为什么本机提交码不会刷新"）：
  /// 本机不是 git 仓库，它这份内容对应的那一次提交**只能从"读到的云端提交"里得知**。
  /// 而下面这几条出口都**读了云端却没有写任何东西**：
  ///   · `noChange` —— 两边内容本来就一样，不提交、不写记账；
  ///   · `push` 分支里 `diffStores` 说内容没变 —— 同理空转；
  ///   · 推送被 `trustedOverwrite` 直接放行之前的那一次读取。
  /// 它们一个都不更新本机提交码，于是点阵屏下排会**永远停在旧号上** ——
  /// 内容明明已经跟着云端走了，显示却说"我还停在很久以前那一次"。
  ///
  /// 补记的是**已知事实**：这一刻本机内容与 [remoteCommitSha] 那一次一致
  /// （内容闸门刚刚证明过），所以记下来不是猜。
  ///
  /// 只动 `localCommitSha` 一个字段：`syncedAt` / `recordCount` / `commitSha`
  /// 一律不动 —— 这不是一次新的同步，只是把"我跟着哪一次"补准。
  void rememberLocalCommitIfChanged(String remoteCommitSha) {
    final record = storage.readSyncRecord();
    if (record == null) return;
    if (record.localCommitSha == remoteCommitSha) return;
    storage.writeSyncRecord(record.copyWith(localCommitSha: remoteCommitSha));
    notifyListeners();
  }

  /// 「该导出了」的提醒阈值（天）。
  static const int exportReminderDays = 7;

  /// 从未导出，或距上次导出已超过 [exportReminderDays] 天。
  ///
  /// 没有云端之后，导出是数据离开这台手机的唯一通道，所以要主动提醒。
  bool get exportOverdue {
    final last = lastExportedAt;
    if (last == null) return true;
    final days = (Ids.nowMillis() - last) / Duration.millisecondsPerDay;
    return days >= exportReminderDays;
  }

  // ------------------------------------------------------------ 外观偏好

  /// 背景图字节（启动时读一次，换图时更新）。
  ///
  /// 缓存在内存里的原因：`Image.memory` 靠同一个 `Uint8List` 实例命中 Flutter 的
  /// 图片缓存；每次 build 都重新读盘会让背景反复闪烁。
  Uint8List? backgroundBytes;

  void _loadBackgroundBytes() {
    backgroundBytes = prefs.hasBackground
        ? storage.readBackgroundImage()
        : null;
  }

  /// 外观类偏好统一入口（主题 / 背景参数）。取色由 UI 层算好后一并传进来。
  void updatePrefs(UiPrefs next) {
    workspace.updatePrefs(next);
    notifyListeners();
  }

  /// 存下背景图并写回偏好；[seedHex] 是从图里取到的主色（可为空）。
  String? applyBackgroundImage(List<int> bytes, {String? seedHex}) {
    try {
      final file = storage.saveBackgroundImage(bytes);
      workspace.updatePrefs(
        prefs.copyWith(
          backgroundImagePath: file.path,
          backgroundSeedHex: seedHex,
        ),
      );
      backgroundBytes = Uint8List.fromList(bytes);
      notifyListeners();
      return null;
    } catch (error) {
      return '保存背景图失败：$error';
    }
  }

  void clearBackgroundImage() {
    storage.deleteBackgroundImage();
    workspace.updatePrefs(
      prefs.copyWith(backgroundImagePath: null, backgroundSeedHex: null),
    );
    backgroundBytes = null;
    notifyListeners();
  }

  /// 设置页展示的数据文件大小。
  String get storeFileSize {
    final file = storage.paths.storeFile;
    if (!file.existsSync()) return '—';
    final kb = file.lengthSync() / 1024;
    return kb < 1024
        ? '${kb.toStringAsFixed(1)} KB'
        : '${(kb / 1024).toStringAsFixed(2)} MB';
  }

  /// 执行业务动作：把 `RuleViolation` 变成可读文案（返回 null 表示成功）。
  ///
  /// 也要接住**写盘失败**。业务动作的写法是「先改内存、再整份原子落盘」，
  /// 写盘失败时内存已经改了；如果让异常抛出去，界面只会记一条框架错误，
  /// 而用户看到的是「改成功了」—— 下次启动才发现改动没了。这种**假装成功**
  /// 比当场报错危险得多，所以磁盘类错误必须翻译成明确的失败文案。
  ///
  /// 只接 [FileSystemException] 与 [StoreLockedByNewerSchema]：前者是磁盘/权限类问题，
  /// 后者是"盘上那份文件属于更新版本的 App、本次一个字节都没写"。
  /// 程序自身的 bug（类型错误等）仍旧照常抛出，不在生产环境里被悄悄咽掉。
  ///
  /// 为什么 [StoreLockedByNewerSchema] 必须在这里被接住并报出来（2026-10-01 修）：
  /// 在那之前 `AppStorage.save` 遇到这种情形是**静默 return** 的 —— 而 `run` 只认异常，
  /// 于是它 `notifyListeners()`、返回 `null`（= 成功），界面照报"改好了"，
  /// 用户整个会话的编辑在退出后全部消失。全仓其它"报成功但没写"的路径都已收口，
  /// **只剩这一处还在假装成功**。
  String? run(void Function() action) {
    final before = workspace.snapshotInMemory();
    try {
      action();
      notifyListeners();
      // 数据变了 ⇒ 提醒排期跟着重算。这是**唯一**的改动网关（界面都走
      // `app.run(() => app.ws.xxx())`），所以挂在这里就覆盖了全部编辑路径。
      // 不 await：`run` 是同步的、界面要立刻拿到结果；而排期是幂等的，
      // 晚几十毫秒生效不影响任何一条提醒的准时性。
      unawaited(refreshReminders());
      return null;
    } on RuleViolation catch (violation) {
      return violation.message;
    } on StoreLockedByNewerSchema {
      // 内存退回动作前：让界面与磁盘保持一致，用户看到的是"这次没生效"
      workspace.rollbackTo(before);
      notifyListeners();
      return '主数据文件由更新版本的 App 写入，本次改动没有保存。'
          '请升级 App 后再编辑 —— 现在继续改，改动在退出后会全部丢失。';
    } on FileSystemException catch (error) {
      // 内存退回动作前：宁可让界面"这次没生效"，也不能显示一个磁盘上没有的状态
      workspace.rollbackTo(before);
      notifyListeners();
      return '保存失败，这次改动没有写入磁盘：${error.message}。请检查存储空间后重试。';
    }
  }

  // ------------------------------------------------------------ 本地提醒（ADR-097）

  /// 这台设备能不能提醒。**电脑端不做**（用户 2026-10-03 定），界面靠它决定
  /// 显不显示那两格设置。
  ///
  /// 它是构造时定下来的字段而不是每次现问平台：一个会话里平台不会变，
  /// 而"现问"会让界面在每帧都可能换一个答案。
  final bool remindersSupported;

  /// 上一次排期失败的原因（`null` = 没出错）。设置页照它显示一句话。
  ///
  /// 为什么不抛给界面：排期是"数据变了顺手做的一件事"，它失败了也不该让
  /// 用户刚做的那次编辑看起来像失败 —— 那次编辑**确实成功了**。
  String? reminderError;

  /// 点通知进来、还等着被导航过去的那条任务 id（外壳取走一次即清）。
  String? pendingReminderTaskId;

  /// 这一会话是否真的往系统里排过东西。
  ///
  /// 它让"从没打开过提醒"的用户**连插件都不初始化** —— 提醒默认是关的，
  /// 绝大多数人不会打开，他们不该为这个功能付任何启动开销。
  bool _hasScheduledReminders = false;

  /// 把重排串成一条链：后一次一定跑在前一次之后，且跑的是**当时的最新数据**。
  Future<void> _reminderChain = Future<void>.value();

  /// 启动时接一次（`bootstrap` 里调）。
  Future<void> startReminders() async {
    final service = NotificationService.instance;
    if (!service.supported) return;
    try {
      await service.initialize(onTap: _onReminderTapped);
      // 冷启动那一次**拿不到**回调（那时还没有监听者），得主动问一句
      // "这次启动是不是用户点了通知进来的"。
      final launchTaskId = await service.takeLaunchPayload();
      if (launchTaskId != null) {
        pendingReminderTaskId = launchTaskId;
        notifyListeners();
      }
      await refreshReminders();
    } catch (error) {
      reminderError = '$error';
    }
  }

  void _onReminderTapped(String taskId) {
    pendingReminderTaskId = taskId;
    notifyListeners();
  }

  /// 外壳取走"该跳去哪条任务"，取走即清（同一条只跳一次）。
  String? takePendingReminderTaskId() {
    final id = pendingReminderTaskId;
    pendingReminderTaskId = null;
    return id;
  }

  /// 按当前数据与设置重排一遍提醒。**幂等**，所以可以从任何地方无脑调。
  Future<void> refreshReminders() {
    _reminderChain = _reminderChain.then((_) => _refreshRemindersOnce());
    return _reminderChain;
  }

  Future<void> _refreshRemindersOnce() async {
    final service = NotificationService.instance;
    if (!service.supported) return;
    try {
      // 两个开关各有各的收尾：总开关关掉时撤掉**只属于它的**那些排期，
      // 「今日事」关掉时同理。为什么要分开（而不是"两个都关才撤"）：
      // 它们本来就是两条独立的通知（见 `UiPrefs.dailyDigestEnabled`），
      // 一个关掉不该把另一个也带走。
      //
      // 实现上仍然是**全撤 + 重排**这一套幂等做法（ADR-097）：
      // "要排什么"由下面算出来，`replaceAll` 一次对齐；
      // 这里只处理"一个都不排"时那次多余的撤销。
      final anyOn = prefs.reminderEnabled || prefs.dailyDigestEnabled;
      if (!anyOn) {
        if (_hasScheduledReminders) {
          await service.cancelAllPending();
          _hasScheduledReminders = false;
        }
        return;
      }
      final now = DateTime.now();
      final leads = prefs.reminderLeads;
      final fires = <ReminderFire>[];
      final catchUps = <ReminderFire>[];
      // 补发去重**落在偏好文件里**（`ui_prefs.json` 的 `reminderCatchUpShown`），
      // 不是存在这个实例的内存里。为什么（2026-10-06 修，用户实机反馈）：
      // 只在内存里的话，**每次重开 App 都是新控制器** ⇒ 同一个"错过窗口"会被
      // 反复补发 —— "截止日期进入一个小时之内时，每当我打开一次软件就会弹一次通知"，
      // 因为「提前 1 小时」那一档的触发时刻在这段时间里已经过去了。
      final shown = prefs.reminderCatchUpShown;
      final nextShown = <String>{};
      // 开着、且所属事件没被搁置的任务：下面两条通知都按同一份清单算。
      // "放下的线不该继续催"：事件已搁置 ⇒ 线下的任务不排、也不补。
      // 提醒正是"催"的地方之一，所以与 `Workspace.overdueTasks()` 同一口径
      // （那一页的理由写在 `openTasks()` 的文档里）。
      final candidates = prefs.reminderEnabled || prefs.dailyDigestEnabled
          ? workspace
                .openTasks()
                .where((task) => !workspace.isEventMutedForDue(task.eventId))
                .toList(growable: false)
          : const <Task>[];
      // 总开关关着就只撤不排：两档提前量属于它（「今日事」走下面另一条路）
      if (prefs.reminderEnabled) {
        for (final task in candidates) {
          final plan = planTaskReminders(
            taskId: task.id,
            taskTitle: task.title,
            eventName: workspace.findEvent(task.eventId)?.name ?? '',
            dueAt: task.dueAt,
            open: true,
            leads: leads,
            now: now,
          );
          fires.addAll(plan.fires);
          final catchUp = plan.catchUp;
          if (catchUp == null) continue; // 还没错过任何一档：不记键
          // 键里带 `dueAt`：改期后键就变了，于是允许重新补发一次（语义与从前一致）
          final key = '${task.id}|${task.dueAt}';
          if (!shown.contains(key)) catchUps.add(catchUp);
          nextShown.add(key);
        }
      }
      // 「今日事」：**当天一条汇总**（用户 2026-10-15）。
      //
      // 它与上面那两档是**并列的另一条**，所以：
      //   · 不读 `reminderEnabled`，只读自己的开关；
      //   · 不数带时刻的任务（那些已经由两档各催过一次，见 `planDailyDigest`）；
      //   · **已搁置事件下的不算**（与上面同一条"放下的线不该继续催"）。
      //
      // 事件名在这里查一次随任务一起交过去（用户 2026-10-29："附上事件名称"）：
      // `planDailyDigest` 是纯函数、拿不到库，查库这一步只能落在这一层。
      //
      // 记账按**日期**：同一天里重排多少次、重开多少次 App，都只弹那一次。
      // 每次重排顺手把不是今天的键清掉 —— 这个集合按天增长，不清就会一直涨。
      final today = Ids.todayDate(now);
      final nextDigestShown = <String>{};
      if (prefs.dailyDigestEnabled) {
        final digest = planDailyDigest(
          tasks: <DailyDigestTask>[
            for (final task in candidates)
              DailyDigestTask(
                dueAt: task.dueAt,
                eventName: workspace.findEvent(task.eventId)?.name ?? '',
              ),
          ],
          now: now,
        );
        if (digest != null) {
          if (prefs.dailyDigestShown.contains(today)) {
            // 今天已经弹过：只把这个键留到下一轮，不再弹
            nextDigestShown.add(today);
          } else if (digest.at.isAfter(now)) {
            // 零点还没到（只在"刚过午夜就重排"这种边界上出现）
            fires.add(digest);
            nextDigestShown.add(today);
          } else {
            // 零点已经过去（今天第一次跑到这里）：立刻补一条，并记账
            catchUps.add(digest);
            nextDigestShown.add(today);
          }
        }
      }
      // 顺手清掉过期键（任务已删 / 已完成 / 已搁置 / 已改期 ⇒ 它的键不再进 nextShown），
      // 免得这个集合随用随涨。**内容没变就不写**：排期会被反复重算（勾一下清单也会），
      // 每次重写一遍偏好文件既没必要，也会把"改动"放大成磁盘写入。
      if (nextShown.length != prefs.reminderCatchUpShown.length ||
          !nextShown.containsAll(prefs.reminderCatchUpShown)) {
        updatePrefs(prefs.copyWith(reminderCatchUpShown: nextShown));
      }
      if (nextDigestShown.length != prefs.dailyDigestShown.length ||
          !nextDigestShown.containsAll(prefs.dailyDigestShown)) {
        updatePrefs(prefs.copyWith(dailyDigestShown: nextDigestShown));
      }
      await service.replaceAll(fires);
      _hasScheduledReminders = fires.isNotEmpty;
      // 补发放在重排**之后**：这样"还有 25 分钟到期"那条补发，
      // 不会比同一条任务排在未来的那一档更早被系统拿去做排序。
      for (final catchUp in catchUps) {
        await service.showNow(catchUp);
      }
      reminderError = null;
    } catch (error) {
      reminderError = '$error';
    }
  }

  /// 打开 / 关掉提醒总开关。
  ///
  /// 打开时**当场申请通知权限** —— 时机是用户 2026-10-03 定的"进设置页打开开关这一刻"，
  /// 而不是启动就弹框：权限框只在用户表达出"我要这个"的地方出现。
  Future<void> setReminderEnabled(bool enabled) async {
    updatePrefs(prefs.copyWith(reminderEnabled: enabled));
    if (enabled) {
      await NotificationService.instance.requestPermission();
    }
    await refreshReminders();
  }

  /// 打开 / 关掉**「今日事」**那条零点汇总（2026-10-15）。
  ///
  /// 与 [setReminderEnabled] 是同一条口径、但**互不隶属**：
  ///   · 打开时同样当场申请通知权限（这条也要发通知，没权限就是白开）；
  ///   · 关掉时**不动**总开关与两档，也不清 `dailyDigestShown`——
  ///     开关只决定"排不排"，不决定"记不记得住"（与 AI / GitHub 那几个开关一致）。
  ///
  /// 打开那一刻如果今天已经过了零点，重排会**立刻补一条**（今天第一次跑到这里），
  /// 这是刻意的：用户刚打开它，就该看到它长什么样。
  Future<void> setDailyDigestEnabled(bool enabled) async {
    updatePrefs(prefs.copyWith(dailyDigestEnabled: enabled));
    if (enabled) {
      await NotificationService.instance.requestPermission();
    }
    await refreshReminders();
  }

  /// 改某一档的提前量（越界会被夹到 [ReminderLead.minMinutes] ~ [ReminderLead.maxMinutes]）。
  Future<void> setReminderLeadMinutes(int slot, int minutes) {
    final value = minutes.clamp(
      ReminderLead.minMinutes,
      ReminderLead.maxMinutes,
    );
    return _updateReminderLead(slot, (lead) => lead.copyWith(minutes: value));
  }

  /// 单独开 / 关某一档。
  Future<void> setReminderLeadEnabled(int slot, bool enabled) =>
      _updateReminderLead(slot, (lead) => lead.copyWith(enabled: enabled));

  Future<void> _updateReminderLead(
    int slot,
    ReminderLead Function(ReminderLead) change,
  ) async {
    final leads = prefs.reminderLeads;
    if (slot < 0 || slot >= leads.length) return;
    final next = List<ReminderLead>.from(leads);
    next[slot] = change(next[slot]);
    updatePrefs(prefs.copyWith(reminderLeads: next));
    await refreshReminders();
  }

  /// 系统通知权限当前开着没有（设置页显示用）。
  Future<bool> notificationsAllowed() =>
      NotificationService.instance.notificationsEnabled();

  /// 节点是否展开；[defaultExpanded] 由调用方按节点状态给
  /// （任务框传的是"未完成→展开、已完成→收起"，于是"已完成自动折叠"是算出来的）。
  bool isExpanded(String id, {bool defaultExpanded = true}) =>
      prefs.isExpanded(id, defaultExpanded: defaultExpanded);

  void setExpanded(String id, {required bool expanded}) {
    workspace.setExpanded(id, expanded: expanded);
    notifyListeners();
  }

  void setLastTab(int index) {
    workspace.setLastTab(index);
    notifyListeners();
  }

  /// 这个项目**按分类摆**吗（`⋮ → 转为分类…` 那一下）。
  ///
  /// 判据两段、缺一不可（2026-10-15）：
  ///   1. **有未归档、未删除的直属下级** —— 推导出来的角色，Q2 / ADR-069 一个字没改；
  ///   2. 或者**被明确转过一次**（[UiPrefs.categoryIds]）—— 让它"还没有下级"时
  ///      也能立住那份版式（见那边的注释）。
  ///
  /// **全仓只用这一个判据**：详情页按它选正文版式，项目列表按它选副标题与色标。
  /// 从前 `project_detail_page` 与 `project_tab` 各算各的（都写 `children.isNotEmpty`），
  /// 加了这一段之后如果还各算各的，就会出现"详情页是分类、列表里是目标"。
  ///
  /// 这一条整体记在 **ADR-100**。
  bool isProjectCategory(String projectId) =>
      prefs.categoryIds.contains(projectId) ||
      workspace.childProjectsOf(projectId).isNotEmpty;

  /// 转成分类 / 取消分类。写入的是**意图**，不是数据字段（见 [UiPrefs.categoryIds]）。
  ///
  /// 取消之后若它已经有下级，它**仍然是分类** —— 那时角色由结构决定，
  /// 这一下只是把"明确的意图"收回来，不动任何项目。
  void setProjectCategory(String projectId, {required bool category}) {
    final next = Set<String>.from(prefs.categoryIds);
    if (category) {
      next.add(projectId);
    } else {
      next.remove(projectId);
    }
    if (next.length == prefs.categoryIds.length &&
        next.containsAll(prefs.categoryIds)) {
      return; // 没变就不写盘（与其它偏好同一条口径）
    }
    updatePrefs(prefs.copyWith(categoryIds: next));
    notifyListeners();
  }

  /// 从备份恢复（**会先把当前数据轮转进备份**，因此恢复动作本身也可回退）。
  String? restoreBackup(String path) {
    try {
      final restored = storage.restoreFromBackup(path);
      // 恢复会把主文件换掉、并把恢复前的那份轮转走 —— 备份集合变了，缓存必须作废（Q-4）
      _backupsCacheRevision = -1;
      workspace = Workspace.fromLoad(
        storage,
        LoadReport(
          store: restored,
          prefs: prefs,
          issues: DecodeIssues(),
          quarantinedPaths: const <String>[],
        ),
      );
      notifyListeners();
      return null;
    } catch (error) {
      return '恢复失败：$error';
    }
  }

  /// 删掉某一份备份；返回 `null` 表示删掉了，否则是拒绝原因。
  ///
  /// 安全线（至少留一份、只认自己列的备份）在存储层，这里只负责转发与刷新。
  String? deleteBackup(String path) {
    final error = storage.deleteBackup(path);
    if (error == null) {
      _backupsCacheRevision = -1; // 删掉一份，缓存作废（Q-4）
      notifyListeners();
    }
    return error;
  }

  /// **只读**一份备份的内容，供"恢复之前先看差在哪"的差异面板用。
  ///
  /// 不动主文件、不写盘、不通知刷新：它只是把盘上那份读出来给界面比。
  /// 返回 `null` = 读不了 / 那份备份不可用，界面照实说。
  StoreFile? readBackupStore(String path) => storage.readBackupStore(path);

  /// 手动留一份备份（「立即备份一份」）：**强制轮转**，不等最小间隔。
  ///
  /// 不复用 `workspace.snapshotNow()` 的原因：那个走的是 `save()` 的节流路径，
  /// 而用户点这个按钮的意思就是"现在、立刻留一份"——节流会让这句话落空。
  /// 返回 `null` 表示成功。
  String? snapshotBackupNow() {
    // 轮转是**先把旧的往后挪、再把主文件复制成 backup.1**，所以 `backup.1` 的
    // 修改时刻变了，就说明这一次真的写出了一份新的。
    final newest = storage.paths.rollingBackup(1);
    final before = newest.existsSync() ? newest.lastModifiedSync() : null;

    try {
      storage.save(workspace.buildStoreFile(), forceRotate: true);
    } on StoreLockedByNewerSchema {
      // **理由必须对**（2026-10-01）：它原来是掉进下面那个
      // `on FileSystemException` 的，于是被锁住时会报"请检查存储空间或权限" ——
      // 而真实原因是"盘上那份文件属于更新版本的 App"。让用户去查存储空间
      // 是把他往错的方向支。
      return '主数据文件由更新版本的 App 写入，这次备份没有写。'
          '请升级 App 后再备份 —— 现在这份备份在磁盘上并不存在。';
    } on FileSystemException catch (error) {
      return '保存失败，这次备份没有写进磁盘：${error.message}。请检查存储空间后重试。';
    }

    // 主文件写成功 ≠ **这一次**的备份写成功（P1-3）。
    //
    // 判据是"新写出来了一份"（比 `backup.1` 的修改时刻），而不是"盘上存在一份"。
    // 为什么改：旧写法 `!rollingBackup(1).existsSync()` 问的是"盘上有没有"，
    // 而这里想知道的是"**这一次**写出来没有" —— 两件事只有在"上一次那份恰好
    // 还留在 backup.1"时才会分叉，而轮转的移位会先把旧的挪成 backup.2、
    // 顺手让备份数少一份，所以那个分叉**很难真的发生**（2026-10-01 试过构造，
    // 没构造成；旧写法在那条路径上也会给出正确结论）。
    //
    // 也就是说这次改的是**判据的语义**、不是修一个已发生的缺陷：新写法直接回答
    // 它想问的问题，不再依赖"移位一定会让旧的那份消失"这个间接性质。
    // 配套的收益是**可测**：`AtomicFile.copyHook` 让"备份写不出来"在 Windows 上
    // 也能确定性复现（原先只能靠只读目录，而 `attrib +R` 对目录不生效，
    // 用例退化成恒过）。
    final after = newest.existsSync() ? newest.lastModifiedSync() : null;
    if (after == null || after == before) {
      return '备份没有写进磁盘，本次备份未能保存。'
          '请检查存储空间或权限后重试；（主数据文件本身已保存）';
    }
    notifyListeners();
    return null;
  }

  // ------------------------------------------------------------ 实现计划的历史正文

  /// 某项目「实现计划」的历史正文（AI 覆盖之前那一版）；没有返回 `null`。
  String? implementationSnapshot(String projectId) =>
      storage.readImplementationSnapshot(projectId);

  /// 覆盖「实现计划」之前留一份旧正文（AI 预览页调用）。
  void saveImplementationSnapshot(String projectId, String text) =>
      storage.saveImplementationSnapshot(projectId, text);

  /// 当前正文（留档用；取不到项目时给空串）。
  String currentImplementation(String projectId) =>
      workspace.findProject(projectId)?.implementation ?? '';

  /// 把「实现计划」退回历史正文，然后**销掉这份历史**。
  ///
  /// 销掉是刻意的：一份历史只值一次反悔 —— 留着它，用户会以为"退回"可以反复按，
  /// 而第二次按下时退回的其实还是同一份，与预期不符。返回 `null` 表示成功。
  String? revertImplementation(String projectId) {
    final snapshot = storage.readImplementationSnapshot(projectId);
    if (snapshot == null) return '没有可退回的上一版';
    final error = run(
      () => workspace.replaceImplementation(projectId, snapshot),
    );
    if (error != null) return error;
    storage.clearImplementationSnapshot(projectId);
    notifyListeners();
    return null;
  }

  // ------------------------------------------------------------ 重置（2026-09-28）

  /// 「重置」的范围：本级 + 它的所有直属下级。
  List<Project> resetScopeOf(String projectId) =>
      workspace.resetScopeOf(projectId);

  /// 一次「重置」影响到的项目**条数**与**清单条目数**（确认框要用它说话）。
  ({int projects, int items}) resetImpactOf(String projectId) {
    final scope = resetScopeOf(projectId);
    var items = 0;
    for (final project in scope) {
      items += project.items.length;
    }
    return (projects: scope.length, items: items);
  }

  /// 执行一次「重置」，并在动手**之前**留一份可退回的档。
  ///
  /// [implementationsOnly] 为真 = 只清「实现」（正文 + 清单）；
  /// 为假 = 连「有什么问题 / 思路」（分类页的「总纲领」）一起清。
  ///
  /// [overrideIds] 把范围收窄：分类页的「重置下级所有实现」要**把自己摘掉**
  /// —— 分类的总纲领是它的定义，清掉等于把分类注销（2026-09-28 实机反馈：
  /// 重置的时候不应重置分类的总纲领）。
  ///
  /// 留档**先于**重置写盘，且写失败不阻断（与 AI 覆盖正文那一套同一条口径：
  /// 护栏失败不该挡住用户本来要做的事）。返回 `null` 表示成功。
  String? resetProject(
    String projectId, {
    required bool implementationsOnly,
    List<String>? overrideIds,
  }) {
    final ids =
        overrideIds ?? <String>[for (final p in resetScopeOf(projectId)) p.id];
    final byId = <String, Project>{
      for (final project in workspace.liveProjects) project.id: project,
    };
    final scope = <Project>[];
    for (final id in ids) {
      final each = byId[id];
      if (each != null) scope.add(each);
    }
    storage.saveResetSnapshot(<String, Map<String, dynamic>>{
      for (final project in scope)
        project.id: ProjectResetSnapshot(
          projectId: project.id,
          purpose: project.purpose,
          implementation: project.implementation,
          items: project.items,
        ).toJson(),
    });
    final error = run(
      () => implementationsOnly
          ? workspace.resetImplementations(ids)
          : workspace.resetProjects(ids),
    );
    if (error != null) return error;
    notifyListeners();
    return null;
  }

  /// 「清除已完成条目」：把范围内**已勾选**的清单条目删掉（跨项目、一次落盘）。
  ///
  /// 与 [resetProject] 的分工：那是"这些都作废了"，这里是"做完的归档掉" ——
  /// 清完只剩未完成项，可以接着排下一批。返回真正删掉的条数。
  int clearDoneItems(String projectId) {
    final scope = resetScopeOf(projectId);
    final removed = workspace.clearDoneItems(<String>[
      for (final p in scope) p.id,
    ]);
    if (removed > 0) notifyListeners();
    return removed;
  }

  /// 把上一次「重置」退回，然后**销掉这份留档**（一份只值一次反悔）。
  ///
  /// 返回 `null` 表示成功。留档在，但里面的项目**一个都不在了**（例如重置之后
  /// 又把它们删了）时也返回 `null` 并销掉留档 —— 那种情况下"没得退"是事实，
  /// 不该报错，更不该留着一个永远退不动的档。
  String? revertProjectReset() {
    final raw = storage.readResetSnapshot();
    if (raw == null) return '没有可退回的上一版';
    final snapshots = <ProjectResetSnapshot>[];
    for (final entry in raw.entries) {
      final snapshot = ProjectResetSnapshot.fromJson(entry.key, entry.value);
      if (snapshot != null) snapshots.add(snapshot);
    }
    if (snapshots.isEmpty) {
      storage.clearResetSnapshot();
      return '没有可退回的上一版';
    }
    final error = run(() => workspace.restoreResets(snapshots));
    if (error != null) return error;
    storage.clearResetSnapshot();
    notifyListeners();
    return null;
  }

  /// 现在有没有一份可退回的"重置之前"。
  bool get hasResetSnapshot => storage.readResetSnapshot() != null;

  // ------------------------------------------------------------ 导出 / 导入

  /// 导出整份数据并交给系统分享面板。
  ///
  /// **"落到私有目录"与"离开这台手机"是两件事**（2026-09-26 定的口径）：
  /// 文件写在应用私有目录里，用户一旦取消分享它就没出去，而卸载 App 会把私有目录
  /// 一起删掉。所以只有 [shareFile] 真的返回 `true` 才记一次"已导出"——
  /// 否则那句"超过 7 天没导出"的提醒不销账，用户不会被一个假账哄过去。
  Future<ExportShareOutcome> exportAndShare() async {
    try {
      final now = Ids.nowMillis();
      final bytes = ExportCodec.encode(
        workspace.buildStoreFile(),
        exportedAt: now,
      );
      final file = storage.writeExport(bytes, nowMillis: now);
      final name = _fileNameOf(file.path);

      final shared = await shareFile(
        file.path,
        text: 'Guide Line 数据导出',
        subject: 'Guide Line 数据导出',
      );
      if (shared) {
        workspace.markExported(now);
        notifyListeners();
        return ExportShareOutcome.shared(name);
      }
      return ExportShareOutcome.stayedLocal(name);
    } catch (error) {
      return ExportShareOutcome.failed('$error');
    }
  }

  /// 生成某项目的**交接说明**（Markdown）并交给系统分享面板。
  ///
  /// 与整库导出分开：这份只含**用户预览过的那一个项目**（目的、实现清单与正文、
  /// 待处理灵感、相关事件与任务线），用来丢给电脑上的 AI。
  /// 分享是否成功不影响文件本身 —— 它已经落在应用私有目录里了（也不涉及导出提醒）。
  Future<({bool ok, String message})> exportHandoffAndShare({
    required String projectId,
    required String markdown,
  }) async {
    try {
      final now = Ids.nowMillis();
      final project = workspace.findProject(projectId);
      final file = storage.writeHandoffExport(
        now,
        markdown,
        projectTitle: project?.title,
      );
      final name = _fileNameOf(file.path);
      final shared = await shareFile(
        file.path,
        text: '${project?.title ?? '项目'} · 交接说明',
        subject: '${project?.title ?? '项目'} · 交接说明',
      );
      return (
        ok: true,
        message: shared ? '已导出并分享：$name' : '文件只落在应用私有目录：$name，没有分享出去。',
      );
    } catch (error) {
      return (ok: false, message: '导出失败：$error');
    }
  }

  /// 把「**合并导入**」的结果落盘（Q25）。
  ///
  /// 与 [applyImport]（整体替换）的差别只在"结果是怎么来的"：合并结果由界面层
  /// 先调 `mergeStoresWithReport` 算出来、拿报告给用户看过（"多进来什么、覆盖了什么"），
  /// 确认之后才走到这里 —— 这一层只负责**落盘 + 重载**，不做任何合并判定。
  ///
  /// 走的是和 [restoreBackup] 同一条路：**强制轮转备份 → 原子写 → 重载工作区**。
  /// 强制轮转（而不是 [AppStorage.save] 的节流）是刻意的：用户刚确认过一次
  /// 覆盖性的合并，这一份"合并之前"的存档是他唯一的退路，不能因为
  /// "五分钟内刚存过"就被节流拦下 —— 那等于承诺了能退回却什么都没留。
  ///
  /// `savedAt` 由 [AppStorage.save] 记成此刻（契约 §2.1：仅供人看、不参与任何判定）。
  /// 返回 `null` 表示成功，否则是可以直接显示的失败文案。
  String? applyMergedStore(StoreFile merged) {
    try {
      storage.save(merged, forceRotate: true);
      workspace = Workspace.fromLoad(
        storage,
        LoadReport(
          store: merged,
          prefs: prefs,
          issues: DecodeIssues(),
          quarantinedPaths: const <String>[],
        ),
      );
      notifyListeners();
      return null;
    } catch (error) {
      return '合并失败：$error';
    }
  }

  /// 用导入的数据**整体替换**当前数据。
  ///
  /// 这是**覆盖性**操作，所以必须 `forceRotate`：先无条件把当前数据轮转进滚动备份，
  /// 「导错了文件」才有退路。不能用普通 `save`——那会被 5 分钟节流拦下，
  /// 用户在刚保存过之后导入，就等于直接覆盖、没有退路（P1-5）。
  String? applyImport(StoreFile store) {
    try {
      storage.save(store, forceRotate: true);
      workspace = Workspace.fromLoad(
        storage,
        LoadReport(
          store: store,
          prefs: prefs,
          issues: DecodeIssues(),
          quarantinedPaths: const <String>[],
        ),
      );
      notifyListeners();
      return null;
    } catch (error) {
      return '导入失败：$error';
    }
  }

  static String _fileNameOf(String path) {
    final parts = path.split(Platform.pathSeparator);
    return parts.isEmpty ? path : parts.last;
  }

  // ---------------------------------------------------------------- AI

  /// AI 整理的总开关（偏好里的那个）。
  bool get aiEnabled => prefs.aiEnabled;

  /// 开 / 关 AI 整理。**只改"显不显示"**：地址、模型、Key 一律原样留着 ——
  /// 关掉是为了让界面清爽，不是"卸载功能"。
  void setAiEnabled(bool enabled) {
    if (enabled == prefs.aiEnabled) return;
    workspace.updatePrefs(prefs.copyWith(aiEnabled: enabled));
    notifyListeners();
  }

  /// 读当前 AI 配置（`apiKey` 从安全存储取，其余从偏好取）。
  ///
  /// `apiKey` 读不出来时当作"没配置"，**不报错** ——
  /// 部分 ROM 上 Keystore 会偶发失败，不该让设置页崩掉。
  Future<AiConfig> readAiConfig() async {
    final key = await credentials.readApiKey();
    return AiConfig(
      baseUrl: prefs.aiBaseUrl,
      apiKey: key ?? '',
      model: prefs.aiModel,
    );
  }

  /// 保存 AI 配置：非敏感部分进偏好，`apiKey` 进安全存储。
  Future<String?> saveAiConfig(AiConfig config) async {
    final normalized = config.normalized();
    try {
      workspace.updatePrefs(
        prefs.copyWith(
          aiBaseUrl: normalized.baseUrl,
          aiModel: normalized.model,
        ),
      );
      // 空 Key 表示"清掉"，不要把空串写进安全存储
      if (normalized.apiKey.isEmpty) {
        await credentials.clearApiKey();
      } else {
        await credentials.writeApiKey(normalized.apiKey);
      }
      // 配置改了就推进版本号：`MoreTab` 的副标题据此决定要不要重读一次
      // （它把 Future 缓存住了，见 Q-5）
      aiConfigRevision += 1;
      notifyListeners();
      return null;
    } catch (error) {
      return '保存失败：$error';
    }
  }

  /// AI 配置的版本号：每保存一次 +1。缓存了 [readAiConfig] 结果的界面用它判新旧。
  int aiConfigRevision = 0;

  /// 真发一次请求做连通性测试（设置页的「测试连接」）。
  ///
  /// 只发一句固定测试文字，**不带用户任何数据**；返回可直接显示的文案。
  /// 失败的文案里包含**实际请求的地址** —— 排查"连不上"时这是最关键的一条信息。
  Future<({bool ok, String message})> testAiConnection(AiConfig config) async {
    final normalized = config.normalized();
    final reason = normalized.validate();
    if (reason != null) return (ok: false, message: reason);

    try {
      final text = await ai.summarizeChecklist(
        config: normalized,
        input: const PromptInput(
          projectTitle: '连接测试',
          purpose: '',
          items: <({String text, bool done})>[(text: '测试一下', done: false)],
        ),
      );
      return (
        ok: true,
        message:
            '连通成功\n'
            '请求地址：${normalized.chatCompletionsUrl}\n'
            '模型：${normalized.model}\n'
            '模型回复：${text.trim()}',
      );
    } on AiRequestException catch (error) {
      return (
        ok: false,
        message:
            '连接失败\n请求地址：${normalized.chatCompletionsUrl}\n模型：${normalized.model}\n'
            '原因：${error.message}',
      );
    } catch (error) {
      return (ok: false, message: '连接失败：$error');
    }
  }

  /// 把项目清单交给模型整理成一段通顺说明（**只返回结果，不写库**）。
  ///
  /// 分成"生成"与"写回"两步是刻意的：模型可能编造清单里没有的东西，
  /// 必须让用户**先看到再确认**（《定义与边界》§10）。
  Future<({String? text, String? error})> summarizeProjectItems(
    String projectId,
  ) async {
    final project = workspace.findProject(projectId);
    if (project == null || project.deleted) return (text: null, error: '项目不存在');
    if (project.items.isEmpty) {
      return (text: null, error: '清单是空的，先加几条再整理');
    }

    final config = await readAiConfig();
    final reason = config.validate();
    if (reason != null) return (text: null, error: reason);

    try {
      final text = await ai.summarizeChecklist(
        config: config.normalized(),
        input: PromptInput(
          projectTitle: project.title,
          purpose: project.purpose,
          items: <({String text, bool done})>[
            for (final item in project.items)
              (text: item.text, done: item.done),
          ],
        ),
      );
      return (text: text, error: null);
    } on AiRequestException catch (error) {
      return (text: null, error: error.message);
    } catch (error) {
      return (text: null, error: '整理失败：$error');
    }
  }

  /// 把「如何解决」正文交给模型**拆成清单条目**（**只返回结果，不写库**）。
  ///
  /// 与 [summarizeProjectItems] 是**同一个功能的两个方向**，由界面上同一枚
  /// 按钮按"手上有什么"自动选（2026-09-28 实机反馈：拆这一步交给 AI）：
  ///   · 有清单 → 整理成正文；
  ///   · 清单为空、正文非空 → 拆成条目。
  ///
  /// 返回的是**一段文本，一行一条**（不是 `List`）：预览页那一个可编辑的编辑框
  /// 两种方向共用，用户改完再点写入。解析交回给 `Workspace.splitImplementationLines`
  /// —— 它本来就会丢掉 `-` / `1.` 这类记号，模型多写记号也不至于出错。
  Future<({String? text, String? error})> splitProjectItems(
    String projectId,
  ) async {
    final project = workspace.findProject(projectId);
    if (project == null || project.deleted) return (text: null, error: '项目不存在');
    if (project.implementation.trim().isEmpty) {
      return (text: null, error: '正文为空，请先填写正文再拆分。');
    }

    final config = await readAiConfig();
    final reason = config.validate();
    if (reason != null) return (text: null, error: reason);

    try {
      final text = await ai.splitIntoItems(
        config: config.normalized(),
        input: PromptInput(
          projectTitle: project.title,
          purpose: project.purpose,
          items: const <({String text, bool done})>[],
          implementation: project.implementation,
        ),
      );
      return (text: text, error: null);
    } on AiRequestException catch (error) {
      return (text: null, error: error.message);
    } catch (error) {
      return (text: null, error: '拆分失败：$error');
    }
  }

  // ------------------------------------------------- GitHub 备份同步

  /// 总开关关着时，推送 / 拉取一律拒绝的那句话。
  static const String _gitHubDisabledMessage =
      'GitHub 备份同步的开关尚未启用，请先在这一页打开「启用 GitHub 备份同步」';

  /// 「远程提交」那一行：**双端对版本的凭证**（ADR-089）。
  ///
  /// 读不到时如实写"读不到"，不写「未知」以外的任何东西 ——
  /// 这一行是给用户对版本的，含糊过去比不给更糟。
  static String _remoteCommitLine(RemoteCommit? commit) {
    if (commit == null || !commit.known) {
      return '远程提交：读不到。这个路径还没有提交，或者分支里一条提交都没有。';
    }
    final when = commit.committedAt == null
        ? ''
        : ' · ${formatStamp(commit.committedAt)}';
    return '远程提交：${shortSha(commit.sha)}$when';
  }

  /// 读 GitHub 备份同步的配置：非敏感部分在偏好里，Token 从安全存储取。
  ///
  /// 与 [readAiConfig] 同一口径：Token 读不出来当"没配置"，不报错 ——
  /// 部分 ROM 上 Keystore 偶发失败，不该让设置页崩掉。
  Future<({GitHubBackupConfig config, String token})>
  readGitHubBackupConfig() async {
    final token = await gitHubStore.readToken();
    return (
      config: GitHubBackupConfig(
        enabled: prefs.githubBackupEnabled,
        owner: prefs.githubBackupOwner,
        repo: prefs.githubBackupRepo,
        branch: prefs.githubBackupBranch,
        path: prefs.githubBackupPath,
      ),
      token: token ?? '',
    );
  }

  /// 保存 GitHub 备份同步的配置。
  ///
  /// 换仓库 / 分支 / 路径时**连记账一起清掉**：旧记账说的是"另一个落点上
  /// 我们同步到哪"，留着它会让冲突判定拿着错误的基线，把"两边都改过"
  /// 误判成"只有一边改过" —— 那正是最不该出错的一步。
  Future<String?> saveGitHubBackupConfig(
    GitHubBackupConfig config,
    String token,
  ) async {
    final cleaned = config.normalized();
    final old = prefs;
    final moved =
        cleaned.owner != old.githubBackupOwner ||
        cleaned.repo != old.githubBackupRepo ||
        cleaned.branch != old.githubBackupBranch ||
        cleaned.path != old.githubBackupPath;

    try {
      workspace.updatePrefs(
        prefs.copyWith(
          githubBackupEnabled: cleaned.enabled,
          // 两条同步只能开一条：开这条就把服务器那条关掉（配置与 Token 保留）。
          serverSyncEnabled: cleaned.enabled ? false : prefs.serverSyncEnabled,
          githubBackupOwner: cleaned.owner,
          githubBackupRepo: cleaned.repo,
          githubBackupBranch: cleaned.branch,
          githubBackupPath: cleaned.path,
        ),
      );
      final trimmed = token.trim();
      if (trimmed.isEmpty) {
        await gitHubStore.clearToken();
      } else {
        await gitHubStore.writeToken(trimmed);
      }
      if (moved) storage.clearSyncRecord();
      gitHubConfigRevision += 1;
      if (cleaned.enabled) {
        // 开 GitHub 这条 ⇒ 服务器那条必须停（含正在等着的长轮询）。
        _stopServerAutoSync();
      }
      notifyListeners();
      return null;
    } catch (error) {
      return '保存失败：$error';
    }
  }

  /// GitHub 配置的版本号：每保存一次 +1（缓存了读结果的界面用它判新旧）。
  int gitHubConfigRevision = 0;

  /// 上次与 GitHub 同步的记账（没同步过返回 null）。
  SyncRecord? readGitHubSyncRecord() => storage.readSyncRecord();

  /// 真连一次 GitHub：读一下远程那一份，证明 Token、仓库、分支都对。
  ///
  /// **只读不写** —— "测试连接"不该顺手往用户仓库里留东西。
  Future<({bool ok, String message})> testGitHubConnection(
    GitHubBackupConfig config,
    String token,
  ) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) return (ok: false, message: reason);
    if (token.trim().isEmpty) return (ok: false, message: '还没填 Token');

    const host = 'https://api.github.com';
    final where = '$host${cleaned.contentsApiPath}，分支 ${cleaned.branch}';

    try {
      final remote = await gitHub.readBackup(
        config: cleaned,
        token: token.trim(),
      );
      // 顺手读"远程此刻那一次提交"：只读一次，不写任何东西。
      // 它与文件内容一起，才答得出"远程停在哪一次上传"。
      final commit = await gitHub.latestCommit(
        config: cleaned,
        token: token.trim(),
      );
      if (remote == null) {
        // 404 有两种意思，Contents API 分不出来（ADR-090）：仓库 / 权限不对，
        // 或者仓库在、只是这份文件还没推过。旧写法一律说「连上了，远程还没有
        // 这份备份」—— owner 拼错也长这样，等于把配置错误报成了正常状态。
        final repo = await gitHub.describeRepository(
          config: cleaned,
          token: token.trim(),
        );
        final branchNote = repo.defaultBranch.isEmpty
            ? ''
            : '，默认分支 ${repo.defaultBranch}';
        return (
          ok: true,
          message:
              '连通成功：仓库 ${repo.fullName} 存在，'
              '${repo.isPrivate ? '私有' : '公开'}$branchNote。\n'
              '请求地址：$where\n'
              '${_remoteCommitLine(commit)}\n'
              '这个路径还没有备份，第一次「推送」会新建它；'
              '分支名写错也会得到同样的结果，请核对上面的默认分支。',
        );
      }
      if (!remote.readable) {
        return (
          ok: true,
          message:
              '连上了，但该文件读不出 Guide Line 数据。\n'
              '请求地址：$where\n'
              '${_remoteCommitLine(commit)}\n'
              '它可能不是本 App 推送的，推送会覆盖它。',
        );
      }
      return (
        ok: true,
        message:
            '连通成功\n'
            '请求地址：$where\n'
            '远程备份：${formatStamp(remote.savedAt)} · '
            '${liveRecordCount(remote.payload!.store)} 条活记录\n'
            '${_remoteCommitLine(commit)}',
      );
    } on GitHubBackupException catch (error) {
      return (ok: false, message: '连接失败\n请求地址：$where\n原因：${error.message}');
    } catch (error) {
      return (ok: false, message: '连接失败：$error');
    }
  }

  /// 看远程现在是什么状态（**只读**，供界面在推送 / 拉取前把情况摆清楚）。
  ///
  /// [remoteCommit] 是远程**此刻**那一次提交：推送前的确认框要把它摆出来，
  /// 用户才知道自己这次覆盖掉的是哪一次上传。
  ///
  /// [offline] 与 [error] 是**两个问题**：`error` 说"为什么没成"（给人看的那句话），
  /// `offline` 说"这算不算网络问题"（决定右上角摆黄胶囊还是红胶囊）。以前后者是
  /// 拿 `error` 这句中文去比对出来的（`looksOffline` 认"连不上"三个字），文案一改
  /// 就静默失配；现在由抛错的地方标（ADR-095）。
  Future<
    ({
      RemoteBackup? remote,
      RemoteCommit? remoteCommit,
      SyncPlan? plan,
      String? error,
      bool offline,
    })
  >
  checkGitHubBackup(GitHubBackupConfig config, String token) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) {
      return (
        remote: null,
        remoteCommit: null,
        plan: null,
        error: reason,
        offline: false,
      );
    }
    if (token.trim().isEmpty) {
      return (
        remote: null,
        remoteCommit: null,
        plan: null,
        error: '还没填 Token',
        offline: false,
      );
    }

    try {
      final remote = await gitHub.readBackup(
        config: cleaned,
        token: token.trim(),
      );
      final remoteCommit = await gitHub.latestCommit(
        config: cleaned,
        token: token.trim(),
      );
      final local = workspace.buildStoreFile();
      final plan = analyzeSync(
        local: local,
        // 本地那句 savedAt 要读**盘上**的：`buildStoreFile()` 现取 `now()`，
        // 拿它做基线的话本地永远"刚改过"（ADR-095 第 ④ 条）。
        localSavedAt: storage.readStoreSavedAt() ?? lastSyncedAt(),
        remote: remote,
        lastSync: storage.readSyncRecord(),
        // 需求④（ADR-093）：云端**此刻**那一次提交的码。它跟上次同步记账里那一个
        // 一致，就说明这中间没有第三方动过云端，本机可以直接覆盖上去。
        remoteCommitSha: remoteCommit?.sha ?? '',
      );
      return (
        remote: remote,
        remoteCommit: remoteCommit,
        plan: plan,
        error: null,
        offline: false,
      );
    } on GitHubBackupException catch (error) {
      return (
        remote: null,
        remoteCommit: null,
        plan: null,
        error: error.message,
        offline: looksOffline(error),
      );
    } catch (error) {
      return (
        remote: null,
        remoteCommit: null,
        plan: null,
        error: '读取远程失败：$error',
        offline: false,
      );
    }
  }

  // ── 回到主页的自动同步（handoff #87c57e） ──────────────────────────────
  //
  // 一条硬口径：**"覆盖式"的动作一律要人先看过差异**（ADR-091/092，延伸到 ADR-093）。
  // 本机的改动是本机发生的，自动传上去是顺水推舟；云端比本机新、或者两边都改过，
  // 是要覆盖掉某一边数据的动作 —— 那种事必须由人看着差异亲手点一次。
  //
  // ADR-093 在这一条上开了两处口子，都是有据可依的：
  //   · 云端的提交码跟上次同步记账**对得上** ⇒ 这中间没有第三方动过云端，本机直接
  //     覆盖上去（需求④）——"没人动过"本身就是"不必再看一眼"的理由；
  //   · 每次进软件先做一次**静默比对**（不转圈），不一致就把那扇面板端出来（需求⑤）。

  /// 自动同步的当前状态（标题栏右侧那枚指示器读它）。
  AutoSyncState autoSync = const AutoSyncState.idle();

  /// 自动同步停在"要不要把这份推上去"这一步时的差异（非 null ⇒ 外壳弹差异面板）。
  ///
  /// 为什么把这个存在控制器上而不是直接弹：弹面板要 `BuildContext`，而控制器是
  /// **不带界面**的。它把"该问了"这件事摆出来，外壳看到就来问 —— 于是
  /// 「比对 → 该推的推 / 有偏差才问」这一整条流程，在没有界面的测试里也能跑完。
  StoreDiff? pendingAutoPushDiff;

  /// 面板开头那两行对照要用的材料（2026-10-02 加）。
  ///
  /// 与 [pendingAutoPushDiff] 一起摆出来 —— 分成两个字段而不是把它包成一个新类型，
  /// 是因为 `pendingAutoPushDiff` 的类型被九个用例与外壳读着，动它会牵一大片；
  /// 这里多一个字段的代价是"两处都要清"，所以下面清待办的地方都成对清。
  ///
  /// 记的是**这一趟比对时**两边各自的：云端那份数据与提交码、本机那份数据与提交码。
  /// 为 null ⇒ 面板退回原来的图例写法（不硬凑一行假数）。
  AutoPushRequest? _pendingAutoPushMeta;

  /// 差异面板开头那两行对照要用的材料（[pendingAutoPushDiff] 非 null 时通常也有）。
  AutoPushRequest? get pendingAutoPushMeta => _pendingAutoPushMeta;

  /// 启动那次**静默比对**（需求⑤）攒下的待办：非 null ⇒ 外壳摆差异面板。
  ///
  /// 与 [pendingAutoPushDiff] 分开，是因为问的不是同一件事：那个问"这一次改的要推
  /// 上去，你看一眼"（按钮是推送 / 暂不推送），这个问"一进来就发现两边对不上，
  /// 你要用哪一边"（按钮是覆盖云端数据 / 使用云端数据）—— 面板同一扇，
  /// 按下去做的事不一样。
  StartupSyncRequest? pendingStartupSync;

  /// 启动比对连不上 GitHub 时要弹的那句警告；外壳弹完必须调
  /// [ackStartupOfflineWarning]。null = 这次不弹（连上了，或者今天已经弹过）。
  String? pendingStartupOfflineWarning;

  // ── 服务器同步的自动那一半 ─────────────────────────────────────────────
  //
  // 与 GitHub 那条**互斥**：两条同步只能开一条（开一条就把另一条关掉，
  // 配置与 Token 保留）。服务器这条允许**自动拉取**，条件是"本机自上次同步后
  // 内容没变、而且没有打开的编辑页 / 输入框"：本机没改过时拉取不会丢掉任何内容，
  // 拉取前仍会强制轮转本地备份。口径见 ADR-108。

  /// 服务器自动同步的当前状态（标题栏那枚带服务器图标的指示器读它）。
  AutoSyncState serverAutoSync = const AutoSyncState.idle();

  /// 服务器那边"要你看一眼"的冲突；非 null ⇒ 外壳摆差异面板。
  StartupSyncRequest? pendingServerSync;

  /// 自动同步在跑（防重入）。
  bool _serverSyncInFlight = false;

  /// 长轮询循环是否活着。
  bool _serverWatchRunning = false;

  /// 应用是否在前台（退到后台就停掉等待与轮询，回来再续上）。
  bool _appInForeground = true;

  /// 旧服务端没有 `/v1/backup/watch` ⇒ 降级成定时轮询。
  bool _serverWatchUnsupported = false;

  /// 服务器有新版本，但刚才正在编辑页 / 输入框里 ⇒ 回到列表后补拉。
  bool _serverSyncDeferred = false;

  Timer? _serverPollTimer;
  Timer? _serverAutoHideTimer;

  /// 服务器配置 + Token 的会话缓存（长轮询每 25 秒一轮，不能每轮都打安全存储）。
  ({ServerBackupConfig config, String token})? _serverConfigCache;

  /// `done` 那颗绿胶囊自己收场的计时器（需求②：停 2 秒再按动画收掉）。
  Timer? _autoHideTimer;

  /// 绿胶囊停多久自己消失。纯计时、不联网，所以在没有界面的测试里也等得起。
  ///
  /// **回到 2 秒（2026-10-02 晚）**。这一档当天被来回改过三次，留个记录免得再绕：
  ///
  /// ```
  /// 2 秒  → 4 秒  → 10 秒  → 2 秒（现在）
  /// ```
  ///
  /// 中间那两次加长是在**误判期间**做的：当时用户报"看不到同步动画"，我把原因归到
  /// "绿胶囊活得太短"，于是先加到 4、再加到 10。**那是错的** —— 真正的原因是
  /// `sync_status_indicator.dart` 的 `_exit` 在收场时被反向到 0 后再没复位，
  /// 导致**第二轮及以后整格恒透明**（详见 CHANGELOG 的 `## [2.4.1]`）。
  /// 那一处修好之后，2 秒这个原值就够用了，不必为了"看得见"而拉长它。
  ///
  /// 真机（正式包）实测的时序，留作以后调这一档的依据 ——
  /// 圆环那一段（网络往返）本来就是 5 秒上下，**2 秒说的是"变绿之后再停多久"**：
  ///
  /// ```
  /// 离开详情页 → 指示器开始转（圆环）      +24 ms
  /// 网络往返回来 → 才变绿（带提交码）       +5.0 s
  /// 绿胶囊自动消失                          +7.0 s
  /// ```
  static const Duration autoSyncDoneLinger = Duration(seconds: 2);

  void _setAutoSync(AutoSyncState next) {
    if (next == autoSync) return;
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
    autoSync = next;
    // 只有"传上去了"会自己收场：黄/红是"要你看一眼"的，常驻到下一次同步成功。
    if (next.phase == AutoSyncPhase.done) {
      _autoHideTimer = Timer(autoSyncDoneLinger, _hideAutoSyncDone);
    }
    notifyListeners();
  }

  void _hideAutoSyncDone() {
    _autoHideTimer = null;
    if (autoSync.phase != AutoSyncPhase.done) return;
    autoSync = const AutoSyncState.idle();
    notifyListeners();
  }

  /// 服务器那条的指示器状态（与 GitHub 那条各自计时、各自收场）。
  void _setServerAutoSync(AutoSyncState next) {
    if (next == serverAutoSync) return;
    _serverAutoHideTimer?.cancel();
    _serverAutoHideTimer = null;
    serverAutoSync = next;
    if (next.phase == AutoSyncPhase.done) {
      _serverAutoHideTimer = Timer(autoSyncDoneLinger, _hideServerAutoSyncDone);
    }
    notifyListeners();
  }

  void _hideServerAutoSyncDone() {
    _serverAutoHideTimer = null;
    if (serverAutoSync.phase != AutoSyncPhase.done) return;
    serverAutoSync = const AutoSyncState.idle();
    notifyListeners();
  }

  @override
  void dispose() {
    // 计时器到点还会摸一次 notifyListeners：不在这里掐掉，退出界面之后就会炸。
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
    _serverAutoHideTimer?.cancel();
    _serverAutoHideTimer = null;
    _serverPollTimer?.cancel();
    _serverPollTimer = null;
    _serverWatchRunning = false;
    super.dispose();
  }

  /// 今天（本地时区）的 `YYYY-MM-DD`。
  ///
  /// 「GitHub 未连接」的警告按**天**只弹一次（Q-6），所以存日期而不是时间戳：
  /// 过了零点，第二天开机就该重新提醒一次。
  static String todayKey([DateTime? now]) {
    final at = now ?? DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)}';
  }

  /// 「回到主页」时跑一次：收掉编辑会话，**这一趟真的编辑过**才看一眼要不要传。
  ///
  /// **这里刻意不额外落盘**。handoff 说的"回到主页产生一次保存"，在 App 里
  /// 早就已经是"每一笔动作各自落一次盘"（`AppStorage.save` 由每个动作调），
  /// 回主页时盘上就是最新的；而在这里再补一次 `save` 不是"更保险"，是有害的：
  /// 主文件里的 `savedAt` 会被顶到现在，`analyzeSync` 于是永远判"本地改过"，
  /// 于是①每一次回主页都多推一个内容一字不差的提交，②本来只是**云端更新**
  /// 的情况会被判成"两边都改过"（那时本地时间戳凭空变新），把该拉的说成冲突。
  /// 所以这一次只做两件事：收会话，然后拿盘上的时间戳与云端比。
  ///
  /// 需求①（ADR-093）：以前是"每一次回主页都连一次网"，于是翻个列表、看一眼统计
  /// 也会转一次圈。现在闸门设在**"这一趟写没写过盘"**上
  /// （`AppStorage.editedSinceSessionStart`）：进编辑会话时记下基线，
  /// 出会话时对一下 —— 这一趟一条记录都没写过就直接收场，不联网、指示器也不出现。
  /// 闸门认的是"写没写过盘"，不是"点没点过界面"：
  /// 进了输入框又原样退出来、点了取消，都不算编辑。
  ///
  /// 比对结果是什么都不做时，指示器**回到静默**而不是留一个"已同步"：
  /// 那一下并没有传任何东西，摆个绿胶囊是骗人。
  Future<void> autoSyncAfterHome() async {
    // 要在 endEditSession() 之前问：会话基线是那时清掉的。
    final edited = storage.editedSinceSessionStart;
    storage.endEditSession();
    if (!edited) return;
    await _autoSyncOnce(announce: true);
    // 两条互斥：另一条没开时这一步只读一次偏好就返回，不联网。
    await _serverAutoSyncOnce(announce: true);
  }

  /// 每次进软件跑一次**静默比对**（需求⑤）：不转圈，只看要不要摆差异面板。
  ///
  /// 与 [autoSyncAfterHome] 的分工：那条是"这一趟改过东西了，顺手传上去"，
  /// 这条是"开机先看一眼手上这份跟云端对不对得上"。总开关关着时**完全不联网**：
  /// 不弹窗、不画胶囊（用户口径）。
  Future<void> startupSyncCheck() => _autoSyncOnce(announce: false);

  /// 自动上传的**防重入闸**：这一趟还跑着就绝不另起一趟（ADR-095 第 ③ 条）。
  ///
  /// 为什么不用 `autoSync.isRunning` 当闸：那个状态只在 `announce = true` 时才置位，
  /// 而且**置位发生在第一个 await 之后** —— 手机外壳与桌面外壳各自在 `initState`
  /// 里喊一声"开机比对一次"，两趟就能同时挤进来（连两次网、弹两次面板）。
  /// 这个标记在方法**第一行**就立起来，`finally` 里放倒。
  bool _autoSyncInFlight = false;

  /// 拿盘上那句"本地数据最后一次落盘的时刻"当冲突判定的基线。
  ///
  /// 盘上还没有主数据文件时（本次运行一次都没写过盘）返回 [SyncRecord.syncedAt]，
  /// 也就是"上次同步的那一刻" —— 那一刻两边是一致的，于是"本地改过吗"这个问题
  /// 得到的答案是**没改过**，这正是事实。
  ///
  /// 以前这里退到 `local.savedAt`，而那个值来自 `buildStoreFile()` 现取的 `now()`
  /// （`Ids.nowMillis()`）：**一次都没编辑过的本机于是被判成"刚改过"**，
  /// 于是①每次回主页都白连一次网，②开机时还摆一扇"这台手机上也有改动"的面板
  /// 去问一个用户根本没做过的事（ADR-095 第 ④ 条）。
  int? lastSyncedAt() => storage.readSyncRecord()?.syncedAt;

  /// 比对一次，并按计划行事。
  ///
  /// [announce] = 要不要转那颗圆环。编辑后的自动同步转（用户要看它在动），
  /// 启动那次静默比对**不转** —— 需求⑤说的"不显示右上角圆环"。
  Future<void> _autoSyncOnce({required bool announce}) async {
    // 进门前上锁：下面每一个 await 都可能换出去，锁必须在这之前立起来。
    if (_autoSyncInFlight) return;
    _autoSyncInFlight = true;
    try {
      await _autoSyncOnceLocked(announce: announce);
    } finally {
      _autoSyncInFlight = false;
    }
  }

  Future<void> _autoSyncOnceLocked({required bool announce}) async {
    // 已经摆着一个待确认的差异时，不再叠第二次比对。

    final saved = await readGitHubBackupConfig();
    // 总开关关着 = 别动网（含"我改主意了"）：连指示器都不出现。
    if (!saved.config.enabled) return;

    final local = workspace.buildStoreFile();

    if (announce) _setAutoSync(const AutoSyncState.running());
    final check = await checkGitHubBackup(saved.config, saved.token);
    if (check.error != null) {
      final reason = check.error!;
      // "算不算连不上"由抛错的地方标（ADR-095 第 ⑤ 条），不拿中文去比对。
      if (check.offline) {
        // 连不上：黄胶囊常驻（不自己消失），点开能看网络那句原话。
        _setAutoSync(AutoSyncState.offline(reason));
        // "继续编辑可能与云端产生差异"那句主动警告只在开机那一次（需求⑤）：
        // 编辑路上连不上时胶囊就在眼前，不必再打断一次。
        if (!announce) _offerOfflineWarning(reason);
      } else {
        _setAutoSync(AutoSyncState.failed(reason));
      }
      return;
    }
    final plan = check.plan;
    if (plan == null) {
      _setAutoSync(const AutoSyncState.failed('比对不出结果，请到同步页查看。'));
      return;
    }

    // 本机 0 条活记录：**先拦下来**，再谈别的（ADR-095 第 ② 条）。
    //
    // 为什么要单独提前到 switch 之前：`analyzeSync` 里"提交码对得上 ⇒ 直接覆盖"
    // 那一条排在 `localEmpty` **前面**（ADR-093 的位置口径），于是"本机 0 条 +
    // 云端仍是上次那次提交"会判成 `push/trustedOverwrite`，从这里直奔
    // `_pushAutoSync`，而 `pushGitHubBackup` 又会用 `localEmpty` 把它拒掉 ——
    // 白跑一趟网络，用户只收到一枚红胶囊，还看不到那扇"要不要把云端取回来"的
    // 面板。本机 0 条这件事比"云端有没有被别人动过"要紧，所以在这一层先判。
    if (liveRecordCount(local) == 0) {
      final remoteStore = check.remote?.payload?.store;
      final cloudHasRecords =
          remoteStore != null && liveRecordCount(remoteStore) > 0;
      if (!announce && cloudHasRecords) {
        pendingStartupSync = StartupSyncRequest(
          diff: diffStores(base: remoteStore, target: local),
          notice: StartupSyncNotice(
            StartupSyncNoticeKind.cloudBackupLocalEmpty,
            remoteRecordCount: liveRecordCount(remoteStore),
          ),
          pullOnly: true,
          cloudStore: remoteStore,
          localStore: local,
          cloudCommit: shortSha(check.remoteCommit?.sha ?? ''),
          localCommit: shortSha(storage.readSyncRecord()?.localCommitSha ?? ''),
        );
      }
      _setAutoSync(
        AutoSyncState.blocked(label: '没有可上传的记录', reason: plan.message),
      );
      // 摆了面板就得喊一声：外壳靠这条通知去拿 `pendingStartupSync`。
      if (pendingStartupSync != null) notifyListeners();
      return;
    }

    switch (plan.action) {
      case SyncAction.noChange:
        // 两边本来就一样：没什么可说的，回到静默（不留一个"成功"骗人）。
        // **但要顺手把本机指纹补进记账**（见 [_rememberLocalShaIfMissing]）：
        // 这条分支是"内容确实是同一份"的**证明**，而它原来什么都不写 ——
        // 于是老记账（`localSha` 为空）永远补不上，点阵屏上排永远是空的。
        rememberLocalShaIfMissing();
        // **本机提交码同理要对齐到刚读到的这次提交**（2026-10-02）：
        // 内容与云端一致这件事刚刚被证明过，那时本机跟着的就是这一次 ——
        // 不补的话下排会永远停在旧号上（用户："为什么本机提交码不会刷新"）。
        rememberLocalCommitIfChanged(check.remoteCommit?.sha ?? '');
        if (announce) _setAutoSync(const AutoSyncState.idle());
        return;
      case SyncAction.push:
        final remoteStore = check.remote?.payload?.store;
        // 远程那份读不出来（还没有这个文件 = 头一次同步）：没有旧版本可比，
        // 也就没什么可摆的，直接传。
        if (remoteStore == null) {
          await _pushAutoSync(saved.config, saved.token);
          return;
        }
        // 内容闸门：`analyzeSync` 判"该推"已经保证两边内容不同，这里再比一次是
        // 同一句话的第二道锁 —— 内容一条不差就绝不提交，不看提交码、不看时间戳。
        final diff = diffStores(base: remoteStore, target: local);
        if (!diff.hasChanges) {
          // 推上去只是把同一份内容再提交一次，没意义（ADR-091）。
          // **但本机跟着的是哪一次要对齐到刚读到的那一次**（2026-10-02）：
          // 这一条也是"内容与云端一致"的证明，不补的话下排永远停在旧号上。
          rememberLocalShaIfMissing();
          rememberLocalCommitIfChanged(check.remoteCommit?.sha ?? '');
          if (announce) _setAutoSync(const AutoSyncState.idle());
          return;
        }
        if (plan.trustedOverwrite) {
          // 需求④：云端还是上次同步留下的那一次提交 ⇒ 这中间没有第三方动过云端，
          // 本机这份直接覆盖上去 —— 不摆面板、不追问。
          //
          // 覆盖之前先把"本机跟着的是哪一次"对齐到**读到的那一次**（2026-10-02）：
          // 推送记录里会把它写成"推之前云端那一次"，而对齐之前那一次可能是**旧的**
          // （记账久未更新时）—— 不对齐就会把下排写成更早的号。
          rememberLocalCommitIfChanged(check.remoteCommit?.sha ?? '');
          await _pushAutoSync(saved.config, saved.token);
          return;
        }
        if (announce) {
          // 有偏差才问（用户口径：与云端比对后上传，出现偏差才弹差异面板）。
          pendingAutoPushDiff = diff;
          _pendingAutoPushMeta = AutoPushRequest(
            diff: diff,
            cloudStore: remoteStore,
            localStore: local,
            // 云端此刻那一次提交（`check.remoteCommit`）、本机手上这份对应的那一次。
            cloudCommit: shortSha(check.remoteCommit?.sha ?? ''),
            localCommit: shortSha(
              storage.readSyncRecord()?.localCommitSha ?? '',
            ),
          );
        } else {
          // 开机这一次：提交码对不上、本机又有改动 ⇒ 摆面板让用户选"用哪一边"
          // （需求④⑤）。这扇面板的两个按钮都会改数据，所以点空白关不掉。
          pendingStartupSync = StartupSyncRequest(
            diff: diff,
            notice: const StartupSyncNotice(
              StartupSyncNoticeKind.cloudNotLastSyncedLocalChanged,
            ),
            cloudStore: remoteStore,
            localStore: local,
            cloudCommit: shortSha(check.remoteCommit?.sha ?? ''),
            localCommit: shortSha(
              storage.readSyncRecord()?.localCommitSha ?? '',
            ),
          );
        }
        // 停在"等你决定"：黄胶囊把这件事摆在右上角（需求：不传也要说一声）。
        _setAutoSync(
          AutoSyncState.blocked(label: '本地有改动', reason: plan.message),
        );
        notifyListeners();
        return;
      case SyncAction.bothChanged:
      case SyncAction.pull:
        final remoteForChoice = check.remote?.payload?.store;
        final choiceDiff = remoteForChoice == null
            ? null
            : diffStores(base: remoteForChoice, target: local);
        if (!announce && choiceDiff != null && choiceDiff.hasChanges) {
          // 开机这一次：两边对不上，摆面板让用户选（需求⑤）。
          // 返回键 = 没选 = 一个字节没动，只把黄胶囊留在原处。
          pendingStartupSync = StartupSyncRequest(
            diff: choiceDiff,
            notice: StartupSyncNotice(
              plan.action == SyncAction.pull
                  ? StartupSyncNoticeKind.cloudNewer
                  : StartupSyncNoticeKind.bothChanged,
            ),
            cloudStore: remoteForChoice,
            localStore: local,
            cloudCommit: shortSha(check.remoteCommit?.sha ?? ''),
            localCommit: shortSha(
              storage.readSyncRecord()?.localCommitSha ?? '',
            ),
          );
        }
        // 编辑路上（announce）刻意**不替用户拉**：拉下来会覆盖手上这份，
        // 那种事要在同步页上看着条数点确认（ADR-091）—— 这里只把原因摆出来。
        _setAutoSync(
          AutoSyncState.blocked(
            label: plan.action == SyncAction.pull ? '云端有更新' : '两边都改过',
            reason: plan.message,
          ),
        );
        notifyListeners();
        return;
      case SyncAction.localEmpty:
        // 走不到这里：本机 0 条在上面就拦掉了。留着这个分支是为了
        // switch 对枚举穷尽 —— 哪天 `analyzeSync` 多出一种"本机空"的动作，
        // 编译器会在这里提醒。
        _setAutoSync(
          AutoSyncState.blocked(label: '没有可上传的记录', reason: plan.message),
        );
        return;
    }
  }

  /// 用户在差异面板上点了「推送」：这一趟才真的传。
  Future<void> confirmPendingAutoPush() async {
    if (pendingAutoPushDiff == null) return;
    pendingAutoPushDiff = null;
    _pendingAutoPushMeta = null;
    _setAutoSync(const AutoSyncState.running());
    final saved = await readGitHubBackupConfig();
    await _pushAutoSync(saved.config, saved.token);
  }

  /// 用户在差异面板上点了「暂不推送」：静默收场 —— 这是他选的，**不记成失败**。
  void cancelPendingAutoPush() {
    if (pendingAutoPushDiff == null) return;
    pendingAutoPushDiff = null;
    _pendingAutoPushMeta = null;
    _setAutoSync(const AutoSyncState.idle());
  }

  /// 把这一趟自动上传做完，并把结果翻成指示器的状态。
  ///
  /// **`ok` 不等于"传上去了"**（ADR-095 第 ① 条）：`pushGitHubBackup` 在动手前
  /// 会再判一次，判出"两边本来就是同一份"（`noChange`）时它一个字节都不写、
  /// 只回一句 `ok: true`。那时候若照旧摆绿胶囊，提交码只能从记账里回读到
  /// **上一次**那一枚 —— 界面于是拿别人的号报这一趟的成功。
  /// 所以这里看 [PushOutcome.wrote]：没写就当作"这趟空转"，回静默。
  Future<void> _pushAutoSync(GitHubBackupConfig config, String token) async {
    final result = await pushGitHubBackup(config, token);
    _reportAutoPush(result);
  }

  /// 把一次推送的结果翻成右上角那个指示器该说的话。
  ///
  /// 三条出口，一条都不许少：
  ///   · 真写了（[PushOutcome.wrote]）→ 绿胶囊 + **这一次**的提交码
  ///     （`pushGitHubBackup` 刚写进记账的那一枚，直接从它手里拿，不回读）；
  ///   · 没成 → 红胶囊 + 原话；
  ///   · 成了但什么都没写（两边本来就是同一份）→ **回静默，不摆绿胶囊、
  ///     绝不报提交码**。为什么不摆一枚黄胶囊说这件事：空转不是"需要你看一眼"
  ///     的状态，摆上去就会**常驻到下一次同步成功**（黄胶囊的规矩），
  ///     等于每次多点一下都留一个永久提示。同一件事在 `_autoSyncOnce` 里也是
  ///     回静默（[SyncAction.noChange] 那句注释），两处口径一致。
  void _reportAutoPush(PushOutcome result) {
    if (!result.ok) {
      _setAutoSync(AutoSyncState.failed(result.message));
      return;
    }
    if (!result.wrote) {
      _setAutoSync(const AutoSyncState.idle());
      return;
    }
    _setAutoSync(AutoSyncState.done(result.commitSha));
  }

  /// 用户在开机那扇面板上点了「覆盖云端数据」：把本机这份推上去。
  ///
  /// 与自动推送的区别是这一步有**明确授权**：用户看过差异、亲手选了"用本机覆盖
  /// 云端"，所以连 pull / bothChanged 也让它过（等于在同步页上点过那第二次确认）。
  ///
  /// **本机 0 条活记录时这扇面板上不会出现这个按钮**（ADR-095 第 ② 条）：
  /// 那种情形下 `pushGitHubBackup` 一定会拒绝（读坏了也显示成 0 条，不拿空的
  /// 覆盖云端），面板给一个按了必然失败的按钮等于先承诺再反悔。
  /// 所以这里读的是**同一套出口**：拒绝就按拒绝报红，不另写一套"应该不会发生"。
  Future<void> acceptStartupPush() async {
    if (pendingStartupSync == null) return;
    pendingStartupSync = null;
    _setAutoSync(const AutoSyncState.running());
    final saved = await readGitHubBackupConfig();
    final result = await pushGitHubBackup(
      saved.config,
      saved.token,
      overrideRemoteChanges: true,
    );
    _reportAutoPush(result);
  }

  /// 用户在开机那扇面板上点了「使用云端数据」：拿云端那份覆盖本机。
  ///
  /// 覆盖之前会先轮转一次本地备份（[pullGitHubBackup] 里面做的），所以点错了
  /// 还能从备份里退回来。
  Future<void> acceptStartupPull() async {
    if (pendingStartupSync == null) return;
    pendingStartupSync = null;
    _setAutoSync(const AutoSyncState.running());
    final saved = await readGitHubBackupConfig();
    final result = await pullGitHubBackup(saved.config, saved.token);
    if (!result.ok) {
      _setAutoSync(AutoSyncState.failed(result.message));
      return;
    }
    // 拉下来之后本机就等于云端那一次提交：绿胶囊上摆的正是那个码。
    _setAutoSync(AutoSyncState.done(readGitHubSyncRecord()?.commitSha ?? ''));
  }

  /// 面板被返回键 / 划走关掉：**一个字节都没动**，只把待办清掉。
  ///
  /// 黄胶囊留着 —— 它本来就是"现在跟云端对不上"的常驻说明，不该跟着面板一起消失。
  void dismissStartupSync() {
    if (pendingStartupSync == null) return;
    pendingStartupSync = null;
    notifyListeners();
  }

  /// 连不上 GitHub：攒一句警告给外壳，同一天只弹一次（Q-6）。
  ///
  /// "今天弹过"是**在用户点掉警告时**才记的（见 [ackStartupOfflineWarning]）：
  /// 没点掉就关掉 App，下次开机还得再说一遍 —— 那句话本来就是提醒人心的。
  void _offerOfflineWarning(String reason) {
    if (pendingStartupOfflineWarning != null) return;
    if (storage.readOfflineWarnedOn() == todayKey()) return;
    pendingStartupOfflineWarning = reason;
    notifyListeners();
  }

  /// 外壳把"连不上 GitHub"的警告弹完了（用户点了「知道了」）：记下今天弹过。
  void ackStartupOfflineWarning() {
    if (pendingStartupOfflineWarning == null) return;
    pendingStartupOfflineWarning = null;
    storage.writeOfflineWarnedOn(todayKey());
    notifyListeners();
  }

  /// 把当前数据推到 GitHub（覆盖远程那一份）。
  ///
  /// [overrideRemoteChanges] 是用户在"两边都改过"时明确选了"用本地覆盖远程"。
  /// 不点它就不会覆盖 —— **这一条不许被界面绕过**：手机上把两份人生记录
  /// 自动并起来，比让用户手动选一次危险得多。
  ///
  /// 返回值见 [PushOutcome]：**`ok` 与"真的写了"是两件事** ——
  /// 判出"两边本来就是同一份"时它一个字节都不写，只回一句 `ok: true`。
  Future<PushOutcome> pushGitHubBackup(
    GitHubBackupConfig config,
    String token, {
    bool overrideRemoteChanges = false,
  }) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) return PushOutcome.failure(reason);
    // 总开关是用户手上的闸：关着就是"别动网"（含"我改主意了"）。
    // 界面会把按钮置灰，但灰按钮挡不住无障碍焦点与热键重入，所以这里再挡一次。
    if (!cleaned.enabled) return PushOutcome.failure(_gitHubDisabledMessage);
    if (token.trim().isEmpty) return PushOutcome.failure('还没填 Token');

    try {
      final remote = await gitHub.readBackup(
        config: cleaned,
        token: token.trim(),
      );
      // 提交码是**那一次提交**的码，不是内容 sha —— `RemoteBackup.sha` 答的是
      // "内容一不一样"，只有提交码答得上来"是不是同一次上传"（ADR-089）。
      // 空仓库 / 这个分支还没有提交时它是 null（客户端对 404、409 都回 null），
      // 于是提交码为空、`commitCodeMatches` 判"对不上"，照旧走正常那条路。
      final remoteCommit = await gitHub.latestCommit(
        config: cleaned,
        token: token.trim(),
      );
      final local = workspace.buildStoreFile();
      final plan = analyzeSync(
        local: local,
        // 盘上那句"本地最后一次落盘"；没落过盘就用上次同步那一刻
        // （见 [lastSyncedAt]：不拿"现在"顶替，否则本机永远"刚改过"）。
        localSavedAt: storage.readStoreSavedAt() ?? lastSyncedAt(),
        remote: remote,
        lastSync: storage.readSyncRecord(),
        // 与自动同步同一套判定（Q-4：手动页本质是自动推送的手动版）：
        // 提交码对得上就直接覆盖，不再要第二次确认。
        remoteCommitSha: remoteCommit?.sha ?? '',
      );

      if (plan.action == SyncAction.noChange) {
        // ⚠️ 这里**不写"同步成功"的账**：调用方必须看 [PushOutcome.wrote]
        // 再决定要不要说"传上去了"（ADR-095 第 ① 条）。
        //
        // 但**本机指纹要补**：这条分支正是"两边内容确实是同一份"的证明，
        // 不补的话老记账的 `localSha` 永远空着、点阵屏上排永远是暗的。
        rememberLocalShaIfMissing();
        // **本机提交码同理**（2026-10-02 用户："为什么本机提交码不会刷新"）：
        // 手动推送走到这条出口时，本机跟着的就是刚读到的这一次云端提交。
        rememberLocalCommitIfChanged(remoteCommit?.sha ?? '');
        return PushOutcome.unchanged('两边是同一份，没有要推的东西。');
      }
      if (plan.action == SyncAction.localEmpty) {
        return PushOutcome.failure(
          plan.message,
          notice: PushReceiptNotice.githubLocalEmpty,
        );
      }
      if (plan.action == SyncAction.pull ||
          plan.action == SyncAction.bothChanged) {
        if (!overrideRemoteChanges) {
          return PushOutcome.failure(
            '${plan.message}\n\n'
            '要覆盖远程请再点一次「推送」并在确认框里选「用本地覆盖远程」。',
          );
        }
      }

      final now = Ids.nowMillis();
      final bytes = ExportCodec.encode(local, exportedAt: now);
      final written = await gitHub.writeBackup(
        config: cleaned,
        token: token.trim(),
        bytes: bytes,
        message: commitMessageFor(
          nowMillis: now,
          recordCount: liveRecordCount(local),
          // 版本号从 platform 传进来：core 不许依赖 platform（分层硬线）。
          appVersion: AppInfo.versionLabel,
        ),
        knownSha: remote?.sha,
      );

      storage.writeSyncRecord(
        SyncRecord(
          syncedAt: now,
          remoteSha: written.sha,
          recordCount: liveRecordCount(local),
          commitSha: written.commitSha,
          // 同一刻本机这一份的指纹：点阵屏下排要摆它。
          localSha: workspace.localContentSha(),
          // **本机提交码** = **刚写上去的那一次提交**（2026-10-02 修正，用户口径）。
          //
          // 原来写的是"推之前云端那一次"（`remoteCommit`），理由是"那样别的设备推过之后
          // 两排就会不一样"。**那个语义是错的**：本机每次推送都在往前写，
          // 于是下排**永远差一代** —— 用户在真机上连做 5 轮勾选，5 轮全是
          // `commitSha=<刚推的>` 而 `localCommitSha=<上一代>`，点阵屏上两排常年"对不上"，
          // 看起来就像"本机提交码不会刷新"。
          //
          // 正确语义：`localCommitSha` 回答"**我手上这份内容在云端对应哪一次提交**"。
          // 刚推完 ⇒ 云端那一次就是刚写上去的这一次 ⇒ 两排**本来就该一样**。
          // 两个码不一样只会在一种情形出现：**云端被别的设备推着往前走了** ——
          // 那正是这两排要回答的事，而且那时它是真的不一样。
          //
          // 读不到写回结果时（空仓库 / 响应里没有 sha）退回原值，不编一个数出来。
          localCommitSha: written.commitSha.isNotEmpty
              ? written.commitSha
              : (storage.readSyncRecord()?.localCommitSha ?? ''),
        ),
      );
      notifyListeners();
      return PushOutcome.written(
        commitSha: written.commitSha,
        notice: PushReceiptNotice.githubWritten,
        message:
            '已推送：${liveRecordCount(local)} 条记录 · ${formatStamp(now)}\n'
            '那一次上传的提交码：${shortSha(written.commitSha)}\n'
            '远程路径：${cleaned.path}，分支 ${cleaned.branch}',
      );
    } on GitHubBackupException catch (error) {
      return PushOutcome.failure('推送失败：${error.message}');
    } catch (error) {
      return PushOutcome.failure('推送失败：$error');
    }
  }

  /// 先把远程那份解出来（**不落盘**），给界面做"拉取前预览"。
  ///
  /// 单独一个方法是因为"用远程覆盖本地"是覆盖性操作：用户必须先看到
  /// **条数与时间**，点过确认，才允许调用 [pullGitHubBackup]。
  /// [commit] 是远程此刻那一次提交 —— 预览框里要摆出提交码，
  /// 用户才知道这次拉的是哪一次上传。
  Future<({RemoteBackup? remote, RemoteCommit? commit, String? error})>
  previewGitHubPull(GitHubBackupConfig config, String token) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) return (remote: null, commit: null, error: reason);
    if (!cleaned.enabled) {
      return (remote: null, commit: null, error: _gitHubDisabledMessage);
    }
    if (token.trim().isEmpty) {
      return (remote: null, commit: null, error: '还没填 Token');
    }

    try {
      final remote = await gitHub.readBackup(
        config: cleaned,
        token: token.trim(),
      );
      if (remote == null) {
        return (remote: null, commit: null, error: '远程还没有这份备份，先推送一次');
      }
      if (!remote.readable) {
        return (remote: null, commit: null, error: '远程备份读不出 Guide Line 数据');
      }
      if (liveRecordCount(remote.payload!.store) == 0) {
        return (
          remote: null,
          commit: null,
          error: '远程备份是 0 条记录，不算可用备份，不能用它覆盖本地。',
        );
      }
      final commit = await gitHub.latestCommit(
        config: cleaned,
        token: token.trim(),
      );
      return (remote: remote, commit: commit, error: null);
    } on GitHubBackupException catch (error) {
      return (remote: null, commit: null, error: error.message);
    } catch (error) {
      return (remote: null, commit: null, error: '读取远程失败：$error');
    }
  }

  /// 用远程那份**整体替换**本地数据（用户已经在预览里确认过）。
  ///
  /// 走 [applyImport] 同一条路：强制轮转备份 → 原子写 → 重载工作区，
  /// 所以"拉错了"还能在「备份与恢复」里退回。
  Future<({bool ok, String message})> pullGitHubBackup(
    GitHubBackupConfig config,
    String token,
  ) async {
    final preview = await previewGitHubPull(config, token);
    if (preview.remote == null) {
      return (ok: false, message: preview.error ?? '读取远程失败');
    }

    final remote = preview.remote!;
    final store = remote.payload!.store;
    final count = liveRecordCount(store);
    final commit = preview.commit;

    final error = applyImport(store);
    if (error != null) return (ok: false, message: '拉取失败：$error');

    final now = Ids.nowMillis();
    storage.writeSyncRecord(
      SyncRecord(
        syncedAt: now,
        remoteSha: remote.sha,
        recordCount: count,
        commitSha: commit?.sha ?? '',
        // 拉取之后两端内容一致，本机指纹就在这一刻记下。
        localSha: workspace.localContentSha(),
        // 本机提交码 = 这次拉的是哪一次提交（拉完两者就是同一次）。
        localCommitSha: commit?.sha ?? '',
      ),
    );
    notifyListeners();
    return (
      ok: true,
      message:
          '已拉取远程备份：$count 条记录 · ${formatStamp(remote.savedAt)}\n'
          '那一次上传的提交码：${shortSha(commit?.sha ?? '')}\n'
          '拉取之前的本地数据已先轮转进备份，可在「备份与恢复」里退回。',
    );
  }

  // ------------------------------------------------- 服务器同步（自建服务）

  static const String _serverDisabledMessage = '服务器同步的开关还没打开，请先在这一页打开「启用服务器同步」';

  /// 读服务器同步的配置：非敏感部分在偏好里，Token 从安全存储取。
  Future<({ServerBackupConfig config, String token})>
  readServerBackupConfig() async {
    final token = await serverStore.readToken();
    return (
      config: ServerBackupConfig(
        enabled: prefs.serverSyncEnabled,
        baseUrl: prefs.serverSyncBaseUrl,
        fingerprint: prefs.serverSyncFingerprint,
      ),
      token: token ?? '',
    );
  }

  /// 保存服务器同步的配置。
  ///
  /// 换了地址或证书指纹时**连记账一起清掉**（与 GitHub 那一边换仓库同理）：
  /// 旧记账说的是"另一个服务器上同步到哪"，留着会让冲突判定拿错基线。
  Future<String?> saveServerBackupConfig(
    ServerBackupConfig config,
    String token,
  ) async {
    final cleaned = config.normalized();
    final old = prefs;
    final moved =
        cleaned.baseUrl != old.serverSyncBaseUrl ||
        cleaned.fingerprint != old.serverSyncFingerprint;

    try {
      workspace.updatePrefs(
        prefs.copyWith(
          serverSyncEnabled: cleaned.enabled,
          // 两条同步只能开一条：开这条就把 GitHub 那条关掉（仓库、Token、记账都保留）。
          githubBackupEnabled: cleaned.enabled
              ? false
              : prefs.githubBackupEnabled,
          serverSyncBaseUrl: cleaned.baseUrl,
          serverSyncFingerprint: cleaned.fingerprint,
        ),
      );
      final trimmed = token.trim();
      if (trimmed.isEmpty) {
        await serverStore.clearToken();
      } else {
        await serverStore.writeToken(trimmed);
      }
      if (moved) storage.clearServerSyncRecord();
      _serverConfigCache = null;
      if (cleaned.enabled) {
        // 开服务器这条 ⇒ GitHub 那条必须停。
        _stopGitHubAutoSync();
        unawaited(startServerAutoSync());
      } else {
        _stopServerAutoSync();
      }
      notifyListeners();
      return null;
    } catch (error) {
      return '保存失败：$error';
    }
  }

  /// 上次与自建服务器同步的记账（没同步过返回 null）。
  SyncRecord? readServerSyncRecord() => storage.readServerSyncRecord();

  /// 真连一次自建服务器：先问 `/healthz`，再用 Token 读一次元信息。
  ///
  /// **只读不写** —— "测试连接"不该顺手往服务器里留东西。
  Future<({bool ok, String message})> testServerConnection(
    ServerBackupConfig config,
    String token,
  ) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) return (ok: false, message: reason);
    if (token.trim().isEmpty) return (ok: false, message: '还没填服务器 Token');

    try {
      await server.ping(config: cleaned);
      final meta = await server.readMeta(config: cleaned, token: token.trim());
      if (meta == null) {
        return (
          ok: true,
          message:
              '连上了 ${cleaned.displayHost}，服务器上还没有备份；'
              '第一次「推送」会在那儿建一份。\n\n还没保存：按右上角「保存」才会写入',
        );
      }
      return (
        ok: true,
        message:
            '连上了 ${cleaned.displayHost}。\n'
            '服务器上：上传编号 ${meta.revision} · ${meta.recordCount} 条 · '
            '${formatStamp(meta.savedAt)}\n\n还没保存：按右上角「保存」才会写入',
      );
    } on ServerBackupException catch (error) {
      return (ok: false, message: error.message);
    } catch (error) {
      return (ok: false, message: '测试连接失败：$error');
    }
  }

  /// 判定"相对服务器现在该做什么"（**只读**：不写数据、不写记账）。
  Future<({SyncPlan? plan, RemoteBackup? remote, String? error})>
  checkServerBackup(ServerBackupConfig config, String token) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) return (plan: null, remote: null, error: reason);
    if (!cleaned.enabled) {
      return (plan: null, remote: null, error: _serverDisabledMessage);
    }
    if (token.trim().isEmpty) {
      return (plan: null, remote: null, error: '还没填服务器 Token');
    }

    try {
      final remote = await server.readBackup(
        config: cleaned,
        token: token.trim(),
      );
      final local = workspace.buildStoreFile();
      final record = storage.readServerSyncRecord();
      final plan = analyzeSync(
        local: local,
        localSavedAt: storage.readStoreSavedAt() ?? record?.syncedAt,
        remote: remote,
        lastSync: record,
        remoteCommitSha: remote?.commitSha ?? '',
      );
      return (plan: plan, remote: remote, error: null);
    } on ServerBackupException catch (error) {
      return (plan: null, remote: null, error: error.message);
    } catch (error) {
      return (plan: null, remote: null, error: '读取服务器失败：$error');
    }
  }

  /// 先把服务器上那份解出来（**不落盘**），给界面做"拉取前预览"。
  Future<({RemoteBackup? remote, String? error})> previewServerPull(
    ServerBackupConfig config,
    String token,
  ) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) return (remote: null, error: reason);
    if (!cleaned.enabled) return (remote: null, error: _serverDisabledMessage);
    if (token.trim().isEmpty) return (remote: null, error: '还没填服务器 Token');

    try {
      final remote = await server.readBackup(
        config: cleaned,
        token: token.trim(),
      );
      if (remote == null) {
        return (remote: null, error: '服务器上还没有这份备份，先推送一次');
      }
      if (!remote.readable) {
        return (remote: null, error: '服务器上的备份读不出 Guide Line 数据');
      }
      if (liveRecordCount(remote.payload!.store) == 0) {
        return (remote: null, error: '服务器上的备份是 0 条记录，不算可用备份，不能用它覆盖本地。');
      }
      return (remote: remote, error: null);
    } on ServerBackupException catch (error) {
      return (remote: null, error: error.message);
    } catch (error) {
      return (remote: null, error: '读取服务器失败：$error');
    }
  }

  /// 把当前数据推到自建服务器（覆盖那一份）。
  ///
  /// 判定与 GitHub 那条管线共用同一套 `analyzeSync`：
  /// 内容相同就不推、本机 0 条不推、两边都改过必须由用户明确覆盖。
  Future<PushOutcome> pushServerBackup(
    ServerBackupConfig config,
    String token, {
    bool overrideRemoteChanges = false,
  }) async {
    final cleaned = config.normalized();
    final reason = cleaned.validate();
    if (reason != null) return PushOutcome.failure(reason);
    if (!cleaned.enabled) return PushOutcome.failure(_serverDisabledMessage);
    if (token.trim().isEmpty) return PushOutcome.failure('还没填服务器 Token');

    try {
      final remote = await server.readBackup(
        config: cleaned,
        token: token.trim(),
      );
      final local = workspace.buildStoreFile();
      final record = storage.readServerSyncRecord();
      final plan = analyzeSync(
        local: local,
        localSavedAt: storage.readStoreSavedAt() ?? record?.syncedAt,
        remote: remote,
        lastSync: record,
        remoteCommitSha: remote?.commitSha ?? '',
      );

      if (plan.action == SyncAction.noChange) {
        return PushOutcome.unchanged('两边是同一份，没有要推的东西。');
      }
      if (plan.action == SyncAction.localEmpty) {
        return PushOutcome.failure(
          plan.message,
          notice: PushReceiptNotice.serverLocalEmpty,
        );
      }
      if ((plan.action == SyncAction.pull ||
              plan.action == SyncAction.bothChanged) &&
          !overrideRemoteChanges) {
        return PushOutcome.failure('${plan.message}\n\n要覆盖服务器上的备份，请再点一次「推送」。');
      }

      final now = Ids.nowMillis();
      final bytes = ExportCodec.encode(local, exportedAt: now);
      final written = await server.writeBackup(
        config: cleaned,
        token: token.trim(),
        bytes: bytes,
        baseRevision: int.tryParse(remote?.commitSha ?? '') ?? 0,
        savedAt: now,
        recordCount: liveRecordCount(local),
        appVersion: AppInfo.versionLabel,
      );

      storage.writeServerSyncRecord(
        SyncRecord(
          syncedAt: now,
          remoteSha: written.sha,
          recordCount: liveRecordCount(local),
          commitSha: written.commitSha,
          localSha: workspace.localContentSha(),
          // 服务器这条线只有一个"这一次上传"的号，两排本来就该一样。
          localCommitSha: written.commitSha,
        ),
      );
      notifyListeners();
      return PushOutcome.written(
        commitSha: written.commitSha,
        message:
            '已推送：${liveRecordCount(local)} 条记录 · ${formatStamp(now)}\n'
            '服务器上的上传编号：${written.commitSha}（每推一次 +1）\n'
            '地址：${cleaned.displayHost}',
      );
    } on ServerBackupException catch (error) {
      return PushOutcome.failure('推送失败：${error.message}');
    } catch (error) {
      return PushOutcome.failure('推送失败：$error');
    }
  }

  /// 用服务器上那份**整体替换**本地数据（用户已经在预览里确认过）。
  ///
  /// 与 GitHub 的拉取走同一条 `applyImport`：强制轮转备份 → 原子写 → 重载工作区。
  Future<({bool ok, String message})> pullServerBackup(
    ServerBackupConfig config,
    String token,
  ) async {
    final preview = await previewServerPull(config, token);
    if (preview.remote == null) {
      return (ok: false, message: preview.error ?? '读取服务器失败');
    }

    final remote = preview.remote!;
    final count = liveRecordCount(remote.payload!.store);
    final applied = _applyServerRemote(remote);
    if (!applied.ok) return (ok: false, message: '拉取失败：${applied.message}');
    return (
      ok: true,
      message:
          '已拉取服务器备份：$count 条记录 · ${formatStamp(remote.savedAt)}\n'
          '服务器上的上传编号：${remote.commitSha}\n'
          '拉取之前的本地数据已先轮转进备份，可在「备份与恢复」里退回。',
    );
  }

  /// 把服务器上的那一份覆盖到本机（自动拉取与手动拉取共用这一条）。
  ///
  /// `applyImport` 会先强制轮转本地备份，所以"拉错了"还能从备份退回来。
  ({bool ok, String message}) _applyServerRemote(RemoteBackup remote) {
    final store = remote.payload?.store;
    if (store == null) {
      return (ok: false, message: '服务器上的备份读不出 Guide Line 数据');
    }
    final count = liveRecordCount(store);
    if (count == 0) {
      return (ok: false, message: '服务器上的备份是 0 条记录，不算可用备份');
    }
    final error = applyImport(store);
    if (error != null) return (ok: false, message: error);

    storage.writeServerSyncRecord(
      SyncRecord(
        syncedAt: Ids.nowMillis(),
        remoteSha: remote.sha,
        recordCount: count,
        commitSha: remote.commitSha,
        localSha: workspace.localContentSha(),
        localCommitSha: remote.commitSha,
      ),
    );
    notifyListeners();
    return (ok: true, message: '已刷新：$count 条记录');
  }

  /// 服务器上的内容与上次同步时一模一样（只是被重新上传了一次）：只对齐记账。
  void _rememberServerSynced(ServerMeta meta) {
    storage.writeServerSyncRecord(
      SyncRecord(
        syncedAt: Ids.nowMillis(),
        remoteSha: meta.sha256,
        recordCount: meta.recordCount,
        commitSha: '${meta.revision}',
        localSha: workspace.localContentSha(),
        localCommitSha: '${meta.revision}',
      ),
    );
    notifyListeners();
  }

  /// 启动服务器自动同步：先静默比对一次，再挂上长轮询。
  ///
  /// 只在"启用服务器同步"时联网；GitHub 那条开着时这里只读一次偏好就返回。
  Future<void> startServerAutoSync() async {
    if (!prefs.serverSyncEnabled || _serverWatchRunning) return;
    await _serverAutoSyncOnce(announce: false);
    if (!prefs.serverSyncEnabled || !_appInForeground) return;
    if (_serverWatchUnsupported) {
      _scheduleServerPoll();
      return;
    }
    unawaited(_runServerWatchLoop());
  }

  /// 立刻比对一次（回到前台、编辑页退出后的补看、测试都用它）。
  Future<void> serverAutoSyncNow({bool announce = false}) =>
      _serverAutoSyncOnce(announce: announce);

  /// 前后台切换：退到后台就停掉长轮询与定时器，回来再续上。
  void setServerAutoSyncForeground(bool foreground) {
    if (_appInForeground == foreground) return;
    _appInForeground = foreground;
    if (!foreground) {
      _serverWatchRunning = false;
      _serverPollTimer?.cancel();
      _serverPollTimer = null;
      return;
    }
    if (!prefs.serverSyncEnabled) return;
    unawaited(startServerAutoSync());
  }

  /// 服务器配置 + Token：**一次会话只读一次安全存储**，配置变了就作废。
  Future<({ServerBackupConfig config, String token})?>
  _autoServerConfig() async {
    if (!prefs.serverSyncEnabled) return null;
    final cache = _serverConfigCache;
    if (cache != null &&
        cache.config.baseUrl == prefs.serverSyncBaseUrl &&
        cache.config.fingerprint == prefs.serverSyncFingerprint) {
      return cache;
    }
    final loaded = await readServerBackupConfig();
    if (loaded.token.isEmpty) return null;
    _serverConfigCache = loaded;
    return loaded;
  }

  /// 长轮询循环：服务器一改就回来比对一次；旧服务端则降级成轮询。
  Future<void> _runServerWatchLoop() async {
    if (_serverWatchRunning) return;
    _serverWatchRunning = true;
    try {
      while (_serverWatchRunning && _appInForeground) {
        final saved = await _autoServerConfig();
        if (saved == null) break;
        final record = storage.readServerSyncRecord();
        final since = int.tryParse(record?.commitSha ?? '') ?? 0;
        try {
          final meta = await server.watchMeta(
            config: saved.config,
            token: saved.token,
            since: since,
          );
          if (!_serverWatchRunning || !_appInForeground) break;
          if (meta != null) {
            await _serverAutoSyncOnce(announce: true);
            // 被"正在输入 / 编辑页"挡下时服务端的版本一直比 since 新，
            // 不隔一下就会变成忙等。
            await Future<void>.delayed(const Duration(seconds: 4));
          }
        } on ServerWatchUnsupported {
          _serverWatchUnsupported = true;
          break;
        } on ServerBackupException catch (error) {
          if (!_appInForeground) break;
          _setServerAutoSync(
            error.network
                ? AutoSyncState.offline(error.message)
                : AutoSyncState.failed(error.message),
          );
          await Future<void>.delayed(const Duration(seconds: 10));
        } catch (error) {
          if (!_appInForeground) break;
          _setServerAutoSync(AutoSyncState.failed('服务器同步失败：$error'));
          await Future<void>.delayed(const Duration(seconds: 10));
        }
      }
    } finally {
      _serverWatchRunning = false;
      if (_serverWatchUnsupported &&
          _appInForeground &&
          prefs.serverSyncEnabled) {
        _scheduleServerPoll();
      }
    }
  }

  /// 旧服务端的降级路径：每 60 秒读一次元信息（不下载整份数据）。
  void _scheduleServerPoll([Duration delay = const Duration(seconds: 60)]) {
    _serverPollTimer?.cancel();
    _serverPollTimer = Timer(delay, () {
      _serverPollTimer = null;
      if (!_appInForeground || !prefs.serverSyncEnabled) return;
      unawaited(_pollServerOnce());
    });
  }

  Future<void> _pollServerOnce() async {
    await _serverAutoSyncOnce(announce: true);
    if (_appInForeground && prefs.serverSyncEnabled) _scheduleServerPoll();
  }

  /// 一次性补看（被"正在输入"挡下之后用）。
  void _scheduleServerRetry([Duration delay = const Duration(seconds: 10)]) {
    _serverPollTimer?.cancel();
    _serverPollTimer = Timer(delay, () {
      _serverPollTimer = null;
      if (!_appInForeground || !prefs.serverSyncEnabled) return;
      unawaited(_serverAutoSyncOnce(announce: false));
    });
  }

  /// 比对一次并按判定行事。与 GitHub 那条同一条防重入闸。
  Future<void> _serverAutoSyncOnce({required bool announce}) async {
    if (_serverSyncInFlight) return;
    _serverSyncInFlight = true;
    try {
      final saved = await _autoServerConfig();
      if (saved == null) return;
      if (announce) _setServerAutoSync(const AutoSyncState.running());
      await _serverSyncLocked(saved);
    } finally {
      _serverSyncInFlight = false;
    }
  }

  Future<void> _serverSyncLocked(
    ({ServerBackupConfig config, String token}) saved,
  ) async {
    final ServerMeta? meta;
    try {
      meta = await server.readMeta(config: saved.config, token: saved.token);
    } on ServerBackupException catch (error) {
      _setServerAutoSync(
        error.network
            ? AutoSyncState.offline(error.message)
            : AutoSyncState.failed(error.message),
      );
      return;
    }

    final record = storage.readServerSyncRecord();
    final local = workspace.buildStoreFile();
    final localCount = liveRecordCount(local);
    final localSha = workspace.localContentSha();

    if (localCount == 0) {
      if (meta != null && meta.recordCount > 0) {
        await _offerServerPullOnly(saved, meta);
      } else {
        _setServerAutoSync(const AutoSyncState.idle());
      }
      return;
    }

    // 服务器上还没有备份（或只有 0 条）：本机有数据就直接建一份。
    if (meta == null || meta.recordCount == 0) {
      await _pushServerAuto(saved);
      return;
    }

    final recordedRevision = int.tryParse(record?.commitSha ?? '') ?? 0;
    final remoteChanged = record == null || meta.revision != recordedRevision;

    if (record == null) {
      // 第一次配这条：先看服务器那份与本机是不是同一份，不同才让人选。
      final remote = await server.readBackup(
        config: saved.config,
        token: saved.token,
      );
      final remoteStore = remote?.payload?.store;
      if (remoteStore == null) {
        _setServerAutoSync(
          const AutoSyncState.failed('服务器上有备份，但读不出内容，这次没有动本机'),
        );
        return;
      }
      if (!diffStores(base: remoteStore, target: local).hasChanges) {
        _rememberServerSynced(meta);
        _setServerAutoSync(const AutoSyncState.idle());
        return;
      }
      await _offerServerConflict(saved, meta, remote: remote);
      return;
    }

    final localChanged = record.localSha.isEmpty || record.localSha != localSha;

    if (!remoteChanged) {
      if (!localChanged) {
        _setServerAutoSync(const AutoSyncState.idle());
        return;
      }
      await _pushServerAuto(saved);
      return;
    }

    // 服务器版本变了，但内容与上次同步时一模一样（另一台设备推了同一份）：
    // 只把记账对齐，不下载、不覆盖。
    if (record.remoteSha.isNotEmpty && record.remoteSha == meta.sha256) {
      _rememberServerSynced(meta);
      _setServerAutoSync(const AutoSyncState.idle());
      return;
    }

    if (localChanged) {
      await _offerServerConflict(saved, meta);
      return;
    }

    // 本机没改过：拉取不会丢掉任何内容。但先避开"手上还有一页 / 正在输入"，
    // 那一下会整份重载工作区。
    if (_editingPageOpen || _isTextEditing || !_appInForeground) {
      _deferServerRefresh();
      return;
    }
    await _pullServerAuto(saved);
  }

  Future<void> _pushServerAuto(
    ({ServerBackupConfig config, String token}) saved,
  ) async {
    _setServerAutoSync(const AutoSyncState.running());
    final result = await pushServerBackup(saved.config, saved.token);
    _reportServerPush(result);
  }

  Future<void> _pullServerAuto(
    ({ServerBackupConfig config, String token}) saved,
  ) async {
    _setServerAutoSync(const AutoSyncState.running());
    final RemoteBackup? remote;
    try {
      remote = await server.readBackup(
        config: saved.config,
        token: saved.token,
      );
    } on ServerBackupException catch (error) {
      _setServerAutoSync(AutoSyncState.failed(error.message));
      return;
    }
    if (remote == null) {
      _setServerAutoSync(const AutoSyncState.idle());
      return;
    }
    final applied = _applyServerRemote(remote);
    if (!applied.ok) {
      _setServerAutoSync(AutoSyncState.failed(applied.message));
      return;
    }
    _setServerAutoSync(AutoSyncState.done(remote.commitSha));
  }

  void _reportServerPush(PushOutcome result) {
    if (!result.ok) {
      if (result.message.contains('覆盖服务器')) {
        _setServerAutoSync(
          AutoSyncState.blocked(label: '服务器有更新', reason: result.message),
        );
      } else {
        _setServerAutoSync(AutoSyncState.failed(result.message));
      }
      return;
    }
    if (!result.wrote) {
      _setServerAutoSync(const AutoSyncState.idle());
      return;
    }
    _setServerAutoSync(AutoSyncState.done(result.commitSha));
  }

  /// 本机 0 条、服务器有数据：只给「使用服务器数据」一个按钮（与 GitHub 同口径）。
  Future<void> _offerServerPullOnly(
    ({ServerBackupConfig config, String token}) saved,
    ServerMeta meta,
  ) async {
    final remote = await server.readBackup(
      config: saved.config,
      token: saved.token,
    );
    final remoteStore = remote?.payload?.store;
    if (remoteStore == null) {
      _setServerAutoSync(const AutoSyncState.failed('服务器上有备份，但读不出内容，这次没有动本机'));
      return;
    }
    final local = workspace.buildStoreFile();
    pendingServerSync = StartupSyncRequest(
      diff: diffStores(base: remoteStore, target: local),
      notice: StartupSyncNotice(
        StartupSyncNoticeKind.serverBackupLocalEmpty,
        remoteRecordCount: liveRecordCount(remoteStore),
      ),
      pullOnly: true,
      cloudStore: remoteStore,
      localStore: local,
      cloudCommit: '${meta.revision}',
      localCommit: storage.readServerSyncRecord()?.commitSha ?? '',
    );
    _setServerAutoSync(
      const AutoSyncState.blocked(
        label: '没有可上传的记录',
        reason: '这台设备还没有记录；服务器上有一份可以取回。',
      ),
    );
    notifyListeners();
  }

  Future<void> _offerServerConflict(
    ({ServerBackupConfig config, String token}) saved,
    ServerMeta meta, {
    RemoteBackup? remote,
  }) async {
    final fetched =
        remote ??
        await server.readBackup(config: saved.config, token: saved.token);
    final remoteStore = fetched?.payload?.store;
    if (remoteStore == null) {
      _setServerAutoSync(const AutoSyncState.failed('服务器上有新版本，但读不出内容，这次没有动本机'));
      return;
    }
    final local = workspace.buildStoreFile();
    pendingServerSync = StartupSyncRequest(
      diff: diffStores(base: remoteStore, target: local),
      notice: const StartupSyncNotice(StartupSyncNoticeKind.serverChanged),
      cloudStore: remoteStore,
      localStore: local,
      cloudCommit: '${meta.revision}',
      localCommit: storage.readServerSyncRecord()?.commitSha ?? '',
    );
    _setServerAutoSync(
      const AutoSyncState.blocked(
        label: '服务器有更新',
        reason: '服务器和这台设备都改过；看过差异再选保留哪一边。',
      ),
    );
    notifyListeners();
  }

  /// 服务器有新版本，但本机正在编辑页 / 输入框里：先挡住，回到列表再补拉。
  void _deferServerRefresh() {
    _serverSyncDeferred = true;
    _setServerAutoSync(
      const AutoSyncState.blocked(
        label: '服务器有更新',
        reason: '服务器上有新版本；先完成手上的输入，回到列表后会自动刷新。',
      ),
    );
    _scheduleServerRetry();
  }

  /// 用户在差异面板上点了「覆盖服务器数据」。
  Future<void> acceptServerStartupPush() async {
    if (pendingServerSync == null) return;
    pendingServerSync = null;
    _serverSyncDeferred = false;
    _setServerAutoSync(const AutoSyncState.running());
    final saved = await _autoServerConfig() ?? await readServerBackupConfig();
    final result = await pushServerBackup(
      saved.config,
      saved.token,
      overrideRemoteChanges: true,
    );
    _reportServerPush(result);
  }

  /// 用户在差异面板上点了「使用服务器数据」。
  Future<void> acceptServerStartupPull() async {
    if (pendingServerSync == null) return;
    pendingServerSync = null;
    _serverSyncDeferred = false;
    final saved = await _autoServerConfig() ?? await readServerBackupConfig();
    await _pullServerAuto(saved);
  }

  /// 面板被返回键 / 划走关掉：一个字节都没动，黄胶囊留着。
  void dismissServerStartupSync() {
    if (pendingServerSync == null) return;
    pendingServerSync = null;
    notifyListeners();
  }

  /// 停掉服务器自动同步（关开关、或改开 GitHub 那条时用）。
  void _stopServerAutoSync() {
    _serverWatchRunning = false;
    _serverPollTimer?.cancel();
    _serverPollTimer = null;
    _serverSyncDeferred = false;
    _serverConfigCache = null;
    pendingServerSync = null;
    if (serverAutoSync.phase != AutoSyncPhase.idle) {
      _setServerAutoSync(const AutoSyncState.idle());
    }
  }

  /// 停掉 GitHub 自动同步（改开服务器那条时用）。
  void _stopGitHubAutoSync() {
    pendingAutoPushDiff = null;
    _pendingAutoPushMeta = null;
    pendingStartupSync = null;
    pendingStartupOfflineWarning = null;
    if (autoSync.phase != AutoSyncPhase.idle) {
      _setAutoSync(const AutoSyncState.idle());
    }
  }

  /// 两条同步只能开一条：旧版本两条都开着时，保留"最近同步过"的那条。
  ///
  /// 都从没同步过就保留 GitHub（它是先有的那条），服务器那条关掉 ——
  /// 想用服务器就再打开，届时 GitHub 那条会自动关。配置 / Token / 记账都不清。
  void _normalizeSyncPipelines() {
    if (!prefs.githubBackupEnabled || !prefs.serverSyncEnabled) return;
    final githubAt = storage.readSyncRecord()?.syncedAt ?? 0;
    final serverAt = storage.readServerSyncRecord()?.syncedAt ?? 0;
    final keepServer = serverAt > githubAt;
    workspace.updatePrefs(
      prefs.copyWith(
        githubBackupEnabled: !keepServer,
        serverSyncEnabled: keepServer,
      ),
    );
  }

  /// 焦点是不是落在某个输入框里（自动拉取要避开"正在打字"）。
  bool get _isTextEditing {
    try {
      final focusContext = FocusManager.instance.primaryFocus?.context;
      if (focusContext == null) return false;
      return focusContext.findAncestorStateOfType<EditableTextState>() != null;
    } catch (_) {
      // 纯逻辑测试里没有 WidgetsBinding：没有界面就没有"正在输入"。
      return false;
    }
  }

  /// 灵感箱空态那句轮换文案：**每次启动抽一次**，种子落进偏好（ADR-084）。
  ///
  /// 三个口径（2026-09-28 实机反馈定稿）：
  ///   · **每次启动都重抽** —— 上一版只在"没有种子"时抽，于是第二次开 App
  ///     还是同一句，看着像随机根本没生效；
  ///   · **同一次运行里不变**：界面只读这个种子，切页签 / 重建 / KeepAlive
  ///     回来都不会换句；
  ///   · 抽签放在这里而不是灵感页：灵感页会被反复重建，在那儿抽等于
  ///     "每进一次换一句"，晃眼而且像看错了。
  void rollEmptyBoxLine() {
    updatePrefs(
      prefs.copyWith(emptyBoxSeed: DateTime.now().microsecondsSinceEpoch),
    );
  }

  /// 启动告警：把加载报告翻译成人能看懂的话。
  static List<String> buildWarnings(LoadReport report) {
    final warnings = <String>[];
    if (report.storeLockedByNewerSchema) {
      // 这条必须独占一句、而且要把"数据没丢"说清楚：
      // 用户看到的会是一个空库（本应用读不懂那份文件），最容易误判成"数据全没了"，
      // 从而做出"重新开始记"或"重新导入"这类会真正造成损失的动作。
      warnings.add(
        '数据文件由更新版本的 App 写入，本版本无法读取，已保持原样未改动。'
        '你的数据仍在文件里，升级 App 后即可看到；在此之前本版本的改动不会被保存。',
      );
      return warnings;
    }
    if (report.recoveredFromBackup != null) {
      warnings.add('主数据文件损坏，已从备份自动恢复');
    }
    if (report.quarantinedPaths.isNotEmpty) {
      warnings.add(
        '检测到损坏文件，已隔离保留现场且未覆盖原文件：${report.quarantinedPaths.length} 个',
      );
    }
    if (report.issues.errors.isNotEmpty) {
      warnings.add('解析时发现 ${report.issues.errors.length} 处问题，已按数据契约降级处理');
    }
    return warnings;
  }
}

/// 一次「推送到 GitHub」的结果（ADR-095 第 ① 条）。
///
/// 为什么不是 `({bool ok, String message})` 那个记录类型：那样**答不出**
/// "这一趟到底写没写远程"。而"推送"有三个结局，不是两个：
///   · 真提交了一次（[wrote] = true）；
///   · 没成（[ok] = false）；
///   · **成了，但一个字节都没写** —— 判定发现两边本来就是同一份
///     （[SyncAction.noChange]）。这一支也回 `ok: true`，可它**没有提交码可报**：
///     界面若照旧摆绿胶囊，就只能去记账里回读到**上一次**那一枚提交码，
///     于是把上一次的号说成这一次的（绿胶囊撒谎）。
///
/// 所以把"写没写"单独摆出来，让调用方没法忽略它。
/// 某几种推送结局还需要界面按端补上设备称呼。
///
/// 共享控制器只给出是哪一种结局；句子由各端 `UiCopy` 生成。
enum PushReceiptNotice { githubWritten, githubLocalEmpty, serverLocalEmpty }

class PushOutcome {
  const PushOutcome._({
    required this.ok,
    required this.wrote,
    required this.message,
    this.commitSha = '',
    this.notice,
  });

  /// 没成：网络、Token、权限、本机 0 条、需要用户二次确认……
  const PushOutcome.failure(String message, {PushReceiptNotice? notice})
    : this._(ok: false, wrote: false, message: message, notice: notice);

  /// 成了，但远程**一个字都没改**（两边本来就是同一份）。
  const PushOutcome.unchanged(String message)
    : this._(ok: true, wrote: false, message: message);

  /// 真写了一次提交。[commitSha] 就是**这一次**的提交码。
  const PushOutcome.written({
    required String commitSha,
    required String message,
    PushReceiptNotice? notice,
  }) : this._(
         ok: true,
         wrote: true,
         message: message,
         commitSha: commitSha,
         notice: notice,
       );

  /// 这一趟有没有失败。
  final bool ok;

  /// 这一趟有没有**真的在远程写下一次提交**。false 时 [commitSha] 必为空串。
  final bool wrote;

  /// 给人看的那句话（失败原因 / 空转说明 / 成功摘要）。
  final String message;

  /// 这一次上传的提交码；没写就是**空串**（不是"未知"，是"这次没有"）。
  final String commitSha;

  /// 非空时，[message] 只是不含设备称呼的事实正文，界面要按此补全。
  final PushReceiptNotice? notice;
}

/// 把「推开一个页面 / 回到外壳」翻译成存储层的编辑会话。
///
/// 三条规则，都是为了"一段操作 = 一份备份"这件事不出错：
///   · **只认 `PageRoute`**：对话框、底部面板、弹出菜单都是 `PopupRoute`，
///     它们不算"进了另一个页面"，不该结束或重置会话；
///   · **跳过第一个路由**：外壳自己是 Navigator 的初始路由，它的 `previousRoute`
///     是 `null`。把它也算成"进页面"的话，App 一启动就永远停在会话里，
///     非会话那套最小间隔节流就再也不会生效；
///   · **按深度配对**：详情页里再推开一层时，只有回到外壳（深度归零）才算离开。
///     所以要数着开着的页面，不能见 push 就进、见 pop 就出。
class _EditSessionObserver extends NavigatorObserver {
  _EditSessionObserver({required this.onEnter, required this.onLeave});

  final void Function() onEnter;
  final void Function() onLeave;

  /// 当前推开的页面数（不含外壳自己）。
  int _openPages = 0;

  void _enter(Route<dynamic>? route, Route<dynamic>? previousRoute) {
    if (route is! PageRoute || previousRoute == null) return;
    _openPages += 1;
    if (_openPages == 1) onEnter();
  }

  void _leave(Route<dynamic>? route) {
    if (route is! PageRoute) return;
    if (_openPages == 0) return;
    _openPages -= 1;
    if (_openPages == 0) onLeave();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _enter(route, previousRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _leave(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _leave(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    // 替换（pushReplacement）目前一处都没用到，但漏掉它会让深度只增不减 ——
    // 一旦将来用上，会话就再也不结束了。按"旧的离开 + 新的进来"处理。
    if (oldRoute is! PageRoute) return;
    _leave(oldRoute);
    if (newRoute is! PageRoute) return;
    _openPages += 1;
    if (_openPages == 1) onEnter();
  }
}
