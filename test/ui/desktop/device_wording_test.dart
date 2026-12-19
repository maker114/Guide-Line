import 'package:flutter_test/flutter_test.dart';
import 'package:guideline/app/app_controller.dart';
import 'package:guideline/app/auto_sync_state.dart';
import 'package:guideline/core/store/github_sync.dart';
import 'package:guideline/ui/desktop/state/desktop_ui_copy.dart';

/// Windows 的用词由电脑端自己持有；共享 app / core 不再产出这些称呼。
void main() {
  const copy = DesktopUiCopy.instance;

  test('电脑端称“这台电脑”，也不把另一台设备叫成手机', () {
    expect(copy.thisDevice, '这台电脑');
    expect(copy.anotherDevice, '另一台设备');
  });

  test('取消分享：保留电脑端的原话', () {
    final message = copy.exportShareMessage(
      const ExportShareOutcome.stayedLocal('guide.json.gz'),
    );
    expect(message, contains('应用私有目录'));
    expect(message, contains('没有离开这台电脑'));
    expect(message, contains('不会销账'));
  });

  test('开机同步面板：电脑端称呼由电脑端取词', () {
    expect(
      copy.startupSyncMessage(
        const StartupSyncNotice(StartupSyncNoticeKind.cloudNewer),
      ),
      contains('云端数据比这台电脑新'),
    );
    expect(
      copy.startupSyncMessage(
        const StartupSyncNotice(StartupSyncNoticeKind.bothChanged),
      ),
      contains('云端和这台电脑都改过'),
    );
    expect(
      copy.startupSyncMessage(
        const StartupSyncNotice(
          StartupSyncNoticeKind.cloudBackupLocalEmpty,
          remoteRecordCount: 5,
        ),
      ),
      contains('云端备份里有 5 条记录，这台电脑上一个字都还没有'),
    );
    expect(
      copy.startupSyncMessage(
        const StartupSyncNotice(StartupSyncNoticeKind.serverChanged),
      ),
      contains('服务器和这台电脑都改过'),
    );
  });

  test('内容相同只是时间戳不同：按电脑端称呼重建说明', () {
    const plan = SyncPlan(
      action: SyncAction.noChange,
      message: '本机上的内容和云端是同一份。',
      notice: SyncPlanNotice.sameContentDifferentTimestamps,
      recordCount: 3,
      localSavedAt: 0,
      remoteSavedAt: 1000,
    );
    final message = copy.syncPlanMessage(plan);
    expect(message, startsWith('这台电脑上的内容和云端是同一份'));
    expect(message, contains('共 3 条记录'));
  });

  test('推送收据与空库拦截：电脑端补上电脑的叫法', () {
    final written = PushOutcome.written(
      commitSha: 'abc1234',
      message: '已推送：2 条记录',
      notice: PushReceiptNotice.githubWritten,
    );
    expect(copy.pushOutcomeMessage(written), contains('另一台设备上读到同一个码'));
    final empty = PushOutcome.failure(
      '本机当前没有记录',
      notice: PushReceiptNotice.githubLocalEmpty,
    );
    expect(copy.pushOutcomeMessage(empty), contains('请先这台电脑上恢复数据'));
  });
}
