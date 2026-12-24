"""
ZFlo iOS 本地交叉编译一键脚本（Windows 本机直接交叉编译 arm64 真机 IPA，无需 GitHub Actions，十几秒出包）。

用法（在项目根目录 D:\\ZFlo-iOS 下执行）：
  1) 完整编译 + 打包 IPA（最常用）：
     python scripts/build-local-ipa.py
     python scripts/build-local-ipa.py my-feature-tag     # 指定输出文件名后缀，生成 ZFlo-unsigned-my-feature-tag.ipa

  2) 只做 iOS 26 SDK 全量交叉类型检查（改完代码快速验证有没有编译/类型错误）：
     python scripts/build-local-ipa.py --check

特性：
  - 本机 swiftc (Swift 6.4.2) + iPhoneOS 26 SDK (D:\\kxbuild) 直接交叉编译 arm64 Mach-O；
  - 复用本地已编译好的 MobileVLCKit.framework 和 GRDB.framework（只编 ZFlo 自己的 Swift 源码，所以极快）；
  - 自动校验 Mach-O 架构 / MH_EXECUTE / minOS=26.0 / RPATH / framework 链接，并打标准 ZIP IPA；
  - 若缓存依赖模块缺失会自动调用 prepare-local-deps 逻辑补齐。
"""
import os, sys, re, subprocess, struct, plistlib, shutil, zipfile, time

PROJECT_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CACHE_ROOT = r"D:\ZFlo-localbuild"
SWIFTTC = os.path.join(os.environ.get("LOCALAPPDATA", r"C:\Users\33404\AppData\Local"),
                       r"Programs\Swift\Toolchains\6.4.2+Asserts\usr\bin\swiftc.exe")
SDK = r"D:\kxbuild\Developer\Platforms\iPhoneOS.platform\Developer\SDKs\iPhoneOS.sdk"
KXBIN = r"D:\kxbuild\bin"
MODULES_DIR = os.path.join(CACHE_ROOT, "modules")
LINK_FW_DIR = os.path.join(CACHE_ROOT, "LinkFW")
OUT_DIR = os.path.join(CACHE_ROOT, "Out")
MODCACHE = os.path.join(CACHE_ROOT, "modcache")
GRDB_SRC = r"D:\kxbuild-dl\pods\GRDB.swift-6.24.1\GRDB"


def ensure_deps():
    for d in (MODULES_DIR, LINK_FW_DIR, OUT_DIR, MODCACHE):
        os.makedirs(d, exist_ok=True)
    grdb_bin = os.path.join(LINK_FW_DIR, "GRDB.framework", "GRDB")
    vlc_bin = os.path.join(LINK_FW_DIR, "MobileVLCKit.framework", "MobileVLCKit")
    grdb_mod = os.path.join(MODULES_DIR, "GRDB.swiftmodule")
    plist_path = os.path.join(CACHE_ROOT, "AppPayload", "Info.plist")

    if not os.path.exists(plist_path) or not os.path.exists(grdb_bin) or not os.path.exists(vlc_bin):
        # 从项目里已有的非本地 IPA 中提取已编译好的 Framework 与 Info.plist
        candidates = []
        for fn in os.listdir(PROJECT_ROOT):
            if fn.startswith("ZFlo-unsigned") and fn.endswith(".ipa") and "local" not in fn:
                p = os.path.join(PROJECT_ROOT, fn)
                if os.path.getsize(p) > 18_000_000:
                    candidates.append(p)
        if not candidates:
            sys.exit("错误：项目根目录下找不到可提取 Framework 的 CI IPA 包，请先放一个官方 ZFlo-unsigned-*.ipa 到根目录")
        ipa = sorted(candidates, key=os.path.getmtime, reverse=True)[0]
        print(f"==> 从 {ipa} 提取 Framework 与 Info.plist 模板...")
        with zipfile.ZipFile(ipa) as z:
            for n in z.namelist():
                if n.endswith("/"):
                    continue
                if n.startswith("Payload/ZFlo.app/Frameworks/") or n in ("Payload/ZFlo.app/Info.plist", "Payload/ZFlo.app/PkgInfo"):
                    rel = n[len("Payload/ZFlo.app/"):]
                    dst = os.path.join(CACHE_ROOT, "AppPayload", rel)
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    with open(dst, "wb") as f:
                        f.write(z.read(n))
        for fw in ("GRDB.framework", "MobileVLCKit.framework"):
            src = os.path.join(CACHE_ROOT, "AppPayload", "Frameworks", fw)
            dst = os.path.join(LINK_FW_DIR, fw)
            if os.path.exists(dst):
                shutil.rmtree(dst)
            shutil.copytree(src, dst)

    # MobileVLCKit 头模块
    vlc_headers = os.path.join(LINK_FW_DIR, "MobileVLCKit.framework", "Headers")
    if not os.path.exists(vlc_headers):
        tmp_h = r"C:\Users\33404\AppData\Local\Temp\vlckit_fw\MobileVLCKit.framework\Headers"
        if os.path.exists(tmp_h):
            shutil.copytree(tmp_h, vlc_headers)
        else:
            sys.exit("缺少 MobileVLCKit Headers 目录，请先恢复 C:\\Users\\33404\\AppData\\Local\\Temp\\vlckit_fw")
    modmap = os.path.join(LINK_FW_DIR, "MobileVLCKit.framework", "Modules", "module.modulemap")
    os.makedirs(os.path.dirname(modmap), exist_ok=True)
    with open(modmap, "w") as f:
        f.write('framework module MobileVLCKit {\n    umbrella header "MobileVLCKit.h"\n    export *\n    module * { export * }\n}\n')

    # 真机 arm64 GRDB.swiftmodule（必须与 pod 的 -DSQLITE_ENABLE_FTS5 一致）
    if not os.path.exists(grdb_mod):
        print("==> 编译 arm64 GRDB.swiftmodule ...")
        bridge = os.path.join(CACHE_ROOT, "grdb_bridge.h")
        with open(bridge, "w") as f:
            f.write(f'#include <string.h>\n#include "D:/kxbuild-dl/pods/GRDB.swift-6.24.1/Support/grdb_config.h"\n')
        gfiles = []
        for r, _, fs in os.walk(GRDB_SRC):
            for fn in fs:
                if fn.endswith(".swift"):
                    gfiles.append(os.path.join(r, fn))
        cmd = [SWIFTTC, "-emit-module", "-module-name", "GRDB", "-target", "arm64-apple-ios26.0",
               "-sdk", SDK, "-swift-version", "5", "-DSQLITE_ENABLE_FTS5",
               "-import-objc-header", bridge, "-module-cache-path", MODCACHE,
               "-emit-module-path", grdb_mod] + gfiles
        subprocess.run(cmd, check=True)


def collect_swift():
    out = []
    for r, _, fs in os.walk(os.path.join(PROJECT_ROOT, "ZFlo")):
        for fn in sorted(fs):
            if fn.endswith(".swift"):
                out.append(os.path.join(r, fn))
    return sorted(out)


def base_args():
    return [
        "-target", "arm64-apple-ios26.0", "-sdk", SDK, "-swift-version", "5",
        "-I", MODULES_DIR, "-F", LINK_FW_DIR,
        "-plugin-path", KXBIN,
        "-load-plugin-executable", rf"{KXBIN}\SwiftUIMacros-tool.exe#SwiftUIMacros",
        "-load-plugin-executable", rf"{KXBIN}\FoundationMacros-tool.exe#FoundationMacros",
        "-load-plugin-executable", rf"{KXBIN}\ObservationMacros-tool.exe#ObservationMacros",
        "-module-cache-path", MODCACHE, "-module-name", "ZFlo",
    ]


def run_typecheck():
    print(f"==> 执行 iOS 26 SDK 全量交叉类型检查 ({len(collect_swift())} 个 Swift 文件)...")
    r = subprocess.run([SWIFTTC] + base_args() + ["-typecheck"] + collect_swift(),
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    log = os.path.join(CACHE_ROOT, "last_typecheck.log")
    with open(log, "w", encoding="utf-8") as f:
        f.write(r.stdout + "\n" + r.stderr)
    errors = [l for l in (r.stdout + "\n" + r.stderr).splitlines() if re.search(r"\.swift:\d+:\d+:\s*error:", l)]
    if r.returncode != 0 or errors:
        for l in errors[:30]:
            print("  ERR:", l)
        sys.exit(f"TYPECHECK_FAILED (完整日志 {log})")
    print(f"TYPECHECK_OK (0 errors) - 日志: {log}")


def build_and_package(tag):
    ensure_deps()
    bin_path = os.path.join(OUT_DIR, "ZFlo")
    args = [SWIFTTC] + base_args() + [
        "-O", "-wmo",
        "-Xlinker", "-syslibroot", "-Xlinker", SDK,
        "-Xlinker", "-platform_version", "-Xlinker", "ios", "-Xlinker", "26.0", "-Xlinker", "26.2",
        "-Xlinker", "-rpath", "-Xlinker", "/usr/lib/swift",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
        "-Xlinker", "-rpath", "-Xlinker", "@loader_path/Frameworks",
    ]
    for fw in ("AVFoundation", "Photos", "MediaPlayer", "CryptoKit", "SwiftUI", "UIKit", "GRDB", "MobileVLCKit"):
        args += ["-Xlinker", "-framework", "-Xlinker", fw]
    args += ["-o", bin_path] + collect_swift()

    t0 = time.time()
    print(f"==> 本地交叉编译 arm64 Release 二进制 ({len(args)} args)...")
    r = subprocess.run(args, capture_output=True, text=True, encoding="utf-8", errors="replace")
    log = os.path.join(CACHE_ROOT, "last_build.log")
    with open(log, "w", encoding="utf-8") as f:
        f.write(r.stdout + "\n" + r.stderr)
    if r.returncode != 0:
        for l in (r.stdout + "\n" + r.stderr).splitlines():
            if re.search(r"\.swift:\d+:\d+:\s*error:|Undefined symbols|ld: ", l):
                print("  ERR:", l)
        sys.exit(f"BUILD_FAILED (完整日志 {log})")
    print(f"==> 编译链接完成，用时 {time.time() - t0:.1f}s")

    package_local_ipa(tag)


def package_local_ipa(tag):
    bin_path = os.path.join(OUT_DIR, "ZFlo")
    data = open(bin_path, "rb").read()
    magic, cputype, cpusub, filetype, ncmds = struct.unpack_from("<IIIII", data, 0)
    assert magic == 0xfeedfacf and filetype == 2, f"不是可执行文件 Mach-O: magic={magic:x} filetype={filetype}"
    off = 32
    rpaths, libs = [], []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd in (0xc, 0x80000018, 0x8000001f):
            noff = struct.unpack_from("<I", data, off + 8)[0]
            libs.append(data[off + noff:off + cmdsize].split(b"\x00")[0].decode("utf-8", "replace"))
        elif cmd == 0x8000001c:
            noff = struct.unpack_from("<I", data, off + 8)[0]
            rpaths.append(data[off + noff:off + cmdsize].split(b"\x00")[0].decode("utf-8", "replace"))
        elif cmd == 0x32:
            platform, minos, sdk, _ = struct.unpack_from("<IIII", data, off + 8)
            assert platform == 2 and (minos >> 16) <= 26, f"平台/minos 异常: {platform} {minos >> 16}"
        off += cmdsize
    assert rpaths == ["/usr/lib/swift", "@executable_path/Frameworks", "@loader_path/Frameworks"], f"RPATH 异常: {rpaths}"
    assert "@rpath/GRDB.framework/GRDB" in libs and "@rpath/MobileVLCKit.framework/MobileVLCKit" in libs

    info = plistlib.load(open(os.path.join(CACHE_ROOT, "AppPayload", "Info.plist"), "rb"))
    info["MinimumOSVersion"] = "26.0"
    payload_root = os.path.join(CACHE_ROOT, "Payload")
    appdir = os.path.join(payload_root, "ZFlo.app")
    if os.path.exists(payload_root):
        shutil.rmtree(payload_root)
    os.makedirs(os.path.join(appdir, "Frameworks"))
    shutil.copyfile(bin_path, os.path.join(appdir, "ZFlo"))
    shutil.copyfile(os.path.join(CACHE_ROOT, "AppPayload", "PkgInfo"), os.path.join(appdir, "PkgInfo"))
    with open(os.path.join(appdir, "Info.plist"), "wb") as f:
        plistlib.dump(info, f, fmt=plistlib.FMT_BINARY)
    for fw in ("GRDB.framework", "MobileVLCKit.framework"):
        shutil.copytree(os.path.join(CACHE_ROOT, "AppPayload", "Frameworks", fw), os.path.join(appdir, "Frameworks", fw))

    out_ipa = os.path.join(PROJECT_ROOT, f"ZFlo-unsigned-{tag}.ipa")
    with zipfile.ZipFile(out_ipa, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for r, _, fs in os.walk(payload_root):
            for fn in sorted(fs):
                full = os.path.join(r, fn)
                rel = ("Payload/" + os.path.relpath(full, payload_root)).replace("\\", "/")
                z.write(full, rel)
    with zipfile.ZipFile(out_ipa) as z:
        assert z.testzip() is None
    print(f"IPA_OK {out_ipa} ({os.path.getsize(out_ipa)} bytes)")


if __name__ == "__main__":
    if "--check" in sys.argv:
        ensure_deps()
        run_typecheck()
    else:
        tag = next((a for a in sys.argv[1:] if not a.startswith("-")), "")
        if not tag:
            tag = "local-" + time.strftime("%H%M%S")
        build_and_package(tag)
