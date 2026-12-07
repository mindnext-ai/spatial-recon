# 空间重建（SpatialRecon）

鸿蒙原生 3D 空间重建应用：环绕物体拍一圈，端侧重建出 3D 高斯模型，当场查看。

- 包名：com.littletech.spatialrecon
- 技术链：AR Engine 采集 → Spatial Recon Kit 端侧 3DGS 重建（NDK）→ ArkGraphics 3D / GSPlugin 渲染 PLY
- 界面：HDS 沉浸光感浮动页签、智感握姿创建钮、WaterFlow 作品流；蓝白（浅色）/ 蓝黑（深色）
- 设备要求：麒麟 9020 / 9030 系列及后续芯片、HarmonyOS NEXT 真机（重建能力仅端侧）

## 开发流程

规范化开发，一律走 GitHub：

1. 开 Issue 描述需求或问题
2. 从 main 切分支：`feat/<简述>` 或 `fix/<简述>`
3. 提交 PR 关联 Issue（`Closes #n`）
4. 审查通过后合并到 main，Issue 自动关闭

本地构建用 DevEco Studio / 命令行工具链打开本目录即可；oh_modules 与 build 产物不入库。
