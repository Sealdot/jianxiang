# Jianxiang

A local-first notebook for the Mac menu bar, iPhone and web. Capture a sentence, a link or a page photo without picking a folder. Open one timeline when you want to find it again.

[Download for Mac](https://github.com/Sealdot/jianxiang/releases/latest) · [How it works](docs/interaction.md) · [Design and research](docs/product.md) · [Tests](docs/testing.md)

## Try it in a minute

1. Click the book in the Mac menu bar or press **Control + Option + Space**.
2. Write `《The Living River》 Return at low tide`. Press **Return**. The editor verifies the local save and gets out of the way.
3. Capture a second passage with the same title. Click the book again and choose **Open Jianxiang**. Open either passage to see the other one.

<img src="docs/images/capture.png" width="560" alt="The Mac Quick Capture editor with a single thought and no category picker">

**Shift + Return** inserts a line break. **Escape** keeps a draft. While composing with an input method, finish or cancel the candidate first. Click the book again to resume.

Use **Command + F** in the editor to open the timeline and **Command + N** there to resume writing. Right-click the book for settings and tools.

## One timeline

A short headline and a category help you scan the list. Open a row for the original text and attachments. **To sort** shows just the entries that need a decision. You can keep an entry exactly as it is. An exact book title can connect passages. A shared keyword only suggests a link.

![Web timeline with recent captures, search, stars and an optional To sort filter](docs/images/home.png)

<details>
<summary>See a related passage and a manual decision</summary>

![The reference to a matching book appears beside the original](docs/images/related.png)

![Manual category choices are available when reviewing an uncertain note](docs/images/sort.png)

</details>

## Get the Mac app

Requires macOS 14 or later. The [release](https://github.com/Sealdot/jianxiang/releases/latest) contains a universal build for Apple silicon and Intel, plus a checksum. It is ad hoc signed and has no Apple notarization. Gatekeeper may block a downloaded copy. You can build from source in Xcode with your own signing team. The core capture and review workflow works without a service, account or model.

If you already use Jianxiang, quit the older app and back up its local library before upgrading. The default Mac data location uses the same library identity. Do not run two copies against the same store. To try a separate local library with the global shortcut disabled, run the following from the folder containing the extracted app.

```sh
./Jianxiang.app/Contents/MacOS/JianxiangMac --jx-isolated-preview
```

## Run the optional web library

Use Python 3.12 and Node.js 22 with npm on macOS. Start from the repository root.

```sh
python3.12 -m venv .venv
.venv/bin/python -m pip install -r server/requirements.txt
npm ci --prefix web
npm run build --prefix web
JX_MODEL_PROVIDER=off ./scripts/library start
```

Open [the local library](http://127.0.0.1:8765) and use the menu to connect the browser with the pairing code printed in the terminal. To display the code again, run `./scripts/library pair-code` in another terminal. Keep the code private. To connect the Mac app, choose **Settings and tools → Connection settings**. A separate local library is never silently merged during pairing.

The service listens on loopback by default. Keep it there unless you have configured a protected connection. Use `./scripts/build-ocr` on a Mac with Xcode for optional image text recognition. `./scripts/build-semantic` enables optional search by meaning when supported by the system.

## Build the native apps

Open [the Xcode project](apple/Jianxiang.xcodeproj) and select **JianxiangMac** for Mac or **Jianxiang** for iOS 17 or later. For device deployment, use your signing team, set a unique `JX_BUNDLE_PREFIX` and enable the corresponding App Group for both the iOS app and its share extension. The checked-in project can be built directly. If you change [project.yml](apple/project.yml), regenerate it with XcodeGen.

## Your data

- Originals stay separate from derived labels, short headlines and links. Automatic sorting uses local rules. The optional draft tools have separate model settings. The command above disables model requests.
- A Mac record, a browser copy and a paired server library can have different sync states. Check recovery before clearing a browser profile or replacing a device. Stars on native devices are local.
- The service stores SQLite and files in `.data` by default. Run `./scripts/library backup` to create a server backup. It does not include independent device libraries. Keep backups private. They contain readable originals.
- External archiving and model-backed drafting can send selected content to configured destinations. Review any existing automation before reconnecting an old library.

## Development

[Reproduce the checks](docs/testing.md) or [read the interaction contract](docs/interaction.md). Use synthetic examples when reporting issues. Please leave private notes, browser data, pairing codes and credentials out of public reports.

Released under the [MIT License](LICENSE).
