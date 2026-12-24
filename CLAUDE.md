# ZFlo iOS — AI 工作规则（必读）

本文件适用于在 `D:\ZFlo-iOS` 目录下工作的所有 AI 会话（Claude Code 等会自动加载本文件）。

## 第一原则：改完代码用「本机交叉编译」出 IPA，禁止默认走 GitHub Actions

本机（Windows）已配齐完整的 iOS 26 交叉编译工具链，**本地交叉编译打包一个 IPA 只需约 1 分钟**；而 GitHub Actions 经常排队 15 分钟超时取消、下载 Release 包也常因网络卡断。用户明确要求：**所有窗口的 AI 默认用本机编译成 IPA，不要一律推到 GitHub 去编译。**

### 改完代码的标准交付流程（直接照做）

```bash
# 1. （可选但推荐）先做 iOS 26 SDK 全量交叉类型检查，约 20 秒（会查类型/API/宏展开，比 swiftc -parse 强得多）
python scripts/build-local-ipa.py --check

# 2. 本地交叉编译并打包未签名 IPA（约 1 分钟），输出在项目根目录 ZFlo-unsigned-<tag>.ipa
python scripts/build-local-ipa.py my-fix-tag

# 3. 直接用 SendUserFile 把根目录生成的 ZFlo-unsigned-my-fix-tag.ipa 发给用户（TrollStore 直接安装）
```

- 需要代码备份时可 `git commit`；`git push origin main` 也可以顺手推，但**不要为了出 IPA 去等 push 触发的云端构建**（云端 build 会自动跑，不用管它，本地包已经发给用户了）。
- **除非**用户明确说「我要云端 CI 包」「手动去 Releases 下载」，或者改动了第三方依赖本身（GRDB / MobileVLCKit 源码或版本），否则**绝不去触发/监控/下载 GitHub Actions**。

### 详细原理、依赖路径与故障恢复

见同目录文档 [LOCAL-BUILD.md](LOCAL-BUILD.md) 和一键脚本 `scripts/build-local-ipa.py`。
