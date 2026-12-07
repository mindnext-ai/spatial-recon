import { HdsTabs, HdsTabsController, hdsMaterial } from '@kit.UIDesignKit';
import { router, window, SymbolGlyphModifier, curves } from '@kit.ArkUI';
import { motion } from '@kit.MultimodalAwarenessKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { Palette, palette } from '../common/Theme';
import { WorksFlowView } from '../views/WorksFlowView';
import { MineView } from '../views/MineView';
import { WorksStore } from '../services/WorksStore';
import { SettingsStore } from '../services/SettingsStore';

/**
 * 根页面：沉浸光感浮动页签，逐项按官方示例口径实现——
 * 页签条：Spatialization「沉浸光感」/ SmartReach 示例的 HdsTabs 写法
 * （BottomTabBarStyle 页签 + barOverlap + barFloatingStyle 的 ADAPTIVE 质感材质，
 * 底边距取导航指示条高度）。
 * 创建按钮：SmartReach 示例的浮动圆形创建钮写法（RelativeContainer 叠层、
 * background_emphasize 圆形钮），停靠在页签条上方一侧；智感握姿感知持握手，
 * 左手持握滑到左侧、右手持握滑到右侧（弹簧动效），即拍摄入口。
 */
@Entry
@Component
struct Index {
  @StorageLink('sysDark') sysDark: boolean = false;
  @State naviH: number = 0;
  // 创建钮的停靠侧：默认右侧，智感握姿感知持握手后左右调换（SmartReach 示例口径）
  @State floatingAlignRules: AlignRuleOption = {
    right: { anchor: '__container__', align: HorizontalAlign.End },
    bottom: { anchor: '__container__', align: VerticalAlign.Bottom }
  };
  private tabsController: HdsTabsController = new HdsTabsController();
  private tabsBar: BottomTabBarStyle[] = [
    new BottomTabBarStyle({
      normal: new SymbolGlyphModifier($r('sys.symbol.square_grid_2x2'))
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .fontColor([$r('sys.color.icon_primary')]),
      selected: new SymbolGlyphModifier($r('sys.symbol.square_fill_grid_2x2'))
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .fontColor([$r('sys.color.icon_emphasize')])
    }, '作品')
      .labelStyle({
        unselectedColor: $r('sys.color.font_primary'),
        selectedColor: $r('sys.color.font_emphasize')
      }),
    new BottomTabBarStyle({
      normal: new SymbolGlyphModifier($r('sys.symbol.person'))
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .fontColor([$r('sys.color.icon_primary')]),
      selected: new SymbolGlyphModifier($r('sys.symbol.person_fill'))
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .fontColor([$r('sys.color.icon_emphasize')])
    }, '我的')
      .labelStyle({
        unselectedColor: $r('sys.color.font_primary'),
        selectedColor: $r('sys.color.font_emphasize')
      })
  ];

  private pal(): Palette {
    return palette(this.sysDark);
  }

  // 智感握姿：持握手变化时，创建钮带弹簧动效滑到另一侧（逐项照 SmartReach 示例）
  handleHoldingHandChange: Callback<motion.HoldingHandStatus> = (status: motion.HoldingHandStatus): void => {
    hilog.info(0x0000, 'SPATIAL_GRIP', 'holdingHandChanged status=%{public}d', status);
    this.getUIContext().animateTo({ curve: curves.interpolatingSpring(0, 1, 288, 30) }, (): void => {
      if (canIUse('SystemCapability.MultimodalAwareness.Motion')) {
        if (status === motion.HoldingHandStatus.LEFT_HAND_HELD) {
          this.floatingAlignRules = {
            left: { anchor: '__container__', align: HorizontalAlign.Start },
            bottom: { anchor: '__container__', align: VerticalAlign.Bottom }
          };
        } else if (status === motion.HoldingHandStatus.RIGHT_HAND_HELD) {
          this.floatingAlignRules = {
            right: { anchor: '__container__', align: HorizontalAlign.End },
            bottom: { anchor: '__container__', align: VerticalAlign.Bottom }
          };
        }
      }
    });
  };

  aboutToAppear(): void {
    try {
      const gripCapable: boolean = canIUse('SystemCapability.MultimodalAwareness.Motion');
      hilog.info(0x0000, 'SPATIAL_GRIP', 'canIUse Motion=%{public}s', String(gripCapable));
      if (gripCapable) {
        motion.on('holdingHandChanged', this.handleHoldingHandChange);
        hilog.info(0x0000, 'SPATIAL_GRIP', 'holdingHandChanged subscribed');
      }
    } catch (error) {
      // 设备不支持握姿感知时创建钮保持默认右侧，不影响使用
      hilog.error(0x0000, 'SPATIAL_GRIP', 'subscribe failed: %{public}s', JSON.stringify(error));
    }
    const ctx = AppStorage.get<common.UIAbilityContext>('appContext');
    if (ctx !== undefined) {
      WorksStore.init(ctx);
      SettingsStore.init(ctx);
      window.getLastWindow(ctx)
        .then((win: window.Window): void => {
          const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
          const h: number = px2vp(sysArea.topRect.height);
          if (h > 0) {
            AppStorage.setOrCreate('statusBarH', h);
          }
          const naviArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
          const nh: number = px2vp(naviArea.bottomRect.height);
          if (nh > 0) {
            this.naviH = nh;
          }
        })
        .catch((): void => {});
    }
    AppStorage.setOrCreate('worksVersion', 0);
  }

  aboutToDisappear(): void {
    try {
      if (canIUse('SystemCapability.MultimodalAwareness.Motion')) {
        motion.off('holdingHandChanged', this.handleHoldingHandChange);
      }
    } catch (error) {
      // 注销失败无副作用，忽略
    }
  }

  build() {
    RelativeContainer() {
      HdsTabs({ controller: this.tabsController }) {
        TabContent() {
          WorksFlowView()
        }
        .tabBar(this.tabsBar[0])

        TabContent() {
          MineView()
        }
        .tabBar(this.tabsBar[1])
      }
      .width('100%')
      .height('100%')
      .barOverlap(true)
      .vertical(false)
      .barPosition(BarPosition.End)
      .scrollable(false)
      .barFloatingStyle({
        barBottomMargin: this.naviH > 0 ? this.naviH : $r('sys.float.padding_level8'),
        adaptToHandedness: true,
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.ADAPTIVE,
          materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
        }
      })
      .backgroundColor(this.pal().bg)

      // 创建（拍摄）按钮：浮动圆形钮，停靠在页签条上方一侧，随持握手左右调换
      Row() {
        SymbolGlyph($r('sys.symbol.plus'))
          .fontColor([$r('sys.color.icon_on_primary')])
          .fontSize(26)
      }
      .width(56)
      .aspectRatio(1)
      .borderRadius('50%')
      .clip(true)
      .backgroundColor($r('sys.color.background_emphasize'))
      .shadow({ radius: 18, color: '#26000000', offsetY: 6 })
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.Center)
      .alignRules(this.floatingAlignRules)
      .margin({
        left: $r('sys.float.padding_level8'),
        right: $r('sys.float.padding_level8'),
        bottom: 100
      })
      .onClick((): void => {
        router.pushUrl({ url: 'pages/CapturePage' });
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.pal().bg)
  }
}
