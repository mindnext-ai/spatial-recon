import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { palette } from '../common/Theme';

const DOMAIN: number = 0x0000;
const TAG: string = 'SpatialRecon';

export default class EntryAbility extends UIAbility {
  /** 主窗口引用：供深浅色运行时切换时重刷窗口底色与系统栏（见 applySystemBars） */
  private mainWin: window.Window | null = null;

  /**
   * 窗口底色 + 系统栏属性与当前深浅色同步：onWindowStageCreate 时初设，
   * onConfigurationUpdate（系统深浅色切换）时重刷。
   */
  private applySystemBars(): void {
    const win: window.Window | null = this.mainWin;
    if (win === null) {
      return;
    }
    const sysDark: boolean = AppStorage.get<boolean>('sysDark') ?? false;
    win.setWindowBackgroundColor(palette(sysDark).bg);
    const barProps: window.SystemBarProperties = {
      statusBarColor: '#00000000',
      navigationBarColor: '#00000000',
      statusBarContentColor: sysDark ? '#FFFFFF' : '#000000',
      navigationBarContentColor: sysDark ? '#FFFFFF' : '#000000'
    };
    win.setWindowSystemBarProperties(barProps)
      .catch((err: Error): void => {
        hilog.warn(DOMAIN, TAG, `setWindowSystemBarProperties failed: ${err.message}`);
      });
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'Ability onCreate');
    AppStorage.setOrCreate('appContext', this.context);
    const sysDark: boolean =
      this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    AppStorage.setOrCreate('sysDark', sysDark);
    AppStorage.setOrCreate('statusBarH', 38);
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    AppStorage.setOrCreate(
      'sysDark',
      newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
    );
    this.applySystemBars();
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, 'Ability onWindowStageCreate');
    windowStage.getMainWindow()
      .then((win: window.Window): void => {
        this.mainWin = win;
        // 全屏布局：内容延伸到状态栏/导航栏之下，标题与页签用浮层材质衔接
        win.setWindowLayoutFullScreen(true)
          .catch((err: Error): void => {
            hilog.warn(DOMAIN, TAG, `setWindowLayoutFullScreen failed: ${err.message}`);
          });
        this.applySystemBars();
      })
      .catch((err: Error): void => {
        hilog.warn(DOMAIN, TAG, `getMainWindow failed: ${err.message}`);
      });
    windowStage.loadContent('pages/Index', (err): void => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, `loadContent failed: ${JSON.stringify(err)}`);
      }
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'Ability onForeground');
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, 'Ability onBackground');
  }
}
