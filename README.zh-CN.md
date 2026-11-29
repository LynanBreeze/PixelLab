# PixelLab

[English](README.md) | [简体中文](README.zh-CN.md)

基于 SwiftUI、Metal、Apple RAW（`CIRAWFilter`）与 Liquid Glass（macOS 26+）打造的原生 macOS **HDR 与 RAW 照片调色应用**。

点击前往 **[GitHub Releases](https://github.com/Shawbbb/PixelLab/releases/latest)** 下载最新公开版安装包（不含内置 API Key，可在应用内自由绑定兼容 Anthropic 协议的 API）。

![PixelLab 放大视图与 Liquid Glass 悬浮调色界面](docs/screenshots/zoom-glass.jpg)

## 核心特性

- **Apple RAW 解码 + 全链路 GPU HDR 管线**：自研 Metal Compute 内核（`extendedLinearDisplayP3` 浮点工作空间），完整保留高达 `+4.0 EV` 的高光余量，贯穿曝光、阴影/高光、自然饱和度、HDR 延展曲线（`0…1.5`）、五点色阶与 6 色系可选颜色。
- **HDR 示波器与 SDR 兼容预览**：实时渲染 HDR 波形图、RGB 分量图、带肤色线的矢量示波器以及标明 `SDR 上限` 与 `HDR +4 EV` 区间的直方图；支持一键开启 `SDR 兼容预览`（`⌥⌘H`，基于 `CISystemToneMap`），预览照片在 iOS 低电量模式或非 HDR 应用中的显示效果。
- **参数化调色模板与多图同步**：内置多种胶片/电影风预设（原始、秋日胶片、冷调哑光、清新日系、青橙电影、经典黑白、褪色复古）与强度滑块；支持多选批量调色、对比线拖拽预览（`⌘Y`）以及 Lightroom 兼容的 XMP 星标/旗标/色标写入。
- **AI 调色助手（自带 API）**：支持通过兼容 Anthropic `/v1/messages` 接口的网关进行自然语言修图——可自动开启 HDR、调节超过 `1.0` 的 HDR 曲线点、跨张匹配风格与曝光；每条 AI 回复下方都会显示**可点击的作用照片标签**，点击即可在图库和视图中直接跳转定位。
- **跨平台 Gain Map / Ultra HDR 导出**：提供「全平台兼容 JPEG」（Display P3 SDR 基图 + EXIF 缩略图 + Ultra HDR `GContainer` / ISO 21496-1 / Apple 双增益图，且 SDR 基图亮度与软件内 `SDR 兼容预览` 严格一致）与「iPhone 原生 HEIF」，兼顾苹果相册、小米/安卓直传及微信发送；同时支持 10-bit PQ HEIF、16-bit PQ PNG、16-bit 线性浮点 TIFF 与 OpenEXR。
- **快速选片与空格秒开全屏**：直接读取 RAW 内嵌缩略图快速加载网格视图，支持 `↑`/`↓` 切换上下张、`Space` 空格键秒开无边框全屏 HDR 预览，并在全屏内继续缩放、拖动、前后对比以及打星标/旗标。

## 功能截图

### HDR 调色、调整前后对比与示波器
左侧网格选片、上方波形图 / 分量图 / 矢量示波器 / HDR 直方图与可拖拽对齐的前后对比分割线，右侧扩展曝光与 HDR 曲线控制面板实时联动。

![HDR 前后对比、示波器与 HDR 曲线](docs/screenshots/hdr-compare-scopes.png)

### 多图批量同步与 AI 对话定位跳转
在图库中多选照片后，可直接应用调色模板或让 AI 一键开启 HDR 并按基准照片统一影调；AI 执行完毕后会在回复气泡下方列出所有受影响的文件名胶囊，点击即可跳转查看每张成片效果。

![多选网格与 AI 批量统一调色](docs/screenshots/multi-select-ai.png)

![AI 回复附带可点击作用文件跳转标签与 HDR 曲线](docs/screenshots/ai-chat-targets.png)

### 白平衡、可选颜色、细节降噪与交互式透视矫正
分别针对色温/色调与 6 色系 HSL、锐化与亮度/色彩降噪/胶片颗粒、画框裁切与 4 点交互式横竖参考线透视矫正提供独立面板。

| 白平衡、色彩与可选颜色 | 锐化、降噪与胶片颗粒 |
|---|---|
| ![色彩与可选颜色面板](docs/screenshots/color-selective.png) | ![细节降噪与胶片颗粒面板](docs/screenshots/detail-panel.png) |

| 交互式横竖参考线透视矫正 | 一键收起面板全画幅看图 |
|---|---|
| ![透视矫正参考线视图](docs/screenshots/perspective-guides.png) | ![收起两侧面板的大画幅视图](docs/screenshots/clean-canvas.png) |

### 跨平台 HDR / Ultra HDR 导出
内置「全平台兼容 JPEG」与「iPhone 原生 HEIF」一键推荐预设，可存储至文件夹、直接存入系统「照片」图库或通过 AirDrop 隔空投送共享。

![HDR 导出与推荐预设界面](docs/screenshots/export-hdr.png)

## 常用快捷键

| 快捷键 | 功能 |
|---|---|
| `↑` / `↓` | 切换上一张 / 下一张照片（同步滚动图库） |
| `Space` | 打开 / 退出无边框全屏预览（也支持 `Esc` 退出） |
| `0`–`5` | 设置星标（`6`–`9` 设置色标） |
| `P` / `X` / `U` / `⌫` | 留用 / 弃用 / 取消旗标 |
| `⌘Y` | 开启 / 关闭调整前后对比分割线 |
| `⌥⌘H` | 开启 / 关闭 SDR 兼容预览 |
| `⌘K` | 展开 / 收起 AI 对话栏 |
| `⌥⌘L` / `⌥⌘P` / `⌥⌘S` | 显示或收起图库 / 调参面板 / 示波器 |
| `⌘1`–`⌘4` | 切换 曝光 / 色彩 / 细节 / 变换 标签页 |
| `⇧⌘E` | 打开导出与共享窗口 |

## 构建与测试

运行环境需要 **macOS 26+** 与 **Xcode 27 (beta)**（需支持 SwiftUI Macros）：

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift test
```

## 打包公开版安装包（不含内置 API）

公开版本会跳过 `Resources/agent.sealed`，用户在应用右下角钥匙图标处填写自己的 API Base URL、Key 与模型名即可使用 AI 功能：

```sh
PUBLIC=1 DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# 生成产物：dist-public/PixelLab.app 与 dist-public/PixelLab.dmg
```

本地标准打包：

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# 生成产物：dist/PixelLab.app 与 dist/PixelLab.dmg
```

### 关于本地加密 API（可选）

`Tools/seal.swift` 可在本地将 API 地址、密钥和模型加密生成 `Resources/agent.sealed` 并打包进应用，由口令解锁。该文件已加入 `.gitignore`，不会提交至仓库，也不会包含在 `PUBLIC=1` 公开版安装包中。
