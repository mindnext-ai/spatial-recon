/**
 * 一个重建作品的元数据。模型与视频都存应用沙箱：
 * filesDir/works/<id>/model.ply、tour.mp4；索引在 works/index.json。
 */
export interface WorkItem {
  id: string;
  name: string;
  createdAt: number;
  /** PLY 绝对路径 */
  modelFile: string;
  /** MP4 运镜视频绝对路径，未导出时为空串 */
  videoFile: string;
  /** 封面占位色种子（真封面截图在后续版本接入） */
  coverSeed: number;
  /** 模型文件大小（字节），未知为 0 */
  sizeBytes: number;
  /** 采集帧数 */
  frames: number;
}
