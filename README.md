# ZFlo Player iOS 独立版

原生 SwiftUI + VLCKit 的 iOS 视频播放器。**独立运行**：本地视频库 + 片源订阅 + 联网解析 + 下载，不依赖电脑端。

## 背景

桌面端 ZFlo Player（Electron）的移动端是「局域网共享网页」（手机浏览器访问电脑 9754 端口）。本工程是**另一条独立产品线**：手机上的完整播放器，功能对标桌面端核心（本地库 / 片源 / 解析 / 下载），但完全本地运行。

## 技术栈

| 层 | 技术 |
|---|---|
| UI | SwiftUI (iOS 16+) |
| 播放 | VLCKit 3.7（MKV/AVI/FLV/RMVB/WEBM/TS/HLS 全格式，VideoToolbox 硬解） |
| 数据库 | GRDB (SQLite) |
| 网络 | URLSession |
| 工程 | XcodeGen + CocoaPods |

## 目录结构

```
ZFlo/
├── App/          # 入口、RootView、设计令牌、沙盒布局
├── Models/       # GRDB 表模型 + 数据库迁移 + 自然排序
├── Services/     # 扫描/缩略图/媒体信息/源解析/源服务/提取器/下载/统计/拼音
├── Player/       # VLC 播放引擎、锁屏桥、播放器视图
└── Views/        # 媒体库/搜索/片源/列表/收藏/统计/下载/设置
```

## 功能对标

| 桌面端 | iOS 版 |
|---|---|
| 本地视频库扫描 | ✅ `VideoLibraryService.syncLibrary()` |
| 分类树 / 最近 / 继续观看 | ✅ GRDB positions 表 |
| 搜索（拼音/模糊） | ✅ `Pinyin.swift` 对齐桌面 `pinyin.ts` |
| 自然排序 | ✅ `NaturalCompare.swift` 对齐 `naturalCompare.ts` |
| 源订阅（m3u/txt/json 采集/翻页） | ✅ `SourceParser` + `SourceService` |
| 联网解析（B站/腾讯/Abyss/通用） | ✅ `VideoExtractorService` + `Extractors.swift` |
| 播放器（手势/倍速/音轨/字幕/截图） | ✅ `PlayerEngine` + `PlayerView` |
| 直链分片下载 / HLS 下载 | ✅ `DownloadService` |
| 观看统计 | ✅ `StatsService` 对齐 `stats.ts` |
| **yt-dlp / ffmpeg 转码 / 局域网共享 / SSE 同步** | ❌ 不移植（独立运行不需要；iOS 无 Python/ffmpeg） |

## 构建（Windows 侧载流程）

本机只有 Windows → 源码在 Windows 编写，**构建在 GitHub Actions 的 macOS runner 上完成**，产物是未签名 .ipa。

1. 推到 GitHub：
   ```bash
   git init && git add . && git commit -m "init"
   git remote add origin https://github.com/<you>/ZFlo-iOS.git
   git push -u origin main
   ```
2. GitHub Actions 自动跑 `build-ipa.yml`：
   - macos-14 runner 装 Xcode + CocoaPods + XcodeGen
   - `pod install`（VLCKit + GRDB）
   - `xcodegen generate` 生成工程
   - `xcodebuild` 无签名构建 iphoneos Release
   - 打包 `ZFlo-unsigned.ipa` 上传 artifact
3. 下载 artifact → 侧载：
   - **TrollStore**（iOS 14.0–16.6.1 等）：`trollstore` 直接安装未签名 .ipa
   - **AltStore**：需要 Apple ID，会签名
   - **Sideloadly**（Windows 工具，免费 Apple ID 即可，7 天重签）

> 未签名 .ipa 无法直接安装到未越狱设备——用 TrollStore（不用签）或 Sideloadly（免费签 7 天）。

## 本地构建（有 Mac 时）

```bash
brew install xcodegen
gem install cocoapods
pod install
xcodegen generate
open ZFlo.xcworkspace
```

真机运行需开发者签名（个人免费账号即可）。

## 注意

- VLCKit 是 LGPL 动态库：自用侧载无问题；对外分发需按 LGPL 提供修改后源码或替换内核。
- ATS 已配置 `NSAllowsArbitraryLoads`（片源直链常有 http，侧载无审核约束）。
- 截图保存需要相册权限（Info.plist 已声明）。
- 老机型（A9/A10 无 Main10 硬解）播 10bit HEVC 会软解卡顿——VLC 会自动回退，可后续在设置加「强制 H.264」。

## Roadmap

- [x] M0 骨架：SwiftUI 五 Tab + VLCKit + 文件导入
- [x] M1 本地库：扫描/网格/搜索/分类/最近/收藏/列表/进度
- [x] M2 播放器：手势/倍速/音轨字幕/截图/后台播放+锁屏
- [x] M3 片源：m3u/txt/json 解析、翻页、去重
- [x] M4 联网解析：B站/腾讯/Abyss/通用
- [x] M5 下载：直链分片 + HLS 分段 + 断点续传
- [ ] M6 打磨：直播源分组、EPG、字幕外挂、AB 循环、PiP（双内核 AVPlayer 路径）
- [ ] 测试：对照桌面 `*.test.ts` 翻译 Swift 单测
