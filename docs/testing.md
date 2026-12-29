# Release checks

Use a clean checkout, the dependencies from [the setup guide](setup.md#web-library) and a built web client. The service tests generate their own pairing credentials and temporary libraries. The test data is synthetic. Never point a fixture at a personal library.

## Reproduce the automated checks

```sh
.venv/bin/python tests/test_timeline.py
.venv/bin/python tests/test_browser.py
mkdir -p .build/offline
(cd web && node offline-test.mjs dist ../.build/offline)
bash tests/native31/run.sh
(cd tools/transcript && python3 -IBS test_evidence.py)
bash tests/native32/run.sh
bash tests/native33/run.sh
bash tests/native41/run.sh
bash tests/native42/run.sh
bash tests/native42/run.sh --link-flow
bash tests/native42/run.sh --migration
bash tests/native43/run.sh
.venv/bin/python tests/native43/roundtrip.py
```

The Mac suite checks the English and Simplified Chinese resource keys and argument positions, compiles one binary and runs the six checks in separate temporary homes. Pass `timeline`, `capture`, `appearance`, `weread`, `wechat` or `douyin` to run one group. The default run uses local fixtures only. The [Mac workflow](../.github/workflows/mac.yml) checks each relevant pull request, builds a universal archive and verifies it after extraction. A newer commit supersedes an older run on that pull request. Verify the merged Git tree matches the tested head before publishing the download.

The browser checks use Playwright Core and an installed Chrome. Set `CHROME_PATH` for the paired walkthrough and `JX_CHROME` for the offline walkthrough if the browser is outside the standard macOS Applications directory. The Swift probes require macOS and Xcode. The capture probe runs without presenting a window.

| Suite | Expected result |
|---|---|
| Service | Six tests covering 60 classification examples, alternative markers, long headlines, original versions, restart, competing changes, scope checks, deleted links, duplicate card names and filtering before pagination. |
| Paired web | Capture a new passage, reload, verify six entries, remove and restore a matching book, sort and undo. Check for horizontal overflow at 1100 and 390 pixels. |
| Independent browser | Test focus, composition, line breaks, draft recovery, drops or attachments, suggestions, manual classification, stars and search with no service writes. |
| Mac retrieval | Exercise search, filters, both at once and opening a selected result. Verify quote boundaries, switching links, stale text and a private test pasteboard. |
| Mac capture | Check panel placement, initial focus, transient focus loss, user-initiated focus changes, disabled empty saves, draft handoff to the timeline, attachment controls, Return, keypad Enter, modifiers, composition routing, Escape, separate IDs, rollback, missing originals and conflict recovery. |
| Appearance and readers | Check light and dark controls, saved and unsaved states, narrow windows, article position, short posts, restricted pages and video attribution. |
| WeRead | Read legacy failure receipts in both languages. Verify a retry checks the account and requests only the affected year. For an annual 499 on a past year, check all twelve reports before applying any change. Reject out-of-period, incomplete and inconsistent months. Preserve unrelated problems and the previous full sync time. Simulate a failed year, a missing page, an account change, repeated imports, a lost acknowledgement, a restart and cancellation. Verify partial data remains searchable. |
| Transcript experiment | Check verbatim quotes, offsets, timestamps, split negatives, upper bounds, decimal boundaries, short steps, stale references and abstention using fictional text. |
| Native timeline | Check 47 assertions on classification, matching, local decisions, persistence, scope and conflict handling with synthetic stores. |

The 4.3 recall suite covers a marker after 12,000 characters, source-specific excerpts, ambiguous and stale history, OCR line breaks, manual additions, privacy boundaries and draft suggestions. The round trip starts a disposable loopback service, stops it for Mac quick capture, restarts it and checks the ID and text in a headless browser. A second local library then exercises the same search and fetch functions as the iPhone remote view. This command runs on a Mac and needs the built web client. Run a separate simulator or phone check for the iPhone UI.

The iPhone suites use isolated stores and fake provider responses. The migration suite covers mixed OCR and links, corrections for individual articles, legacy recovery, interrupted transfers, damaged files and conflicting text. The [OCR fixture](../tests/fixtures/README.md) is a public book page. The optional archived article corpus is separate. Live site checks are outside the default suite.

For a signed build, run the [standalone identity check](iphone.md#upgrade-without-changing-libraries). On Windows, run the [four-process persistence and recall suite](../windows/README.md#verification).

The rule matrix is a set of specified cases. It cannot predict classification accuracy on a real collection.

## Build without installing

```sh
xcodebuild -project apple/Jianxiang.xcodeproj -scheme JianxiangMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath .build/mac CODE_SIGNING_ALLOWED=NO build
xcodebuild -project apple/Jianxiang.xcodeproj -scheme Jianxiang -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath .build/ios CODE_SIGNING_ALLOWED=NO build
```

## Mac menu bar regression

An action being delivered to a status item does not establish that its window appeared. Check visibility on the active screen and input focus separately. Use a temporary library. Do not type test notes into a personal library.

1. Start from another app with the menu bar visible. Click the book once. Confirm a single editor remains visible below the icon for at least a second. Type without clicking the text area.
2. Click the book again. The same text should remain. Press Escape, reopen and verify the draft. During composition, Escape should cancel the candidate before dismissing the editor.
3. Save with Return. Verify a brief confirmation, one new record and an empty editor on the next click. Press Return on the empty editor and check the record count again.
4. Attach a file and press Command + F. Without clicking anywhere, type a query and verify that the search results change. Press Command + N with focus still in search. Check the original draft and attachment, then cancel the file picker and resume typing.
5. Click another app to leave the editor. Confirm that the other app keeps keyboard focus. Repeat using the keyboard shortcut and a second display. Check right-click and Control-click independently.

## Manual checklist

Use a new library with no personal content. This list separates checks that require an interactive session or device from the automated release checks.

- [ ] Invoke the editor over a full-screen app. Save, confirm focus returns to the source app, then repeat with a non-Latin input method. The first Return confirms the candidate.
- [ ] Use VoiceOver and keyboard navigation with no mouse. Check the shortcut conflict message, focus order, buttons, filter names and dark appearance.
- [ ] Quit midway through a mixed capture. After restarting, remove or reselect a missing attachment. Compare the final bytes and text with the intended originals.
- [ ] Use the iOS share extension on a signed device. Reopen the main app while offline, then pair and reconnect. Check that independent entries are still separate.
- [ ] Make competing decisions on two devices. Reopen the entry, choose a version and confirm a single result. Check the local-only star boundary.
- [ ] Back up the service. Restore to a **new directory**. Verify files, original history, decisions, and the new service identity before considering any migration.

Before distributing a Mac archive, verify its SHA-256 digest and run `codesign --verify --deep --strict` on the extracted app. Ad hoc integrity verification does not provide Developer ID identity or Apple notarization.
