[← Jianxiang](../README.md) · [Install or upgrade](setup.md#mac)

# Reading on Mac

Save a thought or a link first. Open the timeline with **⌘ F** to look it up. When you return with **⌘ N**, your unfinished draft and attachments are still there. Quick Capture follows your Mac’s light or dark appearance.

<img src="images/capture-dark.png" alt="Quick Capture in dark mode, with a reminder to take a camera on the next walk" width="560">

The 3.3 preview defaults to US English. Right-click the menu bar icon and choose **Settings and tools → Language · 语言 → 简体中文** for Simplified Chinese on the next launch. This leaves your text, shortcuts and library unchanged.

If a new capture falls outside a search or filter, use **Open last save** to keep the current view. **Clear search**, **Clear filters** and **Clear both** return to all records. Select a result to enable **Open**, or press Return in the search field for the first result.

## Follow a link back to the source

For a new WeChat article or a supported Douyin link, saving the note also requests the public page from the source. Offline saves still keep your original. Jianxiang does not use a signed-in browser session. A successful preview stays on this Mac. The original link and anything you wrote remain separate.

- Search for a phrase from an article or details from a video. Open the result to read, adjust the type size, copy the link or visit the source. The reader remembers your place during the session.
- A restricted or unavailable page keeps its URL. Use **Retry** when it becomes accessible. Use **Load page** to fetch an older uncached link. Upgrading does not revisit the links in your archive.
- The Mac app reads publicly available video details. It does not download the video or generate a transcript. The [offline transcript experiment](../tools/transcript/README.md) runs separately on existing text.

## Bring in WeRead notes

Choose **WeRead** at the bottom of the timeline or right-click the menu bar book and choose **Connect WeRead…**. To work offline, select **Import notes…** and choose a personal JSON or JSONL notes export from `weread-cli`. Import only files from the same account. Reimporting a note updates it by its source ID.

1. For online updates, choose **Get key** in the WeRead window. Paste your own key into the secure field. Successful verification saves the key in this Mac’s Keychain.
2. **Connect and sync** checks reading history, finished books and the notebook list. **On this Mac** counts local content. **Notes pending** indicates notes available at the source.
3. Click the pending book count, pick a title and select **Sync this book**. Check **Tracking** to refresh a book or stop tracking it. The separate all-books option is off by default and requires confirmation of permission.
4. Search by book, author, chapter, highlight or thought. A match deep in a long note shows the words around it. With a standalone library, the main timeline also finds WeRead entries. If you pair another library, use the separate WeRead window.

![WeRead example with fictional titles and notes in dark mode](images/weread-dark.png)

A history request can fail for one year while other books remain available. Use the retry button at the bottom to update a single year. Use **Settings → Recheck history** to revisit completed years. Hourly sync runs while Jianxiang is running and can be paused. Deleting a note on WeRead leaves the saved copy on this Mac.

The WeRead library stays on this device and is excluded from paired-library transfers and model requests. **Disconnect** removes the saved key. Removing local reading data is a separate action. Keep a backup before changing installations.


## Recover a missing year

A partial update keeps the last full sync time visible. **Retry 2025**, for example, verifies the account and requests that year's history only. Use the year menu if several years failed.

If WeRead returns error 499 for a past year, choose **Check 2025 by month** for that year. Jianxiang checks the twelve monthly reports in order. An incomplete or inconsistent report leaves the year pending and keeps your books intact. The monthly check runs only on request. It does not download individual notes.

A cached label means the year could not be refreshed. Other books and notes remain available. Run **Sync now** later for the complete catalogue and tracked notes.

## Copy a passage

Select article text or a video caption and choose **Copy quote**. Paste into a Markdown editor such as Obsidian to keep the source and saved time. **Copy link** copies only the URL. A selection spanning your note and the source is ineligible. For a WeRead highlight or a thought with a linked passage, **Copy quote** includes book details and the original passage only. This command writes to the clipboard. It does not create a vault file.
