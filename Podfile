platform :ios, '16.0'

target 'HDRPlusProto' do
  use_frameworks!
  # Runtime de TensorFlow Lite (con delegado Metal) para correr los modelos del pack local.
  pod 'TensorFlowLiteSwift', :subspecs => ['Core', 'Metal']
end

post_install do |installer|
  installer.pods_project.targets.each do |t|
    t.build_configurations.each do |c|
      c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
    end
  end
end
