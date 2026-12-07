Pod::Spec.new do |spec|
  spec.name = 'ScreenProtectionKit'
  spec.version = '0.1.0'
  spec.summary = 'Multi-window privacy overlays for inactive and captured iOS scenes.'
  spec.homepage = 'https://github.com/ZMsQRT/screen-protection-kit-ios'
  spec.source = { :git => 'https://github.com/ZMsQRT/screen-protection-kit-ios.git', :tag => "v#{spec.version}" }
  spec.license = { :type => 'MIT', :file => 'LICENSE' }
  spec.author = 'ScreenProtectionKit contributors'
  spec.ios.deployment_target = '18.0'
  spec.swift_version = '5.0'
  spec.source_files = 'Sources/ScreenProtectionKit/**/*.swift'
  spec.frameworks = 'SwiftUI', 'UIKit'
end
