/** 采集统计：已推帧数、环绕覆盖率（0~1）、跟踪状态（0 未跟踪 / 1 跟踪中 / 2 受限） */
export interface CaptureStats {
  framesPushed: number;
  coverage: number;
  tracking: number;
}

/** 重建/保存进度：progress 0~1，stage 对应 HMS_SpatialReconStage（0 INIT / 1 BUILDING / 2 PAUSED / 3 FINISHED / 4 SAVING / 5 UNKNOWN） */
export interface ProgressInfo {
  progress: number;
  stage: number;
}

/** 设备是否支持 3DGS 重建：0 支持，801 不支持，其余为错误码 */
export const isSupported: () => number;
/** 创建重建会话（全局单会话），workPath 须为已存在的应用沙箱目录 */
export const createSession: (workPath: string) => number;
/** 启动 AR 采集：创建 AR 会话并开始推帧（帧在 StartSession 前推入） */
export const startCapture: () => number;
/** 停止采集（AR 会话销毁，推帧结束） */
export const stopCapture: () => number;
export const getCaptureStats: () => CaptureStats;
/** 开始重建并自动保存 PLY 到 modelFile，完成时 Promise resolve 最终状态码（0 成功） */
export const startRebuild: (modelFile: string) => Promise<number>;
export const getProgress: () => ProgressInfo;
export const pauseSession: () => number;
export const resumeSession: () => number;
/** 运行模式：0 前台 / 1 后台 */
export const setRunningMode: (mode: number) => number;
/** 重建完成后另行保存：format 0 PLY / 1 MP4（运镜视频） */
export const saveResult: (modelFile: string, format: number) => Promise<number>;
export const destroySession: () => number;
