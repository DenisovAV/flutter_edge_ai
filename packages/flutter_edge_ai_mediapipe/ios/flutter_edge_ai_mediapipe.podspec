#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint flutter_edge_ai_mediapipe.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'flutter_edge_ai_mediapipe'
  s.version          = '2.0.0'
  s.summary          = 'Privacy manifest for the flutter_edge_ai MediaPipe connector on iOS.'
  s.description      = <<-DESC
Carries the PrivacyInfo.xcprivacy for Google's MediaPipe vision libraries,
which the flutter_edge_ai_mediapipe connector ships through Native Assets
(mediapipe_vision). The pod has no source code.
                       DESC
  s.homepage         = 'https://github.com/DenisovAV/flutter_edge_ai'
  s.license          = { :file => '../../flutter_edge_ai/LICENSE' }
  s.author           = { 'Flutter Berlin' => 'flutter@flutterberlin.dev' }
  s.source           = { :path => '.' }
  # Google's iOS libraries (mediapipe_vision, through Native Assets) call APIs
  # on Apple's required-reason list and carry no manifest, and Native Assets
  # cannot add one: this pod's bundle declares them (categories and reasons from
  # Google's doc/privacy_and_licenses.md, which marks the reasons as unconfirmed).
  s.resource_bundles = {
    'flutter_edge_ai_mediapipe_privacy' => ['Resources/PrivacyInfo.xcprivacy']
  }
  s.dependency 'Flutter'
  # 15.0 is the floor of Google's vision library (MediaPipeTasksVisionC has
  # minos 15.0; mediapipe_core lists ios/arm64 at 15.0). 1.4.x's MediaPipe
  # GenAI pods needed 16.0.
  s.platform = :ios, '15.0'
end
