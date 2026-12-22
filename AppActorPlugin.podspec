Pod::Spec.new do |s|
  s.name             = 'AppActorPlugin'
  s.version          = '0.0.1'
  s.summary          = 'AppActor native iOS plugin bridge for hybrid wrappers (Flutter, React Native).'
  s.homepage         = 'https://github.com/appactor/appactor-ios-sdk'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.author           = { 'AppActor' => 'dev@appactor.com' }
  s.source           = { :git => 'https://github.com/appactor/appactor-ios-sdk.git', :tag => s.version.to_s }

  s.ios.deployment_target = '16.0'
  s.swift_version = '5.9'

  s.source_files = 'Sources/AppActorPlugin/**/*.swift'
  s.dependency 'AppActor', '0.0.1'
end
