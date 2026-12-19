# V8 16.1.169.4 adds modern DrumBrake exception handling for Dart 3.14.
v8=ad0155d108f066b65cc1a87105f33f7c9e10adc0
os=ios; jobs=3; ext=dylib
environment=${target#ios-}
flags="target_platform=\"iphoneos\"
target_environment=\"${environment%-arm64}\"
ios_enable_code_signing=false
ios_deployment_target=\"15.0\"
v8_enable_lite_mode=true
v8_jitless=true
v8_enable_turbofan=false
v8_enable_pointer_compression=true
v8_enable_drumbrake=true
v8_drumbrake_bounds_checks=true"
