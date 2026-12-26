# Jianxiang for iPhone 4.2.2

Use **Focus** for new notes and **Library** for saved originals, reading status and local search. Capture works without an account. A model connection is optional.

## Read a mixed note

1. Save a note with a photo and two links. Open **Library → Read sources**.
2. Select **Images & PDFs** and leave analysis off. The app extracts text on the device without visiting the links. The note remains partly read until the links are handled.
3. Choose **Links** to read the sites, or use **Refresh saved links**. Inspect the visit count first. Sites can see the request. Confirmed imports and manually supplied sources are skipped.
4. If a site asks for verification, use **Open & Import** to review the visible text, or choose **Add text or screenshot** under the matching source. Check the address and recognized text before saving. Only the text is added. The original and other links keep their own status.

New selections start with analysis off. When enabled, analysis can send the first 12,000 characters of the combined note and saved source text, including earlier extractions, and the capture time to your provider. Reading only attachments controls which sources are fetched. The analysis input can still include saved link text. Image requests require the separate vision option. Embeddings and provider requests may incur charges. Check a paused run’s saved options before resuming.

## Upgrade without changing libraries

Back up the entire app container or device first. Keep the previous build and backup until you have checked old notes, attachments, added text and search after relaunch. An IPA contains the app, not your library. **Do not uninstall to refresh an expired signature.**

Use the same Apple team, bundle identifier, Keychain groups and storage mode as the previous installation. The standalone build uses the app's private library. The main Xcode project uses an App Group for the share extension. Changing modes can make an existing library inaccessible. An expired development profile requires a new signed build. The validity period depends on the profile.

For the standalone build, choose a fresh working folder and run these commands from the repository root on a Mac with Xcode, XcodeGen and a configured signing account. Supply the same signing team and prefix used before. The bundle ID ends in `.ios`.

```sh
work=$(mktemp -d)
./scripts/standalone-iphone "$work/phone"
xcodebuild -project "$work/phone/Jianxiang.xcodeproj" -scheme Jianxiang \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$work/build" -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$TEAM" JX_BUNDLE_PREFIX="$PREFIX" build
./scripts/verify-iphone-upgrade "$PREVIOUS_IPA" \
  "$work/build/Build/Products/Release-iphoneos/Jianxiang.app"
```

The last command checks a previous standalone development build against the candidate. It accepts locally built app folders or IPA files, verifies the candidate signature, checks profile expiry and compares device coverage and identity. An in-place install and a data check on the target phone are separate steps. Install over the existing app only after verification. Keep certificates, profiles, IPAs and private backups out of Git.

## Recover saved text

When the app reads a legacy source file, it copies it to a protected, record-local file named `.reading-v2.json`. The old `.sources-v1` file is retained. A single-source addition remains attached to that source. For multi-source notes the earlier text stays searchable on the whole note. The app does not guess which link it covered.

To repair an earlier partial transfer, use **Merge local libraries**, select the original library and merge the same records again. The app can fill missing text on identical records without duplicating the originals. Conflicting text or a damaged file stops the merge. Previously completed records may already be present. Keep both libraries, check the originals and work from backups before retrying. Each record is committed separately.

Saved readings stay in the on-device library. The normal sync manifest excludes them. A server backup does not contain these additions. A transfer does not copy the AI history or sync queue. Originals added to a paired library may sync to its server.
