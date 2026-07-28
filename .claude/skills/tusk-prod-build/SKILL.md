---
name: tusk-prod-build
description: Build Tusk in Release mode and copy to ~/Applications
disable-model-invocation: false
allowed-tools: Bash, Read
---

# Tusk Production Build

Build Tusk in Release configuration and copy the app to ~/Applications for use.

## Steps

### 1. Build in Release mode

```
xcodebuild \
  -project Tusk.xcodeproj \
  -scheme Tusk \
  -configuration Release \
  -destination "platform=macOS" \
  build
```

Capture the full output.

### 2. Copy to ~/Applications

Once the build succeeds, copy the built app to ~/Applications:

```
cp -r "$(xcodebuild -project Tusk.xcodeproj -scheme Tusk -configuration Release -showBuildSettings 2>/dev/null | grep BUILT_PRODUCTS_DIR | head -1 | awk '{print $3}')/Tusk.app" ~/Applications/
```

### 3. Verify

Confirm the app is in ~/Applications and is ready to use.

## Error handling

**If the command fails or produces errors:**
- Read the error output carefully.
- Identify the root cause. Common failure categories:
  - **Compile errors** — Swift/ObjC syntax or type errors; pinpoint the file and line.
  - **Linker errors** — missing frameworks or libraries.
  - **Code signing / provisioning** — Release builds may require proper signing configuration.
  - **Missing generated files** — project.yml out of sync; `xcodegen generate` may be needed first.
- Present the user with:
  1. A clear one-line summary of what went wrong.
  2. The specific error line(s) from the output (file path and line number if available).
  3. Concrete recommended actions to resolve it.
- Do NOT attempt to auto-fix — just diagnose and recommend.

## Success

Report success with:
- Build time summary
- Confirmation that app was copied to ~/Applications
- Note that it's ready to use
