import recon from 'librecon.so';

/**
 * Spatial Recon Kit 的 ArkTS 封装：底层是 cpp 桥（librecon.so），
 * 对齐官方 NDK 生命周期：IsSupport → CreateSession → 推帧（采集）
 * → StartSession（重建+存 PLY）→ GetProgress 轮询 → DestroySession。
 * 全局单会话：同一时刻只允许一个重建任务。
 */

export const RECON_OK: number = 0;
export const RECON_NOT_SUPPORTED: number = 801;

export interface CaptureStats {
  framesPushed: number;
  coverage: number;
  tracking: number;
}

export interface ProgressInfo {
  progress: number;
  stage: number;
}

/** stage 数值 → 中文名（HMS_SpatialReconStage） */
export function stageName(stage: number): string {
  switch (stage) {
    case 0:
      return '准备中';
    case 1:
      return '重建中';
    case 2:
      return '已暂停';
    case 3:
      return '已完成';
    case 4:
      return '保存中';
    default:
      return '处理中';
  }
}

export class ReconService {
  private static sessionAlive: boolean = false;
  private static capturing: boolean = false;

  static isSupported(): boolean {
    return recon.isSupported() === RECON_OK;
  }

  /** 创建会话；workPath 必须是已存在的目录（作品目录） */
  static createSession(workPath: string): number {
    const code: number = recon.createSession(workPath);
    ReconService.sessionAlive = code === RECON_OK;
    return code;
  }

  static startCapture(): number {
    const code: number = recon.startCapture();
    ReconService.capturing = code === RECON_OK;
    return code;
  }

  static stopCapture(): void {
    if (ReconService.capturing) {
      recon.stopCapture();
      ReconService.capturing = false;
    }
  }

  static captureStats(): CaptureStats {
    return recon.getCaptureStats();
  }

  /** 开始重建并自动存 PLY；Promise resolve 最终状态码（0 成功） */
  static startRebuild(modelFile: string): Promise<number> {
    return recon.startRebuild(modelFile);
  }

  static progress(): ProgressInfo {
    return recon.getProgress();
  }

  static pause(): number {
    return recon.pauseSession();
  }

  static resume(): number {
    return recon.resumeSession();
  }

  static setRunningMode(background: boolean): number {
    return recon.setRunningMode(background ? 1 : 0);
  }

  /** 另存一份（运镜视频 format=1 / 再存 PLY format=0） */
  static saveResult(modelFile: string, format: number): Promise<number> {
    return recon.saveResult(modelFile, format);
  }

  static destroySession(): void {
    ReconService.stopCapture();
    if (ReconService.sessionAlive) {
      recon.destroySession();
      ReconService.sessionAlive = false;
    }
  }

  static hasSession(): boolean {
    return ReconService.sessionAlive;
  }
}
