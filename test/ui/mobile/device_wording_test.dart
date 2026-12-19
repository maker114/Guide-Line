import 'package:flutter_test/flutter_test.dart';
import 'package:guideline/app/app_controller.dart';
import 'package:guideline/app/auto_sync_state.dart';
import 'package:guideline/core/store/github_sync.dart';
import 'package:guideline/ui/mobile/state/mobile_ui_copy.dart';

/// Android 的用词由手机端自己持有，迁移前的原话逐项保留。
void main() {
  const copy = MobileUiCopy.instance;

  test('手机端保持“这台手机”与“另一台手机”', () {
    expect(copy.thisDevice, '这台手机');
    expect(copy.anotherDevice, '另一台手机');
  });

  test('取消分享：仍说“没有离开手机”', () {
    final message = copy.exportShareMessage(
      const ExportShareOutcome.stayedLocal('guide.json.gz'),
    );
    expect(message, contains('没有离开手机'));
    expect(message, isNot(contains('电脑')));
  });

  test('开机同步面板：手机端保留原来的措辞', () {
    expect(
      copy.startupSyncMessage(
        const StartupSyncNotice(StartupSyncNoticeKind.cloudNewer),
      ),
      contains('云端数据比这台手机新'),
    );
    expect(
      copy.startupSyncMessage(
        const StartupSyncNotice(
          StartupSyncNoticeKind.cloudNotLastSyncedLocalChanged,
        ),
      ),
      contains('这台手机上也'),
    );
    expect(
      copy.startupSyncMessage(
        const StartupSyncNotice(StartupSyncNoticeKind.serverChanged),
      ),
      contains('服务器和这台设备都改过'),
    );
  });

  test('内容相同只是时间戳不同：手机端仍称“这台手机”', () {
    const plan = SyncPlan(
      action: SyncAction.noChange,
      message: '本机上的内容和云端是同一份。',
      notice: SyncPlanNotice.sameContentDifferentTimestamps,
      recordCount: 3,
      localSavedAt: 0,
      remoteSavedAt: 1000,
    );
    final message = copy.syncPlanMessage(plan);
    expect(message, startsWith('这台手机上的内容和云端是同一份'));
    expect(message, contains('共 3 条记录'));
  });

  test('推送收据与空库拦截：手机端保留手机的叫法', () {
    final written = PushOutcome.written(
      commitSha: 'abc1234',
      message: '已推送：2 条记录',
      notice: PushReceiptNotice.githubWritten,
    );
    expect(copy.pushOutcomeMessage(written), contains('另一台手机上读到同一个码'));
    final empty = PushOutcome.failure(
      '本机当前没有记录',
      notice: PushReceiptNotice.serverLocalEmpty,
    );
    expect(copy.pushOutcomeMessage(empty), contains('请先这台手机上恢复数据'));
  });
}
