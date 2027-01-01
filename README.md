# Jianxiang

A local-first notebook for Mac, iPhone, Windows and the web. Save a thought, link or photo without choosing a folder. Search one timeline or follow a book title from one note to the next.

**[Download for Mac](https://github.com/Sealdot/jianxiang/releases/latest)** · [Install](docs/setup.md#mac) · [Web](docs/setup.md#web-library) · [iPhone 4.3](docs/iphone.md) · [Windows 4.3](windows/README.md)

<p>
<picture>
  <source media="(max-width: 600px)" srcset="docs/images/quick-capture-mobile.png">
  <img src="docs/images/quick-capture.png" alt="Mac Quick Capture with a passage from The Living River ready to save">
</picture>
</p>

**Stable Mac download · 3.2.9 · macOS 14 or later** · Apple silicon and Intel · Works offline without an account or server

This branch contains the **Mac 3.2.10 (19) source candidate** for [WeRead background sync](docs/mac.md#bring-in-weread-notes). The download above remains the stable release.

The downloadable Mac app is ad hoc signed and hasn’t been notarized by Apple. [Back up your library before upgrading](docs/setup.md#mac).

[Reading on Mac](docs/mac.md) covers WeRead highlights, WeChat articles, Douyin links and finding the original passage. See the [product roadmap](docs/product.md) for proposed experiments.

## Try it with two reading notes

1. Click the book in the menu bar or press <kbd>Control</kbd> + <kbd>Option</kbd> + <kbd>Space</kbd>.
2. Save each line as a separate note. Press <kbd>Return</kbd> to save and click the book to write again.

   `《The Living River》 Find the old ferry`<br>`《The Living River》 Return at low tide`
3. In [Quick Capture](docs/images/capture.png), press <kbd>⌘ F</kbd> and search for `low tide`. Double-click the result and follow the link to the ferry note.

Jianxiang marks both notes as **Reading** and links them because the titles inside `《 》` match. A shared keyword can suggest a link. You can unlink the notes without changing either original.

<p>
<picture>
  <source media="(max-width: 600px)" srcset="docs/images/same-book-mobile.png">
  <img src="docs/images/same-book.png" alt="The same example in the web app. The low tide note links to the ferry note and explains that both name the same book.">
</picture>
</p>

<details>
<summary>See the web timeline and how to sort a note</summary>

Scan short headlines and categories in one timeline. Open **To sort** to see just the entries that need a decision.

![Web timeline showing Reading, Plan, Idea and To sort alongside saved notes](docs/images/home.png)

Open a note to see the [original and its links](docs/images/related.png). For an uncategorized note, choose a category or select **Keep as is**. Either way, the original stays searchable.

![A note about a blue field notebook with category choices and Keep as is](docs/images/sort.png)

</details>

## Pick up where you left off

While writing, press <kbd>⌘ F</kbd> to look up an earlier note, then <kbd>⌘ N</kbd> to return to your draft with its attachments. Use <kbd>Shift</kbd> + <kbd>Return</kbd> for a new line or <kbd>Esc</kbd> to keep the draft for later.

## On Windows

[Build the Windows desktop app](windows/README.md) to capture and search offline, add follow-ups and restore backups. It uses a separate local library. Windows backups cannot be opened by the Apple apps.

## On iPhone and the web

[Find a passage on iPhone](docs/iphone.md) with a few remembered words. Library and Ask look through saved text, including the ends of long articles. Open the matching image, PDF or link, or read the quote in context. **Revisit notes** brings attachment reading, link refresh and analysis into one place. Use the [standalone upgrade checklist](docs/iphone.md#upgrade-without-changing-libraries) if you already have an independent installation.

[Build the iPhone app](docs/setup.md#native-builds) to share photos and links from other apps, or [run the web app](docs/setup.md#web-library) to write in your browser. Pair devices with a self-hosted library to share new entries. Existing standalone libraries stay separate. [See where your data lives and how to back it up.](docs/setup.md#data-and-backups)

---

When reporting an issue, use sample notes. Keep private text, browser data, pairing codes and credentials out of public reports.

[Interaction guide](docs/interaction.md) · [Design decisions](docs/product.md) · [Tests](docs/testing.md) · [MIT](LICENSE)
