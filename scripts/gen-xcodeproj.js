#!/usr/bin/env node
/**
 * 在 Windows/Linux 上生成标准 Xcode 工程文件（替代 macOS 专属的 XcodeGen）
 * 用法: node scripts/gen-xcodeproj.js
 * 输出: ZFlo.xcodeproj/project.pbxproj + xcshareddata/xcschemes/ZFlo.xcscheme
 */
const fs = require('fs')
const path = require('path')
const crypto = require('crypto')

const ROOT = path.resolve(__dirname, '..')
const PROJECT_DIR = path.join(ROOT, 'ZFlo')
const OUT_DIR = path.join(ROOT, 'ZFlo.xcodeproj')

// 稳定 UUID：基于字符串 hash（24 位十六进制大写）
function uuid(key) {
  return crypto.createHash('md5').update(key).digest('hex').slice(0, 24).toUpperCase()
}

const TARGET_UUID = uuid('target:ZFlo')
const PROJECT_UUID = uuid('project:ZFlo')
const MAIN_GROUP_UUID = uuid('group:main')
const PRODUCTS_GROUP_UUID = uuid('group:Products')
const ZFLO_GROUP_UUID = uuid('group:ZFlo')
const RESOURCES_GROUP_UUID = uuid('group:ZFlo/Resources')
const APP_REF_UUID = uuid('product:ZFlo.app')
const SOURCES_PHASE_UUID = uuid('phase:Sources')
const FRAMEWORKS_PHASE_UUID = uuid('phase:Frameworks')
const RESOURCES_PHASE_UUID = uuid('phase:Resources')
const PROJ_CONFIG_LIST_UUID = uuid('configlist:project')
const TARGET_CONFIG_LIST_UUID = uuid('configlist:target')
const PROJ_DEBUG_UUID = uuid('config:project:Debug')
const PROJ_RELEASE_UUID = uuid('config:project:Release')
const TARGET_DEBUG_UUID = uuid('config:target:Debug')
const TARGET_RELEASE_UUID = uuid('config:target:Release')

// 收集源文件：ZFlo 下所有 .swift（按目录分组）
const SWIFT_DIRS = ['App', 'Models', 'Player', 'Services', 'Views']
const groups = {} // dir -> [filename]
const allSwift = []
for (const dir of SWIFT_DIRS) {
  const abs = path.join(PROJECT_DIR, dir)
  if (!fs.existsSync(abs)) continue
  groups[dir] = fs.readdirSync(abs).filter(f => f.endsWith('.swift')).sort()
  for (const f of groups[dir]) allSwift.push({ dir, file: f })
}

// ---- PBXBuildFile / PBXFileReference ----
const buildFiles = []
const fileRefs = []
const sourcePhaseFiles = []

for (const { dir, file } of allSwift) {
  const refUuid = uuid(`file:ZFlo/${dir}/${file}`)
  const buildUuid = uuid(`build:ZFlo/${dir}/${file}`)
  fileRefs.push(
    `\t\t${refUuid} /* ${file} */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = ${file}; sourceTree = "<group>"; };`
  )
  buildFiles.push(
    `\t\t${buildUuid} /* ${file} in Sources */ = {isa = PBXBuildFile; fileRef = ${refUuid} /* ${file} */; };`
  )
  sourcePhaseFiles.push(`\t\t\t\t${buildUuid} /* ${file} in Sources */,`)
}

// Assets.xcassets
const ASSETS_REF_UUID = uuid('file:ZFlo/Resources/Assets.xcassets')
const ASSETS_BUILD_UUID = uuid('build:ZFlo/Resources/Assets.xcassets')
fileRefs.push(
  `\t\t${ASSETS_REF_UUID} /* Assets.xcassets */ = {isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = "<group>"; };`
)
buildFiles.push(
  `\t\t${ASSETS_BUILD_UUID} /* Assets.xcassets in Resources */ = {isa = PBXBuildFile; fileRef = ${ASSETS_REF_UUID} /* Assets.xcassets */; };`
)

// Info.plist（文件引用，不进构建阶段）
const INFO_REF_UUID = uuid('file:ZFlo/Info.plist')
fileRefs.push(
  `\t\t${INFO_REF_UUID} /* Info.plist */ = {isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; };`
)

// 产品引用
fileRefs.push(
  `\t\t${APP_REF_UUID} /* ZFlo.app */ = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = ZFlo.app; sourceTree = BUILT_PRODUCTS_DIR; };`
)

// ---- 目录分组 ----
const groupSections = []
const zfloChildren = []
for (const dir of SWIFT_DIRS) {
  if (!groups[dir]) continue
  const groupUuid = uuid(`group:ZFlo/${dir}`)
  zfloChildren.push(`\t\t\t\t${groupUuid} /* ${dir} */,`)
  const children = groups[dir]
    .map(f => `\t\t\t\t${uuid(`file:ZFlo/${dir}/${f}`)} /* ${f} */,`)
    .join('\n')
  groupSections.push(
    `\t\t${groupUuid} /* ${dir} */ = {\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n${children}\n\t\t\t);\n\t\t\tpath = ${dir};\n\t\t\tsourceTree = "<group>";\n\t\t};`
  )
}
zfloChildren.push(`\t\t\t\t${RESOURCES_GROUP_UUID} /* Resources */,`)
zfloChildren.push(`\t\t\t\t${INFO_REF_UUID} /* Info.plist */,`)

groupSections.push(
  `\t\t${RESOURCES_GROUP_UUID} /* Resources */ = {\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n\t\t\t\t${ASSETS_REF_UUID} /* Assets.xcassets */,\n\t\t\t);\n\t\t\tpath = Resources;\n\t\t\tsourceTree = "<group>";\n\t\t};`
)

const pbxproj = `// !$*UTF8*$!
{
\tarchiveVersion = 1;
\tclasses = {
\t};
\tobjectVersion = 56;
\tobjects = {

/* Begin PBXBuildFile section */
${buildFiles.join('\n')}
/* End PBXBuildFile section */

/* Begin PBXFileReference section */
${fileRefs.join('\n')}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
\t\t${FRAMEWORKS_PHASE_UUID} /* Frameworks */ = {
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
\t\t${MAIN_GROUP_UUID} = {
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t${ZFLO_GROUP_UUID} /* ZFlo */,
\t\t\t\t${PRODUCTS_GROUP_UUID} /* Products */,
\t\t\t);
\t\t\tsourceTree = "<group>";
\t\t};
\t\t${PRODUCTS_GROUP_UUID} /* Products */ = {
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t${APP_REF_UUID} /* ZFlo.app */,
\t\t\t);
\t\t\tname = Products;
\t\t\tsourceTree = "<group>";
\t\t};
\t\t${ZFLO_GROUP_UUID} /* ZFlo */ = {
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
${zfloChildren.join('\n')}
\t\t\t);
\t\t\tpath = ZFlo;
\t\t\tsourceTree = "<group>";
\t\t};
${groupSections.join('\n')}
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
\t\t${TARGET_UUID} /* ZFlo */ = {
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = ${TARGET_CONFIG_LIST_UUID} /* Build configuration list for PBXNativeTarget "ZFlo" */;
\t\t\tbuildPhases = (
\t\t\t\t${SOURCES_PHASE_UUID} /* Sources */,
\t\t\t\t${FRAMEWORKS_PHASE_UUID} /* Frameworks */,
\t\t\t\t${RESOURCES_PHASE_UUID} /* Resources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = ZFlo;
\t\t\tproductName = ZFlo;
\t\t\tproductReference = ${APP_REF_UUID} /* ZFlo.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t${PROJECT_UUID} /* Project object */ = {
\t\t\tisa = PBXProject;
\t\t\tattributes = {
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastUpgradeCheck = 1500;
\t\t\t\tTargetAttributes = {
\t\t\t\t\t${TARGET_UUID} = {
\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;
\t\t\t\t\t};
\t\t\t\t};
\t\t\t};
\t\t\tbuildConfigurationList = ${PROJ_CONFIG_LIST_UUID} /* Build configuration list for PBXProject "ZFlo" */;
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = "zh-Hans";
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t\t"zh-Hans",
\t\t\t);
\t\t\tmainGroup = ${MAIN_GROUP_UUID};
\t\t\tproductRefGroup = ${PRODUCTS_GROUP_UUID} /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t${TARGET_UUID} /* ZFlo */,
\t\t\t);
\t\t};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t${RESOURCES_PHASE_UUID} /* Resources */ = {
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t${ASSETS_BUILD_UUID} /* Assets.xcassets in Resources */,
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t${SOURCES_PHASE_UUID} /* Sources */ = {
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
${sourcePhaseFiles.join('\n')}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
\t\t${PROJ_DEBUG_UUID} /* Debug */ = {
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;
\t\t\t\tCOPY_PHASE_STRIP = NO;
\t\t\t\tDEBUG_INFORMATION_FORMAT = dwarf;
\t\t\t\tENABLE_TESTABILITY = YES;
\t\t\t\tGCC_OPTIMIZATION_LEVEL = 0;
\t\t\t\tGCC_PREPROCESSOR_DEFINITIONS = (
\t\t\t\t\t"DEBUG=1",
\t\t\t\t\t"$(inherited)",
\t\t\t\t);
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.0;
\t\t\t\tONLY_ACTIVE_ARCH = YES;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-Onone";
\t\t\t};
\t\t\tname = Debug;
\t\t};
\t\t${PROJ_RELEASE_UUID} /* Release */ = {
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;
\t\t\t\tCOPY_PHASE_STRIP = NO;
\t\t\t\tDEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
\t\t\t\tENABLE_NS_ASSERTIONS = NO;
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.0;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_COMPILATION_MODE = wholemodule;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-O";
\t\t\t\tVALIDATE_PRODUCT = YES;
\t\t\t};
\t\t\tname = Release;
\t\t};
\t\t${TARGET_DEBUG_UUID} /* Debug */ = {
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tCURRENT_PROJECT_VERSION = 1;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = ZFlo/Info.plist;
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.0;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"@executable_path/Frameworks",
\t\t\t\t);
\t\t\t\tMARKETING_VERSION = 1.0.0;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.zflo.player.ios;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSWIFT_EMIT_LOC_STRINGS = YES;
\t\t\t\tSWIFT_VERSION = 5.9;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
\t\t\t};
\t\t\tname = Debug;
\t\t};
\t\t${TARGET_RELEASE_UUID} /* Release */ = {
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tCURRENT_PROJECT_VERSION = 1;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = ZFlo/Info.plist;
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.0;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"@executable_path/Frameworks",
\t\t\t\t);
\t\t\t\tMARKETING_VERSION = 1.0.0;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.zflo.player.ios;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSWIFT_EMIT_LOC_STRINGS = YES;
\t\t\t\tSWIFT_VERSION = 5.9;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
\t\t\t};
\t\t\tname = Release;
\t\t};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
\t\t${PROJ_CONFIG_LIST_UUID} /* Build configuration list for PBXProject "ZFlo" */ = {
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t${PROJ_DEBUG_UUID} /* Debug */,
\t\t\t\t${PROJ_RELEASE_UUID} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t};
\t\t${TARGET_CONFIG_LIST_UUID} /* Build configuration list for PBXNativeTarget "ZFlo" */ = {
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t${TARGET_DEBUG_UUID} /* Debug */,
\t\t\t\t${TARGET_RELEASE_UUID} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t};
/* End XCConfigurationList section */
\t};
\trootObject = ${PROJECT_UUID} /* Project object */;
}
`

const scheme = `<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1500"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "${TARGET_UUID}"
               BuildableName = "ZFlo.app"
               BlueprintName = "ZFlo"
               ReferencedContainer = "container:ZFlo.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      shouldUseLaunchSchemeArgsEnv = "YES">
      <Testables>
      </Testables>
   </TestAction>
   <LaunchAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "${TARGET_UUID}"
            BuildableName = "ZFlo.app"
            BlueprintName = "ZFlo"
            ReferencedContainer = "container:ZFlo.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction
      buildConfiguration = "Release"
      shouldUseLaunchSchemeArgsEnv = "YES"
      savedToolIdentifier = ""
      useCustomWorkingDirectory = "NO"
      debugDocumentVersioning = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "${TARGET_UUID}"
            BuildableName = "ZFlo.app"
            BlueprintName = "ZFlo"
            ReferencedContainer = "container:ZFlo.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction
      buildConfiguration = "Debug">
   </AnalyzeAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
`

// 写出
const schemeDir = path.join(OUT_DIR, 'xcshareddata', 'xcschemes')
fs.mkdirSync(schemeDir, { recursive: true })
fs.writeFileSync(path.join(OUT_DIR, 'project.pbxproj'), pbxproj, 'utf8')
fs.writeFileSync(path.join(schemeDir, 'ZFlo.xcscheme'), scheme, 'utf8')

// 校验括号平衡
const open = (pbxproj.match(/{/g) || []).length
const close = (pbxproj.match(/}/g) || []).length
console.log(`OK: ZFlo.xcodeproj generated`)
console.log(`  swift files: ${allSwift.length}`)
console.log(`  braces: { ${open} / } ${close} ${open === close ? '✓' : '✗ MISMATCH'}`)
console.log(`  scheme: ZFlo.xcscheme`)
