---
name: SwiftNVR Release
description: Build and publish a SwiftNVR GitHub beta release (DMG + SHA-256), tag it, and optionally update the Mac mini
---

# SwiftNVR release process

Use this when asked to cut/publish a SwiftNVR version or update the Mac mini from a release.

## Prepare

1. Confirm the version number and that the user approved publishing/deploying.
2. Verify the working tree contains only the intended changes (`git status`, `git diff --stat`).
3. Run the Kit tests:
   ```sh
   cd Packages/SwiftNVRKit
   swift test --scratch-path "$TMPDIR/opencode/swiftpm-reset"
   ```
   and a debug app build:
   ```sh
   cd /Users/jerry/Developer/SwiftNVR
   xcodebuild -project SwiftNVR.xcodeproj -scheme SwiftNVR -configuration Debug \
     -derivedDataPath .build/xcode -destination 'platform=macOS' build
   ```
4. If testing before publishing, build with `Scripts/release.sh`, zip `build/DerivedData/Build/Products/Release/SwiftNVR.app`, install on the mini (same swap steps as below) and verify; bump the version to a new unused beta while testing.

## Version and commits

1. Bump both version fields in `project.yml`:
   - `MARKETING_VERSION` (e.g. `1.0.0-beta.24`)
   - `CURRENT_PROJECT_VERSION` (monotonic integer, e.g. `27`)
2. Regenerate the Xcode project so `SwiftNVR.xcodeproj/project.pbxproj` matches:
   ```sh
   xcodegen generate
   ```
   (`Scripts/release.sh` also runs this, but commit the matching pbxproj with the version bump.)
3. Commit source changes **without** the version bump first, staging explicit paths. Do not use `git commit -a` when the version bump is already in the tree — it includes every tracked modified file.
4. Commit the version bump as `Release <version>`.
5. Tag `v<version>` on the release commit.

## Build and publish

1. Build the signed-ad-hoc release (default is ad-hoc signed, not notarized):
   ```sh
   Scripts/release.sh
   ```
   Outputs:
   - `build/SwiftNVR-<version>.dmg`
   - `build/SwiftNVR-<version>.dmg.sha256`
2. Verify checksum and record it:
   ```sh
   shasum -a 256 build/SwiftNVR-<version>.dmg
   ```
3. Write release notes to a file using an absolute path (avoid shell variable/heredoc pitfalls). Mention fixes, known limitations, and the ad-hoc signed first-launch note (`right-click → Open`).
4. Push `main` and the tag, then create the prerelease with **both** assets:
   ```sh
   gh release create v<version> \
     build/SwiftNVR-<version>.dmg \
     build/SwiftNVR-<version>.dmg.sha256 \
     --prerelease --title "SwiftNVR <version>" --notes-file /absolute/path/notes.md
   ```
   **The `.sha256` asset is required by the in-app updater** — a release missing it cannot auto-update (this happened on beta.17).
5. Verify:
   ```sh
   gh release view v<version> --json assets -q '.assets[] | .name + " " + (.size|tostring)'
   ```

## Update the Mac mini (only when asked)

Host: `jerry@Jerrys-M1-Mac-mini.local`. Read-only unless the user explicitly asked to update it.

1. Back up the database and verify it:
   ```sh
   B="$HOME/SwiftNVR-backup-beta<N>"; mkdir -p "$B"; cd "$B"
   sqlite3 "file:$HOME/Library/Application Support/SwiftNVR/swiftnvr.sqlite?mode=ro" ".backup $B/swiftnvr.sqlite"
   sqlite3 swiftnvr.sqlite "pragma integrity_check"
   ```
2. Download the published release DMG and `.sha256` from GitHub and verify:
   ```sh
   U=https://github.com/Aetherix-code/SwiftNVR/releases/download/v<version>
   curl -sfLO $U/SwiftNVR-<version>.dmg; curl -sfLO $U/SwiftNVR-<version>.dmg.sha256
   shasum -a 256 -c SwiftNVR-<version>.dmg.sha256
   ```
3. Mount, stage, verify signature, quit gracefully, wait for exit, replace app, clear quarantine, relaunch:
   ```sh
   hdiutil attach -nobrowse -quiet -mountpoint "$B/mnt" SwiftNVR-<version>.dmg
   rm -rf staged.app; ditto mnt/SwiftNVR.app staged.app
   hdiutil detach -quiet "$B/mnt"; rmdir mnt
   codesign --verify --deep --strict staged.app
   osascript -l JavaScript -e 'ObjC.import("AppKit"); const a=$.NSRunningApplication.runningApplicationsWithBundleIdentifier("app.swiftnvr.SwiftNVR").js; a.forEach(x=>x.terminate); a.length'
   for i in $(seq 60); do pgrep -x SwiftNVR >/dev/null || break; sleep 1; done
   # only replace if the old process actually exited
   rm -rf /Applications/SwiftNVR.app; ditto staged.app /Applications/SwiftNVR.app
   xattr -cr /Applications/SwiftNVR.app
   rm -rf staged.app SwiftNVR-<version>.dmg*
   open /Applications/SwiftNVR.app
   ```
4. Verify version and logs (log show on the remote Mac can be slow; filter by subsystem):
   ```sh
   defaults read /Applications/SwiftNVR.app/Contents/Info CFBundleShortVersionString
   /usr/bin/log show --last 2m --predicate 'process == "SwiftNVR" AND subsystem == "com.swiftnvr.SwiftNVR"' --style compact \
     | grep -E 'HKSV pipeline created|HKSV pipeline stalled|pipeline error|HDS stream error|HKSV audio pass-through|HDS open rejected busy'
   ```
   Expect 12 `HKSV pipeline created` (all `hardware=true`), 10 `HKSV audio pass-through 16000Hz 1ch` on the mini (2 PCMA cameras fall back), no errors, and successful HDS recording opens. Remove any temporary remote test directory (`~/SwiftNVR-test`).
5. Remember the mini has no Accessibility/Automation permission for the remote shell — you cannot programmatically close its window; ask the user, or hide the app via `NSRunningApplication.hide()` to test the off-screen path.

## Notes on measuring after deploy

- Use read-only `sqlite3 file:...?mode=ro` for DB checks; never modify/delete user data without explicit permission and a backup.
- Off-screen CPU/UI behavior: `CGWindowListCopyWindowInfo` confirms whether a window is onscreen; `sample SwiftNVR 10` + `top -pid` show whether UI timers/previews are active. Closing/hiding the window should leave `PreviewFrameScaler` / `TimelineView` at 0.
- Known current limitations to mention in notes if relevant: 4K camera hardware-decoder frame skips on overloaded cameras; occasional HKSV recorder stalls are logged and self-rebuilt; classic HKSV is H.264/AAC.
