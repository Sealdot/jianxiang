# Jianxiang for iPhone 4.3

Use **Focus** for new notes and **Library** for saved originals, reading status and local search. Capture works without an account. A model connection is optional.

## Find a passage

Try **Library** with `Amber Beacon`, then ask `What did I write about Amber Beacon?` in **Ask**. Chinese text also works. Try `琥珀航标` and `琥珀航标如何使用？`. Search uses the full text already saved on the phone. It can recognize quoted phrases and common question forms in English and Chinese. It does not visit a site or run OCR when you type.

- A result names the matching part and shows the words in context. Open it to view the associated image, PDF or original link. When other parts in that note contain the same words, expand **Also found in this note**.
- Choose **Read saved text** to check the passage saved on your device. **Open live webpage** visits the current site, where the text may have changed. For a photo or PDF, open the original file separately. If an excerpt appears more than once in a verified image or PDF, you can open the file or read its saved text from the start. The app does not infer a page number or draw a box on the original.
- In **Ask**, choose **View source** to check a local match. Setting up AI is optional. If the note has been removed, you can still read the saved excerpt. If the text has changed or the quote has more than one possible location, the app avoids jumping to an unverified match.
- Use **Clear search** to remove the query and keep the current filters and section. When no notes match, try different words. If a filter is active, **Clear filters** keeps your query in place.
- A stored analysis may refer to older text. Check any warnings about unread sources, partial extraction or an earlier analysis. Extraction covers up to 40 PDF pages and 48,000 body characters per source. Only available text is searchable.

While you type in **Focus**, one older passage can appear with the shared words. Tap to read the earlier note or dismiss it for this draft. This lookup runs locally and leaves the draft unchanged. The note detail view also suggests a related passage when it finds a distinctive phrase.

## Read a mixed note

1. Save a note with a photo and two links. Open **Library → Revisit notes**. The selection respects your Library filters. **View last report** or **Review unfinished reading** takes you back to earlier work.
2. Select **Images & PDFs** and leave analysis off. Text recognition runs on the device. The note stays partly read while links are pending. Select **All** in the list to reread previously handled notes in the chosen scope.
3. Choose **Links** to revisit websites or **All** in the source picker to include attachments. Check the planned visit count. Sites can see requests. Confirmed imports and manually supplied text are reused.
4. If a site asks for verification, use **Open & Import** to review the visible text, or choose **Add text or screenshot** under the matching source. Check the address and recognized text before saving. Only the text is added. The original and other links keep their own status.

For previously saved text, choose **Analyze notes** in **Revisit notes**. It is available directly in Library for text-only selections. You can review the text separately from rereading files or visiting websites.

New selections start with analysis off. When enabled, analysis can send the first 12,000 characters of the combined note and saved source text, including earlier extractions, and the capture time to your provider. Reading only attachments controls which sources are fetched. The analysis input can still include saved link text. Image requests require the separate vision option. Embeddings and provider requests may incur charges. Check a paused run’s saved options before resuming.

An Ask passage can come from anywhere within saved text, including beyond the analysis limit. Each passage is capped at 640 characters. Review the selected passages and optional earlier exchange before sending a question to a provider.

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
