# Release checks

Use a clean checkout, the dependencies from [the setup guide](../README.md) and a built web client. The service tests generate their own pairing credentials and temporary libraries. The test data is synthetic. Never point a fixture at a personal library.

## Reproduce the automated checks

```sh
.venv/bin/python tests/test_timeline.py
.venv/bin/python tests/test_browser.py
mkdir -p .build/offline
(cd web && node offline-test.mjs dist ../.build/offline)
bash tests/mac31/run.sh
bash tests/native31/run.sh
```

The browser checks use Playwright Core and an installed Chrome. Set `CHROME_PATH` for the paired walkthrough and `JX_CHROME` for the offline walkthrough if the browser is outside the standard macOS Applications directory. The Swift probes require macOS and Xcode. The capture probe runs without presenting a window.

| Suite | Expected result |
|---|---|
| Service | Six tests covering 60 classification examples, alternative markers, long headlines, original versions, restart, competing changes, scope checks, deleted links, duplicate card names and filtering before pagination. |
| Paired web | Capture a new passage, reload, verify six entries, remove and restore a matching book, sort and undo. Check for horizontal overflow at 1100 and 390 pixels. |
| Independent browser | Test focus, composition, line breaks, draft recovery, drops or attachments, suggestions, manual classification, stars and search with no service writes. |
| Mac capture | Check Return, keypad Enter, Shift, Command, composition routing, Escape, separate IDs, failed replacement rollback, missing originals and conflict recovery. |
| Native timeline | Check 47 assertions on classification, matching, local decisions, persistence, scope and conflict handling with synthetic stores. |

The rule matrix is a set of specified cases. It cannot predict classification accuracy on a real collection.

## Build without installing

```sh
xcodebuild -project apple/Jianxiang.xcodeproj -scheme JianxiangMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath .build/mac CODE_SIGNING_ALLOWED=NO build
xcodebuild -project apple/Jianxiang.xcodeproj -scheme Jianxiang -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath .build/ios CODE_SIGNING_ALLOWED=NO build
```

## Manual checklist

Use a new library with no personal content. This list separates checks that require an interactive session or device from the automated release checks.

- [ ] Invoke the editor over a full-screen app. Save, confirm focus returns to the source app, then repeat with a non-Latin input method. The first Return confirms the candidate.
- [ ] Use VoiceOver and keyboard navigation with no mouse. Check the shortcut conflict message, focus order, buttons, filter names and dark appearance.
- [ ] Quit midway through a mixed capture. After restarting, remove or reselect a missing attachment. Compare the final bytes and text with the intended originals.
- [ ] Use the iOS share extension on a signed device. Reopen the main app while offline, then pair and reconnect. Check that independent entries are still separate.
- [ ] Make competing decisions on two devices. Reopen the entry, choose a version and confirm a single result. Check the local-only star boundary.
- [ ] Back up the service. Restore to a **new directory**. Verify files, original history, decisions, and the new service identity before considering any migration.

Before distributing a Mac archive, verify its SHA-256 digest and run `codesign --verify --deep --strict` on the extracted app. Ad hoc integrity verification does not provide Developer ID identity or Apple notarization.
