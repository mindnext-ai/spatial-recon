import { router, promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { Scene, Camera } from '@kit.ArkGraphics3D';
import { spatialRender } from '@kit.SpatialReconKit';
import { Palette, palette } from '../common/Theme';
import { WorkItem } from '../model/WorkItem';
import { WorksStore } from '../services/WorksStore';
import { ReconService } from '../services/ReconService';

interface ViewerParams {
  id: string;
}

/**
 * 查看器：ArkGraphics 3D 场景 + SpatialReconKit 的 GSPlugin 加载 PLY，
 * Component3D 呈现，手指旋转/缩放由组件内置手势处理。
 * 动作：导出运镜视频（走重建会话另存 MP4，会话已被新采集替换时不可用）、
 * 导出模型文件（系统保存选择器）、删除作品。
 */
@Entry
@Component
struct ViewerPage {
  @StorageLink('sysDark') sysDark: boolean = false;
  @StorageLink('statusBarH') statusBarH: number = 38;
  @State work: WorkItem | null = null;
  @State scene: Scene | null = null;
  @State loadText: string = '模型加载中';
  @State exporting: boolean = false;
  private workId: string = '';
  private disappeared: boolean = false;

  private pal(): Palette {
    return palette(this.sysDark);
  }

  async aboutToAppear(): Promise<void> {
    const params = router.getParams() as ViewerParams | undefined;
    if (params === undefined || !params.id) {
      this.loadText = '作品不存在';
      return;
    }
    this.workId = params.id;
    const work: WorkItem | null = WorksStore.get(this.workId);
    this.work = work;
    if (work === null) {
      this.loadText = '作品不存在';
      return;
    }
    try {
      const scene: Scene = await Scene.load();
      if (this.disappeared) {
        scene.destroy();
        return;
      }
      const renderContext = Scene.getDefaultRenderContext();
      if (renderContext !== null) {
        await renderContext.loadPlugin(spatialRender.GSPlugin.PLUGIN_ID);
      }
      await spatialRender.GSPlugin.loadGSNode(scene, { uri: `file://${work.modelFile}` });
      const camera: Camera = await scene.getResourceFactory().createCamera({ name: 'mainCamera' });
      camera.position = { x: 0, y: 0.2, z: 2.2 };
      camera.enabled = true;
      if (this.disappeared) {
        scene.destroy();
        return;
      }
      this.scene = scene;
      this.loadText = '';
    } catch (e) {
      this.loadText = '模型加载失败';
    }
  }

  aboutToDisappear(): void {
    this.disappeared = true;
    if (this.scene !== null) {
      this.scene.destroy();
      this.scene = null;
    }
  }

  private async exportVideo(): Promise<void> {
    if (this.work === null || this.exporting) {
      return;
    }
    if (this.work.videoFile !== '') {
      promptAction.showToast({ message: '运镜视频已导出，在作品目录中' });
      return;
    }
    this.exporting = true;
    const dir: string = WorksStore.createWorkDir(this.workId);
    const videoFile: string = `${dir}/tour.mp4`;
    const status: number = await ReconService.saveResult(videoFile, 1);
    this.exporting = false;
    if (status === 0) {
      WorksStore.setVideo(this.workId, videoFile);
      this.work = WorksStore.get(this.workId);
      promptAction.showToast({ message: '运镜视频已生成' });
    } else {
      promptAction.showToast({ message: '导出失败：重建会话已结束' });
    }
  }

  private async exportModel(): Promise<void> {
    if (this.work === null) {
      return;
    }
    const ctx = AppStorage.get<common.UIAbilityContext>('appContext');
    if (ctx === undefined) {
      return;
    }
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [`${this.work.name}.ply`];
      const uris: string[] = await new picker.DocumentViewPicker(ctx).save(options);
      if (uris.length === 0) {
        return;
      }
      let src: fileIo.File | null = null;
      let dst: fileIo.File | null = null;
      try {
        src = fileIo.openSync(this.work.modelFile, fileIo.OpenMode.READ_ONLY);
        dst = fileIo.openSync(uris[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        fileIo.copyFileSync(src.fd, dst.fd);
      } finally {
        if (dst !== null) {
          fileIo.closeSync(dst);
        }
        if (src !== null) {
          fileIo.closeSync(src);
        }
      }
      promptAction.showToast({ message: '模型文件已导出' });
    } catch (e) {
      promptAction.showToast({ message: '导出失败' });
    }
  }

  private deleteWork(): void {
    AlertDialog.show({
      title: '删除作品',
      message: '模型文件会一并删除，删了就没了。',
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '删除',
        fontColor: '#E84026',
        action: (): void => {
          WorksStore.remove(this.workId);
          const v: number = AppStorage.get<number>('worksVersion') ?? 0;
          AppStorage.setOrCreate('worksVersion', v + 1);
          router.back();
        }
      }
    });
  }

  build() {
    Column() {
      Row() {
        Button() {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(20)
            .fontColor([this.pal().text])
        }
        .width(40)
        .height(40)
        .borderRadius(20)
        .backgroundColor(this.pal().surfaceAlt)
        .onClick((): void => {
          router.back();
        })

        Column({ space: 2 }) {
          Text(this.work?.name ?? '作品')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Text('单指旋转 · 双指缩放')
            .fontSize(11)
            .fontColor(this.pal().textSub)
        }
        .alignItems(HorizontalAlign.Start)
        .margin({ left: 12 })

        Blank()
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: this.statusBarH + 8, bottom: 8 })

      Stack() {
        if (this.scene !== null) {
          Component3D({ scene: this.scene })
            .width('100%')
            .height('100%')
        }
        if (this.loadText !== '') {
          Text(this.loadText)
            .fontSize(14)
            .fontColor(this.pal().textSub)
        }
      }
      .width('100%')
      .layoutWeight(1)
      .backgroundColor(this.pal().surfaceAlt)
      .borderRadius(24)
      .margin({ left: 12, right: 12 })
      .clip(true)

      Row({ space: 10 }) {
        Button(this.exporting ? '导出中' : (this.work?.videoFile ? '视频已导出' : '运镜视频'))
          .layoutWeight(1)
          .height(48)
          .fontSize(14)
          .backgroundColor(this.pal().surfaceAlt)
          .fontColor(this.pal().text)
          .borderRadius(14)
          .enabled(!this.exporting)
          .onClick((): void => {
            this.exportVideo();
          })
        Button('导出模型')
          .layoutWeight(1)
          .height(48)
          .fontSize(14)
          .backgroundColor(this.pal().surfaceAlt)
          .fontColor(this.pal().text)
          .borderRadius(14)
          .onClick((): void => {
            this.exportModel();
          })
        Button('删除')
          .layoutWeight(1)
          .height(48)
          .fontSize(14)
          .backgroundColor(this.pal().surfaceAlt)
          .fontColor(this.pal().danger)
          .borderRadius(14)
          .onClick((): void => {
            this.deleteWork();
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 36 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.pal().bg)
  }
}
