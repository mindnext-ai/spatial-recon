import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

/**
 * 应用设置（preferences 持久化）。目前只有一项：
 * bgRun —— 后台运行：开启后重建过程中切后台/锁屏，长时任务不被系统挂起。
 * 内存缓存 + AppStorage 双写，页面用 @StorageLink('bgRun') 直接绑定。
 */
export class SettingsStore {
  private static pref: preferences.Preferences | undefined = undefined;
  private static cachedBgRun: boolean = true;

  static init(ctx: common.UIAbilityContext): void {
    preferences.getPreferences(ctx, 'settings')
      .then((p: preferences.Preferences): void => {
        SettingsStore.pref = p;
        const v: boolean = p.getSync('bgRun', true) as boolean;
        SettingsStore.cachedBgRun = v;
        AppStorage.setOrCreate('bgRun', v);
      })
      .catch((): void => {
        AppStorage.setOrCreate('bgRun', SettingsStore.cachedBgRun);
      });
  }

  static bgRun(): boolean {
    return SettingsStore.cachedBgRun;
  }

  static setBgRun(v: boolean): void {
    SettingsStore.cachedBgRun = v;
    AppStorage.setOrCreate('bgRun', v);
    if (SettingsStore.pref !== undefined) {
      SettingsStore.pref.putSync('bgRun', v);
      SettingsStore.pref.flush();
    }
  }
}
