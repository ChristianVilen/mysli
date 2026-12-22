# Launcher

> Status: Phases 1–4 implemented. Interactive UX prototypes live in [launcher-prototypes.html](launcher-prototypes.html).

Launcher is an opt-in seventh tool in Mysli (`MysliTool.launcher`). It provides a fast, offline, keyboard-first floating bar for five workflows: app launching, offline math and conversions, an emoji and symbol picker, front-app menu bar search, and local file search—plus dynamic Mysli actions, running-app controls, and recent meeting titles.

## Phases

Launcher shipped in four phases, with file search last so low-risk daily value shipped first:

1. **Phase 1 — Core Launcher:** AppKit capsule + morphing drawer (`NSGlassEffectView`), `Command+Space` registration & conflict guide, Apps & System Settings, Mysli actions (including Window Tiling actions and running-app Quit / Hide / Force Quit), recent meeting titles, `Command+K` action menu, offline Calculator & Conversions, and frecency persistence.
2. **Phase 2 — Emoji & Symbols:** `Control+Command+Space` picker, bundled CLDR + symbols dataset, Top 10 frecency row, default skin tone setting, and direct insertion / paste-and-restore.
3. **Phase 3 — Search Menu Items:** On-demand `AXMenuBar` walk with `AXUIElementSetMessagingTimeout` and `AXPress` execution.
4. **Phase 4 — File Search:** Benchmarked tuned Spotlight (`MDQuery` with `maxCount=200` and unsorted `NSMetadataQuery`) against a `getattrlistbulk(2)` in-memory tree index on 149k real home-directory entries. Spotlight hit a 63–274 ms median latency floor (135 ms `mds` scan floor on specific queries) and truncated short queries, while the custom tree crawled in 0.84 s warm / 2.28 s cold (~13 MB RAM) and answered all queries in 0.63–2.50 ms median. Shipped the pure in-memory `getattrlistbulk` + `FSEvents` tree index (no disk snapshot needed), split preview pane, `SF_DATALESS` iCloud guard, and `⌘Y` Quick Look.

## Scope

### Included

- **Apps & System Settings:** fuzzy search across installed apps (including Finder, `/Applications/Utilities`, nested Xcode tools like Simulator/Instruments, and Setapp) and a curated list of System Settings panes, with persisted frecency and running-app actions (Quit, Hide, Force Quit via `NSRunningApplication`).
- **Offline calculator & conversions:** arithmetic, percentages (including Finnish decimal comma), bases (hex/bin/dec), physical/digital/CSS units, timezones, and date math. Strictly offline; no live currency rates.
- **Emoji & Symbol picker:** visual grid with a pinned **Top 10 frequent/recent** row, CLDR keyword search, common symbols, default skin tone setting, and direct insertion into the frontmost app.
- **Search Menu Items:** on-demand Accessibility walk of the frontmost app's menu bar (`AXMenuBar`), triggering the chosen item via `AXPress`. The tightly scoped `AXPress` decision is recorded in `AGENTS.md` so the Teams rule ("never perform actions") still applies:
  > Search Menu Items may call `AXPress` only on an enabled menu item of the frontmost app's menu bar, captured when the launcher opens, and only after the user picks that item. It never caches menus to disk or logs menu titles.
- **Local file search:** Pure in-memory `getattrlistbulk` + `FSEvents` tree index (`LauncherFileIndex`, excluding `Settings.meetingsFolder` by default), offline rule-based natural-language kind and modification-date query parsing (`LauncherFileQueryParser`), two-stage fuzzy re-ranking, content-aware split preview pane (`LauncherFilePreviewPane` + `LauncherFilePreviewContent`), `SF_DATALESS` iCloud placeholder guard, and unified in-drawer `⌘Y` expanded preview (`LauncherExpandedFilePreviewView`, native viewers for code/text/markdown/folders and embedded `QLPreviewView` for PDFs/images/media/docs).
- **Mysli actions & recent meetings:** dynamic commands matching only enabled Mysli tools (recording start/pause/resume/stop, Keep Awake presets, Window Tiling commands, Screenshots, Clipboard History, Paste Last Dictation, Settings pages) plus jumping to recent meetings by title.

### Explicitly excluded

Extensions or plugin store, web search bangs, snippets, floating scratchpad notes, AI chat, live currency rates, full-text file content indexing, and absorbing `ClipboardPanel` (`Shift+Command+C` remains standalone).

## Settings, onboarding, and shortcuts

- **Opt-in by default:** `Settings.launcherEnabled` defaults to `false`, and **Skip setup** leaves it off so Mysli never surprises a user with a `Command+Space` conflict.
- **Folder access on request:** turning Launcher on never opens `~/Desktop`, `~/Documents`, or `~/Downloads`, because opening them shows a macOS Files and Folders prompt. The file index skips those three folders until the user clicks **Allow** on the Files and Folders permission row (onboarding, the Permissions page) or in the bar that Files mode shows. Allow sets `Settings.launcherProtectedFoldersRequested`, reads each folder once so macOS asks one time, and resyncs the index. After a refusal, the button opens the Files and Folders pane instead.
- **Carbon registration only:** all global shortcuts register through `CarbonHotkeyRegistrar` and are individually rebindable or clearable on the **Launcher** Settings page. Mysli never modifies macOS keyboard preferences.
  - **Open / Close Launcher:** `Command+Space` by default. Pressing it while open dismisses the panel; reopening within ~10 seconds restores the last query (highlighted so typing immediately replaces it, unless a completed action or meeting row cleared it). When Spotlight owns `Command+Space` in `CopySymbolicHotKeys`, the **Launcher** Settings page shows a conflict guide pointing to Keyboard Settings (`SystemShortcutConflictGuide` with the Spotlight spec). If registration fails because another app holds `Command+Space` (e.g. during migration from Raycast), the warning stays generic and never blames another app.
  - **Open Emoji & Symbols:** `Control+Command+Space` by default, opening directly in Emoji & Symbols mode with the search field focused and highlighted. Settings explicitly explains that this takes over `Edit ▸ Emoji & Symbols` system-wide and that macOS's built-in viewer remains available via `Globe+E`.
  - **Open File Search / Search Menu Items:** optional, unbound by default; users can bind direct shortcuts in Settings.
- **In-panel key equivalents:** Follow `AGENTS.md`—key equivalents (`Command+K` for the action menu, `Command+Return` for secondary action, `Command+Y` for Quick Look) route through `StatusMenu.applicationMenu()`, never ad hoc inside the panel. Bare `Command+C` is reserved for copying selected text in the search field; secondary file actions (Copy Path, Copy File, Reveal in Finder, Quick Look) live in the `Command+K` action list (discoverable and VoiceOver-accessible).

## Interaction model (Direction B: Floating Pill + Morphing Drawer)

### Panel geometry & chrome

- **Detached search capsule + morphing drawer:** the search input sits in a standalone `NSGlassEffectView` capsule centered in the upper third of the screen under the pointer, with a subtle gap above a separate morphing `NSGlassEffectView` results drawer (`.nonactivatingPanel` `FloatingPanel`, keeping Mysli in the background and the previous app frontmost).
- **Persistent quick-mode rail:** compact mode pills (`All` · `Files` · `Menu` · `Emoji & Symbols`) sit between the capsule and the drawer so modes are always visible and switchable via `Tab` / `Shift+Tab`, click, command name, or direct shortcut.
- **Footer with words (`LauncherFooterView`):** one line at the bottom of the drawer says what `Return`, `Command+Return`, `Command+K`, and `Esc` do for the selected item. Rows show no keycaps of their own. The expanded preview has its own hints in its header.

### Root mode (`Command+Space`)

- **Empty query:** displays the search capsule, mode rail, and a Suggestions drawer (top frecency apps/commands plus entries for **File Search**, **Search Menu Items**, and **Emoji & Symbols**). **Meeting titles never appear in empty-query suggestions** so screen sharing never exposes recent meeting names before the user types.
- **Predictable `Return`:** typing `⌘Space`, `saf`, `Return` in under 150 ms must synchronously execute the top result for the current text. Late-arriving async results (such as files) never jump above an app or steal `Return`.
- **Non-empty query:** ranks results in one pass:
  1. Live **Calculator / Conversion** answer appears inline as a right-aligned pill inside the search capsule (`= 558 ↵`) only when the query unambiguously parses as a calculation/conversion. Pressing `Return` copies the formatted result to the clipboard (allowing it into Clipboard History) and closes.
  2. **Apps, System Settings, Mysli actions, and matching meeting titles** ranked by fuzzy score + frecency.
  3. **Top matching files** (up to `LauncherFileSession.maxRootFileResults`, 5, below apps/actions).

### Sub-modes

Entered via the quick-mode rail (`Tab` / `Shift+Tab` or click), typing the command name + `Return`, or pressing a direct shortcut. `Backspace` on an empty sub-mode query or `Escape` pops back to `All`; `Escape` dismisses the panel directly in `All` or when opened straight into a sub-mode via its direct shortcut.

- **Emoji & Symbols (`Control+Command+Space` or `Tab`):** visual grid with a **Top 10 frecency** row above categorized emoji and common symbols (arrows, math, macOS keycaps `⌘ ⌥ ⌃ ⇧`, typography, currency signs). `Return` inserts directly into the frontmost app; `Command+Return` (or `Command+K`) copies without pasting. Default skin tone is set on the **Launcher** Settings page (yellow by default).
- **Search Menu Items (`Tab` or optional shortcut):** lists enabled items from the frontmost app's menu bar with breadcrumb paths (e.g. `File → Export As → PDF…`) and shortcut hints. `Return` invokes `AXPress`.
- **File Search (Phase 4):** split drawer with matching files on the left and a live content-aware preview + metadata pane on the right (syntax-tinted code/text/markdown snippets, folder contents peek, `QLThumbnailGenerator` thumbnails with image pixel dimensions, modified date, and path). `Return` opens the file/folder; `Command+Return` reveals in Finder; `Command+Y` expands a full-width preview right inside the Launcher drawer (`↑`/`↓` scroll the preview, `Esc`/`Command+Y` return to the list); `Command+K` exposes Reveal in Finder, Copy Path, Copy File, and Quick Look (`Command+Y`).

## Performance & architecture

### Latency targets (measured with `os_signpost`)

Measure key-down to first rendered frame on screen:
- **Typing / re-ranking:** within **1 frame (8 ms at 120 Hz)**.
- **Panel open (hotkey to first frame):** within **2 frames (~16 ms)**.

### Window & rendering

- Pure AppKit `FloatingPanel` kept warm in memory using `NSGlassEffectView` (`NSTableView` for lists, `NSCollectionView` for the Emoji grid), matching `ClipboardPanel`'s non-activating, all-spaces, full-screen-auxiliary setup.
- Zero synchronous icon or thumbnail reads on the main actor. App icons pre-warm into a bounded `NSCache`; file thumbnails decode asynchronously via `QLThumbnailGenerator` with cancellation on selection change.

### Unicode folding & fuzzy matching kernel

- **Normalization & folding:** fold every indexed string and search query to one canonical form (**NFD**, strip combining diacritics, case-fold) so Finnish/accented letters (`ä`/`ö` ↔ `a`/`o`) and macOS HFS+/APFS NFD filenames match NFC search-field input cleanly. Keep an offset map back to the original UTF-16/Character indices for accurate match highlighting.
- **Matcher:** pure Swift 6.2 kernel using `Span<UInt8>` and `InlineArray` on folded UTF-8 bytes. Bitmask prefilter + Smith-Waterman local alignment with word-boundary, camelCase, prefix, and contiguous-run bonuses + frecency boost.
- Match localized app display name, bundle name, and common aliases (e.g. `prefs` → System Settings).

### App, System Settings, and Mysli indices

- **Apps:** primary source is `NSMetadataQuery` for `kMDItemContentType == "com.apple.application-bundle"` (covers Finder in `/System/Library/CoreServices`, `/Applications/Utilities`, nested Xcode apps like Simulator/Instruments, and Setapp, with live updates). Fixed directory scan stays as a fallback if Spotlight is disabled.
- **System Settings panes:** curated static table of `x-apple.systempreferences:` pane IDs and aliases (more reliable than scanning ExtensionKit bundles).
- **Running apps:** refreshed on open via `NSWorkspace.shared.runningApplications` (excluding Mysli's own PID) to offer Quit, Hide, and Force Quit via `NSRunningApplication` (no permissions required).
- **Mysli actions:** built dynamically from `Settings.enabledTools` and live controller state (active recording, Keep Awake session, Window Tiling commands when enabled).
- **Recent meeting titles:** lightweight folder / `meeting.json` metadata via `MeetingLibrary`, matched only on non-empty queries.

### Calculator & conversions

- Hand-written pure-Swift recursive-descent parser (no `NSExpression`, no JS runtime, no network).
- **Strict trigger rules:** bare numbers or app-like tokens (`2048`, `1password`, `2fa`) must **not** trigger a calculator result; require an operator, function, percentage phrase, explicit conversion keyword (`in`/`to`), or recognized date/time phrase. Dates and phone numbers without spaces (`2026-12-22`, `22/12/2026`, `555-1234`) do not trigger either; the same digits with spaces around the sign do.
- **Percentages:** `A% of B` is part of the grammar and binds like multiplication, so `100 - 20% of 50` is 90. A `%` after `+` or `-` without `of` is a share of the left side: `100 + 20%` is 120.
- **Whole numbers** stay exact up to about 38 digits (`Int128`). Other results use `Double`.
- **Locale & tables:** accept both `.` and Finnish decimal `,` in numeric expressions. A comma with exactly three digits after it (`1,000`) follows the number format of the Mac. When that format uses the comma for neither purpose, it is a decimal comma and the pill shows how the number was read. The locale and the time zone are read at each calculation. Own an explicit unit-word table (since `Foundation.Measurement` converts units but does not parse names) with an explicit `KB` (1000) vs `KiB` (1024) convention, plus a curated timezone city/abbreviation table that disambiguates short names like `EST`.

### Emoji & Symbols insertion

- Bundled static CLDR emoji + common symbols dataset (~400 KB) derived from official Unicode/CLDR data (never linking Apple's private `CoreEmoji` framework), loaded lazily on first use.
- **Insertion:** single glyphs go through `CGEventKeyboardSetUnicodeString` when Accessibility is granted, without touching the clipboard. Multi-scalar ZWJ and skin-tone sequences, and apps that drop synthetic Unicode events, fall back to `DictationPasteboard`, which marks its write with `org.nspasteboard.TransientType` and restores the previous clipboard. A pending insertion is cancelled when Launcher opens again before the 50 ms focus delay ends.

### Search Menu Items (`AXMenuBar`)

- Captures the frontmost app's `pid` synchronously when the launcher opens, touching zero Accessibility APIs during ordinary root searches.
- Walks `AXMenuBar` off-main-thread only when entering Search Menu mode, setting `AXUIElementSetMessagingTimeout` (matching `DictationContext.swift`) so hung apps never stall the walk, batching reads via `AXUIElementCopyMultipleAttributeValues`, and enforcing caps on depth, nodes, items, and time. The walk is breadth-first, so one large submenu (such as a font list) cannot use up the caps before the other menus are read. The items keep their menu order. When a cap stops the walk, the footer and the empty state say "Not all menus were read", and the log gets only the item count.
- Accessibility is **not** required for the whole Launcher tool: if missing, Search Menu shows an inline row opening Mysli's Permissions view via `PermissionsManager` (never triggering the macOS system prompt).

### File Search (Phase 4)

- **Default privacy exclusion:** exclude the active `Settings.meetingsFolder` from File Search by default (matched case-insensitively on NFC-normalized paths and POSIX `realpath(3)` symlink resolutions, and re-crawled when changed in Settings). A symlink elsewhere that points into the meetings folder is also excluded, both in the index and in the preview loader. Meeting folder names can contain meeting titles, which must not leak into file results during screen sharing.
- **Benchmark outcome:** release-mode (`swiftc -O`) interleaved benchmarks on 149,409 home-directory entries measured tuned Spotlight (`MDQuery` with `maxCount=200` and unsorted `NSMetadataQuery`) at 63–274 ms median (135 ms `mds` scan floor on specific queries) with arbitrary short-query truncation, whereas the custom `getattrlistbulk(2)` tree crawled in 0.84 s warm / 2.28 s cold (~13.2 MB RAM) and answered every query in 0.63–2.50 ms median.
- **Pure in-memory tree index (`LauncherFileIndex`):**
  - **Tree representation:** stores each entry as `(parentIndex, rawOffset, rawLen, foldedOffset, foldedLen, bitmask, flags, modTime, size)` rather than full paths, plus a `dirPathToIndex` map with the canonical path of each indexed directory for `FSEvents` resync. No disk snapshot is written because the full crawl completes in ~1 s.
  - **No CoW stalls:** all live-tree mutations and queries serialize on one `LauncherFileIndexActor`, while full crawls run `@concurrent` off-actor and swap in atomically.
  - **Two-stage search:** single-word queries match filenames only directly over the folded byte arena before running `LauncherFuzzyMatcher` on the top coarse shortlist; queries with `/` or multiple words match reconstructed relative paths.
  - **`FSEvents` resilience:** `SystemFSEventsWatcher` handles `kFSEventStreamEventFlagMustScanSubDirs`, `RootChanged`, dropped events, mount/unmount, directory creates and renames, and buffering events during active crawls, offloading recursive rescans to background crawls and compacting tombstones automatically. Events on excluded directories (`node_modules`, `DerivedData`, `~/Library`, and the rest) and directory removals never start a full recrawl. Events on excluded directories are dropped before the 4,096-event buffer of an active crawl, so a build cannot fill it.
  - **Cloud drives and volumes:** the index skips `~/Library`, which holds iCloud Drive (`~/Library/Mobile Documents`) and the other cloud drives (`~/Library/CloudStorage`), because macOS can show a prompt when an app opens them. The empty state and `README.md` say so. A folder named `Library` in another place is indexed. The crawl lists a mounted volume in the home folder by name but does not enter it (different device ID).
  - **Search again when ready:** a search during the first crawl shows "Indexing files…", and `LauncherFileSession` runs it again when the crawl ends.
  - **Path queries:** a query that starts with `~/` or the home folder path is matched relative to the home folder.
  - **Natural-language kind and date queries (`LauncherFileQueryParser`):** strictly offline, rule-based parser (no model, no network, no Spotlight) that extracts English kind words (`pdf`, `image`/`photo`/`picture`/`screenshot`, `document`, `spreadsheet`, `presentation`/`slides`, `video`/`movie`, `audio`, `archive`, `folder`/`directory`, and plurals) into extension or folder filters, relative modification-date phrases (`today`, `yesterday`, `this week`, `last week`, `this month`, `last month`) using the injected clock and calendar, and remaining words as name keywords (dropping English filler words such as `from`, `about`, `the`, and `in` only when a kind or date filter matched). Queries with `/` or no kind/date filter bypass structured parsing and behave identically to literal search. Structured matches merge with literal name matches so a file whose name matched the raw query (such as `last week notes.txt` for `last week`) still appears. Package documents (`.pages`, `.numbers`, `.key`, `.rtfd`) match document extensions rather than `folder`.
  - **Integrated file previews (`LauncherFilePreviewContent`, `LauncherFilePreviewPane`, `LauncherExpandedFilePreviewView`):**
    - Inline split pane renders bounded off-main-thread UTF-8 text/code/markdown with lightweight syntax tinting (`LauncherSyntaxHighlighter`), bounded folder contents peeks, and `QLThumbnailGenerator` thumbnails (with header-only `ImageIO` pixel dimensions for images), using `ClipboardPreviewView`-style crossfades when stepping between files.
    - `⌘Y` expands a unified, keyboard-first full-width preview right inside `LauncherPanel`'s single `LauncherGlassSurface` (no separate macOS window), with a minimal header (icon, filename, metadata, quiet `Esc` hint), native scrollable code/text/markdown/folder viewers, and an embedded `QLPreviewView` (`shouldCloseWithWindow = false`) for PDFs, images, media, and Office documents. `↑`/`↓` always scroll the preview rather than jumping files.
  - **iCloud placeholders:** checks `SF_DATALESS` (from `ATTR_CMN_FLAGS` during crawl and off-main-actor `lstat`/`stat` including symlink targets) before reading bytes, listing folders, or invoking `QLThumbnailGenerator`/`QLPreviewView` so Mysli never triggers silent iCloud downloads. Before `⌘Y` hands a package document (`.pages`, `.numbers`, `.key`, `.rtfd`) to `QLPreviewView`, a bounded shallow scan checks its inner files for `SF_DATALESS` too.

## Privacy, permissions, and persistence

- **Strictly offline:** makes zero network requests.
- **Persisted frecency & short-prefix learning:** stores compact usage records in a local JSON file under `~/Library/Application Support/<Bundle.appName>/`, written only when the user picks an item, with a **Clear Launcher History** button in Settings:
  - Item frecency: app bundle IDs, System Settings pane IDs, command IDs, emoji codepoints, and picked file paths with counts/timestamps.
  - Short-prefix learning: maps 1–3 folded characters (lowercase, accents stripped—never raw typed text) to a small bounded list of picked item IDs that decay over time like frecency. Enabled only for **apps, System Settings panes, Mysli commands, and emoji**—never for meetings (whose folder IDs contain meeting titles) or files.
- **Logging:** follows Mysli's privacy rules (`Log.launcher` with all paths, queries, menu titles, and app/window names kept `<private>`).

## UX prototypes

Three competing interactive browser prototypes live in [launcher-prototypes.html](launcher-prototypes.html). **Direction B (Floating Pill + Morphing Drawer)** was selected:

1. Direction A — Unified Glass Sheet (single panel, wide calc card, bottom action bar).
2. **Direction B — Floating Pill + Morphing Drawer (chosen):** detached top search capsule, persistent quick-mode rail (`All · Files · Menu · Emoji`, `Tab` to cycle), and inline right-aligned calc answer pill. The prototype had key hints on each row and no footer. The app shows them in a footer, because the keys had no words on the rows.
3. Direction C — Inspector Command Deck (persistent dual-pane inspector).

## Verification

- **Unit tests (fakes, <0.1 s each):** NFD/NFC + Finnish diacritic folding & highlight offset mapping; fuzzy matcher & short-query bounds; calculator/unit/timezone/date parser (including decimal comma and non-trigger cases like `2048`, `1password`, `2fa`); dynamic Mysli action filtering; screen-sharing rule (no meeting titles on empty query, `Settings.meetingsFolder` excluded from File Search); `AXMenuBar` flattening, timeout, and node caps over fake AX snapshots; frecency decay, short-prefix learning (verifying meetings/files are excluded), and Top 10 ordering; shortcut conflict & `StatusMenu.applicationMenu()` routing (`⌘K`, `⌘Return`, `⌘Y`); paste-and-restore isolation; `getattrlistbulk` tree index, natural-language file query parsing (`LauncherFileQueryParser`), kind/date filtering and literal-match merging, `FSEvents` resilience, `SF_DATALESS` placeholder skipping, bounded UTF-8/folder/image-dimension content loading, syntax highlighting, and unified in-drawer `⌘Y` preview + keyboard scrolling.
- **UI verification:** native AppKit `#Preview` surfaces and opt-in light/dark snapshot tests.
- **Manual checks (nobody has done these yet):** `os_signpost` key-down-to-frame latency; fast typing race (`⌘Space`, `saf`, `Return` in <150 ms with zero dropped keys or bleed to previous app); `Command+Space` / `Control+Command+Space` across full-screen spaces; the Files and Folders prompt after **Allow** on `~/Documents`/`~/Desktop`/`~/Downloads`, and no prompt before it; live `AXMenuBar` traversal in heavy/hung apps; Emoji insertion (`CGEventKeyboardSetUnicodeString` vs `DictationPasteboard`) across native & Electron apps; live Quick Look (`⌘Y`) and real iCloud `SF_DATALESS` files; and VoiceOver navigation (including `Command+K` actions).
