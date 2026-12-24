require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

# The host app installs this through autolinking. New Architecture only (React Native 0.82+).
Pod::Spec.new do |s|
  s.name         = "react-native-ota"
  s.version      = package["version"]
  s.summary      = package["description"]
  s.homepage     = "https://github.com/react-native-ota/react-native-ota"
  s.license      = package["license"]
  s.authors      = { "react-native-ota" => "maintainers@example.com" }

  s.platforms    = { :ios => "15.1" }
  s.source       = { :git => "https://github.com/react-native-ota/react-native-ota.git", :tag => "v#{s.version}" }

  # ios/Module holds what needs React Native; the Swift package builds ios/RNOta without it.
  s.source_files = "ios/RNOta/**/*.{h,m,mm,swift}", "ios/Module/**/*.{h,m,mm}"

  # The Objective-C++ module imports the Swift half's generated header.
  s.pod_target_xcconfig = { "DEFINES_MODULE" => "YES" }
  # The archive extractor inflates with the system zlib.
  s.library = "z"

  # React Native's dependencies and codegen settings for a TurboModule.
  install_modules_dependencies(s)
end
