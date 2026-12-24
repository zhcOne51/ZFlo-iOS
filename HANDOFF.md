# ZFlo iOS —— AI 交接文档

> 给接手的 AI：这是一个在 Windows 上开发并**在本地交叉编译出 IPA** 的 iOS 原生视频播放器（第三方依赖与 CI 工具链见 CLAUDE.md 和 LOCAL-BUILD.md）。

## 一、项目定位

- **产品**：ZFlo Player iOS 独立版（对标桌面 Electron 播放器 D:\vidhub 的核心功能）
- **目标用户**：iOS 26/27 系统（用户用 TrollStore 侧载，不需要签名/上架）
- **仓库**：https://github.com/zhcOne51/ZFlo-iOS （**公开仓库**）
- **本地目录**：D:\ZFlo-iOS

## 二、技术栈与关键约束（不要随意改动）

| 项 | 值 | 说明 |
|---|---|---|
| UI | SwiftUI，**部署目标 iOS 26.0** | 用户要求用官方 Liquid Glass（`.glassEffect()` API），**不要降回低版本** |
| 播放内核 | **MobileVLCKit 3.7.3**（CocoaPods） | iOS 版是 MobileVLCKit；CocoaPods 上的 VLCKit 3.7.x 是 macOS 版，别搞混 |
| 数据库 | GRDB.swift **6.24**（CocoaPods 最高版本） | 模型用 `PersistableRecord`（非 mutating），只有 SearchHistory 用 MutablePersistableRecord |
| 工程文件 | **手工生成的 .xcodeproj**（scripts/gen-xcodeproj.js） | Windows 无 XcodeGen；**新增 .swift 文件后必须跑 `node scripts/gen-xcodeproj.js` 重新生成**，否则不会编译进包 |
| CI | GitHub Actions `macos-15` + **动态选最新 Xcode**（当前 26.3） | Xcode 26 提供 iOS 26 SDK；workflow 里已有 "Select latest Xcode" 步骤 |
| 签名 | 无签名构建（`CODE_SIGNING_ALLOWED=NO`） | 产物给 TrollStore/Sideloadly 侧载 |
| 脚本沙箱 | `ENABLE_USER_SCRIPT_SANDBOXING: NO` | Xcode 15+ 默认 YES 会阻止 rsync 嵌入 framework，**别改回 YES** |

## 三、构建与交付流水线（重要：默认用本机交叉编译，不要用 GitHub！）

> ⚠️ **先看项目根目录 `CLAUDE.md` 和 `LOCAL-BUILD.md`！** 本机已配好 iOS 26 SDK + Swift 宏插件的交叉编译链，本地交叉编译出 arm64 真机 IPA 只需约 1 分钟，而 GitHub Actions 排队经常超过 15 分钟被取消、下载 IPA 也常卡断。**所有 AI 默认用下面的一键本地脚本出 IPA 发给用户，不要 push 后等 GitHub 编译！** 下面 2~5 小节的 GitHub 流程仅在你修改第三方依赖库或用户明确点名要 CI 包时才用。

### 1. 本机改代码并交叉类型检查
- Swift 源码在 `ZFlo/`（App/Models/Player/Services/Views）。
- 一键类型检查（含 iOS 26 SDK 类型/API/宏检查，约 20 秒）：
  ```bash
  python scripts/build-local-ipa.py --check
  ```

### 2. 本地交叉编译打包并直接发给用户（标准流程）
```bash
python scripts/build-local-ipa.py my-tag
# 生成 D:\ZFlo-iOS\ZFlo-unsigned-my-tag.ipa，用 SendUserFile 发给用户即可（TrollStore 直接安装，无需签名）。
```
需要代码备份时可 `git commit` 并顺手 `git push origin main`（云端 CI 会自动跑，不用等它）。

### （备用）GitHub 云端构建（仅特殊场景用）

### 3. 监控构建（用 Node，本机 curl 被网络环境干扰）
```bash
node -e '
const TOKEN=process.env.GH_TOKEN; // 或从用户处获取
(async()=>{
  const h={Authorization:"Bearer "+TOKEN,Accept:"application/vnd.github+json","User-Agent":"zflo-build"};
  const j=await (await fetch("https://api.github.com/repos/zhcOne51/ZFlo-iOS/actions/runs?per_page=1",{headers:h})).json();
  const r=(j.workflow_runs||[])[0];
  console.log(r.id, r.status, r.conclusion, r.head_commit.message.split("\n")[0]);
})();
'
```

### 4. 下载构建产物 ipa（构建成功后）
```bash
node -e '
const TOKEN=process.env.GH_TOKEN;
const fs=require("fs");
(async()=>{
  const h={Authorization:"Bearer "+TOKEN,Accept:"application/vnd.github+json","User-Agent":"zflo-build"};
  const rel=await (await fetch("https://api.github.com/repos/zhcOne51/ZFlo-iOS/releases",{headers:h})).json();
  const asset=rel[0].assets[0];
  const dl=await fetch("https://api.github.com/repos/zhcOne51/ZFlo-iOS/releases/assets/"+asset.id,
    {headers:{Authorization:"Bearer "+TOKEN,Accept:"application/octet-stream","User-Agent":"zflo-build"}});
  const buf=Buffer.from(await dl.arrayBuffer());
  fs.writeFileSync("D:/ZFlo-iOS/ZFlo-unsigned-"+Date.now()+".ipa",buf);
  console.log("saved:",buf.length);
})();
'
```
下载后用 `unzip -l` 验证：`Payload/ZFlo.app/ZFlo` + `Frameworks/MobileVLCKit.framework` + `Frameworks/GRDB.framework` 齐全，然后用 SendUserFile 发给用户。

### 5. 构建失败时看日志
```bash
node -e '
const TOKEN=process.env.GH_TOKEN;
(async()=>{
  const h={Authorization:"Bearer "+TOKEN,Accept:"application/vnd.github+json","User-Agent":"zflo-build"};
  const res=await fetch("https://api.github.com/repos/zhcOne51/ZFlo-iOS/actions/runs/<RUN_ID>/logs",{headers:h});
  const buf=Buffer.from(await res.arrayBuffer());
  require("fs").writeFileSync("D:/kxbuild-dl/logs.zip",buf);
})();
'
# unzip 后 grep "error:" 提取编译错误
```

## 四、GitHub PAT（安全注意）

- 推送/查询 GitHub 需要一个 PAT（repo 权限），由用户提供
- **不要把 PAT 写进任何文件或提交到仓库**（仓库是公开的）
- 建议用户在本地设置：`git config credential.helper` 或把 token 存在环境变量 `GH_TOKEN`
- 若 token 失效，向用户索要新的（用户在 https://github.com/settings/tokens 生成）

## 五、已踩过的坑（改代码前必读）

1. **采集接口必须带 `ac=detail`**（SourceService.buildSourceRequestUrl）——不带则返回网站首页，解析 0 条
2. **源请求必须带浏览器 UA**（采集站拒绝 CFNetwork 默认 UA）
3. **MobileVLCKit 无 `MediaThumbnailer`/`videoSnapshot`/`tracks`/`bitRate`**——缩略图用 AVAssetImageGenerator，截图用 `saveVideoSnapshot(at:withWidth:andHeight:)`
4. **VLC 音量是 `mediaPlayer.audio?.volume`**（audio 是可选）
5. **iOS 16 的 `.onChange(of:)` 是单参数**；iOS 26 部署目标下可用新 API，但本项目现有代码用单参数形式
6. **struct View 里不能用 `[weak self]`**（值类型）
7. **GRDB `unique()` 没有 `indexed:` 参数**
8. **播放链路走 `appState.player`**（RootView 的 fullScreenCover 驱动），不要用 NotificationCenter（modal 转换期会丢）
9. **外部文件夹访问**用 security-scoped bookmark（FileSystem.beginAccess），文件导入复制到沙盒 Documents/Media
10. **推送前跑 gen-xcodeproj.js**（新增文件时）

## 六、功能清单（当前状态）

- ✅ 媒体库：文件导入（fileImporter）、目录扫描、缩略图、拼音搜索、自然排序、分类树
- ✅ 播放：VLCKit 全格式、手势（点按/双击/横滑 seek/竖滑音量亮度）、倍速、音轨字幕、截图、锁屏控制、后台播放、队列切集
- ✅ 片源：订阅源（m3u/txt/json 采集接口）、翻页、ac 回退、去重、直播源
- ✅ 联网解析：B站/腾讯/Abyss/YouTube/Vimeo/通用正则
- ✅ 下载：直链分片 + HLS 分段 + 断点续传
- ✅ 统计、收藏、播放列表、设置（源管理偏好）
- ⏳ 待完善：用户反馈的具体 bug（见 issue/聊天记录）

## 七、用户交互约定

- 用户只用 Windows，**不要要求他装 Xcode/Mac 环境**；构建一律走 GitHub Actions
- 用户用中文交流；回复简洁直接
- 交付 ipa 用 SendUserFile 发送，并说明安装方式（TrollStore 直接装 / Sideloadly 签名）
- 用户设备是 iOS 26/27（TrollStore 侧载）
