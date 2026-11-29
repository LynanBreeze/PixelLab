# PixelLab

[English](README.md) | [简体中文](README.zh-CN.md)

PixelLab 是一款原生 macOS RAW 与 HDR 照片调色应用。导入文件夹、选片、调色，再导出在苹果设备、安卓手机和微信里都能正确显示的照片。界面适配了 macOS Liquid Glass 风格。

**[前往 GitHub Releases 下载最新 DMG](https://github.com/Shawbbb/PixelLab/releases/latest)**

![PixelLab 调色界面与 Liquid Glass 面板](docs/screenshots/zoom-glass.jpg)

## 能做什么

### 快速选片
- 网格或列表浏览文件夹，缩略图大小可调。
- 用 `↑` / `↓` 切换照片，按 `Space` 全屏预览。
- `0`–`5` 打星标，`6`–`9` 设色标，`P` / `X` 留用或弃用。
- 按星标、旗标、色标筛选图库。标记写入 XMP，Lightroom 可直接读取。

### RAW 调色
- 调节曝光、对比度、高光、阴影、白色和黑色。
- 用曲线和五点色阶分通道调整影调。
- 调节白平衡、饱和度、自然饱和度和 6 色系可选颜色。
- 添加锐化、降噪和胶片颗粒。
- 裁切、旋转、自动水平，在照片上画参考线完成透视矫正。
- 在照片上用吸管左右拖动，直接调整指针下的亮度或颜色。

### HDR 调色
- 每张照片可单独开启 HDR，保留最高 `+4 EV` 的高光细节。
- 查看 HDR 波形图、RGB 分量图、带肤色线的矢量示波器和直方图，并标出 SDR 上限。
- 开启 `SDR 兼容预览`（`⌥⌘H`），查看照片在非 HDR 屏幕上的效果。

### 模板与同步
- 内置秋日胶片、冷调哑光、清新日系、青橙电影、经典黑白、褪色复古等模板，拖动模板行即可调节强度。
- 多选照片后拖动一个滑块，这一项会同时作用到所有选中的照片。
- 复制粘贴调色设置，或把一张照片的设置同步到其他选中照片。
- 拖动对比分割线（`⌘Y`）查看调整前后效果。

### AI 调色
- 用一句话描述想要的效果，助手会自动调好参数。
- 每张照片都有 AI 推荐修改，按 `Tab` 即可采用。
- 让 AI 统一一组照片的曝光和风格。回复会列出改过的照片，点击即可跳转。
- 可接入任何兼容 Anthropic 协议的 API，并在应用内选择推理模型和识图模型。

### 导出与分享
- **全平台兼容 JPEG**：带 HDR 增益图（Ultra HDR、ISO 21496-1、Apple），在苹果相册、iOS、安卓和微信中都能显示 HDR。
- **iPhone 原生 HEIF**：以 iPhone 原生格式保存 HDR。
- 还可导出 10-bit PQ HEIF、16-bit PNG、16-bit 浮点 TIFF 和 OpenEXR。
- 存到文件夹、存入「照片」，或用 AirDrop 发送。

## 截图

### HDR 调色、前后对比与示波器
![HDR 前后对比、示波器与 HDR 曲线](docs/screenshots/hdr-compare-scopes.png)

### 多图批量调色与 AI
![多选网格与 AI 调色请求](docs/screenshots/multi-select-ai.png)

![AI 回复附带可点击的照片标签与 HDR 曲线](docs/screenshots/ai-chat-targets.png)

### 色彩、细节与透视
| 色彩与可选颜色 | 锐化、降噪与胶片颗粒 |
|---|---|
| ![色彩与可选颜色面板](docs/screenshots/color-selective.png) | ![细节降噪与胶片颗粒面板](docs/screenshots/detail-panel.png) |

| 透视参考线 | 全画幅看图 |
|---|---|
| ![透视矫正参考线](docs/screenshots/perspective-guides.png) | ![收起面板的大画幅视图](docs/screenshots/clean-canvas.png) |

### HDR 导出
![HDR 导出窗口与推荐预设](docs/screenshots/export-hdr.png)

## 快捷键

| 快捷键 | 功能 |
|---|---|
| `↑` / `↓` | 上一张 / 下一张 |
| `Space` | 全屏预览（`Esc` 退出） |
| `0`–`5` | 星标 |
| `6`–`9` | 色标 |
| `P` / `X` / `U` / `⌫` | 留用 / 弃用 / 取消旗标 / 弃用 |
| `⌘Y` | 前后对比 |
| `⌥⌘H` | SDR 兼容预览 |
| `⌘K` | AI 对话栏 |
| `⌥⌘L` / `⌥⌘P` / `⌥⌘S` | 图库 / 调参面板 / 示波器 |
| `⌘1`–`⌘4` | 曝光 / 色彩 / 细节 / 变换 标签页 |
| `⇧⌘E` | 导出与共享 |

## 构建

需要 macOS 26 或更高版本，以及 Xcode 27 beta。

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift test
```

## 打包

公开版 DMG，用户在应用内绑定自己的 API：

```sh
PUBLIC=1 DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# → dist-public/PixelLab.app 与 dist-public/PixelLab.dmg
```

本地 DMG：

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# → dist/PixelLab.app 与 dist/PixelLab.dmg
```

如需打包一个开箱即用 API 的本地版本，运行 `Tools/seal.swift` 把 API 地址、密钥和模型加密为 `Resources/agent.sealed`，用户在应用内输入口令解锁。该文件只保存在本机，已列入 `.gitignore`。
