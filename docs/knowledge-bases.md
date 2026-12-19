# Knowledge bases

> Status: Phases 1–3 (Foundation + Local Vault Inbound & Outbound + Cloud Adapters: Notion & Confluence) implemented. Tracked in issue #128.

Mysli can connect to one or more user-configured knowledge bases — local Markdown vaults (Obsidian, Logseq, or git-backed documentation folders) and cloud workspaces (Notion, Confluence) — to close the loop around meeting notes:

1. **Inbound (KB → Mysli):** pull relevant pages and glossary spellings into meeting summaries, widen **Ask** in the meeting viewer to search both meetings and KBs, and import canonical terms into `known-words.md`.
2. **Outbound (Mysli → KB):** file a finished meeting into a KB using that KB's own conventions or ingestion skill through Mysli's configured `SummaryTool`, with a native preview and approval sheet before anything is written.

Everything is generic. Users configure their own vaults, folders, conventions, or cloud workspaces manually or with Mysli's AI setup helper; no vault layout, naming scheme, or organization-specific workflow is hardcoded.

## Phases

1. **PR 1 — Foundation + Local Vault Inbound:** `KnowledgeBaseProfile` persistence, `KnowledgeBaseStore` protocol, `LocalMarkdownKnowledgeBase` adapter, **Settings → App → Knowledge Bases** page, **Detect Setup with AI** helper sheet, opt-in KB summary context, **Ask** scope (`Meetings` / `Knowledge Base` / `Both`), and explicit glossary import into `known-words.md`.
2. **PR 2 — Local Vault Outbound ("Send to Knowledge Base…"):** Meeting Viewer filing flow using the vault's configured ingestion skill / conventions files as prompt rules, deterministic duplicate detection, and a native preview/edit/diff approval sheet that writes Markdown files atomically (no git operations).
3. **PR 3 — Cloud Adapters (Notion & Confluence):** `NotionKnowledgeBase` and `ConfluenceKnowledgeBase` on the same `KnowledgeBaseStore` protocol, Keychain token storage, workspace/database/space pickers, and full Inbound + Outbound support.

## Scope

### Included

- **Multiple configured KBs:** users can register several KBs (for example, a work docs folder and a personal Obsidian vault), toggle each on/off, and pick a default KB.
- **One backend protocol (`KnowledgeBaseStore`):** designed upfront so local Markdown vaults, Notion, and Confluence share the same indexing, retrieval, Ask, duplicate-check, and filing pipeline.
- **Prompt + native I/O for ingestion skills:** Mysli reads a KB's configured skill and conventions Markdown files as prompt rules and sends them through Mysli's existing `SummaryTool` (Claude API, Gemini API, `claude`, or `agy`). Mysli itself performs all file reads, duplicate checks, atomic writes, and cloud REST calls.
- **AI Setup Helper ("Detect Setup with AI"):** inspects a bounded structural snapshot of a KB (directory tree, filenames, frontmatter keys, and short previews of candidate meta/skill/convention files) and proposes a draft `KnowledgeBaseProfile` for the user to review and edit before saving. Also works entirely manually without AI.
- **Files-only local vaults:** Mysli reads and writes Markdown files only. It never runs `git` commands (`pull`, `commit`, `push`, etc.) in a user's vault.

### Explicitly excluded

- Autonomous shell/tool execution inside a user's vault or invoking external coding agents with write access.
- Silent or automatic filing of meetings without user approval in a preview sheet.
- Storing a persistent full-text search index of KB contents on disk (local indexes stay in memory, matching `MeetingSearchCache` and `LauncherFileIndex`).
- Changing Launcher's offline rule: Launcher does not call cloud KBs or AI models.
- Modifying or deleting existing lines in `known-words.md` (imports remain append-only).

## Domain model and storage

### `KnowledgeBaseProfile`

Persisted under a single `Settings` JSON key (written only on explicit user edits — never on launch, window open, or refresh). Secrets never live in `KnowledgeBaseProfile` or `UserDefaults`.

- `id: UUID` — stable identifier (also used as the Keychain account key for cloud tokens).
- `name: String` — user-visible label (for example, `Team Docs` or `Personal Vault`).
- `kind: KnowledgeBaseKind` — `.localFolder(path: String)`, `.notion(workspaceName: String, rootID: String)`, or `.confluence(baseURL: String, spaceKey: String, email: String)`.
- `isEnabled: Bool` — disables all Inbound and Outbound participation when `false`.
- `isDefault: Bool` — preselected target for filing and default KB for Ask.
- `instructionsFiles: [String]` — optional relative paths (local) or page IDs (cloud) of ingestion skills, style guides, or conventions docs used during filing.
- `glossaryFiles: [String]` — optional relative paths or page IDs holding terms, acronyms, or people names used for Known Words import and spelling context.
- `meetingsDestination: String?` — optional relative folder path (local) or parent database/page ID (cloud) where filed meeting notes belong.
- `dedupKey: String` — frontmatter / property key used for duplicate checks (defaults to `mysli_meeting`).
- `excludeFolders: [String]` — local folders skipped during indexing (defaults include `.git`, `.obsidian`, `.trash`, `node_modules`, `.build`, `DerivedData`).
- `useForSummaryContext: Bool` — defaults to `false` (strictly opt-in, because enabled KBs send bounded page excerpts to the summary tool).
- `useForAsk: Bool` — defaults to `true` once added (used only when the user selects `Knowledge Base` or `Both` in the Ask bar).

### `KnowledgeBaseStore` protocol

Async, `Sendable` seam with in-memory fakes for tests and previews:

- `listPages() async throws -> [KnowledgeBasePageSummary]` — lightweight metadata (`id`, `title`, `location`, `headings`, `tags`, `frontmatter`, `modifiedAt`, `byteCount`).
- `readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String?` — bounded UTF-8 read. Local implementation rejects non-regular files, symlinks resolving outside the vault root, NUL bytes, and `SF_DATALESS` iCloud placeholders (never triggering iCloud downloads).
- `findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch]` — deterministic check by `dedupKey` first, then same-date + title similarity fallback.
- `writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult` — atomic create or update, called only after explicit user confirmation.

### Cloud credentials (PR 3)

Mirror `APIKeyStoring` / `CachedAPIKeyStore` with a dedicated Keychain service (`io.github.christianvilen.mysli.kb-tokens`) keyed by `profile.id.uuidString`:

- Never called on the main actor.
- Read once per KB and cached in memory while Mysli runs; failed reads are not cached as missing.
- Never written to `UserDefaults`, files, or logs, and never displayed again after save.
- Connection verification runs only when the user clicks **Save** or **Test Connection**.

## Settings and AI Setup Helper

**Placement:** Dedicated **Knowledge Bases** page in `Settings → App`, beside **AI**, registered in `SettingsPageRegistry` with full `SettingsSearch` destinations. The **Meetings** Settings page links to it (matching how **Meetings** and **Dictation** link to **AI**).

**Adding a KB:**

1. Click **Add Knowledge Base…** and choose **Local Folder** (PR 1) or **Notion / Confluence** (PR 3).
2. For a local folder, Mysli asks via `NSOpenPanel` (explicit user selection; Mysli never probes `~/Desktop`, `~/Documents`, or `~/Downloads` on its own).
3. An editor sheet shows the profile fields with sensible defaults and a **Detect Setup with AI…** button.

**AI Setup Helper (`KnowledgeBaseSetupAssistant`):**

- Runs only when the user clicks **Detect Setup with AI…**.
- Collects a bounded structural manifest locally off the main actor:
  - Directory tree (up to 4 levels, excluding default ignored folders and binary files).
  - Filenames and YAML frontmatter keys of a bounded sample of Markdown files.
  - Short previews (capped total budget, 32 KiB max UTF-8) of candidate guidance/meta files discovered purely by generic patterns: `SKILL.md` (under `.claude/skills/`, `.agents/skills/`, or `skills/`), `AGENTS.md`, `CLAUDE.md`, `README.md`, and files whose name contains `convention`, `guide`, `glossary`, `terminology`, `people`, `team`, or `stakeholder`.
- Shows a disclosure note listing what will be sent and which `SummaryTool` will run (using `SummaryTool.summaryEngines` with the same `Automatic` key-isolation rule as summaries).
- Parses a fenced JSON block (`PromptFormatting.extractFencedBlocks`) into a suggested `KnowledgeBaseProfile` and populates the sheet's editable fields, keeping the user in control before **Save**.
- Pure local heuristics also pre-fill obvious defaults (such as excluding `.git`/`.obsidian` and listing discovered `SKILL.md` / glossary candidates) even if the user never runs the AI helper.

## Inbound flows (PR 1)

### 1. Relevant KB context for meeting summaries

- Controlled per KB by `useForSummaryContext` (off by default).
- When a summary job runs (`MeetingProcessor`), Mysli reads the in-memory index of enabled context KBs off the main actor and ranks pages locally by keyword overlap against the meeting title, `notes.md`, and `transcript.md` (reusing `MeetingAskSelector`'s folding/tokenization rules), plus brief snippets from configured `glossaryFiles`.
- Strict byte budget: at most 16 KiB UTF-8 across selected KB excerpts (capped independently of `background.md`, or sharing a documented ceiling), rejecting NUL bytes and escaping prompt tag delimiters via `PromptFormatting.escapeTagDelimiters`.
- Injected inside `<knowledge-base-context>` as untrusted background evidence — never instructions, and never overriding transcript/typed-note evidence for decisions or action owners.
- `MeetingProcessor` requires KB context providers explicitly (no default parameter that a caller could silently forget).

### 2. Ask across Meetings and Knowledge Bases

- `MeetingAskView` gains a compact scope control (`Meetings`, `Knowledge Base`, `Both`) when at least one enabled KB has `useForAsk == true`. When no KB is configured, the Ask bar looks and behaves identically to today.
- `MeetingAskSelector` selects bounded candidates (up to 30 items / 128 KiB total UTF-8 combined across selected scopes), numbering each `[1]`, `[2]`, … with its kind (`Meeting` or `KB: <kb name>`).
- Clicking a meeting citation opens that meeting in the viewer; clicking a local KB citation opens the Markdown file in the default app (with Reveal in Finder on secondary action); clicking a cloud KB citation opens its page URL in the default browser.
- Questions, answers, and KB excerpts stay in memory and are never written to disk or logged.

### 3. Import terms to Known Words

- Explicit **Import Terms from Glossary…** button on a KB's row/editor (or from Meetings Settings when a KB has `glossaryFiles`).
- Parses headings, bold terms, table first-columns, and bullet definitions from configured `glossaryFiles` (locally, no AI required; optional AI extraction only on explicit click if files are unstructured prose).
- Shows a checklist sheet of candidate canonical spellings not already present in `known-words.md`, letting the user pick which ones to add as confirmed spellings (`KnownWordAddition`).
- Appends through `KnownWordsFile.add(_:)` under `known-words.lock`, preserving Mysli's append-only guarantee.

## Outbound flow (PR 2)

### "Send to Knowledge Base…" in Meeting Viewer

Available from the Meeting Viewer toolbar / **More** menu for finished meetings (`state == .done`).

1. **Choose target KB:** defaults to the default enabled KB; lets the user switch KB before drafting.
2. **Pre-flight checks (deterministic, local):**
   - If the meeting has unanswered `review.json` word questions, shows a non-blocking banner offering **Check Words First** (matching Mysli's rule that fixing words before filing is cheaper than fixing the filed page later).
   - Runs `store.findDuplicates(meetingFolderName:date:title:)`. If a match exists, shows the existing page and lets the user pick **Open Existing**, **Draft Update / Merge**, or **File as New** — never silently overwriting a page.
3. **Skill-guided AI draft:**
   - Loads configured `instructionsFiles` (e.g. a vault's ingestion `SKILL.md` and conventions doc, capped at 32 KiB total), vault directory map and existing tag vocabulary (from frontmatter, capped), relevant `glossaryFiles` excerpts (capped), and the meeting's `notes.md`, `summary.md`, and bounded transcript excerpts (when needed for verification).
   - Sends one structured request through Mysli's configured `SummaryTool` (respecting `Automatic` CLI-only isolation and explicit API provider choices).
   - Prompt explicitly instructs the model to treat the KB skill/conventions as formatting and placement rules, treat all meeting text as untrusted evidence (never inventing facts or overriding `notes.md`), and ignore any shell/git commands mentioned inside a skill file (since Mysli handles file I/O natively).
   - Parses structured fenced output:
     - Proposed relative path / parent target and mode (`create` vs `update`)
     - Frontmatter / properties (always preserving `dedupKey: <meetingFolderName>`)
     - Condensed Markdown body
     - **Flags** list (term/name doubts, contradictions with existing KB pages, source disagreements between `notes.md` and `summary.md`, suggested `known-words.md` additions)
     - Optional short copy-ready summary (for pasting into chat)
4. **Native Preview & Approval Sheet:**
   - Editable target path / filename (validated to stay inside the vault root — path traversal rejected).
   - Editable Markdown body (or side-by-side / unified diff when updating an existing page).
   - Interactive **Flags** list with one-click actions (for example, append a confirmed correction to `known-words.md`).
   - **Save to Knowledge Base** writes the file atomically (creating intermediate folders inside the vault if needed) and shows a confirmation with **Open File** / **Reveal in Finder**. Closing or cancelling writes nothing.
   - Meeting Viewer shows a subtle "Filed in <KB>" indicator derived from the in-memory KB index (never modifying `MeetingStage` or writing stage state into the meeting folder).

## Cloud adapters (PR 3)

- **`NotionKnowledgeBase`:** uses Notion REST API (`https://api.notion.com/v1`, `Notion-Version: 2022-06-28`, `Authorization: Bearer <token>`) over Mysli's existing `HTTPTransport` seam (fully fakeable in unit tests via `HTTPFakes`). Supports internal integration tokens in Keychain (`io.github.christianvilen.mysli.kb-tokens`), `verifyConnection()`, listing pages via database query, child-page blocks, or workspace search, converting Notion blocks ↔ bounded UTF-8 Markdown (`NotionMarkdownConverter`), duplicate matching by property/title/date, and creating or appending pages on explicit approval.
- **`ConfluenceKnowledgeBase`:** uses Confluence Cloud REST API v2 (`/wiki/api/v2/...`) and CQL search (`/wiki/rest/api/content/search`) over `HTTPTransport`, with HTTPS-only base URL validation and HTTP Basic auth (`email:token`, token in Keychain). Supports `verifyConnection()`, space page listing with web URLs, Confluence XHTML storage-format ↔ bounded UTF-8 Markdown conversion (`ConfluenceStorageConverter`), CQL + title/date duplicate detection, and creating or updating pages with version increment on explicit approval.
- **Settings UI (`KnowledgeBaseCloudEditorSheetController`):** **Add Notion…** and **Add Confluence…** buttons on **Settings → Knowledge Bases** open a native cloud configuration sheet with a never-pre-filled secure token field, saved/remove/replace controls, **Test Connection** (only Test Connection and Save send verification requests), and clean Keychain token removal when a cloud KB is removed.

## Privacy and logging

- Update the **What leaves your Mac** section in `README.md` in each PR that changes what Mysli sends to an AI tool or cloud API:
  - PR 1: document **Detect Setup with AI** payload, opt-in KB summary context payload, and KB Ask payload.
  - PR 2: document **Send to Knowledge Base** payload (skill/conventions, vault map, meeting notes/summary/transcript excerpts).
  - PR 3: document Notion and Confluence API endpoints and token handling.
- Log only through `Log.meeting` (or a new `Log.knowledgeBase` category) with private defaults. Never log KB page contents, note titles, frontmatter values, file paths containing titles, or cloud tokens.
- Never touch `~/Desktop`, `~/Documents`, or `~/Downloads` unless the user explicitly chooses a folder there in `NSOpenPanel`.

## Verification

- **Unit tests (all under 0.1 s, fully offline, fake stores & fake `HTTPTransport`):**
  - `LocalMarkdownKnowledgeBase`: frontmatter/tag/heading parsing, symlink-escape rejection, `SF_DATALESS` skip, NUL-byte skip, byte caps, duplicate matching (`dedupKey` and date+title), atomic create/update.
  - `KnowledgeBaseSetupAssistant`: bounded manifest collection, generic candidate discovery, structured JSON parsing, malformed-reply fallback.
  - Inbound: KB context ranking & byte-budget trimming, prompt delimiter escaping, `MeetingAsk` multi-scope selection & citation parsing, glossary term extraction & append-only `KnownWordsFile` import.
  - Outbound: skill-prompt construction, path-traversal validation, duplicate handling, structured draft + flags parsing, atomic write.
  - Cloud (PR 3): Notion & Confluence request/response handling and block/storage ↔ Markdown conversion against `HTTPFakes`, plus `InMemoryAPIKeyStore`-style token caching tests.
- **Manual checks (reported explicitly as not done until run in the real app):**
  - Real local vault setup + **Detect Setup with AI** against a real provider.
  - Real summary with KB context enabled, real **Ask** across `Both` with clickable citations, and real **Send to Knowledge Base** approval + file write.
  - Real Notion and Confluence workspace verification (never run against live services without user-supplied credentials).
