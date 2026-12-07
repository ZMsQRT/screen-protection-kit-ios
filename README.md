# ScreenProtectionKit

A Swift CocoaPod for iOS 18+ that covers protected windows when their scene is inactive or captured. Add `pod 'ScreenProtectionKit', '0.1.0'`.

Use `SecureScreen.shared.setSecure(true)` or `view.screenProtection(true)`. Set `privacyAccessibilityLabel` to localized text. A custom `SecureScreen.Environment` and notification center allow isolated testing. This overlay covers inactive and captured scenes; it does not promise to prevent a system screenshot.

## CocoaPods

```ruby
source 'https://github.com/ZMsQRT/screen-protection-kit-ios.git'
source 'https://cdn.cocoapods.org/'

pod 'ScreenProtectionKit', '0.1.0'
```
