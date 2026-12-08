# 空间重建（SpatialRecon）

鸿蒙原生 3D 空间重建应用：环绕物体拍一圈，端侧重建出 3D 高斯模型，当场查看。

- 包名：com.littletech.spatialrecon
- 技术链：AR Engine 采集 → Spatial Recon Kit 端侧 3DGS 重建（NDK）→ ArkGraphics 3D / GSPlugin 渲染 PLY
- 界面：HDS 沉浸光感浮动页签、智感握姿创建钮、WaterFlow 作品流；蓝白（浅色）/ 蓝黑（深色）
- 设备要求：麒麟 9020 / 9030 系列及后续芯片、HarmonyOS NEXT 真机（重建能力仅端侧）

## 分支与合并全景

![分支与合并全景](https://graph.mindnext.cn/graph/mindnext-ai/spatial-recon.svg)

> 图由自托管的 git-graph-service 按仓库最新提交实时生成；GitHub 图片代理有约 5 分钟缓存，合并新 PR 后稍候即自动更新。

## 开发流程

规范化开发，一律走 GitHub：

1. 开 Issue 描述需求或问题
2. 从 main 切分支：`feat/<简述>` 或 `fix/<简述>`
3. 提交 PR 关联 Issue（`Closes #n`）
4. 审查通过后合并到 main，Issue 自动关闭

本地构建用 DevEco Studio / 命令行工具链打开本目录即可；oh_modules 与 build 产物不入库。

构建注意：

- **不要给 `build-profile.json5` 配 `compileSdkVersion`**。它一旦钉死版本，换一个
  DevEco 就会报 `00303313 Configuration Error`（本仓库曾钉 26.0.0，在 26.0.1 上直接编不过）。
  官方模板已不设置该字段，用 IDE 内置 SDK 即可，`compatibleSdkVersion`/`targetSdkVersion`
  照常写。
- hvigor 不接受含非 ASCII 字符的项目路径。若仓库所在的磁盘目录带中文（例如
  `...\软件\...`），命令行构建会报 `Invalid project path`；请复制到纯 ASCII 路径再构建。
- 打包（`PackageHap`）需要 Java；用 DevEco 自带的 `tools\hvigor\bin\hvigorw.bat`
  即可，它会自行解析 JDK，不必手动配 `JAVA_HOME`。

## 持续集成（PR 检查）

`.github/workflows/ci.yml` 分两个 job：

- **工程契约校验**（`ubuntu-latest`，托管 runner，秒级）：跑 `tools/ci/verify.py`，
  做 10 组不依赖鸿蒙 SDK 的静态检查——
  资源引用断链、页面注册与路由目标、原生桥三方契约
  （`napi_init.cpp` 导出 ↔ `Index.d.ts` ↔ ArkTS 调用 ↔ CMake 链接）、
  清单一致性（bundleName / 版本号 / 权限 / 后台模式 / ABI）、
  AppStorage 键是否声明、相对 import 可解析、行尾编码、密钥与构建产物误入库、
  workflow 脚本引用。失败会在 PR 上以行内注解标出文件与行号，并写入 Job Summary。
  `tools/ci/test_verify.py` 用 13 个变异用例保证校验器本身不会「永远绿」。
- **真机构建**（自托管，默认跳过）：真实 `assembleHap` 需要 DevEco Studio 与鸿蒙 SDK，
  GitHub 托管 runner 不具备，因此只在自建 runner 上跑。启用方法：
  1. 在装有 DevEco 的 Windows 机器上注册 self-hosted runner，打 `harmonyos`、`windows`
     标签，并把 DevEco 安装目录配到环境变量 `DEVECO_HOME`；
  2. 仓库 Settings → Secrets and variables → Actions → Variables 新增
     `HOS_SELFHOSTED = true`。
  未设置该变量时该 job 显示为 skipped，不阻塞 PR（且只对同仓库分支生效，防止 fork PR
  在自托管机器上执行任意代码）。26.x 的 DevEco 模板不再生成项目级 `hvigorw` 包装脚本，
  所以 job 直接调 `%DEVECO_HOME%\tools\hvigor\bin\hvigorw.bat`，它自带 JDK 解析。

本地自检：

```bash
python3 tools/ci/verify.py          # 只跑契约校验
python3 tools/ci/test_verify.py     # 校验器自测
```

仓库统一 LF 行尾（见 `.gitattributes`），Windows 下也请保持 LF，否则会出现整文件假 diff。

