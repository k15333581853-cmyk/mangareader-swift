# MangaReader · 漫画书库

**iOS / iPadOS 17+ · SwiftUI · 0.3.20 · [GPL-3.0-only](LICENSE)**

MangaReader 是一款面向 iPhone 和 iPad 的个人阅读器。你可以从「文件」导入漫画，在 WebDAV 上浏览分卷目录，或从 OPDS 书目获取电子书。阅读器会记录章节、页码和卷轴位置，方便切换作品后从上次停下的地方继续。

[阅读指南](docs/阅读指南.md) · [应用源码](Sources) · [检查脚本](Checks) · [第三方许可](#第三方组件)

## 阅读体验

| 场景 | 支持的操作 |
| --- | --- |
| 漫画 | 打开 CBZ、ZIP、PDF 与图片目录，选择横向翻页、日漫方向、双向卷轴或 iPad 横屏对页 |
| 画质 | 按页选择平滑去噪、2× 或 4× 增强，可随时切回原图。4× 通过两次 2× 推理完成 |
| 弹幕 | 为作品关联本地弹幕文件，按章节和页面展示，单独调整显示方式 |
| 图书与音频 | 阅读 EPUB，管理音乐与听书队列，查看阅读历史与统计 |
| 文件管理 | 管理本地文件夹、下载和缓存。移出书架与删除本地文件是两项独立操作 |

## 在模拟器中运行

准备 macOS、支持 iOS 17 SDK 的 Xcode 和可用的 iOS 模拟器。首次构建需要联网解析 Swift Package Manager 依赖。

```bash
git clone https://github.com/k15333581853-cmyk/mangareader-swift.git
cd mangareader-swift
open MangaReader.xcodeproj
```

1. 在 Xcode 中选择 **MangaReader** 方案和目标模拟器，等待依赖解析完成，按 ⌘R。
2. 将自有的 CBZ 或 PDF 放进模拟器「文件」，在应用首页点 **＋** 导入，打开后翻几页，再退出并重新打开，检查阅读位置。
3. 如需在真机运行，在 Signing & Capabilities 中选择自己的开发团队，并设置可用的 Bundle ID。仓库不包含签名证书或描述文件。

## 开发导航

| 模块 | 入口 |
| --- | --- |
| 应用与书库 | [MangaReaderApp.swift](Sources/MangaReaderApp.swift) · [LibraryStore.swift](Sources/LibraryStore.swift) |
| 分页、翻页与渲染 | [Reader.swift](Sources/Reader.swift) · [ComicPages.swift](Sources/ComicPages.swift) |
| 图像增强 | [Enhancement.swift](Sources/Enhancement.swift) · [PageSmoothing.swift](Sources/PageSmoothing.swift) |
| 电子书 | [EbookReader.swift](Sources/EbookReader.swift) · [EPUBNavigator.swift](Sources/EPUBNavigator.swift) |
| 远程文件 | [WebDAV.swift](Sources/WebDAV.swift) · [OPDS.swift](Sources/OPDS.swift) |
| 音频与统计 | [AudioQueue.swift](Sources/AudioQueue.swift) · [ReadingStatistics.swift](Sources/ReadingStatistics.swift) |

在装有 Swift 工具链的环境执行 `bash Checks/run_redesign_checks.sh` 可运行独立检查。完整界面测试依赖 Xcode 和模拟器，涉及分卷导入的测试需自行准备 [测试代码](Checks/PageCurlUITests.swift) 所需的样本。仓库不分发书库、阅读历史、服务器凭据或自动传包配置。

## 第三方组件

- [Readium Swift Toolkit 3.11.1](https://github.com/readium/swift-toolkit/tree/3.11.1) 通过 Swift Package Manager 集成，版本见 [Package.resolved](MangaReader.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)。
- [ComicZIP](Vendor/ComicZIP) 包含 ZIPFoundation 0.9.21 和 JPEG 解码代码。参见 [ZIPFoundation 许可](Vendor/ComicZIP/LICENSE)、[JPEG 许可](Vendor/ComicZIP/JPEG-LICENSE.md) 和 [IJG 声明](Vendor/ComicZIP/JPEG-README.ijg)。This software is based in part on the work of the Independent JPEG Group.
- Waifu2x 模型来源和校验值见[阅读指南](docs/阅读指南.md#第三方)，保留[原许可](Sources/Resources/Waifu2x-LICENSE.txt)。

## 许可

Copyright © 2026 MangaReader contributors. 本项目自有代码按 [GNU GPL 第 3 版](LICENSE) 发布。分发受该许可约束的修改版本时，须保留版权与许可声明，并按许可要求提供对应源码。第三方组件及模型沿用各自许可。
