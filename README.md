# GLBLook

**GLB 模型快速预览** · Interactive GLB previews for macOS Quick Look and QuickLook for Windows

在文件管理器里选中一个 `.glb` 文件，按空格键查看。拖动模型调整角度，滚动缩放，切换材质、原色、素模与线框，或使用柔光、暖光和轮廓光观察表面细节。

## 内嵌动画

含动作的模型会在预览窗口下方显示播放条。默认循环播放待机动作，若无待机动作则播放第一段。可以从菜单切换片段、暂停、拖动时间轴或选“初始姿态”。不带动作的模型保留静态预览。访达文件列表的缩略图使用单帧画面。

## 大文件预览

当前源码（macOS 1.3.0、Windows 1.2.0）按需读取 GLB 2.0 的场景、几何、内嵌贴图和选中动作的关键帧。静态几何与动画分别计算资源用量。文件须小于 4 GiB，场景描述 JSON 最多 64 MiB。两端会在贴图总像素过多时降低预览分辨率，原文件保持不变。几何复杂度仍有单独限制，详见各平台说明。

## 旧版下载

下列预发布包仍使用原先的文件和场景描述限制。需要动画或大文件支持时，请使用当前源码构建。

| 平台 | 安装包 | 说明 |
| --- | --- | --- |
| macOS 14+ · Apple Silicon | [GLBLook 1.1.0](https://github.com/su-night/GLBLook/releases/download/preview-1/GLBLook-macOS-arm64.zip) | 快速查看与缩略图扩展，临时签名，未经公证 |
| Windows · QuickLook 4.6.0 | [GLBLook 1.0.0 测试版](https://github.com/su-night/GLBLook/releases/download/preview-1/QuickLook.Plugin.GLBLook.qlplugin) | QuickLook 插件，需要 WebView2 和 WebGL 2 |

[预发布说明与 SHA-256 校验值](https://github.com/su-night/GLBLook/releases/tag/preview-1) · [构建与测试记录](https://github.com/su-night/GLBLook/actions/runs/52063013906)

## macOS

[macOS 源码与安装说明](macOS/README.md) · Swift、Metal、AppKit

需要支持 Metal 的 Mac、macOS 14 或更新版本以及带 macOS SDK 的 Xcode。

```sh
cd macOS
./build.sh
./install.sh
```

应用会安装到 `~/Applications/GLBLook.app`。访达的快速查看和缩略图扩展可独立工作，无需让应用常驻。构建脚本使用本机临时签名。

## Windows

[Windows 源码与安装说明](windows/README.md) · C#、WPF、WebView2、Three.js

Windows 测试版基于 [QuickLook for Windows](https://github.com/QL-Win/QuickLook) 4.6.0。运行 QuickLook 后，选中 `QuickLook.Plugin.GLBLook.qlplugin`，按空格键，点击 **Install**，然后重启 QuickLook。需要 WebView2 和 WebGL 2。

## 构建

[GitHub Actions](https://github.com/su-night/GLBLook/actions/workflows/build.yml) 在推送时构建和测试两个平台，只有手动触发工作流才上传安装包。macOS 版包含访达缩略图扩展，Windows 版仅提供 QuickLook 窗口内的预览。

## 模型与隐私

预览文件中的默认场景。建议使用带内嵌贴图的 GLB 2.0 文件。模型在本机读取，仓库不包含用户模型、贴图或测试预览图。两端使用不同的渲染器，材质和光照细节可能有差异。
