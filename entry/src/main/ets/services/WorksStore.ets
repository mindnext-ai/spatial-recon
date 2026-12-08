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

  private static persist(): void {
    const file: fileIo.File = fileIo.openSync(
      WorksStore.indexPath(),
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
    );
    fileIo.writeSync(file.fd, JSON.stringify(WorksStore.items));
    fileIo.closeSync(file);
  }
}
