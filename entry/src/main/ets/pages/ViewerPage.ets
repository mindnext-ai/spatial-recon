import { router, promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { Scene, Camera, RenderingPipelineType, Quaternion } from '@kit.ArkGraphics3D';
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
 * Component3D 呈现；旋转/缩放由页面手势驱动模型节点（单指拖转、双指捏合、双击复位）。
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
  @State sceneOpt: SceneOptions | null = null;
  @State loadText: string = '模型加载中';
  @State exporting: boolean = false;
  private workId: string = '';
  private disappeared: boolean = false;
  private gsNode: spatialRender.GSNode | null = null;
  private yawDeg: number = 0;
  private pitchDeg: number = 0;
  private startYaw: number = 0;
  private startPitch: number = 0;
  private nodeScale: number = 1;
  private startScale: number = 1;

  private pal(): Palette {
    return palette(this.sysDark);
  }

  /** 轴角转四元数 */
  private axisQuat(ax: number, ay: number, az: number, deg: number): Quaternion {
    const half: number = deg * Math.PI / 360;
    const s: number = Math.sin(half);
    return { x: ax * s, y: ay * s, z: az * s, w: Math.cos(half) };
  }

  /** 四元数乘法 a*b */
  private quatMul(a: Quaternion, b: Quaternion): Quaternion {
    return {
      x: a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
      y: a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
      z: a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
      w: a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z
    };
  }

  /** 把累计的偏航/俯仰角写回模型节点 */
  private applyRotation(): void {
    if (this.gsNode === null) {
      return;
    }
    const qy = this.axisQuat(0, 1, 0, this.yawDeg);
    const qx = this.axisQuat(1, 0, 0, this.pitchDeg);
    const q = this.quatMul(qy, qx);
    this.gsNode.rotation = { x: q.x, y: q.y, z: q.z, w: q.w };
  }

  private applyScale(): void {
    if (this.gsNode === null) {
      return;
    }
    this.gsNode.scale = { x: this.nodeScale, y: this.nodeScale, z: this.nodeScale };
  }

  private resetView(): void {
    this.yawDeg = 0;
    this.pitchDeg = 0;
    this.nodeScale = 1;
    this.applyRotation();
    this.applyScale();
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
      // 文件先验：空文件/半截文件喂给 GS 插件会直接崩，先挡下来
      const stat = fileIo.statSync(work.modelFile);
      console.info(`[Viewer] model file size=${stat.size} path=${work.modelFile}`);
      if (stat.size <= 0) {
        this.loadText = '模型文件为空';
        return;
      }
      const renderContext = Scene.getDefaultRenderContext();
      if (renderContext === null) {
        this.loadText = '模型加载失败：渲染上下文不可用';
        return;
      }
      await renderContext.loadPlugin(spatialRender.GSPlugin.PLUGIN_ID);
      const scene: Scene = await Scene.load();
      if (this.disappeared) {
        scene.destroy();
        return;
      }
      try {
        this.gsNode = await spatialRender.GSPlugin.loadGSNode(scene, { uri: `file://${work.modelFile}`, offset: 0 }, scene.root);
      } catch (e1) {
        // file:// 形式不认时退回裸路径再试一次
        console.error(`[Viewer] loadGSNode file:// failed: ${JSON.stringify(e1)}`);
        this.gsNode = await spatialRender.GSPlugin.loadGSNode(scene, { uri: work.modelFile, offset: 0 }, scene.root);
      }
      const camera: Camera = await scene.getResourceFactory().createCamera(
        { name: 'gsCam', path: '//gsCam' }, { renderingPipeline: RenderingPipelineType.FORWARD });
      camera.enabled = true;
      camera.position = { x: 0, y: 0.2, z: 5 };
      if (this.disappeared) {
        scene.destroy();
        return;
      }
      this.scene = scene;
      this.sceneOpt = { scene: scene, modelType: ModelType.SURFACE } as SceneOptions;
      this.loadText = '';
    } catch (e) {
      console.error(`[Viewer] load failed: ${JSON.stringify(e)}`);
      this.loadText = '模型加载失败';
    }
  }

  aboutToDisappear(): void {
    this.disappeared = true;
    this.sceneOpt = null;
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
          Text('单指旋转 · 双指缩放 · 双击复位')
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
        if (this.sceneOpt !== null) {
          Component3D(this.sceneOpt)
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
      .gesture(
        GestureGroup(GestureMode.Parallel,
          PanGesture({ fingers: 1, direction: PanDirection.All })
            .onActionStart((): void => {
              this.startYaw = this.yawDeg;
              this.startPitch = this.pitchDeg;
            })
            .onActionUpdate((event: GestureEvent): void => {
              this.yawDeg = this.startYaw + event.offsetX * 0.25;
              let p: number = this.startPitch + event.offsetY * 0.25;
              if (p > 85) {
                p = 85;
              }
              if (p < -85) {
                p = -85;
              }
              this.pitchDeg = p;
              this.applyRotation();
            }),
          PinchGesture({ fingers: 2 })
            .onActionStart((): void => {
              this.startScale = this.nodeScale;
            })
            .onActionUpdate((event: GestureEvent): void => {
              let s: number = this.startScale * event.scale;
              if (s > 5) {
                s = 5;
              }
              if (s < 0.2) {
                s = 0.2;
              }
              this.nodeScale = s;
              this.applyScale();
            }),
          TapGesture({ count: 2, fingers: 1 })
            .onAction((): void => {
              this.resetView();
            })
        )
      )

      Row({ space: 10 }) {
        Button(this.exporting ? '导出中' : (this.work?.videoFile ? '视频已导出' : '运镜视频'))
          .layoutWeight(1)
          .height(48)
          .fontSize(14)
          .backgroundColor(this.pal().surfaceAlt)
          .fontColor(this.pal().text)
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
          .onClick((): void => {
            this.exportModel();
          })
        Button('删除')
          .layoutWeight(1)
          .height(48)
          .fontSize(14)
          .backgroundColor(this.pal().surfaceAlt)
          .fontColor(this.pal().danger)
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
