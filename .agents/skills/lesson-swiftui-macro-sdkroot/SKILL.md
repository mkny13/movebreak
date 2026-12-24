---
name: lesson-swiftui-macro-sdkroot
description: Use when a direct swiftc build fails with "plugin for module 'SwiftUIMacros' not found" or "external macro implementation type 'SwiftUIMacros.StateMacro' could not be found" in SwiftUI code the change did not touch.
metadata:
  mahler-id: movebreak
  created: 2026-12-23
  updated: 2026-12-23
  source: mkny13/movebreak#211
---

# SwiftUI macro plugin not found

This is a toolchain and SDK mismatch, not a code error: do not edit the SwiftUI source.

Compare `xcode-select -p` with `xcrun --show-sdk-path`. If Xcode is selected but the SDK
resolves under CommandLineTools, set both for that one command:

```bash
X=/Applications/Xcode.app/Contents/Developer
DEVELOPER_DIR=$X SDKROOT=$X/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk ./scripts/build_app.sh
```

Do not change the machine-wide `xcode-select` setting.
