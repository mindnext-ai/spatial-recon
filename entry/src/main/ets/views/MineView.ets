import { deviceInfo } from '@kit.BasicServicesKit';
import { Palette, palette } from '../common/Theme';
import { WorksStore } from '../services/WorksStore';
import { ReconService } from '../services/ReconService';
import { SettingsStore } from '../services/SettingsStore';

/** 「我的」页：设备支持状态、作品统计、设置与应用信息。全部本地信息，不涉及账号。 */
@Component
export struct MineView {
  @StorageLink('sysDark') sysDark: boolean = false;
  @StorageLink('statusBarH') statusBarH: number = 38;
  @StorageLink('bgRun') bgRun: boolean = true;
  @StorageLink('worksVersion')
  @Watch('onWorksChanged')
  worksVersion: number = 0;
  @State supported: boolean = true;
  @State workCount: number = 0;
  @State totalSize: string = '0 MB';

  private pal(): Palette {
    return palette(this.sysDark);
  }

  aboutToAppear(): void {
    this.refresh();
  }

  onWorksChanged(): void {
    this.refresh();
  }

  private refresh(): void {
    this.supported = ReconService.isSupported();
    const items = WorksStore.list();
    this.workCount = items.length;
    // 按目录实际占用统计：裁剪模型(model_focus.ply)与运镜视频也算进去
    const bytes: number = WorksStore.diskUsageBytes();
    this.totalSize = `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }

  @Builder
  InfoRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(14)
        .fontColor(this.pal().text)
      Blank()
      Text(value)
        .fontSize(14)
        .fontColor(this.pal().textSub)
    }
    .width('100%')
    .padding({ top: 14, bottom: 14 })
  }

  build() {
    Column() {
      Column({ space: 4 }) {
        Text('我的')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pal().text)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 20, right: 20, top: this.statusBarH + 12, bottom: 10 })

      Column() {
        this.InfoRow('设备', `${deviceInfo.marketName} ${deviceInfo.productModel}`)
        Divider().color(this.pal().line)
        this.InfoRow('3D 重建', this.supported ? '本机支持' : '本机不支持')
        Divider().color(this.pal().line)
        this.InfoRow('作品数量', `${this.workCount} 个`)
        Divider().color(this.pal().line)
        this.InfoRow('模型占用', this.totalSize)
      }
      .width('100%')
      .padding({ left: 16, right: 16 })
      .backgroundColor(this.pal().surface)
      .borderRadius(18)
      .margin({ left: 16, right: 16, top: 8 })

      Column() {
        Row() {
          Column({ space: 2 }) {
            Text('后台运行')
              .fontSize(14)
              .fontColor(this.pal().text)
            Text('重建时切到后台或锁屏，任务继续完成')
              .fontSize(12)
              .fontColor(this.pal().textSub)
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Toggle({ type: ToggleType.Switch, isOn: this.bgRun })
            .selectedColor(this.pal().primary)
            .onChange((isOn: boolean): void => {
              SettingsStore.setBgRun(isOn);
            })
        }
        .width('100%')
        .padding({ top: 12, bottom: 12 })
      }
      .width('100%')
      .padding({ left: 16, right: 16 })
      .backgroundColor(this.pal().surface)
      .borderRadius(18)
      .margin({ left: 16, right: 16, top: 12 })

      Column() {
        this.InfoRow('重建引擎', 'Spatial Recon Kit · 3DGS')
        Divider().color(this.pal().line)
        this.InfoRow('数据处理', '全部在设备上完成，不上传')
        Divider().color(this.pal().line)
        this.InfoRow('版本', '1.0.0')
      }
      .width('100%')
      .padding({ left: 16, right: 16 })
      .backgroundColor(this.pal().surface)
      .borderRadius(18)
      .margin({ left: 16, right: 16, top: 12 })

      Blank()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.pal().bg)
  }
}
