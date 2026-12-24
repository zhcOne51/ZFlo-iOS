# ZFlo iOS 本地交叉编译出 IPA 完整指南（所有 AI 窗口必读）

> 目的：以后所有 AI 窗口改完 ZFlo 代码后，**直接用本机（Windows）交叉编译出 arm64 真机 IPA** 发给用户，
> 不要动不动 `git push` 然后等 GitHub Actions 排队 15 分钟再下载包（又慢又经常超时/断流）。

## 一、本地 vs GitHub 编译对比

| 方式 | 耗时 | 稳定性 | 适用场景 |
|---|---|---|---|
| **本机交叉编译（推荐，默认用这个）** | **约 20 秒类型检查 / 约 1 分钟完整 `-O` 编译出包** | 不受外网排队影响，稳定 | 日常所有 UI、播放器、逻辑、Bug 修复 |
| GitHub Actions (`build-ipa.yml`) | 排队 0~20+ 分钟（`macos-15-intel` 常 15 分钟抢不到机器被 cancel）+ 构建 ~10 分钟 | 下载 Release IPA 常因网络卡断超时 | 用户明确要求云端包，或升级/修改了第三方依赖库本身 |

## 二、最快使用方法（一键脚本）

脚本位置：`scripts/build-local-ipa.py`（Python 3 标准库，无第三方依赖）。

```bash
# 1) 只做全量交叉类型检查（查 SwiftUI/GRDB/VLCKit API 签名、类型推断、宏展开，约 20 秒）
python scripts/build-local-ipa.py --check

# 2) 编译并打包 IPA（约 1 分钟），Tag 可自己起（建议跟功能或提交号相关，方便区分）
python scripts/build-local-ipa.py fix-progress-seek
```

成功后最后一行会打印：
```
IPA_OK D:\ZFlo-iOS\ZFlo-unsigned-fix-progress-seek.ipa (1949xxxx bytes)
```

然后直接调用 `SendUserFile` 把这个 `.ipa` 文件发给用户（用户用 **TrollStore** 安装即可，无需签名）。
日志文件位置：`D:\ZFlo-localbuild\last_typecheck.log`（类型检查日志）和 `D:\ZFlo-localbuild\last_build.log`（编译日志）。

## 三、它是怎么编译的（原理与路径清单）

本机其实装有完整的 iOS 交叉编译环境（最初是用来跑 kxbuild 的，后来发现它的 iOS 26 SDK 可以直接给 ZFlo 交叉编译）：

- **Swift 编译器**：`C:\Users\33404\AppData\Local\Programs\Swift\Toolchains\6.4.2+Asserts\usr\bin\swiftc.exe`
- **iOS 26 SDK（含真机 arm64 版 SwiftUI/UIKit/AVFoundation 等 .swiftmodule 和 tbd）**：
  `D:\kxbuild\Developer\Platforms\iPhoneOS.platform\Developer\SDKs\iPhoneOS.sdk`
- **SwiftUI 宏插件**（没有这几个参数 `@State` 会报 `SwiftUIMacros.StateMacro plugin not found`）：
  - `-plugin-path D:\kxbuild\bin`
  - `-load-plugin-executable D:\kxbuild\bin\SwiftUIMacros-tool.exe#SwiftUIMacros`
  - `-load-plugin-executable D:\kxbuild\bin\FoundationMacros-tool.exe#FoundationMacros`
  - `-load-plugin-executable D:\kxbuild\bin\ObservationMacros-tool.exe#ObservationMacros`
- **依赖框架与模块缓存目录**：`D:\ZFlo-localbuild\`（注意：不在 Temp 里，不会被系统清理）
  - `LinkFW\GRDB.framework\GRDB` + `LinkFW\MobileVLCKit.framework\MobileVLCKit`：从之前云端 CI 成功的 IPA 里提取的 **arm64 真机动态库**（版本与 Podfile 锁定的 `GRDB 6.24.1`、`MobileVLCKit 3.7.3` 完全一致）。
  - `modules\GRDB.swiftmodule`：按官方 `GRDB.xcconfig` 参数（`-DSQLITE_ENABLE_FTS5` + `Support/grdb_config.h`）为 `arm64-apple-ios26.0` 编译出的模块，与上面的二进制 ABI 匹配。
  - `LinkFW\MobileVLCKit.framework\Headers` 与 `Modules\module.modulemap`：VLCKit 头文件模块定义。
  - `AppPayload\Info.plist` + `PkgInfo`：来自 CI 成功包的真实 `Info.plist`（含全部权限声明、后台播放 audio、ATS 允许 http 等）。
- **编译与链接核心参数**：
  - `-target arm64-apple-ios26.0 -sdk <iPhoneOS.sdk> -swift-version 5 -O -wmo`
  - 链接器路径通过 `-Xlinker -syslibroot -Xlinker <SDK>` 和 `-Xlinker -platform_version -Xlinker ios -Xlinker 26.0 -Xlinker 26.2` 指定。
  - `-Xlinker -rpath` 设置 `/usr/lib/swift`、`@executable_path/Frameworks`、`@loader_path/Frameworks`。
  - **不要加 `-c`**（加了 `-c` 只会生成 `.o` 目标文件而不是可执行程序，一定要链接出 `filetype == MH_EXECUTE (2)` 的 Mach-O，脚本已内置断言检查）。

## 四、常见踩坑与故障恢复

1. **新增/删除 `.swift` 文件后**：
   - 本地脚本每次自动 `walk(ZFlo)` 递归找所有 `.swift`，**新增文件本地立即编进去，不用改配置**。
   - 但如果要推 GitHub CI，CI 用的是 `xcodegen generate`（读 `project.yml` 里的目录配置，同样自动包含子目录）；若单独用本地 `ZFlo.xcodeproj`，可顺手跑 `node scripts/gen-xcodeproj.js` 刷新。
2. **类型检查报错怎么看**：
   - `last_typecheck.log` 里会有 warning 上下文代码行（比如某行字符串里含 `error:` 字样），**不要把它误判为编译错误**。脚本里已经用正则 `\.swift:\d+:\d+:\s*error:` 精确过滤真正的编译错误。
   - 如果报错是 `the compiler is unable to type-check this expression in reasonable time`，说明某个 `body` 或闭包里嵌套表达式太复杂，把它拆成独立的 `private var xxx: some View` 或子函数即可。
3. **Git Bash 环境导致 RPATH 路径错**：
   - 如果从 Git Bash 直接手动调 `swiftc` 且没关路径转换，`/usr/lib/swift` 会被 MSYS 转成 `D:/Git/Git/usr/lib/swift` 导致手机启动闪退！脚本里通过 Python `subprocess.run` 直接调 `swiftc.exe` 不经过 shell 转换，没有这个问题。
4. **如果 `D:\ZFlo-localbuild` 或 `C:\Users\33404\AppData\Local\Temp\vlckit_fw` 被清理了**：
   - `AppPayload` 和 `LinkFW` 的 framework 二进制会自动从根目录下任一 CI `ZFlo-unsigned-*.ipa` 重新提取。
   - `GRDB.swiftmodule` 会自动用 `D:\kxbuild-dl\pods\GRDB.swift-6.24.1\GRDB` 下的源码重新编译。
   - `MobileVLCKit` 的 Headers 在 `Temp\vlckit_fw` 丢失时，可从 `D:\kxbuild-dl\pods\MobileVLCKit.tar.xz` 里恢复（用流式 `tarfile.open(..., 'r|xz')` 读取 `VLCKit-doxygen/html/*_8h_source.html` 去 HTML 标签还原；注意压缩包可能不完整，遇到 EOF 忽略已提取到的部分即可）。当前 Temp 里的头文件是齐全的。
5. **什么情况下才需要真的用 GitHub 编译**：
   - 你改了 `Podfile`（升级了 MobileVLCKit / GRDB 版本）；
   - 修改了第三方库自身代码需要重编 framework；
   - 用户明确要求要 GitHub Releases 上的 CI 官方包。
   其余所有情况一律用 `python scripts/build-local-ipa.py`！
