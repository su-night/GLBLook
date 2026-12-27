# GLBLook for Windows

为 [QuickLook for Windows](https://github.com/QL-Win/QuickLook) 提供二进制 glTF 2.0 模型的交互预览。在资源管理器里选中 `.glb` 文件，按空格键查看。

## 安装

1. 安装并启动 [QuickLook](https://github.com/QL-Win/QuickLook/releases)。插件使用 4.6.0 的 SDK。系统需要支持 WebGL 2 的显卡环境和 [Microsoft Edge WebView2 Evergreen Runtime](https://developer.microsoft.com/microsoft-edge/webview2/)。
2. 找到 `QuickLook.Plugin.GLBLook.qlplugin`。若下载的是 GitHub Actions 的 ZIP 构建产物，请先解压外层 ZIP，保留 `.qlplugin` 文件原样。
3. 选中插件文件，按空格键，点击 **Install**，重启 QuickLook。若另一个插件也接管 GLB，请检查是否需要停用它。

这个插件仅提供 QuickLook 内的模型预览。Windows 资源管理器的缩略图需要单独的系统扩展。

## 操作

拖动旋转，滚动缩放，按住 Shift 拖动平移，双击复位。底部工具栏支持固定角度旋转、背景切换、模型信息和缩放。切换到原色或线框会停用光照。材质与素模模式可选柔光、暖光和轮廓光。

## 本地构建

需要 Node.js 24、npm 和 .NET 10 SDK。进入本目录，依次执行以下命令。

```sh
cd viewer
npm ci
npm test
npm run build
cd ..
dotnet restore QuickLook.Plugin.GLBLook.csproj --locked-mode
dotnet build QuickLook.Plugin.GLBLook.csproj -c Release --no-restore -p:PackageQuickLook=true
```

产物为 `dist/QuickLook.Plugin.GLBLook.qlplugin`。插件以 .NET Framework 4.6.2 为目标，使用 AnyCPU，包内含 x86、x64 和 ARM64 的 WebView2 加载器。QuickLook.Common 由宿主提供。加载器的架构覆盖范围不等同于实际设备验证范围。

在有桌面环境的 Windows 上可用以下命令测试构建出的插件。测试程序解压本地安装包，用 QuickLook SDK 创建预览上下文，并在独立 WPF 窗口中验证合成三角形的加载。无需注册插件或提供模型。实际资源管理器快捷键仍需在 QuickLook 宿主中验证。

```powershell
dotnet restore tests/Smoke.csproj --locked-mode
dotnet build tests/Smoke.csproj -c Release --no-restore
./tests/bin/Release/net462/Smoke.exe
```

## 渲染与限制

- C# 宿主在后台读取单个本地模型，分段传给 WebView2。Three.js 与脚本编译进本地页面，预览不依赖 CDN。不会把模型所在的文件夹映射给页面。
- 支持带内嵌 PNG、JPEG 或 WebP 的 GLB 文件和默认骨骼姿态。暂不播放动画，不支持外部资源、稀疏访问器、Draco、meshopt、KTX2 和 GPU 实例化。贴图和透明度可能与原创作工具存在差异。
- 预览上限为 256 MiB 文件、8 MiB JSON、150 万顶点、200 万三角形，单张贴图边长最多 8192 像素，贴图合计最多 67,108,864 像素。
- 依赖 [QuickLook.Common](https://www.nuget.org/packages/QuickLook.Common/4.6.0)、[WebView2](https://www.nuget.org/packages/Microsoft.Web.WebView2/1.0.4078.44) 和 [Three.js](https://github.com/mrdoob/three.js)。构建使用 [esbuild](https://esbuild.github.io/)。随包再分发的依赖声明位于插件内的 `licenses` 目录。
