# Interaction guide

## Mac

| Action | Outcome |
|---|---|
| Click the book icon | The editor opens below the menu bar on that screen. Start typing immediately. Clicking again brings the same draft forward. |
| Press Control + Option + Space | Open the editor on the display containing the pointer. The shortcut can be changed or disabled. |
| Type or paste | Ordinary text stays editable. Pasted standalone URLs, images or selected files can become parts of one entry. |
| Shift + Return | Insert a line break. Active composition takes priority over app shortcuts. |
| Return, keypad Enter, Command + Return or Save | Validate the parts, save under a stable ID and verify the local record. On success, dismiss and briefly show Saved. |
| Escape, Command + W or click away | Keep the draft and dismiss after a successful draft write. Escape first cancels any active composition. |
| Open Jianxiang or Command + F in the editor | Keep the draft and focus the timeline search box. Type a query immediately. |
| Quick Capture or Command + N on the timeline | Return to your draft, even when the cursor is in the search box. |
| Right-click or Control-click the icon | Reach Quick Capture, Open Jianxiang, Settings and tools, or Quit. |
| Browse the timeline | See one chronological list with search, Starred, To sort and additional filters. Double-click or press Return for detail. |
| Repair a failure | Re-select or explicitly remove missing parts. For a conflicting ID, choose Save as new to preserve both entries. |

The Mac keeps staged copies in its own store. A replaced part retains its identity while the new bytes go to a fresh file. The draft manifest must be written successfully before the previous staged copy is removed. A draft supports up to 40 parts including text. Each file can be up to 100 MB. Remote limits can differ. Local success is independent of network delivery.

## Web and iPhone

The web home includes a single composer, a search box and a chronological feed. Enter saves, Shift + Enter adds a line, and Escape retains text. Save selected attachments before leaving the page. Browser storage can be cleared by the browser or by a private session ending. Pair a library before collecting anything that needs to be shared. Use Sync & recovery to inspect outstanding transfers.

On iPhone, Focus can show an older passage as you write. In Library, search for a phrase and open its matching part. Choose **Revisit notes** to read attachments, refresh links or review saved text for analysis. [See the iPhone guide](iphone.md) for the difference between fetching a source and sending text to a model. The standalone build supports Shortcuts. Sharing from other apps requires the App Group build.

## Windows

Press **Ctrl+Enter** to save. Use **Ctrl+F** to search and **Ctrl+N** to return to capture. Add follow-ups to preserve original text. The [Windows guide](../windows/README.md) explains backup and restore.

## Sorting rules for new entries

Use these examples in a fresh library. Original text is preserved including the markers.

| Input | Result | Explanation |
|---|---|---|
| `《The Living River》 A second look` | Reading | One distinct book title or one usable OCR title candidate. |
| `《North》 and 《South》` | To sort | Several distinct titles prevent an automatic match. |
| `Idea: record the dawn chorus` | Idea | An explicit idea prefix. |
| `Plan: meet at the pier` | Plan | An explicit plan prefix. |
| `https://example.org/trails` or a file on its own | Reference | A standalone web address or attachment. |
| `Blue notebook` | To sort | Insufficient evidence. |
| User chooses Keep as is | Keep as is | Manual choice persists until changed or reset. |

The first meaningful clause, up to 40 characters, becomes a short headline. Recognized prefixes can be omitted from it. Only the original is authoritative. This is rule-based extraction. It does not infer deadlines, promise reminders or call a language model.

## Associations and corrections

- A single book title shared by entries can link them automatically. On the service a unique matching card title also qualifies. Several matching cards remain suggestions.
- Shared terms can yield suggestions. Confirm or dismiss them in detail. A suggestion has no effect on category, original content or external archives.
- Link overrides apply to the entry being edited. Undo immediately to reverse a dismissal. A manual category survives a new original version. Reset it to use the latest automatic result.
- The service checks the current library, visibility and edit revision. A stale edit returns HTTP 409. Reload before deciding which change to keep.
- Native local decisions are stored independently of the original upload queue. On paired records, open detail or use retry to reconcile an offline decision. Native stars are local. Independent browser decisions stay in their browser library.
- Independent storage has no access to remote cards. OCR and available suggestions can differ before processing and synchronization finish.

## Service integration

Authenticated search hits of kind `items` and item detail include `timeline`. `GET /api/search?pending=true` filters before pagination. `GET /api/items/{id}/timeline` returns the current derived result. Send `PUT` to the same route with `revision` and a category, a target, or both. Use `null` to clear a category. A target includes `kind`, `id` and one of `link`, `hide` or `reset` as its action. Supply `X-JX-Library` and `X-JX-Instance` from the paired identity. Keep the bearer credential private.

Facts, terms, edits and link decisions live in additive SQLite tables. Text and OCR processing update the derived index. No edit writes into the original manifest or triggers an export.
