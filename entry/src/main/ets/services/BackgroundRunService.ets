import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, common, Want, WantAgent } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SettingsStore } from './SettingsStore';

/**
 * 后台长时任务：重建开始时按「后台运行」设置申请 DATA_TRANSFER 长时任务，
 * 应用切后台或锁屏后重建线程不被系统挂起；系统会在通知栏显示一条常驻通知，
 * 点通知回到应用。重建结束（成功/失败/取消）即释放。
 */
export class BackgroundRunService {
  private static running: boolean = false;

  static async start(ctx: common.UIAbilityContext): Promise<void> {
    if (!SettingsStore.bgRun() || BackgroundRunService.running) {
      return;
    }
    try {
      const want: Want = {
        deviceId: '',
        bundleName: 'com.littletech.spatialrecon',
        abilityName: 'EntryAbility'
      };
      const agent: WantAgent = await wantAgent.getWantAgent({
        wants: [want],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0
      });
      await backgroundTaskManager.startBackgroundRunning(ctx,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      BackgroundRunService.running = true;
      hilog.info(0x0000, 'SPATIAL_BG', 'background running started');
    } catch (e) {
      hilog.error(0x0000, 'SPATIAL_BG', 'start failed: %{public}s', JSON.stringify(e));
    }
  }

  static async stop(ctx: common.UIAbilityContext): Promise<void> {
    if (!BackgroundRunService.running) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      hilog.info(0x0000, 'SPATIAL_BG', 'background running stopped');
    } catch (e) {
      hilog.error(0x0000, 'SPATIAL_BG', 'stop failed: %{public}s', JSON.stringify(e));
    }
    BackgroundRunService.running = false;
  }
}
