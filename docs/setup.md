[← Jianxiang](../README.md)

# Set up Jianxiang

The Mac app works on its own. Add the [web library](#web-library) if you want to run a server or pair devices. The [iPhone app](#native-builds) is available as source.

## Mac

The [latest release](https://github.com/Sealdot/jianxiang/releases/latest) includes a universal Mac app for Apple silicon and Intel on macOS 14 or later. The app is ad hoc signed and has no Apple notarization. If Gatekeeper blocks it, you can [build it in Xcode](#native-builds) with your own signing team.

**Upgrading?** Quit the old copy and back up `~/Library/Application Support/Jianxiang/` before replacing the app. Both copies use the same library by default. Run only one at a time.

1. In the release assets, download the Mac ZIP and `SHA256SUMS` into the same folder.
2. In Terminal, open that folder and run `shasum -a 256 -c SHA256SUMS`. Look for the ZIP filename followed by `OK` before extracting it.
3. Move `Jianxiang.app` to Applications and launch it. Click the book in the menu bar to write your first note. Right-click it for **Settings and tools**.

To try a separate library, quit the app and run this command from the folder containing `Jianxiang.app`. Preview mode uses separate preferences and disables the global shortcut by default.

```sh
./Jianxiang.app/Contents/MacOS/JianxiangMac --jx-isolated-preview
```

## Web library

Use Python 3.12 and Node.js 22 with npm on macOS. From the repository root, install the dependencies and build the web client once.

```sh
python3.12 -m venv .venv
.venv/bin/python -m pip install -r server/requirements.txt
npm ci --prefix web
npm run build --prefix web
```

Start the service with model requests disabled.

```sh
JX_MODEL_PROVIDER=off ./scripts/library start
```

- **Browser** — Open [the local library](http://127.0.0.1:8765) and choose **More options → Connect device**. Enter the code from Terminal and click **Connect library**. Run `./scripts/library pair-code` in another terminal to see it again. Keep this code private.
- **Mac** — Right-click the book in the menu bar. Choose **Settings and tools → Connection settings…** and enter the server address and pairing code.
- **Other devices** — The default address works only on the Mac running the service. Keep it on loopback unless you have configured a protected connection. Use HTTPS for a remote server.

Pairing leaves existing standalone notes in their original library. To copy Mac notes to the paired library, open **Settings and tools → Local libraries…**, select the source records and confirm the merge.

For optional image text recognition, run `./scripts/build-ocr` on a Mac with Xcode. For search by meaning on supported systems, run `./scripts/build-semantic`.

## Windows

The [Windows 4.2.2 guide](../windows/README.md) covers compiling, local capture, backups and recovery. The app uses a Windows-only library.

## Native builds

Existing standalone iPhone users should follow the [upgrade checklist](iphone.md#upgrade-without-changing-libraries) before changing signing settings. The table below describes the main project, including the optional share extension.

Open [Jianxiang.xcodeproj](../apple/Jianxiang.xcodeproj) in Xcode and choose a scheme.

| Scheme | Target | Setup |
| --- | --- | --- |
| `JianxiangMac` | macOS 14+ | Select your signing team to build a local copy. |
| `Jianxiang` | iOS 17+ | Choose your team, set a unique `JX_BUNDLE_PREFIX` and enable the same App Group for the app and the `JianxiangShare` extension. |

The repository includes the Xcode project. Regenerate it with XcodeGen only if you edit [project.yml](../apple/project.yml).

## Data and backups

Jianxiang stores the original separately from labels, headlines and links. Local rules handle sorting. Model-assisted drafts and external archives can send selected content to configured destinations. Review your automation settings before reconnecting an existing library.

- **Mac and iPhone** keep device records and pending transfers. Stars stay on the device. Back up standalone libraries separately.
- **Browser** storage can disappear when you clear a profile or close a private session. Check **Sync & recovery** before switching browsers or devices.
- **Server** data lives in `.data/` by default. Run `./scripts/library backup` from the repository root to write a ZIP to `.data-backups/`. It contains readable originals. Keep it private. The ZIP covers the server library only.

[Interaction guide](interaction.md) · [Build and test instructions](testing.md)
