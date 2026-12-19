import '../../../app/app_controller.dart';
import '../../../app/auto_sync_state.dart';
import '../../../core/store/github_sync.dart';

/// 界面文案里会随端变化的设备称呼与句子。
///
/// 共享的业务/数据层只返回状态与事实；电脑端与手机端各自在
/// `ui/desktop/state`、`ui/mobile/state` 给出自己的词，经 [UiCopyScope]
/// 交给当前这端的界面。共享页面不判断平台，只向当前作用域取词。
abstract class UiCopy {
  const UiCopy();

  /// 本机的称呼：电脑端“这台电脑”，手机端“这台手机”。
  String get thisDevice;

  /// 同步收据里提到的另一台设备。
  String get anotherDevice;

  /// 导出取消分享时说“没有离开……”用的本机称呼（手机端沿用“手机”）。
  String get exportStayedDeviceName;

  /// 服务器启动同步面板里的本机称呼（手机端沿用原来的“这台设备”）。
  String get serverDeviceName;

  String exportShareMessage(ExportShareOutcome outcome) {
    switch (outcome.status) {
      case ExportShareStatus.shared:
        return '已导出并分享：${outcome.fileName}';
      case ExportShareStatus.stayedLocal:
        return '文件只落在应用私有目录：${outcome.fileName}，'
            '没有离开$exportStayedDeviceName，导出提醒不会销账；'
            '如需销账请成功分享一次。';
      case ExportShareStatus.failed:
        return '导出失败：${outcome.error}';
    }
  }

  String startupSyncMessage(StartupSyncNotice notice) {
    final count = notice.remoteRecordCount ?? 0;
    switch (notice.kind) {
      case StartupSyncNoticeKind.cloudBackupLocalEmpty:
        return '云端备份里有 $count 条记录，'
            '$thisDevice上一个字都还没有。可以先把云端那份取回来，'
            '取回之后两边就是同一份了。';
      case StartupSyncNoticeKind.cloudNewer:
        return '云端数据比$thisDevice新，提交码对不上。请选择保留哪一边的数据。';
      case StartupSyncNoticeKind.bothChanged:
        return '云端和$thisDevice都改过，提交码对不上。请选择保留哪一边的数据。';
      case StartupSyncNoticeKind.cloudNotLastSyncedLocalChanged:
        return '云端数据已经不是上次同步过的那一次提交，提交码对不上，'
            '$thisDevice上也有改动。请选择保留哪一边的数据。';
      case StartupSyncNoticeKind.serverBackupLocalEmpty:
        return '服务器上有 $count 条记录，'
            '$serverDeviceName上一个字都还没有。可以先把服务器那份取回来。';
      case StartupSyncNoticeKind.serverChanged:
        return '服务器和$serverDeviceName都改过，请选择保留哪一边的数据。';
    }
  }

  String syncPlanMessage(SyncPlan plan) {
    if (plan.notice == SyncPlanNotice.sameContentDifferentTimestamps) {
      return '$thisDevice上的内容和云端是同一份，'
          '只是时间戳对不上（两边最后都改于 ${formatStamp(plan.localSavedAt)} / '
          '${formatStamp(plan.remoteSavedAt)}）。\n'
          '共 ${plan.recordCount} 条记录，不需要推送也不需要拉取。';
    }
    return plan.message;
  }

  String pushOutcomeMessage(PushOutcome outcome) {
    switch (outcome.notice) {
      case PushReceiptNotice.githubWritten:
        return '${outcome.message}\n'
            '提交码是"同一次上传"的凭证：$anotherDevice上读到同一个码，就是同一份。';
      case PushReceiptNotice.githubLocalEmpty:
        return '${outcome.message}\n\n'
            '为避免误覆盖远程数据，这里不再继续：请先$thisDevice上恢复数据，'
            '或者到远程把备份保存下来。';
      case PushReceiptNotice.serverLocalEmpty:
        return '${outcome.message}\n\n'
            '为避免误覆盖服务器上的备份，这里不再继续：请先$thisDevice上恢复数据。';
      case null:
        return outcome.message;
    }
  }
}
