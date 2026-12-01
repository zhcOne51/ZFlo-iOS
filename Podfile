# ZFlo iOS 独立版 —— 依赖管理
# VLCKit 提供全格式解码（mkv/avi/flv/rmvb/ts/webm + 网络流），LGPL 二进制
platform :ios, '16.0'

target 'ZFlo' do
  use_frameworks!
  pod 'VLCKit', '~> 3.7'
  pod 'GRDB.swift', '~> 6.29'
end

# 侧载构建（CI）：跳过签名，产物 .ipa 直接可用 TrollStore/AltStore
post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
      config.build_settings['CODE_SIGNING_REQUIRED'] = 'NO'
    end
  end
end
