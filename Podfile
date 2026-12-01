# ZFlo iOS 独立版 —— 依赖管理
# VLCKit 提供全格式解码（mkv/avi/flv/rmvb/ts/webm + 网络流），LGPL 二进制
# 版本说明：GRDB.swift 的 CocoaPods 版本最高 6.24.1；VLCKit 最高 3.7.3
# 本机网络受限时可设 USE_TUNA_MIRROR=1 使用清华镜像源（需能 clone 其 git specs）
source 'https://mirrors.tuna.tsinghua.edu.cn/git/CocoaPods/Specs.git' if ENV['USE_TUNA_MIRROR']

platform :ios, '16.0'

target 'ZFlo' do
  use_frameworks!
  # iOS 版是 MobileVLCKit（CocoaPods 上的 VLCKit 3.7.x 是 macOS 版）
  pod 'MobileVLCKit', '~> 3.7.3'
  pod 'GRDB.swift', '~> 6.24'
end

# 侧载构建：跳过签名，产物 .ipa 直接可用 TrollStore/AltStore
post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
      config.build_settings['CODE_SIGNING_REQUIRED'] = 'NO'
    end
  end
end
