import { router } from '@kit.ArkUI';
import { Palette, palette } from '../common/Theme';
import { WorkItem } from '../model/WorkItem';
import { WorksStore } from '../services/WorksStore';
import { ReconService } from '../services/ReconService';

/**
 * 首页作品列表：官方 WaterFlow 瀑布流（两列不等高），
 * 结构对齐官方 Spatialization 示例的 WaterFlowView（WaterFlowSections 分段）。
 * 封面暂为蓝色系占位块（按作品 seed 取色），真封面截图后续版本接入。
 */
@Component
export struct WorksFlowView {
  @StorageLink('sysDark') sysDark: boolean = false;
  @StorageLink('statusBarH') statusBarH: number = 38;
  @StorageLink('worksVersion')
  @Watch('onWorksChanged')
  worksVersion: number = 0;
  @State items: WorkItem[] = [];
  @State supported: boolean = true;
  private sections: WaterFlowSections = new WaterFlowSections();

  private pal(): Palette {
    return palette(this.sysDark);
  }

  aboutToAppear(): void {
    this.supported = ReconService.isSupported();
    this.reload();
  }

  onWorksChanged(): void {
    this.reload();
  }

  private reload(): void {
    this.items = WorksStore.list();
    const section: SectionOptions = {
      itemsCount: this.items.length,
      crossCount: 2,
      columnsGap: 12,
      rowsGap: 12,
      margin: { left: 16, right: 16, top: 4, bottom: 130 }
    };
    if (this.sections.length() === 0) {
      this.sections.splice(0, 0, [section]);
    } else {
      this.sections.update(0, section);
    }
  }

  private coverColor(seed: number): string {
    const colors: string[] = ['#BFD7FF', '#9CC2FF', '#7FA8F5', '#CFE3FF', '#A8CBFA', '#8FB4F0'];
    return colors[seed % colors.length];
  }

  private cardHeight(seed: number): number {
    const heights: number[] = [176, 216, 192, 232];
    return heights[seed % heights.length];
  }

  private sizeText(bytes: number): string {
    if (bytes <= 0) {
      return '';
    }
    return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }

  private dateText(ts: number): string {
    const d: Date = new Date(ts);
    return `${d.getMonth() + 1}月${d.getDate()}日`;
  }

  @Builder
  WorkCard(item: WorkItem) {
    Stack({ alignContent: Alignment.BottomStart }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.coverColor(item.coverSeed))
      // 占位封面装饰：错落的圆与方，模拟模型轮廓
      Circle()
        .width(120)
        .height(120)
        .fill('#FFFFFF')
        .opacity(0.18)
        .position({ x: '52%', y: '12%' })
      Column()
        .width(64)
        .height(64)
        .borderRadius(14)
        .backgroundColor('#FFFFFF')
        .opacity(0.22)
        .rotate({ angle: 24 })
        .position({ x: '18%', y: '30%' })
      Row() {
        Text('3D')
          .fontSize(10)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .backgroundColor('#0A59F7')
          .borderRadius(6)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .padding({ right: 10, top: 10 })
      .alignSelf(ItemAlign.Start)

      Column({ space: 2 }) {
        Text(item.name)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(`${this.dateText(item.createdAt)}${this.sizeText(item.sizeBytes) ? ' · ' + this.sizeText(item.sizeBytes) : ''}`)
          .fontSize(11)
          .fontColor(this.pal().textSub)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 10, right: 10, bottom: 10, top: 8 })
      .backgroundColor(this.pal().surface)
    }
    .width('100%')
    .height(this.cardHeight(item.coverSeed))
    .borderRadius(18)
    .clip(true)
    .backgroundColor(this.pal().surface)
    .onClick((): void => {
      router.pushUrl({ url: 'pages/ViewerPage', params: { id: item.id } });
    })
  }

  build() {
    Column() {
      // 标题区
      Column({ space: 4 }) {
        Text('空间重建')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pal().text)
        Text('环绕拍摄，设备上生成 3D 模型')
          .fontSize(13)
          .fontColor(this.pal().textSub)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 20, right: 20, top: this.statusBarH + 12, bottom: 10 })

      if (!this.supported) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
            .fontSize(16)
            .fontColor([this.pal().danger])
          Text('当前设备不支持 3D 重建（需要麒麟 9020 及后续芯片）')
            .fontSize(12)
            .fontColor(this.pal().danger)
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 6, bottom: 6 })
      }

      if (this.items.length === 0) {
        Column({ space: 10 }) {
          Text('3D')
            .fontSize(44)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().primarySoft)
          Text('还没有作品')
            .fontSize(15)
            .fontColor(this.pal().text)
          Text('点悬浮的 +，环绕物体拍一圈')
            .fontSize(12)
            .fontColor(this.pal().textSub)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        WaterFlow({ sections: this.sections }) {
          ForEach(this.items, (item: WorkItem): void => {
            FlowItem() {
              this.WorkCard(item)
            }
          }, (item: WorkItem): string => item.id)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.pal().bg)
  }
}
