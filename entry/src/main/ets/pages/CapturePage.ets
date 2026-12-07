import { router, promptAction } from '@kit.ArkUI';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { Palette, palette } from '../common/Theme';
import { WorksStore } from '../services/WorksStore';
import { ReconService, CaptureStats } from '../services/ReconService';

/**
 * 采集页：XComponent 承接原生 AR 预览（librecon.so 渲染相机外纹理），
 * 上层叠环绕引导（虚线圈 + 覆盖进度环 + 动态提示）。
 * 帧由原生泵线程推入重建会话；点「完成并重建」停采集进重建页。
 */
@Entry
@Component
struct CapturePage {
  @StorageLink('sysDark') sysDark: boolean = false;
  @StorageLink('statusBarH') statusBarH: number = 38;
  @State frames: number = 0;
  @State coverage: number = 0;
  @State tracking: number = 0;
  @State errorText: string = '';
  private workId: string = '';
  private keepSession: boolean = false;
  private disappeared: boolean = false;
  private pollTimer: number = -1;
  private xController: XComponentController = new XComponentController();

  private pal(): Palette {
    return palette(this.sysDark);
  }

  async aboutToAppear(): Promise<void> {
    const ctx = AppStorage.get<common.UIAbilityContext>('appContext');
    if (ctx === undefined) {
      this.errorText = '应用上下文不可用';
      return;
    }
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
    const perms: Permissions[] = ['ohos.permission.CAMERA'];
    const res = await atManager.requestPermissionsFromUser(ctx, perms);
    if (this.disappeared) {
      return;
    }
    if (res.authResults.length === 0 || res.authResults[0] !== 0) {
      this.errorText = '需要相机权限才能拍摄重建';
      return;
    }
    this.workId = `w${Date.now()}`;
    const dir: string = WorksStore.createWorkDir(this.workId);
    const code: number = ReconService.createSession(dir);
    if (code !== 0) {
      this.errorText = code === 801 ? '当前设备不支持 3D 重建' : `重建会话创建失败（${code}）`;
      return;
    }
    const startCode: number = ReconService.startCapture();
    if (startCode !== 0) {
      this.errorText = `采集启动失败（${startCode}）`;
      return;
    }
    this.pollTimer = setInterval((): void => {
      const stats: CaptureStats = ReconService.captureStats();
      this.frames = stats.framesPushed;
      this.coverage = stats.coverage;
      this.tracking = stats.tracking;
    }, 400);
  }

  aboutToDisappear(): void {
    this.disappeared = true;
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (!this.keepSession) {
      ReconService.destroySession();
      if (this.workId !== '') {
        WorksStore.remove(this.workId);
      }
    }
  }

  private tipText(): string {
    if (this.tracking !== 1) {
      return '正在建立跟踪，拿稳手机缓慢移动';
    }
    if (this.coverage < 0.4) {
      return '保持 30–50cm 距离，缓慢环绕物体';
    }
    if (this.coverage < 0.75) {
      return '继续环绕，补上侧面和背面角度';
    }
    return '覆盖差不多了，可以完成重建';
  }

  private finishCapture(): void {
    if (this.frames < 20) {
      promptAction.showToast({ message: '帧数太少，再多绕一点' });
      return;
    }
    this.keepSession = true;
    ReconService.stopCapture();
    router.replaceUrl({
      url: 'pages/RebuildPage',
      params: { id: this.workId, frames: this.frames }
    });
  }

  build() {
    Stack() {
      XComponent({ id: 'arPreview', type: XComponentType.SURFACE, libraryname: 'recon', controller: this.xController })
        .width('100%')
        .height('100%')

      Column() {
        // 顶部栏
        Row() {
          Button() {
            SymbolGlyph($r('sys.symbol.chevron_left'))
              .fontSize(20)
              .fontColor(['#FFFFFF'])
          }
          .width(40)
          .height(40)
          .borderRadius(20)
          .backgroundColor('#00000055')
          .onClick((): void => {
            router.back();
          })

          Blank()

          Text('环绕拍摄')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFF')
            .backgroundColor('#00000055')
            .borderRadius(14)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })

          Blank()

          Text(`${this.frames} 帧`)
            .fontSize(12)
            .fontColor('#FFFFFF')
            .backgroundColor('#00000055')
            .borderRadius(14)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .width(64)
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: this.statusBarH + 8 })

        Blank()

        // 环绕引导：虚线圈 + 覆盖进度环
        Stack() {
          Column()
            .width(248)
            .height(248)
            .borderRadius(124)
            .border({ width: 2, color: '#FFFFFF59', style: BorderStyle.Dashed })
          Progress({ value: this.coverage * 100, total: 100, type: ProgressType.Ring })
            .width(248)
            .height(248)
            .color('#4C8DFF')
            .backgroundColor('#FFFFFF1A')
            .style({ strokeWidth: 6 })
          Circle()
            .width(6)
            .height(6)
            .fill('#FFFFFF')
        }
        .alignSelf(ItemAlign.Center)

        Blank()

        // 底部面板
        Column({ space: 12 }) {
          Text(this.errorText !== '' ? this.errorText : this.tipText())
            .fontSize(14)
            .fontColor('#FFFFFF')
            .width('100%')
          Row({ space: 10 }) {
            Column({ space: 4 }) {
              Text(`覆盖 ${Math.round(this.coverage * 100)}%`)
                .fontSize(12)
                .fontColor('#B9C8E4')
              Progress({ value: this.coverage * 100, total: 100, type: ProgressType.Linear })
                .color('#4C8DFF')
                .backgroundColor('#FFFFFF26')
                .height(6)
                .borderRadius(3)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Text(this.tracking === 1 ? '跟踪中' : '寻找中')
              .fontSize(12)
              .fontColor(this.tracking === 1 ? '#2ED3A3' : '#FFB84D')
          }
          .width('100%')

          Button('完成并重建')
            .width('100%')
            .height(50)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .backgroundColor(this.pal().primary)
            .fontColor('#FFFFFF')
            .borderRadius(16)
            .enabled(this.errorText === '')
            .onClick((): void => {
              this.finishCapture();
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 18, bottom: 34 })
        .backgroundColor('#0B1526D9')
        .backgroundBlurStyle(BlurStyle.Thick)
        .borderRadius({ topLeft: 24, topRight: 24 })
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#04070F')
  }
}
