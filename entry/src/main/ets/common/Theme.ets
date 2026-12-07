import { uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hdsMaterial } from '@kit.UIDesignKit';

/**
 * 全局设计令牌：蓝白（浅色）/ 蓝黑（深色），不使用离散（弥散）渐变。
 * 材质适配走官方 Spatialization 示例的 MaterialUtil 口径：API 26 且设备
 * 支持 HDS 系统材质时用 ImmersiveMaterial 沉浸材质，否则降级为普通
 * 背景色 + BlurStyle 模糊，保证旧设备观感不塌。
 */

export interface Palette {
  /** 页面底色 */
  bg: string;
  /** 卡片/面板底色 */
  surface: string;
  /** 次级填充（浅蓝灰） */
  surfaceAlt: string;
  /** 品牌主色 */
  primary: string;
  /** 主色浅填充（选中态底） */
  primarySoft: string;
  /** 主文本 */
  text: string;
  /** 次文本 */
  textSub: string;
  /** 分隔线 */
  line: string;
  /** 成功/完成 */
  ok: string;
  /** 警告/危险 */
  danger: string;
  /** 深色取景界面上的文本（采集页恒为深底） */
  onCamera: string;
}

const LIGHT: Palette = {
  bg: '#F4F7FE',
  surface: '#FFFFFF',
  surfaceAlt: '#EAF1FE',
  primary: '#0A59F7',
  primarySoft: '#DCE9FF',
  text: '#14264C',
  textSub: '#5B6B8C',
  line: '#D9E4F7',
  ok: '#00A870',
  danger: '#E84026',
  onCamera: '#FFFFFF'
};

const DARK: Palette = {
  bg: '#04070F',
  surface: '#0B1526',
  surfaceAlt: '#12203A',
  primary: '#4C8DFF',
  primarySoft: '#16305C',
  text: '#E8F0FE',
  textSub: '#8CA3C7',
  line: '#1D2F4D',
  ok: '#2ED3A3',
  danger: '#FF6B57',
  onCamera: '#FFFFFF'
};

export function palette(dark: boolean): Palette {
  return dark ? DARK : LIGHT;
}

/** 设备是否支持 HDS 沉浸系统材质（与官方示例同口径判定） */
export function materialSupported(): boolean {
  return deviceInfo.apiAvailable('26.0.0') && hdsMaterial.getSystemMaterialTypes().length > 0;
}

interface ModifierOptions {
  modifier: CommonModifier;
  backgroundColor?: ResourceColor;
  materialColor?: ResourceColor;
  backgroundBlurStyle?: BlurStyle;
}

/**
 * 沉浸材质 Modifier 工厂（适配自官方 Spatialization 示例 MaterialUtil）：
 * 支持时挂 ImmersiveMaterial（ULTRA_THIN + interactive 光感），
 * 不支持时回退背景色/模糊。
 */
export class AppMaterial {
  public static getMaterialModifier(options: ModifierOptions): CommonModifier {
    if (materialSupported()) {
      const materialOptions: uiMaterial.ImmersiveOptions = {
        style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
        interactive: true,
        lightEffect: { color: undefined }
      };
      if (options.materialColor) {
        materialOptions.materialColor = options.materialColor;
      }
      options.modifier.systemMaterial(new uiMaterial.ImmersiveMaterial(materialOptions));
    } else {
      if (options.backgroundColor) {
        options.modifier.backgroundColor(options.backgroundColor);
      }
      if (options.backgroundBlurStyle) {
        options.modifier.backgroundBlurStyle(options.backgroundBlurStyle);
      }
    }
    return options.modifier;
  }
}
