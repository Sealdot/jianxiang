# Jianxiang for Windows 4.3.0

An English, offline notebook for 64-bit Windows. Save a thought, a web address or a file without choosing a category. Follow-ups have their own timestamps and leave the original intact. No account, network service, AI model or package download is required.

## Build and run

Use Windows 10 or 11 x64 with .NET Framework 4.8 or newer and Windows PowerShell 5.1 or PowerShell 7. The script uses the system's 64-bit .NET Framework C# compiler. From the repository root, run the following in PowerShell.

~~~powershell
.\windows\build.ps1 -Test
~~~

The script prints the path to **Jianxiang.exe** in a new temporary directory. To keep a build in a particular location, pass `-OutDir` with a **new** folder path. Run just the EXE to start. It is unsigned. The app requires the installed Windows framework and has no installer. Omit `-Test` for an application-only build.

## Try it

1. In **Quick capture**, write `《The Living River》 Find the old ferry`. Save with **Ctrl+Enter**. Add a second note with the same title enclosed in `《 》`. **Same book** searches for that exact marker when the original has a single distinct title.
2. Paste a standalone HTTP or HTTPS URL, or use the optional link field alongside text. **Copy link** copies the URL without visiting it.
3. **Attach file** includes a snapshot of one file up to 8 MiB when you save. Use **Save file** with a new destination to export the bytes. Treat files from other people's backups as untrusted.
4. Use **Ctrl+F** to search originals, URLs, file names and follow-ups. Search ignores case. **Esc** clears the focused search box. **Ctrl+N** returns to the current capture draft.
5. Select an entry and use **Add** or **Ctrl+Enter** in the bottom field for a follow-up. Unsaved drafts stay in memory while browsing. Save them before closing or backing up.

## Find a passage

Try **Ctrl+F** with a quotation, a file name, \`What did I write about Amber Beacon?\` or \`琥珀航标如何使用？\`. The timeline shows a short excerpt and identifies the original, link, file name or numbered follow-up. The reading pane scrolls to the highlighted words. Search covers all stored text, including long endings. It does not read the contents of attached files.

**Related** appears when an earlier note shares a distinctive phrase, such as a shared hashtag, quoted wording or a two-word proper name. The shared words appear below the note. The button opens the earlier entry and searches for the shared words. A book marker keeps its **Same book** shortcut. Clearing the search returns to the full timeline.

The 4.2.2 data format and location are unchanged. Keep a backup before updating.

## Storage and recovery

Saved records and attachments live in `%LOCALAPPDATA%\Jianxiang\Windows\notes.jxw`. The app keeps this file on the device. The library and its backups are **unencrypted**. Use a local folder for backups. The library limit is 64 MiB including XML and Base64 encoding. This edition targets small personal notebooks.

- **Back up** writes every saved note and attachment to a new `.jxw` file, even during a filtered search. Keep multiple independent copies. Existing files are never replaced by the export actions.
- **Restore** validates a Jianxiang Windows backup, then merges it. Identical records are skipped. Independent follow-ups are combined. If one identifier has different originals, both versions remain in the timeline, marked **Version**. Differing follow-ups with the same ID are also retained. Restoring the same backup again adds nothing.
- A write is staged beside the library and flushed before replacement. The preceding revision is retained as `notes.jxw.previous`. Only one writer can open the library. If a library cannot open, close the app, preserve the entire directory, and work from copies. Move the damaged library and previous revision together to a separate recovery folder. Start with an empty library and restore a known-good backup, or a copy of the previous revision renamed with a `.jxw` extension.
- This Windows format is independent of the Mac, iOS and web libraries. There is no cross-device sync, mobile backup importer, OCR, automatic URL fetching, permanent draft storage or editing/deletion of saved originals.

## Verification

`build.ps1 -Test` compiles `Tests.cs` against the finished EXE and runs four separate processes in a unique fixture directory beneath the build output. The checks cover hidden form controls, minimum window size, text and link capture, Unicode, search, file export, writer exclusion, restart, restore into a fresh library, branched follow-ups, repeated restores, ID collisions, rejected damaged input and external file changes. All examples use invented data. The test harness never opens the normal user library or displays a window. Native file dialogs and interactive desktop behavior still merit a manual check on the target system.

The Windows workflow also builds the 4.2.2 writer and opens its test notebook and backup with the current build. The download contains only the unsigned application executable.
