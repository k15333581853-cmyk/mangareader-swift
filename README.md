# MangaReader · 阅读、漫画、音乐与听书

**iOS / iPadOS 17+ · SwiftUI · 0.3.20 · [GPL-3.0-only](LICENSE)**

MangaReader 是一款面向 iPhone 和 iPad 的开源个人媒体应用。你可以在同一个 App 里读电子书、看漫画、播放音乐和收听有声书。内容来自你自己的文件和远程书库。

[阅读指南](docs/阅读指南.md) · [运行项目](#在模拟器中运行) · [开发导航](#开发导航) · [第三方许可](#第三方组件)

## 四种使用场景

### 电子书阅读

通过 Readium 打开 EPUB，按目录跳转章节，在正文中搜索关键词。读到需要回看的段落时，可以添加书签、写下笔记。再次打开书籍时，从上次的阅读位置继续。

### 漫画阅读

打开 CBZ、ZIP、PDF 或图片目录，选择横向翻页、从右向左阅读或纵向卷轴。iPad 横屏支持对页显示。阅读器会保存章节、页码和卷轴位置。

- **逐页弹幕**　将本地 JSON 或 ZIP 弹幕包绑定到作品，按章节和页码匹配内容。可以调整行数、速度和透明度，也可以单独关闭某部作品的弹幕。
- **画质增强**　在设备上用 Core ML 运行 Waifu2x，支持 2× 和 4× 放大。4× 模式对每个图块连续执行两次 2× 推理，避免分配整张中间图。可开启文字保护，保留对白框中的细笔画，或切回原图对比。

### 音乐播放

按专辑和曲目浏览音乐，将歌曲加入播放列表。播放时可查看队列，在顺序播放、列表循环、单曲循环和随机播放之间切换。

### 有声书与听书

将有声书音频导入「听书」，按章节播放。播放器会记住播放位置和听书倍速，方便下次从中断处继续。需要反复听一段内容时，可选择单章循环。

## 管理个人媒体库

从系统「文件」导入本地内容，或连接 WebDAV 浏览远程目录。电子书还可以通过 OPDS 书目查找和获取。远程 PDF 支持通过 HTTP Range 按需读取，要求服务器支持分段请求。

应用提供阅读历史、统计和缓存管理。移出书架与删除本地文件是两项独立操作。仓库仅提供客户端代码和运行所需的资源，不附带书籍、漫画、音乐或有声书内容。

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
| 音乐与听书 | [AudioShelf.swift](Sources/AudioShelf.swift) · [AudioPlayer.swift](Sources/AudioPlayer.swift) · [AudioQueue.swift](Sources/AudioQueue.swift) |
| 阅读统计 | [ReadingStatistics.swift](Sources/ReadingStatistics.swift) |

在装有 Swift 工具链的环境执行 `bash Checks/run_redesign_checks.sh` 可运行独立检查。完整界面测试依赖 Xcode 和模拟器，涉及分卷导入的测试需自行准备 [测试代码](Checks/PageCurlUITests.swift) 所需的样本。仓库不分发书库、阅读历史、服务器凭据或自动传包配置。

## 第三方组件

- [Readium Swift Toolkit 3.11.1](https://github.com/readium/swift-toolkit/tree/3.11.1) 通过 Swift Package Manager 集成，版本见 [Package.resolved](MangaReader.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)。
- [ComicZIP](Vendor/ComicZIP) 包含 ZIPFoundation 0.9.21 和 JPEG 解码代码。参见 [ZIPFoundation 许可](Vendor/ComicZIP/LICENSE)、[JPEG 许可](Vendor/ComicZIP/JPEG-LICENSE.md) 和 [IJG 声明](Vendor/ComicZIP/JPEG-README.ijg)。This software is based in part on the work of the Independent JPEG Group.
- Waifu2x 模型来源和校验值见[阅读指南](docs/阅读指南.md#第三方)，保留[原许可](Sources/Resources/Waifu2x-LICENSE.txt)。

## 许可

Copyright © 2026 MangaReader contributors. 本项目自有代码按 [GNU GPL 第 3 版](LICENSE) 发布。分发受该许可约束的修改版本时，须保留版权与许可声明，并按许可要求提供对应源码。第三方组件及模型沿用各自许可。
