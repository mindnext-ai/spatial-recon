import { router } from '@kit.ArkUI';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { Palette, palette } from '../common/Theme';
import { WorksStore } from '../services/WorksStore';
import { ReconService, ProgressInfo, stageName } from '../services/ReconService';
import { BackgroundRunService } from '../services/BackgroundRunService';

interface RebuildParams {
  id: string;
  frames: number;
}

/**
 * 重建页：StartSession 后轮询 GetProgress 展示真实进度与阶段；
 * 完成回调兑现后登记作品（读 PLY 文件大小）并可跳查看页。
 * 会话在重建后保留，查看页的「导出运镜视频」还要用它另存 MP4；
 * 开始下一次采集时原生层会销毁旧会话。
 */
@Entry
@Component
struct RebuildPage {
  @StorageLink('sysDark') sysDark: boolean = false;
  @StorageLink('statusBarH') statusBarH: number = 38;
  @State progress: number = 0;
  @State stage: number = 0;
  @State done: boolean = false;
  @State failed: boolean = false;
  @State paused: boolean = false;
  @State statusText: string = '正在重建';
  private workId: string = '';
  private frames: number = 0;
  private pollTimer: number = -1;
  private modelFile: string = '';
  private settled: boolean = false;

  private pal(): Palette {
    return palette(this.sysDark);
  }

  aboutToAppear(): void {
    const params = router.getParams() as RebuildParams | undefined;
    if (params === undefined || !params.id) {
      this.settled = true;
      this.failed = true;
      this.statusText = '参数无效';
      return;
    }
    this.workId = params.id;
    this.frames = params.frames ?? 0;
    const ctx = AppStorage.get<common.UIAbilityContext>('appContext');
    if (ctx !== undefined) {
      BackgroundRunService.start(ctx);
    }
    const stopBg = (): void => {
      if (ctx !== undefined) {
        BackgroundRunService.stop(ctx);
      }
    };
    const dir: string = WorksStore.createWorkDir(this.workId);
    const modelFile: string = `${dir}/model.ply`;
    this.modelFile = modelFile;
    this.pollTimer = setInterval((): void => {
      const info: ProgressInfo = ReconService.progress();
      this.progress = info.progress;
      this.stage = info.stage;
      if (!this.done && !this.failed) {
        this.statusText = stageName(info.stage);
      }
      // 兜底：完成回调（Promise）万一没兑现，以引擎自身状态为准——
      // 阶段 FINISHED(3) 且进度 100% 且模型文件已落盘有内容，同样走成功收尾
      if (!this.settled && info.progress >= 1 && info.stage === 3) {
        let size: number = 0;
        try {
          size = fileIo.statSync(this.modelFile).size;
        } catch (e) {
          size = 0;
        }
        if (size > 0) {
          stopBg();
          this.finishSuccess();
        }
      }
    }, 300);
    ReconService.startRebuild(modelFile)
      .then((status: number): void => {
        stopBg();
        if (status === 0) {
          this.finishSuccess();
        } else {
          this.finishFail(status);
        }
      });
  }

  private clearPollTimer(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private finishSuccess(): void {
    if (this.settled) {
      return;
    }
    this.settled = true;
    this.clearPollTimer();
    this.progress = 1;
    this.done = true;
    this.statusText = '重建完成';
    let size: number = 0;
    try {
      size = fileIo.statSync(this.modelFile).size;
    } catch (e) {
      size = 0;
    }
    WorksStore.add({
      id: this.workId,
      name: `作品 ${new Date().getMonth() + 1}月${new Date().getDate()}日`,
      createdAt: Date.now(),
      modelFile: this.modelFile,
      videoFile: '',
      coverSeed: Math.floor(Math.random() * 1000),
      sizeBytes: size,
      frames: this.frames
    });
    const v: number = AppStorage.get<number>('worksVersion') ?? 0;
    AppStorage.setOrCreate('worksVersion', v + 1);
  }

  private finishFail(status: number): void {
    if (this.settled) {
      return;
    }
    this.settled = true;
    this.clearPollTimer();
    this.failed = true;
    this.statusText = status === 801 ? '当前设备不支持 3D 重建' : `重建失败（${status}）`;
  }

  aboutToDisappear(): void {
    this.settled = true;
    this.clearPollTimer();
    if (!this.done) {
      const ctx = AppStorage.get<common.UIAbilityContext>('appContext');
      if (ctx !== undefined) {
        BackgroundRunService.stop(ctx);
      }
      ReconService.destroySession();
      if (this.workId !== '') {
        WorksStore.remove(this.workId);
      }
    }
  }

  private togglePause(): void {
    if (this.paused) {
      ReconService.resume();
      this.paused = false;
    } else {
      ReconService.pause();
      this.paused = true;
    }
  }

  private cancel(): void {
    const ctx = AppStorage.get<common.UIAbilityContext>('appContext');
    if (ctx !== undefined) {
      BackgroundRunService.stop(ctx);
    }
    ReconService.destroySession();
    WorksStore.remove(this.workId);
    router.back();
  }

  build() {
    Column() {
      Row() {
        Text('生成 3D 模型')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pal().text)
        Blank()
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: this.statusBarH + 12 })

      Column({ space: 6 }) {
        Text(`${Math.round(this.progress * 100)}%`)
          .fontSize(64)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pal().text)
        Text(this.statusText)
          .fontSize(14)
          .fontColor(this.failed ? this.pal().danger : this.pal().textSub)
      }
      .margin({ top: 48 })

      Progress({ value: this.progress * 100, total: 100, type: ProgressType.Linear })
        .color(this.pal().primary)
        .backgroundColor(this.pal().surfaceAlt)
        .height(8)
        .borderRadius(4)
        .width('100%')
        .padding({ left: 24, right: 24 })
        .margin({ top: 28 })

      Column() {
        this.StepRow('关键帧与位姿', this.done || this.stage >= 3 ? 2 : (this.stage >= 1 ? 1 : 0))
        this.StepRow('高斯优化重建', this.done || this.stage >= 3 ? 2 : (this.stage === 1 || this.stage === 2 ? 1 : 0))
        this.StepRow('保存 PLY 模型', this.done ? 2 : (this.stage === 4 ? 1 : 0))
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 6 })
      .backgroundColor(this.pal().surface)
      .borderRadius(18)
      .margin({ left: 16, right: 16, top: 24 })

      Text('全程在设备上计算，不上传任何画面。重建时手机发热是正常现象，温度过高会自动降速。')
        .fontSize(12)
        .fontColor(this.pal().textSub)
        .width('100%')
        .padding({ left: 20, right: 20, top: 16 })

      Blank()

      if (this.done) {
        Button('查看模型')
          .width('100%')
          .height(50)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .backgroundColor(this.pal().primary)
          .fontColor('#FFFFFF')
          .borderRadius(16)
          .onClick((): void => {
            router.replaceUrl({ url: 'pages/ViewerPage', params: { id: this.workId } });
          })
          .margin({ left: 20, right: 20, bottom: 40 })
      } else if (this.failed) {
        Button('返回')
          .width('100%')
          .height(50)
          .fontSize(16)
          .backgroundColor(this.pal().surfaceAlt)
          .fontColor(this.pal().text)
          .borderRadius(16)
          .onClick((): void => {
            ReconService.destroySession();
            WorksStore.remove(this.workId);
            router.back();
          })
          .margin({ left: 20, right: 20, bottom: 40 })
      } else {
        Row({ space: 12 }) {
          Button(this.paused ? '继续' : '暂停')
            .layoutWeight(1)
            .height(50)
            .fontSize(16)
            .backgroundColor(this.pal().surfaceAlt)
            .fontColor(this.pal().text)
            .borderRadius(16)
            .onClick((): void => {
              this.togglePause();
            })
          Button('取消')
            .layoutWeight(1)
            .height(50)
            .fontSize(16)
            .backgroundColor(this.pal().surfaceAlt)
            .fontColor(this.pal().danger)
            .borderRadius(16)
            .onClick((): void => {
              this.cancel();
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 40 })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.pal().bg)
  }

  @Builder
  StepRow(label: string, state: number) {
    Row() {
      Text(label)
        .fontSize(14)
        .fontColor(this.pal().text)
      Blank()
      Text(state === 2 ? '已完成' : (state === 1 ? '进行中' : '等待'))
        .fontSize(13)
        .fontColor(state === 0 ? this.pal().textSub : this.pal().primary)
    }
    .width('100%')
    .padding({ top: 10, bottom: 10 })
  }
}
