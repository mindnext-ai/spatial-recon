import { router, promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { Scene, Camera, RenderingPipelineType, Quaternion, EnvironmentBackgroundType } from '@kit.ArkGraphics3D';
import { spatialRender } from '@kit.SpatialReconKit';
import { Palette, palette } from '../common/Theme';
import { WorkItem } from '../model/WorkItem';
import { WorksStore } from '../services/WorksStore';
import { ReconService } from '../services/ReconService';

interface ViewerParams {
  id: string;
}

/** PLY 二进制布局（解析头部得到） */
interface PlyLayout {
  count: number;
  stride: number;
  headerLen: number;
  xOff: number;
  yOff: number;
  zOff: number;
  opOff: number;
  posDouble: boolean;
}

/** 主体聚焦结果：裁剪后的文件 + 主体中心 + 包围半径 */
interface ModelFocus {
  path: string;
  cx: number;
  cy: number;
  cz: number;
  radius: number;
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

  /** PLY 标量类型字节数 */
  private plyTypeSize(t: string): number {
    if (t === 'char' || t === 'uchar' || t === 'int8' || t === 'uint8') {
      return 1;
    }
    if (t === 'short' || t === 'ushort' || t === 'int16' || t === 'uint16') {
      return 2;
    }
    if (t === 'double' || t === 'float64') {
      return 8;
    }
    return 4;
  }

  /**
   * 主体聚焦预处理：解析 PLY 顶点，以坐标中位数为中心，
   * 只保留 85% 分位半径内（且不透明度达标）的高斯点，写出裁剪版并缓存。
   * 任何异常都回退原文件、零偏移，绝不阻断查看。
   */
  private async prepareFocusedModel(work: WorkItem): Promise<ModelFocus> {
    const fallback: ModelFocus = { path: work.modelFile, cx: 0, cy: 0, cz: 0, radius: 0 };
    try {
      const dir: string = work.modelFile.substring(0, work.modelFile.lastIndexOf('/'));
      const cropPath: string = `${dir}/model_focus.ply`;
      const metaPath: string = `${dir}/model_focus.json`;
      const srcSize: number = fileIo.statSync(work.modelFile).size;
      if (fileIo.accessSync(cropPath) && fileIo.accessSync(metaPath)) {
        const metaText: string = await fileIo.readText(metaPath);
        const meta = JSON.parse(metaText) as Record<string, number>;
        if (meta.radius > 0 && meta.srcSize === srcSize) {
          return { path: cropPath, cx: meta.cx, cy: meta.cy, cz: meta.cz, radius: meta.radius };
        }
      }
      const file = fileIo.openSync(work.modelFile, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(srcSize);
      fileIo.readSync(file.fd, buf);
      fileIo.closeSync(file);
      const bytes: Uint8Array = new Uint8Array(buf);
      // 头部是 ASCII，扫到 end_header 为止
      let headerEnd: number = -1;
      const scanLimit: number = Math.min(bytes.length, 8192);
      for (let i = 0; i + 10 < scanLimit; i++) {
        if (bytes[i] === 101 && bytes[i + 1] === 110 && bytes[i + 2] === 100 && bytes[i + 3] === 95 &&
          bytes[i + 4] === 104 && bytes[i + 5] === 101 && bytes[i + 6] === 97 && bytes[i + 7] === 100 &&
          bytes[i + 8] === 101 && bytes[i + 9] === 114) {
          headerEnd = i + 10;
          if (headerEnd < bytes.length && bytes[headerEnd] === 13) {
            headerEnd++;
          }
          if (headerEnd < bytes.length && bytes[headerEnd] === 10) {
            headerEnd++;
          }
          break;
        }
      }
      if (headerEnd < 0) {
        return fallback;
      }
      let headerText: string = '';
      for (let i = 0; i < headerEnd; i++) {
        headerText += String.fromCharCode(bytes[i]);
      }
      if (!headerText.includes('binary_little_endian')) {
        return fallback;
      }
      const layout: PlyLayout = { count: 0, stride: 0, headerLen: headerEnd, xOff: -1, yOff: -1, zOff: -1, opOff: -1, posDouble: false };
      let inVertex: boolean = false;
      const lines: string[] = headerText.split('\n');
      for (const rawLine of lines) {
        const line: string = rawLine.trim();
        if (line.startsWith('element ')) {
          inVertex = line.startsWith('element vertex ');
          if (inVertex) {
            layout.count = parseInt(line.substring('element vertex '.length));
          }
        } else if (inVertex && line.startsWith('property ')) {
          const parts: string[] = line.split(/\s+/);
          if (parts.length >= 3 && parts[1] !== 'list') {
            const t: string = parts[1];
            const name: string = parts[2];
            if (name === 'x') {
              layout.xOff = layout.stride;
              layout.posDouble = (t === 'double' || t === 'float64');
            } else if (name === 'y') {
              layout.yOff = layout.stride;
            } else if (name === 'z') {
              layout.zOff = layout.stride;
            } else if (name === 'opacity') {
              layout.opOff = layout.stride;
            }
            layout.stride += this.plyTypeSize(t);
          }
        }
      }
      if (layout.count <= 0 || layout.stride <= 0 || layout.xOff < 0 || layout.yOff < 0 || layout.zOff < 0) {
        return fallback;
      }
      const view: DataView = new DataView(buf);
      const n: number = layout.count;
      const xs: number[] = new Array<number>(n);
      const ys: number[] = new Array<number>(n);
      const zs: number[] = new Array<number>(n);
      for (let i = 0; i < n; i++) {
        const base: number = layout.headerLen + i * layout.stride;
        if (layout.posDouble) {
          xs[i] = view.getFloat64(base + layout.xOff, true);
          ys[i] = view.getFloat64(base + layout.yOff, true);
          zs[i] = view.getFloat64(base + layout.zOff, true);
        } else {
          xs[i] = view.getFloat32(base + layout.xOff, true);
          ys[i] = view.getFloat32(base + layout.yOff, true);
          zs[i] = view.getFloat32(base + layout.zOff, true);
        }
      }
      const median = (arr: number[]): number => {
        const sorted: number[] = [...arr].sort((a: number, b: number): number => a - b);
        return sorted[Math.floor(sorted.length / 2)];
      };
      const cx: number = median(xs);
      const cy: number = median(ys);
      const cz: number = median(zs);
      const dists: number[] = new Array<number>(n);
      for (let i = 0; i < n; i++) {
        const dx: number = xs[i] - cx;
        const dy: number = ys[i] - cy;
        const dz: number = zs[i] - cz;
        dists[i] = Math.sqrt(dx * dx + dy * dy + dz * dz);
      }
      const sortedDists: number[] = [...dists].sort((a: number, b: number): number => a - b);
      const radius: number = sortedDists[Math.floor(sortedDists.length * 0.85)];
      if (radius <= 0) {
        return fallback;
      }
      const keep: boolean[] = new Array<boolean>(n);
      let keepCount: number = 0;
      for (let i = 0; i < n; i++) {
        let ok: boolean = dists[i] <= radius;
        if (ok && layout.opOff >= 0) {
          const base: number = layout.headerLen + i * layout.stride;
          const op: number = view.getFloat32(base + layout.opOff, true);
          if (op < -3.0) {
            ok = false;
          }
        }
        keep[i] = ok;
        if (ok) {
          keepCount++;
        }
      }
      if (keepCount < 1000) {
        return fallback;
      }
      const newHeader: string = headerText.replace(/element vertex \d+/, `element vertex ${keepCount}`);
      const outBuf: ArrayBuffer = new ArrayBuffer(newHeader.length + keepCount * layout.stride);
      const out: Uint8Array = new Uint8Array(outBuf);
      for (let i = 0; i < newHeader.length; i++) {
        out[i] = newHeader.charCodeAt(i);
      }
      let dst: number = newHeader.length;
      for (let i = 0; i < n; i++) {
        if (keep[i]) {
          const src: number = layout.headerLen + i * layout.stride;
          for (let k = 0; k < layout.stride; k++) {
            out[dst + k] = bytes[src + k];
          }
          dst += layout.stride;
        }
      }
      const outFile = fileIo.openSync(cropPath, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(outFile.fd, outBuf);
      fileIo.closeSync(outFile);
      const metaFile = fileIo.openSync(metaPath, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(metaFile.fd, JSON.stringify({ cx: cx, cy: cy, cz: cz, radius: radius, srcSize: srcSize }));
      fileIo.closeSync(metaFile);
      console.info(`[Viewer] focus crop: kept ${keepCount}/${n}, radius=${radius.toFixed(3)}`);
      return { path: cropPath, cx: cx, cy: cy, cz: cz, radius: radius };
    } catch (e) {
      console.error(`[Viewer] focus prepare failed, fallback: ${JSON.stringify(e)}`);
      return fallback;
    }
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
      const focus: ModelFocus = await this.prepareFocusedModel(work);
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
        // 场景背景设为无，露出页面深色底，主体更突出
        scene.environment.backgroundType = EnvironmentBackgroundType.BACKGROUND_NONE;
      } catch (e0) {
        // 背景设置失败不影响加载
      }
      try {
        this.gsNode = await spatialRender.GSPlugin.loadGSNode(scene, { uri: `file://${focus.path}`, offset: 0 }, scene.root);
      } catch (e1) {
        // file:// 形式不认时退回裸路径再试一次
        console.error(`[Viewer] loadGSNode file:// failed: ${JSON.stringify(e1)}`);
        this.gsNode = await spatialRender.GSPlugin.loadGSNode(scene, { uri: focus.path, offset: 0 }, scene.root);
      }
      if (focus.radius > 0 && this.gsNode !== null) {
        // 把主体中心移到坐标原点：旋转轴心和画面中心都对准主体
        this.gsNode.position = { x: -focus.cx, y: -focus.cy, z: -focus.cz };
      }
      const camera: Camera = await scene.getResourceFactory().createCamera(
        { name: 'gsCam', path: '//gsCam' }, { renderingPipeline: RenderingPipelineType.FORWARD });
      camera.enabled = true;
      let camZ: number = 5;
      if (focus.radius > 0 && camera.fov > 0) {
        camZ = focus.radius / Math.tan(camera.fov * Math.PI / 360) * 1.15;
        if (camZ < 0.8) {
          camZ = 0.8;
        }
        if (camZ > 8) {
          camZ = 8;
        }
      }
      camera.position = { x: 0, y: 0.2, z: camZ };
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
            .fontColor('#C7D2E4')
        }
      }
      .width('100%')
      .layoutWeight(1)
      .backgroundColor('#0D1320')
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
