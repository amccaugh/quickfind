# QuickFind

**Instant filename search for macOS, inspired by [Everything](https://www.voidtools.com/) on Windows.**

<img width="900" height="489" alt="demo" src="https://github.com/user-attachments/assets/94b72784-2358-4e3c-878b-b9a5bbe7bf5a" />

Press a hotkey, start typing part of a file name, and matching files from your whole home folder appear as you type, typically in under 10 ms even with over a million files indexed. Open a file, reveal it in Finder, copy its path, Quick Look it, or drag it into another app, all from the keyboard.

With nothing typed, QuickFind shows your **most recently modified files**, so whatever you were just working on is always one hotkey away.

- ⚡ **Fast:** an in-memory index with a multi-threaded substring search. About 5 ms per query over 1.3 million files on Apple Silicon.
- 🔄 **Always current:** live updates from FSEvents, typically within a second. On relaunch, QuickFind replays the file-system history instead of re-scanning everything.
- ☁️ **Cloud drives:** Google Drive, Dropbox, OneDrive and iCloud Drive are searchable without QuickFind ever downloading anything. They're rescanned on a schedule (every 6 hours by default) and watched for changes in between.
- 🔍 **Two match modes:** Everything-style substring matching (default), or fuzzy matching powered by [fzf](https://github.com/junegunn/fzf).
- 🗂 **Sorting:** by relevance, or by **date modified** or **size** across *all* matches, not just the first page.
- ⚙️ **Visible rules:** a Preferences window lists exactly which folders are scanned, excluded and ranked lower. Nothing is filtered or reordered behind your back.
- 🪶 **Lightweight:** a menu-bar app with no Dock icon. About 160–230 MB of RAM for 1.3M files, and essentially no CPU when idle. On battery, QuickFind checks for file changes less often while you aren't using it. Whenever the search window is in use, results are current.

## Requirements

- macOS 13 (Ventura) or later, on Apple Silicon or Intel
- Xcode **or** just the Command Line Tools (`xcode-select --install`)
- [`fd`](https://github.com/sharkdp/fd), used to scan folders: `brew install fd`
- [`fzf`](https://github.com/junegunn/fzf), optional, for fuzzy mode: `brew install fzf`

## Install

There are no prebuilt binaries yet; build from source:

```bash
git clone https://github.com/amccaugh/quickfind.git
cd quickfind
./build.sh --install     # builds QuickFind.app and copies it to ~/Applications
open ~/Applications/QuickFind.app
```

`./build.sh` without `--install` just builds `./QuickFind.app` in the project folder.

**First launch:** QuickFind indexes your home folder and `/Applications`. That takes a few seconds for about a million files, and searching works while it runs. macOS will probably ask whether QuickFind may access Documents, Downloads, Desktop and other protected folders, and indexing waits until you answer. To avoid the individual prompts, give QuickFind **Full Disk Access** in System Settings → Privacy & Security.

To start it automatically, turn on **Preferences → General → Open QuickFind at login**. It then starts silently in the menu bar.

## Using it

The default hotkey is **⌃⌥Space** (Control-Option-Space), and you can change it in Preferences. The hotkey brings the window to the front, or hides it if it's already focused. The window stays open when you switch to other apps.

| Key | Action |
|---|---|
| *type* | Filter results as you type |
| ↑ ↓ PgUp PgDn | Move the selection |
| ↩ / double-click | Open |
| ⌘↩ or ⌘R | Show in Finder |
| ⌥↩ | Open Terminal in the item's folder |
| ⌘C | Copy the file(s), as in Finder: paste into Finder to copy them, or into text to get their names |
| ⌥⌘C | Copy path, single-quoted when needed so it can be pasted into a shell; several paths are separated by spaces |
| ⌥⇧⌘C | Copy the containing folder's path (quoted the same way) |
| ⌘Y (or Space in the list) | Quick Look |
| ⌘F | Switch between substring and fuzzy mode |
| ⌘P | Match against the full path instead of just the name (also the **Path (⌘P)** button) |
| ⌘0 | Back to relevance order |
| ⌘, | Preferences |
| Esc / ⌘W | Hide |

You can drag rows into other apps. Right-click a row for more actions.

### Sorting

Results start sorted by **Date Modified**, newest first. Click a column header to sort, and the choice is remembered.
- **Date Modified** and **Size** sort the *entire* set of matches, so an empty search sorted by size lists your largest files. Their first click sorts newest or largest first.
- **Name** and **Folder** reorder the results currently shown.
- ⌘0 returns to relevance order:
  1. exact name match
  2. name starts with the query
  3. name contains it

  Within each tier, shorter names and paths come first.

### Query syntax (substring mode)

Matching is case-insensitive, and accented characters match regardless of Unicode normalization.

| Query | Matches |
|---|---|
| `foo bar` | Names containing both `foo` and `bar` |
| `src/main` | A term containing `/` is matched against the full path (`~/` works too) |
| `!tmp` | Excludes names containing `tmp` |
| `ext:pdf;docx` | Only these extensions |
| `file:` / `folder:` | Only files / only folders |
| `"two words"` | A quoted phrase, matched as one term |

**Path mode** (⌘P, or the **Path (⌘P)** button, which is highlighted while it's on) matches every term against the full path, so `projects pdf` finds PDFs anywhere under a `projects` folder and `!archive` leaves out anything with `archive` in its path. Files whose own name matches still rank first. In fuzzy mode, fzf matches the whole path.

**Fuzzy mode** (⌘F) runs your query through `fzf --filter` and uses [fzf's query syntax](https://github.com/junegunn/fzf#search-syntax). It matches against the last two path components, or against the whole path if your query contains `/`.

## Preferences: what gets indexed, excluded and downranked

Every rule is visible and editable in **Preferences** (⌘, or the menu-bar 🔍 menu). Settings are stored in `~/.config/quickfind/config.json`, which you can also edit by hand; afterwards choose **Reload Settings File** in the menu-bar menu.

### Indexing

Changes here take effect after **Apply & Rescan**.

| Setting | Default | Meaning |
|---|---|---|
| Folders to scan | `~`, `/Applications` | Everything inside is indexed |
| Excluded folders | `~/Library/Caches`, `~/Library/Containers`, `~/Library/Group Containers`, `~/Library/Logs`, `~/Library/Metadata` | Never indexed |
| Excluded names | `.git`, `node_modules`, `__pycache__`, `.DS_Store`, `.Trash`, `.cache`, `*.photoslibrary` | Any matching file or folder name, anywhere, plus its contents |
| Include hidden files | on | Index dotfiles and dot-folders |
| Respect .gitignore rules | off | Off: git-ignored files (build output, `.env`, data…) are still indexed. The `.gitignore` files themselves are always indexed |

### Cloud folders

The defaults are `~/Library/CloudStorage` (Google Drive, Dropbox, OneDrive…) and `~/Library/Mobile Documents` (iCloud Drive). Cloud folders are indexed differently, because a normal scan of them makes macOS's File Provider download every folder listing. That can keep `fileproviderd` and Finder busy for a long time.

- **Never downloads anything.** QuickFind runs with macOS's "don't materialize dataless files" I/O policy, so its own file-system calls can't trigger a download. Its crawler only reads folder listings that are already on this Mac. A folder whose contents have never been fetched is listed, but not looked inside. Preferences shows how many such folders there are.
- **Watched live, best effort:** changes are tracked as the cloud app syncs them to this Mac. Scheduled rescans catch anything that was missed, such as changes in folders whose listing isn't on this Mac.
- **Rescan schedule:** every *N* minutes, hours or days (default 6 hours; at most every 5 minutes), daily at a set time, or only when you click **Rescan Cloud Folders Now**. By default, rescans run only when the Mac is on power. Interval rescans use macOS's background-activity scheduler, which picks moments when the Mac is idle. A daily rescan missed while the Mac was asleep runs after it wakes.
- **Also fetch folder listings that aren't on this Mac** (optional, off by default): every rescan, scheduled or manual, also fetches missing folder listings at a limited rate, so every cloud folder becomes searchable. It never fetches file contents.

On a Google Drive with about 150,000 items, a cloud rescan takes a few seconds, and `fileproviderd` uses essentially no CPU during it.

### Ranking

Changes apply immediately, with no rescan.

*Downranked* items are still indexed and searchable, but deliberately ranked lower. This keeps system and app-internal files from burying your own documents. Downranked results appear **dimmed**, and hovering over the name shows which rule applies.

| Setting | Default |
|---|---|
| Downranked folders | `~/Library`, `/System`, `/private` |
| Downranked names | `.*` (hidden items), `*.app/` (inside app bundles; a trailing `/` means contents only, so apps themselves rank normally), `site-packages`, `node_modules` |
| Rank lower in relevance results | on |
| List after other files when sorting by date or size | on (off = strictly by date or size) |
| Empty search: hide downranked items | on |
| Empty search: hide folders | on (folder dates change whenever anything inside changes) |

When the empty-search list hides anything, the status line says so.

### General

The General tab has:
- how often QuickFind picks up file changes on battery while it isn't in use (default every 10 seconds). QuickFind only reads files and never changes them. While the search window is in use, changes are picked up right away; on power, within a second
- the hotkey recorder
- the maximum number of results shown (default 1000)
- **Open QuickFind at login** (a standard macOS login item)
- the detected `fd` and `fzf` paths

## How it works

- **Scanning:** [`fd`](https://github.com/sharkdp/fd) walks each folder in parallel, and QuickFind reads each item's size and modification date with `lstat`.
- **Index:**
  - File names are stored in shared byte buffers, and each folder's path is stored once and shared by its children. 1.3M entries take about 110 MB of index data.
  - A lowercased, NFC-normalized copy of each name is used for matching.
- **Search:**
  - The entries are split across all CPU cores, and each core matches its share with `memmem`.
  - Each match gets a single sortable 64-bit key encoding its rank, so only the best *N* need to be fully sorted.
  - A newer keystroke cancels the search in progress.
- **Live updates:**
  - FSEvents with per-file events: each change is checked with `lstat` and applied to the index.
  - Folders moved in from elsewhere are crawled.
  - Excluded folders are filtered out by FSEvents itself.
- **Cloud folders:** a native crawler (`opendir`/`readdir`/`lstat`) runs under the process-wide `IOPOL_MATERIALIZE_DATALESS_FILES_OFF` policy. It skips folders flagged `SF_DATALESS`, and its disk I/O is throttled at background priority.
- **Battery:**
  - The search window only refreshes its results while it's focused.
  - FSEvents batching depends on use:
    - while the window is in use, 0.2 s, and focusing the window delivers any held-back changes immediately
    - in the background on power, 1 s
    - in the background on battery, 10 s
  - The cache is written at most every 2 min (10 min on battery) while files keep changing.
- **Cache:** the index is saved to `~/Library/Caches/QuickFind/` together with the last processed FSEvents ID.
  - On launch the cache loads in about a second.
  - Changes made while QuickFind wasn't running are replayed from the system's FSEvents history.
  - A full re-scan happens only when indexing settings change, when that history is unavailable, or on **Rescan Now**.
- **Fuzzy mode:** `fzf --filter` reads the cached path list, so very recent changes can take up to ~20 s to appear there. Substring mode is always current.

## Known limitations

- **Signing:** builds are ad-hoc signed. macOS treats each rebuild as a new app, so the folder-access prompts may come back after you rebuild, unless QuickFind has Full Disk Access.
- **`.gitignore` and live changes:** "Respect .gitignore rules" applies to scans. Files created while QuickFind is running are added even if git ignores them, until the next rescan.
- **Cloud folders:** contents of cloud folders whose listing isn't on this Mac aren't searchable until you open them in Finder or run a deep scan.
- **Fuzzy mode speed:** fuzzy mode takes roughly 0.5–1 s per query on a million-plus files, because fzf ranks everything each time.
- **What's searched:** QuickFind searches **file names and paths only**, not file contents.
- **Prompts can stall indexing:** indexing waits on macOS privacy prompts, so an unanswered prompt leaves the first scan unfinished.

## Development

```bash
./build.sh                                              # build ./QuickFind.app
QuickFind.app/Contents/MacOS/QuickFind --bench readme   # index stats and query timings against your real index
QF_CACHE_DIR=/tmp/qf-cache QuickFind.app/Contents/MacOS/QuickFind --selftest /tmp/qf-root
```

`--selftest` runs the real indexing pipeline against a scratch folder. It checks:
- searching and exclusions
- `.gitignore` handling
- downranking, including live rule changes
- live create, move, rename and delete
- replaying changes made while the app wasn't running

`QF_CACHE_DIR` keeps the test from touching your real cache.

`build.sh` uses `swiftc` directly, so the Command Line Tools are enough. `Package.swift` is there so Xcode and SourceKit can open the project.

| File | Purpose |
|---|---|
| `Sources/QuickFind/FileIndex.swift` | Compact in-memory index and cache serialization |
| `Sources/QuickFind/Matcher.swift` | Query parser, parallel substring search, fzf runner |
| `Sources/QuickFind/IndexStore.swift` | Scans, live updates, cache, search dispatch |
| `Sources/QuickFind/Indexer.swift` | `fd` crawling and the on-disk cache format |
| `Sources/QuickFind/FSWatcher.swift` | FSEvents stream |
| `Sources/QuickFind/Config.swift` | Settings, migration, exclusion and downrank rules |
| `Sources/QuickFind/SearchWindowController.swift` | Search window, results table, keyboard handling, Quick Look |
| `Sources/QuickFind/PreferencesWindow.swift` | Preferences window (SwiftUI) |
| `Sources/QuickFind/AppDelegate.swift` | Menu-bar item, hotkey, login item, wiring |
| `Sources/QuickFind/HotKey.swift` | Global hotkey (Carbon `RegisterEventHotKey`, no Accessibility permission needed) |

## License

QuickFind is free software, released under the [GNU General Public License v3.0](LICENSE). You may use, modify and redistribute it under the terms of that license.

## Acknowledgements

- [Everything](https://www.voidtools.com/) by voidtools, the inspiration
- [fd](https://github.com/sharkdp/fd) by David Peter, which does the scanning
- [fzf](https://github.com/junegunn/fzf) by Junegunn Choi, which powers fuzzy mode
