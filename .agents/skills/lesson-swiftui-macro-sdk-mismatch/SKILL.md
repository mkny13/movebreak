---
name: lesson-swiftui-macro-sdk-mismatch
description: Use when a swiftc build fails with "plugin for module 'SwiftUIMacros' not found" (often followed by "'self' is immutable" errors on @State properties) on a Mac that has both Xcode and CommandLineTools.
metadata:
  mahler-id: lesson-swiftui-macro-sdk-mismatch
  created: 2026-12-24
  updated: 2026-12-24
  source: mkny13/movebreak#217
---

# SwiftUI macro plugin not found

This is a toolchain selection problem, not a source error. Do not edit the SwiftUI code.

1. Run `xcrun --show-sdk-path`. A CommandLineTools path explains the failure when Xcode is
   installed. Setting `DEVELOPER_DIR` alone may not change the reported SDK.
2. Point both variables at Xcode for the build command only:

   ```bash
   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
   SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk \
   ./scripts/build_app.sh
   ```

3. Report that verification needed this override. Do not change the machine's `xcode-select`.
