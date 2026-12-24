Pod::Spec.new do |s|
  s.name             = 'aliyun_voice'
  s.version          = '0.0.1'
  s.summary          = 'Aliyun Voice SDK Flutter plugin - ASR + TTS'
  s.description      = <<-DESC
  Flutter plugin wrapping Aliyun NUI SDK for speech recognition (ASR) and text-to-speech (TTS).
                       DESC
  s.homepage         = 'https://github.com/p1aywind/aliyun_voice'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'p1aywind' => 'p1aywind@example.com' }
  s.source           = { :path => '.' }

  # SPM 布局：源码与 xcframework 都放在 aliyun_voice/ 包目录内，CocoaPods 与 SPM 共用一份。
  s.source_files     = 'aliyun_voice/Sources/aliyun_voice/**/*.{h,m}'
  s.public_header_files = 'aliyun_voice/Sources/aliyun_voice/include/**/*.h'

  s.vendored_frameworks = 'aliyun_voice/nuisdk.xcframework'
  s.resource_bundles = {
    'AliyunVoice' => ['aliyun_voice/nuisdk.xcframework/ios-arm64/nuisdk.framework/Resources.bundle/**/*']
  }

  s.pod_target_xcconfig = {
    'OTHER_LDFLAGS' => '$(inherited) -framework "nuisdk"'
  }

  s.platform         = :ios, '12.0'
  s.swift_version    = '5.0'

  s.frameworks       = 'Foundation', 'AVFoundation', 'AudioToolbox'
  s.dependency        'Flutter'
end
