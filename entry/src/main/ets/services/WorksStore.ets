import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { WorkItem } from '../model/WorkItem';

/**
 * 作品库本地存储：索引 JSON + 每作品一个目录。
 * 只做本地文件，不联网、不上传。
 */
export class WorksStore {
  private static rootDir: string = '';
  private static items: WorkItem[] = [];

  static init(context: common.UIAbilityContext): void {
    WorksStore.rootDir = `${context.filesDir}/works`;
    if (!fileIo.accessSync(WorksStore.rootDir)) {
      fileIo.mkdirSync(WorksStore.rootDir);
    }
    WorksStore.reload();
  }

  private static indexPath(): string {
    return `${WorksStore.rootDir}/index.json`;
  }

  static reload(): void {
    try {
      if (fileIo.accessSync(WorksStore.indexPath())) {
        const text: string = fileIo.readTextSync(WorksStore.indexPath());
        WorksStore.items = JSON.parse(text) as WorkItem[];
      } else {
        WorksStore.items = [];
      }
    } catch (e) {
      // 索引损坏：先留档再清空，别让"作品全没了"变成无据可查
      try {
        const keep: string = `${WorksStore.rootDir}/index.corrupt.json`;
        if (fileIo.accessSync(keep)) {
          fileIo.unlinkSync(keep);
        }
        fileIo.renameSync(WorksStore.indexPath(), keep);
      } catch (eKeep) {
      }
      WorksStore.items = [];
    }
  }

  static list(): WorkItem[] {
    return [...WorksStore.items].sort((a: WorkItem, b: WorkItem) => b.createdAt - a.createdAt);
  }

  /** 为新作品建目录，返回目录路径；重建会话的 workPath 也用它 */
  static createWorkDir(id: string): string {
    const dir: string = `${WorksStore.rootDir}/${id}`;
    if (!fileIo.accessSync(dir)) {
      fileIo.mkdirSync(dir);
    }
    return dir;
  }

  static add(item: WorkItem): void {
    WorksStore.items.push(item);
    WorksStore.persist();
  }

  private static removeDirRecursive(dir: string): void {
    try {
      if (!fileIo.accessSync(dir)) {
        return;
      }
      const entries: string[] = fileIo.listFileSync(dir);
      for (const name of entries) {
        const child: string = `${dir}/${name}`;
        if (fileIo.statSync(child).isDirectory()) {
          WorksStore.removeDirRecursive(child);
        } else {
          fileIo.unlinkSync(child);
        }
      }
      fileIo.rmdirSync(dir);
    } catch (e) {
      // 清理失败不影响主流程
    }
  }

  static remove(id: string): void {
    WorksStore.items = WorksStore.items.filter((it: WorkItem) => it.id !== id);
    WorksStore.persist();
    WorksStore.removeDirRecursive(`${WorksStore.rootDir}/${id}`);
  }

  /** 运镜视频导出后回填路径 */
  static setVideo(id: string, videoFile: string): void {
    const item: WorkItem | undefined = WorksStore.items.find((it: WorkItem) => it.id === id);
    if (item !== undefined) {
      item.videoFile = videoFile;
      WorksStore.persist();
    }
  }

  static get(id: string): WorkItem | null {
    const found: WorkItem | undefined = WorksStore.items.find((it: WorkItem) => it.id === id);
    return found ?? null;
  }

  /** 作品目录实际磁盘占用：含查看时生成的裁剪模型、元数据与运镜视频 */
  static diskUsageBytes(): number {
    let total: number = 0;
    for (const it of WorksStore.items) {
      const dir: string = `${WorksStore.rootDir}/${it.id}`;
      try {
        for (const name of fileIo.listFileSync(dir)) {
          total += fileIo.statSync(`${dir}/${name}`).size;
        }
      } catch (e) {
        // 目录已被删掉，跳过
      }
    }
    return total;
  }

  /**
   * 原子写索引：先写同目录临时文件并落盘，再改名覆盖。
   * 掉电/被杀最多丢这一次改动，不会留下半截 JSON 把整个作品库读废。
   */
  private static persist(): void {
    const target: string = WorksStore.indexPath();
    const tmp: string = `${target}.tmp`;
    const file: fileIo.File = fileIo.openSync(
      tmp,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
    );
    try {
      fileIo.writeSync(file.fd, JSON.stringify(WorksStore.items));
      try {
        fileIo.fsyncSync(file.fd);
      } catch (eSync) {
        // 某些实现不支持 fsync，退化为普通写
      }
    } finally {
      fileIo.closeSync(file);
    }
    fileIo.renameSync(tmp, target);
  }
}
