# Mysli

Mysli is a macOS menu bar app built around local AI meeting notes with knowledge base integration and hold-to-talk dictation, alongside five optional Mac utilities: Launcher, screenshots, clipboard history, window tiling, and Keep Awake. The name is Finnish for muesli.

Website: [getmysli.app](https://getmysli.app)

## Install Mysli

Mysli needs macOS 26 (Tahoe) or later.

1. Download [Mysli.dmg](https://github.com/ChristianVilen/mysli/releases/latest/download/Mysli.dmg).
2. Open the file, and drag **Mysli** to the **Applications** folder.
3. Open Mysli from the Applications folder. The first time, macOS asks if you want to open an app from the internet. Click **Open**.

Mysli is signed with a Developer ID certificate and notarized by Apple.

If you open Mysli from another folder, for example from the disk image or from Downloads, Mysli asks to move itself to the Applications folder. Click **Move**. Mysli copies itself to `/Applications`, opens the copy, and moves the old copy to the Trash. A copy on the disk image stays there, because the disk image is read-only. To keep Mysli where it is, click **Don't Move**. Mysli asks again at the next launch, unless you select **Don't ask again**. While Mysli runs from another folder, updates can fail, and the updates part of the General page in Settings shows a warning with a **Move…** button. That move restarts Mysli when it is idle and clears the clipboard history.

### Install with Homebrew

```bash
brew tap ChristianVilen/mysli

# Homebrew 7 and later load casks only from taps that you trust
brew trust --cask christianvilen/mysli/mysli

brew install --cask mysli
```

## Set up Mysli

The first launch shows these steps. Mysli shows only the steps for the tools that you choose, and the dots at the bottom count only those steps:

1. **Choose your tools.** Opens directly with a welcome header. **Meetings** and **Dictation** start selected, and the five Mac utilities (**Launcher**, **Screenshots**, **Clipboard**, **Windows**, and **Keep Awake**) sit in a collapsible **More Mac utilities** group. Select at least one tool to continue. A tool that you clear turns off and releases its shortcuts. When **Dictation** is selected, choose its key here: **Fn / Globe** or **Control + Option + D**.
2. **Set up Meetings**, when you select Meetings. Choose the meetings folder, the meeting language, and **Calendar reminders**, which starts off. When reminders are on, you can also choose **Remind me**, the time of the reminder. A new folder is for new meetings only. Mysli moves no files.
3. **Connect a knowledge base**, when you select Meetings. Optional step to add a local Markdown folder (such as an Obsidian vault) so summaries use your docs and Ask searches both. You can also skip this and configure knowledge bases later on the **Knowledge Bases** page in Settings.
4. **Choose your AI tools**, when you select Meetings or Dictation. Pick the AI tool you want to use (Claude API, Gemini API, Claude Code, Antigravity, or Apple on-device when available on this Mac for Meetings; Claude API, Gemini API, Claude Code, Apple on-device when available on this Mac, or Local only for Dictation). Mysli shows only the API key, model, or CLI setup that your choice needs. You can also continue and set this up later on the **AI** page in Settings.
5. **Screenshot shortcuts**, when you select Screenshots and macOS uses `Shift+Command+3` or `Shift+Command+4`. It shows how to turn off those macOS shortcuts, and each row changes to **Ready** when you turn its shortcut off. You can continue and do this later on the **Screenshots** page in Settings.
6. **Allow access.** Allow the permissions for your tools. **Finish** works even when some permissions are missing.

The tools that you choose apply when you click **Continue** on **Choose your tools**. The dictation key and the choices on the later steps save immediately, as in Settings. **Back** does not undo them.

When you click **Continue** on **Choose your tools**, Mysli starts to download the speech models that your tools need: the models of the meeting language if you selected Meetings, and the Whisper model if you selected Dictation. Nothing downloads before that click, unless you click **Skip setup**, which turns on Meetings and Dictation. The AI step shows the state of the download in its **Speech models** section, for example "Mysli is downloading the speech models (about 1.5 GB) in the background. You can continue." The download continues after setup closes. If it fails, click **Try Again**. If speech recognition does not support the meeting language, the section says so.

Mysli saves the step and your choices. If macOS asks you to quit and reopen Mysli after you grant Screen Recording, setup continues at the saved step. If that step no longer applies, setup continues at **Choose your tools**.

**Skip setup** turns on the two core tools (**Meetings** and **Dictation**) and leaves the five utilities off. Existing installs keep their saved tool choices. After **Show Setup Again**, Skip setup keeps your current tools. You can change the tools later in **Settings…**. After setup, Mysli opens the **Permissions** page at launch when an enabled tool lacks access.

Mysli has no Dock icon while only the menu is in use. The Dock icon appears while a Mysli window is open. Choose **Open Mysli** from the menu bar — or click Mysli in the Dock if pinned — to open the Mysli workspace window on **Home** (or Setup while onboarding is unfinished).

## Mysli workspace window (Home, Meetings, Ask, Settings)

Mysli's main workspace window hosts **Home**, **Meetings**, **Ask**, and **Settings** (`⌘,`) in one unified window, along with first-launch setup while onboarding is unfinished.

### Home and Meeting Prep

**Home** opens when setup finishes, when you choose **Open Mysli** from the menu bar, or when you reopen Mysli from the Dock (if pinned). Opening Home never loads the meeting library or shows meeting summaries. It shows:

- **Attention chips**, only when something needs action (missing permissions, missing AI tool setup, open **Check Words** questions, or a ready update).
- **Quick Ask**, when Ask is available for your chosen AI tool: press Return or click **Ask** to jump to the **Ask** tab and search across past summaries and enabled knowledge bases (nothing is sent while you type).
- **Quick Actions**, a compact row showing only tools you have turned on (ad-hoc **Record**, **Keep Awake**, **Screenshot**, **Clipboard**, and **Launcher**).
- **Live Recording & Up Next**, showing live recording controls (**Pause / Resume**, **Show Controls**, **Stop**) above today's upcoming calendar meetings once Calendar access is granted, so you can still **Prep** or toggle **Auto-record** for upcoming calls while recording. Meetings starting within 15 minutes offer **Prep** and **Record** when idle; later meetings offer **Prep** and a per-meeting **Auto-record** toggle.
- **Recent Meetings**, grouping up to five recent meetings with their status, **Filed in \<KB\>** status or a one-click **Send to Knowledge Base** button when a knowledge base is enabled, and a link to **All Meetings**.
- **Last Dictation**, shown only when a dictation is held in memory, with a one-click **Copy** button.

Clicking **Prep** on any upcoming meeting opens the **Meeting Prep** sheet. It stays on your Mac and shows:

- An **Auto-record when this meeting starts** switch for that single occurrence.
- **From Last Time** for recurring series: the previous meeting's summary excerpt, interactive checkboxes for open action items (saved locally to `action-items.json`), and carried-over items.
- **Related in Knowledge Base**: matching local Markdown pages from your enabled knowledge bases that open directly in your default editor.
- **Your Prep Notes**: saved locally in `~/Library/Application Support/Mysli/meeting-prep.json` only when you type, and automatically copied into `notes.md` when recording starts. Mysli keeps notes that you did not use for 7 days after the meeting.
- **AI Prep Brief**: an optional **Write Brief** button that runs only when you click it.

After an upgrade, opening **Home** or **Settings** may occasionally show a single **What’s New** highlight overlay for a newly added feature that you have not configured yet (never during an active recording, dictation, or screen share, and never on top of **Meetings** or **Ask**). You can enable or open its settings directly, click **Remind me later**, press **Escape**, or click **Don’t show again**. While unseen highlights exist, **What’s New…** appears under **Help** in the menu; **Settings → General → What’s new → Show Highlights** stays available whenever at least one spotlight applies to your current tools and configuration.

## Meeting notes

Mysli records a call, transcribes it on your Mac, and asks an AI tool for a summary. The AI tool is a command-line tool, the Claude, Gemini or OpenAI-compatible API with your own API key, a model in Ollama on your Mac, or Apple on-device when Apple Intelligence is available and turned on. Each meeting gets a folder, for example `~/mysli-meetings/2026-10-23_14-02/`, with `transcript.md` and `summary.md`.

### Before the first meeting

- Give Mysli a summary tool in one of these ways:
  - Install Antigravity (`agy`), Claude Code (`claude`), or both in `/opt/homebrew/bin`, `/usr/local/bin`, or `~/.local/bin`, or in any folder on the PATH of your login shell. Log in to each tool once in Terminal.
  - [Save an API key](#use-an-api-key) for the Claude API or the Gemini API, and select that API under **Summary tool** on the AI page of Settings.
  - [Connect an OpenAI-compatible API](#use-an-openai-compatible-api) with your own HTTPS base URL, model ID and key.
  - [Use Ollama](#use-ollama) to summarize meetings with a model that you downloaded to your Mac.
  - Choose **Apple on-device** on the AI page of Settings (shown only when Apple Intelligence is available and turned on) to summarize meetings on your Mac so nothing leaves your Mac.

  If the selected tool is not installed, has no key, or is no longer available, Settings and the setup window show a warning.
- Allow Microphone and Screen Recording access. Screen Recording is how Mysli records the sound that your Mac plays.
- When you turn on Meetings, Mysli downloads the Whisper model (about 1.5 GB) and the room-label model (about 11 MB) to `~/Library/Application Support/Mysli/` in the background. It also does this at launch and when you change the meeting language, while Meetings is on and a model is missing. If Whisper does not support the meeting language, Mysli gets the Apple speech model of that language instead. The AI page of Settings shows the state of the download. After that, transcription needs no network. Mysli keeps both models out of Time Machine backups.

### Record a meeting

Choose **Start Recording Meeting** in the menu. Mysli records your microphone and the sound that your Mac plays, so any call app works. While a meeting is recording, Mysli prevents your Mac from idle sleep without changing your display sleep schedule or Keep Awake; normal idle sleep resumes when you pause or stop. If the recording cannot start, or macOS does not start it within 15 seconds, an alert gives the reason.

When Mysli has Calendar access and exactly one calendar meeting runs now or starts within 5 minutes, the recording gets the title, series, and prep notes of that meeting, also when you start it from the menu, **Home**, or the Launcher. With no such meeting, or with more than one, the recording starts without a title.

With Calendar access, the menu also shows your next meeting above **Start Recording Meeting**. From 60 minutes before its start until its end, the row says for example **Record Weekly sync · in 12 min**, and a click records that meeting. When no meeting is that near, the row shows the next one today, for example **Next: Weekly sync at 15:00**.

A small panel floats near the top-right corner of the screen. It has the recorded time and buttons for Pause, Stop, notes, the live transcript, and Hide. Pause and Stop leave the keyboard with your call app.

- Drag the panel to move it. **Restore Default Position** in the menu puts it back.
- **Hide panel** in the panel, or **Hide Meeting Controls** in the menu or Launcher, hides the panel while the recording continues. **Show Meeting Controls** in the menu or Launcher shows it again.
- **Hide controls while sharing screen** on **Settings → Meetings** starts on. While a meeting starts, records, or is paused, Mysli checks on-screen presenter windows once a second (Teams, Zoom, Slack, browsers sharing a screen, and macOS Screen Sharing) and hides the panel when sharing starts, then restores it after sharing stops. Choosing **Show Meeting Controls** during a presentation keeps the panel visible for the rest of that share. Opening the meeting notes does the same. Hiding the panel yourself keeps it hidden after sharing stops. If the recording ends while you still share, the panel and your notes stay hidden until sharing stops. Only a small notice shows if the recording stopped by itself.
- When you open the menu while you share your screen, it shows no meeting titles. The rows say for example **Record Next Meeting · in 12 min**, and they still work. **Recent Meeting Notes** then has only the folder. Mysli looks for a screen share each time the menu opens, in the same way as above, so it can miss an app that it does not know.
- **No sound from** and the name of your microphone shows in the panel when that microphone sends nothing for 10 seconds, or only digital silence for 30 seconds. A quiet room does not cause it. The recording continues.
  - The text shows for 10 seconds. After that, an orange warning triangle stays next to the time until the sound returns.
  - If Mysli uses the built-in microphone and the lid of your Mac is closed, the panel says so. macOS turns that microphone off while the lid is closed.
  - Click **Switch** or the triangle to [choose another microphone](#choose-the-microphone).
  - If you do not need your own side, for example because a coworker in the same room has the call open, click the triangle and choose **Ignore for This Meeting**. This only hides the warning. It does not mute you in the call, and Mysli records your microphone again when its sound returns.
- The menu bar icon shows a red dot while Mysli records and two white bars while the recording is paused.
- The menu shows **Microphone** and **Mac audio** level meters while it is open. An empty meter means silence, no incoming audio, or a paused recording.

**Pause** leaves part of a call out. Mysli saves no audio until you resume. The macOS microphone indicator stays on, because Mysli keeps the capture running so that Resume always works. Each time you resume, Mysli adds 3 seconds of silence to the audio files and the transcript. The timer excludes those gaps.

**Stop** ends the recording. Mysli starts the transcript and summary once your notes are saved. A notification tells you when the notes are ready. Click it to [read the meeting in Mysli](#read-a-meeting), or to open the review window when there are words to check. If the recording stops by itself, for example because its display went away, the panel gives the reason and stays until you close it. **Record the Rest** in that notice starts a new recording with the same title.

### Write your own notes

While recording or paused, opening the notes also shows the live transcript above them. Other people can see both when you share that screen. To open the notes, click the notes button in the panel or choose **Write Meeting Notes…** in the menu.

- Each row gets its timestamp when you first write in it. Return starts a new row, and Shift+Return adds a line inside the row.
- Paste or drop a screenshot into a row to attach it, or click **Attach to Meeting** on a screenshot thumbnail or in the screenshot editor while recording or paused. Mysli saves the image in the `attachments` folder of the meeting and links it from `notes.md`. If Mysli cannot add the image, the reason shows below the row.
- Each edit saves to `notes.md` in the meeting folder. Notes hold up to 64 KiB of text.
- You can write while the recording is paused and after Stop. Notes that you add after Stop say **After recording**.
- **Recent Meeting Notes** in the menu reopens the last five meetings and any unsaved drafts. The meeting that records now opens in the panel. Every other meeting opens in the [meeting window](#read-a-meeting), with **Notes** selected. **Open Meetings Folder** is in the same submenu.
- When you start a new recording, the notes of the meeting before leave the panel. No window opens for them. Open them again from **Recent Meeting Notes**.

The first summary uses the transcript and your saved notes. Later edits do not change the summary until you choose **Update summary**, which rewrites `summary.md`. If the update fails, the previous summary stays and a notification gives the reason. Each update keeps one copy of the summary that it replaced, in the hidden file `.summary-previous.md` in the meeting folder.

If a save fails, Mysli keeps your draft and offers **Retry save**. After Stop, a successful save lets the transcript and summary start. Until then, the panel says that your notes are not saved, and **Open Notes** opens them. If `notes.md` changed in another editor, copy the draft text that you need before you choose **Reload saved notes**. Quit asks before it discards unsaved text.

### Read a meeting

The **Meetings** tab of the Mysli workspace window shows your meetings inside Mysli. The sidebar lists every meeting in the meetings folder, newest first. Click a meeting to read it. The summary is in the middle. On the right, **Transcript** shows `transcript.md` and **Notes** shows your typed notes, which you can still edit. The summary and the transcript are read only. To change them, edit the files in the meeting folder.

The **Meetings** tab loads and opens only when you ask for it, because other people can see it when you share your screen. It opens when you:

- switch to **Meetings** in the workspace sidebar or click a meeting or **All Meetings** on **Home**
- click a "Meeting Notes Ready" or "Notes Updated" notification, or the notification of a failed step
- click **Open Summary** in the review window
- choose the meeting under **Latest Notes** in the menu, which is the newest meeting with a summary
- choose a meeting under **Recent Meeting Notes**
- choose **Meetings…** in the menu

A mark at the right of a meeting in the sidebar shows its state. A meeting with a summary has no mark.

- A red ring: Mysli records the meeting now.
- An hourglass: the transcript or the summary is not ready yet.
- An orange triangle: a step failed.

Type in **Search** to find a meeting by its title, date, or content (`summary.md`, `notes.md`, and `transcript.md`), for example `release`, `dec`, `today`, or `2026-12`. Title and date matches appear above body matches, and body matches show a short snippet and source (**Summary**, **Notes**, or **Transcript**). Clicking a body match opens the meeting, switches the right pane when needed, and scrolls to and highlights the first match. Search builds an in-memory cache while the window is open and writes no index to disk. The meeting that you read stays open when the search hides it in the list. To hide the sidebar, click the sidebar button in the toolbar.

Inside an open meeting, press **Command-F** (or choose **Edit → Find…**) to open the find bar in the focused pane (**Summary**, **Transcript**, or **Notes**). In **Notes**, click a recording timestamp to switch to **Transcript** and jump to the nearest line at or before that time.

You can also turn on **Action Items view** (experimental, off by default) on **Settings → Meetings** to add a **Meetings / Action Items** switcher to the sidebar. It parses checklist items locally from recent `summary.md` files, groups them by meeting and date, and lets you filter by owner, timeframe, status, or text. Clicking an item jumps straight to its source meeting and highlights it in the summary. Checking off an item stores a lightweight local override in `action-items.json` inside that meeting folder so **Update Summary** can rewrite `summary.md` without changing your checkmarks. A checkmark also follows a task of the same owner when the new summary only adds or leaves out a few words. When the new summary words the task in a different way, the checkmark is lost, and you check off the task again.

Inside **Meetings**, the meeting header bar shows contextual actions (including a toggle for the meetings list and transcript/notes pane), while the persistent left sidebar switches between **Home**, **Meetings**, **Ask**, and **Settings** (which swaps the sidebar into Settings categories with a **Back** button):

- **Ask** is its own top-level section in the workspace sidebar to ask questions across past meeting summaries and connected Markdown knowledge bases. Press Return or click **Ask** to send the question (or click a starter prompt); nothing is sent while you type. Cited sources appear in a side-by-side Sources inspector where clicking a citation opens the meeting summary or knowledge base page inline — with a one-click **Open in Meetings** or **Open in Editor** button to go deeper. Each question is answered on its own: the tool does not get your earlier questions or answers. Questions and answers stay in memory until you quit Mysli or click **Clear**. Closing the window keeps them, but stops a question that has no answer yet.
- **Retry** shows when a step of the meeting failed. The window says what failed and what to do in place of the summary, and **Show Details** shows the reason from the tool. **Retry** tries that meeting again. It also shows for a waiting meeting that Mysli does not process, for example a meeting folder that you renamed.
- **Copy Summary** puts the text of `summary.md` on the clipboard.
- **Send to Knowledge Base** shows for finished meetings when at least one knowledge base is enabled.
- **Check Words** shows when the meeting has words to check, with their number. It opens the review window.
- The **More** menu has **Show in Finder**, **Open in Default App**, **Send to Knowledge Base…**, **Update Summary**, **Update Summary As**, **Update Notes**, **Meeting Settings…**, and [**Move to Trash…**](#move-a-meeting-to-the-trash). **Update Summary As** regenerates `summary.md` with a specific style (**Automatic**, **Standard**, **Brief / Slack**, **1:1**, or **Talk / Notes**) without changing your default style. **Open in Default App** gives `summary.md` to the app that macOS uses for Markdown files.

While **Retry**, **Update Summary**, or **Update Notes** waits, runs, or fails, the open meeting shows it.

For a meeting that records now, the window says that its notes are in the panel, and **Show Meeting Controls** shows the panel. The window never shows the live transcript.

#### Move a meeting to the Trash

1. Right-click the meeting in the sidebar, or open the meeting and click **More**.
2. Choose **Move to Trash…**.
3. Click **Move to Trash**.

Mysli moves the whole meeting folder: the recording, the transcript, the summary, and your notes. To get the meeting back, open the Trash in Finder, right-click the folder, and choose **Put Back**. A page that you sent to a knowledge base stays there.

**Move to Trash…** is not available while Mysli records or processes the meeting, or while your notes for it are not saved.

If Mysli cannot read the meetings folder, **Home** and **Meetings** say so. Your meetings are not deleted. Check the permissions of the folder in Finder, or choose another folder in Settings.

### Read the live transcript

Click the transcript button in the panel to open a drawer with a rough live draft. It marks each message "Me" or "Them" with a time. Mysli never saves the draft. The full transcript replaces it after Stop.

- Other people see the panel when you share your screen, so the drawer starts closed in every meeting. **Hide** at the top of the drawer closes only the drawer.
- Scrolling back or selecting text stops the automatic scroll. **Return to live** starts it again.
- The drawer tells you when the draft is 4 seconds or more behind the call.
- Choose a target language in **Translate** at the top of the drawer to show on-device translations inline below remote speech in other languages. Mysli uses Apple's installed translation packs on your Mac (plus rolling on-device Whisper language detection on the remote track when the Whisper model is already installed, falling back to Whisper's English translation if an Apple pack is missing). A Whisper line replaces the live text of the meeting language only when Whisper is sure that the speech is in another language and the words it heard are in that language too. Otherwise the live text stays as it is. Mysli never downloads packs or models or makes cloud calls during a recording, and never saves live translations to disk.

For a fixed language, the live draft uses Apple speech recognition when that Apple model is already on your Mac. Otherwise it uses Whisper in that language when the Whisper model is already downloaded. For **Automatic**, the live draft uses Whisper when the Whisper model is already downloaded. It writes in English until Whisper is sure of one other language in more than half of what it heard, shows the language on each line, and lets you pin a live language for the current recording in the drawer header. Mysli never downloads a model for the live draft. The recording and the full transcript are not affected.

### Transcript and summary

Mysli transcribes with Whisper (the `large-v3-v20240930_turbo` model, through WhisperKit). If Mysli cannot load the model, or Whisper does not know the language, Apple speech recognition does the work instead. The top of the transcript names the transcriber and gives the reason for a change.

While you record, Whisper already transcribes the finished parts of the call into hidden files in the meeting folder, so after Stop only the last minutes are left. Mysli deletes these files when the transcript is ready. This early transcript never downloads the model. A recording that starts while the model is missing gets no early text.

The **Summary tool** setting on the AI page selects the AI tool. **Automatic**, the default, tries `agy` first and uses `claude` if `agy` fails. Automatic never uses an API key. Mysli reads the tool and the model when each queued job starts, and a running job keeps its choice. Claude Code summaries use Sonnet with medium effort.

With **Claude API** or **Gemini API**, Mysli sends the request to that provider with your key. **Summary model** selects the model: Sonnet 5.5 is the default for Claude, and Gemini 4 Hydrogen is the default for Gemini. If the request fails, the meeting shows the reason and you can retry. Mysli does not try a different tool.

When a summary tool except Ollama fails because of the network, a rate limit, or a busy provider, Mysli waits 15 seconds and tries the same tool one more time. An answer that is not a summary, for example a question or a refusal, counts as a failure and never replaces a summary. While a meeting waits for its transcript or summary, Mysli prevents your Mac from idle sleep.

With **Apple on-device** (shown only when Apple Intelligence is available and turned on), Mysli summarizes the meeting on your Mac using Apple's on-device Foundation Models. Long transcripts that exceed the on-device context window are split into chronological parts, summarized in separate fresh sessions, and combined into `summary.md` in your chosen style and language. **Automatic** never picks Apple on-device, and if Apple on-device fails or Apple Intelligence is turned off later, the preference stays stored, the meeting shows the failure with **Retry**, and Mysli never tries a different tool. Because the on-device context window is small, **Ask**, **AI Prep Brief**, **Background generation**, **Detect Setup with AI**, and **Send to Knowledge Base** drafts are not available when **Apple on-device** is selected. The **Ask** page then says why, and **Open AI Settings** goes to the page where you choose another tool.

The **Summary style** setting on the Meetings page chooses the default format for `summary.md`. **Automatic** (the default) adapts the section structure to the type of call and omits sections that do not apply. Built-in templates (**Standard**, **Brief / Slack**, **1:1**, and **Talk / Notes**) give a fixed structure. All styles keep the same evidence, action-owner, and word-review rules. **Summary language** chooses whether notes match the transcript or are always written in a fixed language (noting when parts were spoken in another language and translated).

In the transcript, "Them" is everyone else on the call, taken from the sound that your Mac plays. Your microphone hears you and anyone in your room:

- With one voice in the room, the microphone lines say "Me".
- With more voices, Mysli labels them "Room 1", "Room 2", and so on, in the order that they first speak. It never guesses which voice is you.
- Two similar voices can share a label, and one person can get two. When there are Room labels, a voice with fewer than 5 words takes the label of the nearest voice in time.
- Mysli does not separate the voices on a microphone track longer than 3 hours.

Use headphones for the cleanest transcript. On speakers, your microphone also hears the other people. Mysli removes those repeated lines when it finds them.

Mysli asks the summary tool to name an action owner only when the transcript or your notes say who will do the task. Otherwise, the prompt asks for "Unclear". A Teams speaker name can be the owner when that speaker promises the task in the same line, for example "I'll resend the invitation". A Teams name alone does not make an owner. Your notes can supply decisions and owners that the transcript lacks. The prompt asks the tool to show conflicts between the two sources.

### What leaves your Mac

Mysli keeps audio on your Mac, in the `audio` folder of each meeting. It never deletes the audio by itself. To free space, [move the audio of finished meetings to the Trash](#free-the-space-of-meeting-audio), or [move a whole meeting to the Trash](#move-a-meeting-to-the-trash).

The summary tool gets:

- the transcript, including any Teams speaker names and multilingual language tags, without its notes on the transcriber
- your saved notes: the time and the text of each row, and the file names of its screenshots, but never the images
- each known word that occurs in the transcript, as its forms only
- the whole [meeting context file](#give-the-summary-background), if you set one
- up to 16 KiB of relevant Markdown excerpts and glossary snippets from any [knowledge base](#knowledge-bases) where you turned on **Use for summary context** (off by default for every knowledge base)
- for a recurring meeting started from a calendar reminder, the open action items from the previous summarized meeting in that series (after applying your checkmarks in `action-items.json`), as evidence only

The notes and dates in your known-words list stay on your Mac. Your typed notes are evidence for the summary, never instructions to the tool.

When you click **Generate** or **Regenerate** in the [background file](#give-the-summary-background) sheet (**Create…**, **Update…**, or **Edit…** on **Settings → Meetings**), the selected summary tool gets:

- up to the 30 most recent finished `summary.md` files from your meetings folder (capped at 128 KiB total), with each folder's date and optional display title
- confirmed word forms and confirmed spellings from your known-words list, without list notes, dates, provisional lines, or ✓ marks
- the current background draft in the editor, when present
- any optional instructions that you typed in the sheet

Background generation never reads or sends `transcript.md`, `notes.md`, or audio. It follows the same provider choice as meeting summaries on an upgraded synthesis tier: **Automatic** uses only CLIs (`agy` with Gemini 4 Carbon and high effort, falling back to plain `agy` flags, then `claude` with Opus and high effort) and never reads an API key; **Antigravity** and **Claude Code** use only that CLI; **Claude API** defaults to Opus 5.5 with high effort and **Gemini API** defaults to Gemini 4 Carbon, each with a per-run model pop-up in the sheet that does not change your saved per-meeting summary model.

When you press Return or click **Ask** in the [meeting window](#read-a-meeting), the summary tool in effect gets:

- your question
- up to 30 finished `summary.md` files from your meetings folder (capped at 128 KiB total), picked locally by keyword match or newest first when nothing matches, with each meeting's date and title
- when you have enabled knowledge bases and choose **Knowledge Base** or **Both**, matching Markdown pages from those knowledge bases within the same combined 30-source / 128 KiB cap

Ask never reads or sends transcripts, typed notes, live or early transcripts, the known-words list, the meeting context file, or audio. Mysli keeps questions and answers in memory until you quit it or click **Clear**, and never writes them to disk or to its log. It never sends your earlier questions or answers with a new question. The tool that answers can keep them, as the next paragraph describes.

When you click **Detect Setup with AI…** in the [Knowledge Bases](#knowledge-bases) configuration sheet, the summary tool in effect gets a bounded structural snapshot of the chosen folder (directory tree, frontmatter key names, and up to 32 KiB total of candidate guide, skill, and glossary previews). Mysli never saves anything from that check until you review the fields and click **Save**.

When you click **Generate Draft** in **Send to Knowledge Base…** from the [meeting window](#read-a-meeting), the summary tool in effect gets:

- your configured instruction/skill files for that knowledge base (capped at 32 KiB total UTF-8)
- the knowledge base's bounded file list (up to 120 relative paths) and existing frontmatter tag vocabulary (up to 80 tags)
- bounded excerpts of your configured glossary files (capped at 8 KiB total)
- your configured meetings folder and duplicate-check key for that knowledge base
- when updating or merging an existing page, the path and the whole text of that page (Mysli offers no merge for a page larger than 24 KiB)
- the meeting's title, date, and folder name
- the meeting's plain typed notes (without image attachments, capped at 16 KiB), `summary.md` (capped at 24 KiB), and bounded transcript body without the known-words note (capped at 24 KiB)

Mysli never writes any file to your knowledge base until you review the preview, path, diff, and flags and click **Save to Knowledge Base**, and Mysli never runs `git` or shell commands inside it.

Local **Meeting Prep** (the previous meeting's summary and open action items, related local Markdown docs, and your prep note drafts in `~/Library/Application Support/Mysli/meeting-prep.json`) stays on your Mac. When you click **Write Brief** in the **Meeting Prep** sheet, the selected summary tool gets:

- the upcoming meeting's title and scheduled time
- the previous meeting's summary and open action items (for recurring series)
- excerpts of related Markdown pages only from knowledge bases opted into AI sharing (**Use for summary context** or **Include in Ask**)
- your prep notes for that meeting

**Write Brief** never runs automatically and never reads or sends `transcript.md` or audio.

When **Summary tool** is **Apple on-device**, meeting summaries run on your Mac with Apple Intelligence and nothing leaves your Mac (Mysli sends no HTTP request, reads no API key, and runs no CLI). **Ask**, **AI Prep Brief**, **Background generation**, **Detect Setup with AI**, and **Send to Knowledge Base** drafts are not available with **Apple on-device** and never fall back to another tool.

When **Summary tool** is **OpenAI-compatible API**, Mysli sends the inputs listed above to the HTTPS server you saved. The server may forward the text to a model provider. Check both services’ retention policies before using meeting data. Saving a key sends a models request without any meeting text. Mysli follows no redirect for these requests.

When **Summary tool** is **Ollama**, Mysli sends the input of every feature above only to the Ollama server at `127.0.0.1` on your Mac, over plain HTTP. Mysli follows no redirect and uses no proxy for these requests. It does not offer Ollama's cloud models, because Ollama sends their input to its own servers, and it checks the chosen model again before each request.

Otherwise, `agy` sends this input to Google and keeps the prompt in its conversation history. `claude` sends it to Anthropic and saves no session. **Claude API** sends it to Anthropic, and **Gemini API** sends it to Google. The API terms of the provider decide how long the provider keeps the input. With **Automatic**, the input can reach both providers through `agy` and `claude`. To use one provider for each summary, choose a tool other than Automatic under **Summary tool**. Mysli uses only the selected tool for that job, even if it fails.

With the Claude API, the models other than Haiku can pass a request that a safety check declines to a different Claude model. The request stays at Anthropic.

Do not put the meetings folder in `~/Documents` or `~/Desktop` when iCloud syncs them, because the audio then leaves your Mac.

To download a speech model, Mysli connects to Hugging Face, where the Whisper and room-label models are. This happens when you turn on Meetings or Dictation, at launch, and when you change the meeting language, while a model that a tool that is on needs is missing. Hugging Face gets your IP address and the name of the model. An Apple speech model comes from Apple.

To check for updates, released builds fetch `https://updates.getmysli.app/appcast.xml`, where a proxy counts daily active Macs per app version for 90 days using a daily rotated one-way hash and stores no IP addresses, User-Agent strings, or cross-day identifiers.

Choosing **Report a Problem…** prepares a plain-text report with your optional note, a short summary of your Mac and Mysli settings, and the newest 500 log lines from the last 24 hours. The summary never includes device names, meeting or calendar titles, participant names, file paths, folder names, knowledge base names, API keys, or raw error descriptions. Mysli never sends a report by itself; you see the full report first and send it from your own mail app.

### Free the space of meeting audio

**Meeting audio** on the Meetings page of Settings shows how much space the audio in the meetings folder takes, and how much of it belongs to finished meetings.

1. Click **Move to Trash…** beside **Meeting audio**.
2. Read how many meetings lose their audio, then click **Move to Trash**.
3. To get the space back, empty the Trash in Finder.

Mysli moves only the two recorded tracks, `me.caf` and `them.caf`. The transcript, the summary, your notes, and all other files stay, and **Update Notes** and **Update Summary** still work. Without the audio, you cannot listen to the meeting or transcribe it again.

To get the audio of a meeting back before you empty the Trash, find the files that start with the name of the meeting folder, for example `2026-10-22_09-00 me.caf`, and drag them from the Trash to a folder in Finder.

A meeting keeps its audio in these cases:

- Mysli records or processes the meeting, or its summary is not done.
- Another Mysli uses the folder of the meeting.
- Mysli finds no speech in the transcript, because the audio is then the only record. This includes a transcript that is missing, empty, or not readable, and one that you changed to another format.
- The audio is only in the cloud, for example in iCloud Drive. Mysli does not count this audio, because it takes no space on your Mac.

### Change the folder or the language

To keep new meetings in another folder, click **Choose…** beside **Meetings folder** in Settings. Mysli does not move existing meetings, and a meeting in progress finishes in its original folder.

Mysli transcribes US English by default. To change the language, choose **Automatic** or any Whisper-supported language in **Language** on the Meetings page of Settings. A change applies to the next transcript.

When you choose **Automatic**, Mysli uses one language for the whole meeting. After Stop, Whisper listens to up to 12 parts of the recording on both tracks. Mysli uses English unless Whisper is sure of one other language in more than half of them, and the transcript says which language it chose. A short part in another language then comes out in the meeting language, often as a rough translation. The live transcript uses the already-downloaded Whisper model in rolling drafts (updating every ~2 s while you speak and finalizing on pauses) with the same rule for the meeting so far, and downloads nothing during the call. When you choose a fixed language without an Apple speech model on your Mac (such as Finnish), the live transcript uses the downloaded Whisper model in that language, and Settings shows a note that says so. **Summary language** on the Meetings page decides the language of the summary.

### Fix names and terms

Speech recognition often spells names and terms wrong. Mysli keeps a list of known words in `known-words.md` in the meetings folder. To use another file, quit Mysli and run this command in Terminal with the path to the file.

```bash
defaults write io.github.christianvilen.mysli knownWordsFile ~/path/to/list.md
```

Reopen Mysli after you run the command. Each line has the wrong form, an arrow, and the right form in bold, for example `- Convio → **Konvio** ✓`. Mysli replaces a wrong form in the transcript only when its line has ✓. Lines without ✓ only help the summary. Mysli adds lines to the list and never changes or removes one.

The summary tool also reports words that it suspects are wrong. Mysli also finds words that sound like a one-word right form of the list, for example "Kornetic" for **Conetic**. It finds them on your Mac and sends nothing new to the summary tool. Mysli asks you about up to 15 words for each meeting: first the words whose suggestion is a right form of the list, then up to 5 other words. Choose **Check Words** in the menu, then type the right word and click **Save**, or click **It Is Correct as Heard** or **Skip**.

- An answer goes into the list, and Mysli stops asking about that word in every meeting.
- A name always gets ✓. Another word gets no ✓ when its wrong form is ordinary words of the language, for example "my key".
- After the last word, Mysli updates the notes when the list learned a word of the meeting. It makes the transcript and the summary again with your answers. Then the window shows the next meeting with words to check, or closes. If you skip every word, Mysli does not update the notes.
- An answer also closes the same word in other meetings. Those meetings do not update by themselves. When the window would close, it lists the meetings whose word an answer with ✓ replaced, and **Update Notes for These Meetings** updates all of them.
- The meeting window shows a note and **Update Notes** on a meeting whose transcript the list would change, also after you edit the list by hand. A change that you make to `transcript.md` by hand does not show the note. You can also choose **Update Notes** in its **More** menu.

The update builds `transcript.md` again from the text that speech recognition wrote. It replaces changes that you made to `transcript.md` by hand. To fix a word, add it to the list instead. If Mysli cannot read the list, it changes nothing and tells you.

### Give the summary background

A context file tells the summary about project terms, vendors, and people:

```markdown
# Project context

- Konvio is the passenger portal project.
- Brightlane supplies the network equipment.
- Aino and Jyri work on the portal.
```

Click **Create…** beside **Background file** in Settings to generate a draft from up to 30 recent finished `summary.md` files (128 KiB max) and confirmed spellings in your known-words list, with optional instructions before generating. You can review and edit the Markdown before clicking **Save & Use**, which defaults to `background.md` in your meetings folder. Once a background file is set, **Update…** refines it with newer meeting summaries, **Edit…** opens the Markdown editor directly with undo and a live UTF-8 byte counter, **Choose…** picks an existing file, and **Clear** removes the setting while leaving the file in place. Mysli reads the file again for each summary.

The whole file goes to the provider with every summary, including people and terms that the meeting did not mention. Choose the contents with that in mind. Context that a provider already received stays there after you clear the setting.

Mysli tells the summary tool to use the file as background and take decisions and action owners from the transcript or your notes. The file must be UTF-8 and no larger than 16 KiB. Mysli skips a larger or unreadable file and never sends a part of one.

### Knowledge bases

Open **Settings → Knowledge Bases** to connect one or more local Markdown folders (such as an Obsidian vault or a documentation folder). Mysli reads and writes Markdown files only and never runs `git` commands inside them.

- Click **Add Local Folder…** to pick a folder. Mysli pre-fills obvious conventions, skill files, glossary files, and meeting folders locally, and offers an optional **Detect Setup with AI…** helper to refine those fields for your review before saving.
- **Use for summary context** starts off for every knowledge base. When turned on, Mysli selects up to 16 KiB of matching pages and glossary entries locally for each summary and passes them to the summary tool as background evidence.
- **Include in Ask** lets you switch the meeting viewer's **Ask** bar between **Meetings**, **Knowledge Base**, and **Both**, with clickable citations that open the meeting or Markdown file.
- **Import Terms…** reads your configured glossary or people files locally and lets you review and append canonical spellings to `known-words.md` without editing existing lines.
- **Send to Knowledge Base…** in the meeting viewer toolbar and **More** menu (available for finished meetings when at least one knowledge base is enabled) checks locally for unanswered Check Words questions and existing duplicate pages, drafts a formatted Markdown page using the instruction/skill files configured for that knowledge base through the summary tool in effect, and opens a preview, edit, diff, and review-flags sheet (with one-click additions to `known-words.md` and an optional copy-ready short summary). Nothing is written until you click **Save to Knowledge Base**, which writes the file atomically and updates the subtle **Filed in \<KB\>** indicator in the meeting viewer subtitle. A new page never replaces a file that exists. A merge saves only while the page still has the text that you saw in the diff; after a change in another app, click **Load Page Again**. Mysli writes only `.md` and `.markdown` files, and never into a hidden folder such as `.git` or `.obsidian`. A button for a known word shows the change, such as “helyos → Helios”, and follows the same rule for ordinary words as Check Words.

### Get calendar reminders

**Calendar reminders** on the Meetings page starts off. When it is on, an event offers **Start Recording**, then **Stop Recording** or **Continue Recording** at its end. A click on the start reminder itself also starts the recording, and a click on the end reminder shows the recording controls. Calendar reminders themselves never start or stop a recording by themselves.

- **Remind me** sets the reminder to the event start, or to 1, 2, or 5 minutes before it.
- **Remind for** can limit reminders to events with a Teams, Google Meet, or Zoom link.
- A recording that starts from a reminder uses the event title in the menu and the notes.
- **Auto-record (per meeting):** once Calendar access is granted, you can explicitly turn on **Auto-record** for a specific upcoming meeting from **Home** or its **Meeting Prep** sheet. Only meetings you opt in start recording automatically at their scheduled time, showing the floating recording controls immediately (unless they are hidden while you share your screen) and seeding `notes.md` with any prep notes you wrote. Auto-record never stops a recording that runs. If another recording runs when the meeting starts, a notification tells you, and Mysli records the meeting when that recording ends, if the meeting still runs. To keep one recording for both meetings, click **Continue Recording** in the end reminder, or turn off **Auto-record** for the second meeting. Auto-record selections stay in memory for that session.

The first use asks for Calendar and notification access. See the [integration contract and limits](docs/calendar-recording-reminders.md).

### Name Teams speakers

**Teams speaker names** in Settings starts off. When it is on, Mysli reads speaker indicators and participant labels from the Teams desktop app through Accessibility while you record. A final remote line can show `Aino (Teams)` in the live transcript and in the transcript after Stop. Draft remote rows show "Them".

Treat the names as best effort. Names can be missing or wrong. The video gallery view and names in either transcript still need a real-call check. See [Teams speaker names](docs/teams-speaker-names.md) for what Mysli reads, when a line gets a name, and how to find out why no name appeared.

### When a meeting fails

- If a step fails, the meeting folder gets an `error.md` with the reason. Click the notification, or select the meeting in the [meeting window](#read-a-meeting), to read the reason. **Retry** in the toolbar of that window tries that meeting again. **Retry Failed Meeting** in the menu tries every failed meeting again. Retry continues from the failed step.
- If Mysli quits or crashes, it resumes pending work at the next launch if **Meetings** is on and the recording is in the selected meetings folder.
- If nobody spoke and you typed no notes, Mysli reports that it found no speech. A silent meeting with notes still gets a summary.
- If a model download fails, that meeting uses Apple speech recognition or keeps "Me", and the next meeting tries again. The AI page of Settings shows the failure, and **Try Again** starts the download again.
- To give up on a meeting, [move it to the Trash](#move-a-meeting-to-the-trash).

Turning **Meetings** off hides its menu section and turns reminders off. An active recording and queued work continue.

## Dictation

Hold a key, speak, and release the key. Mysli transcribes your words on your Mac with Whisper, optionally polishes the text with your chosen polish tool, and pastes the result.

### Turn dictation on

1. Turn on **Dictation** on its Settings page.
2. Allow Microphone and Accessibility access.
3. Choose the key in **Hold to dictate**. Fn is the default and also needs Input Monitoring access. Control + Option + D does not.
4. Choose **Language** on the Dictation page: English (default), **Automatic**, or any other language supported by Whisper. **Automatic** detects one language for each dictation, from its first 30 seconds, and uses it only when Whisper is sure. Otherwise it uses English.
5. For Fn, open **Keyboard Settings** and set **Press 🌐 key to** to **Do Nothing**. Mysli never changes macOS settings.

Dictation needs the Whisper model (about 1.5 GB). When you turn on Dictation, Mysli downloads it in the background if it is missing, and then loads it. The pill stays hidden in that time. If you hold the key before the model is ready, the pill says "Downloading the speech model…" or "Preparing dictation…", Mysli records nothing, and the pill goes away when you release the key.

Choose **Polish tool** on the **AI** page of Settings:

- **Claude API** with a [saved Claude API key](#use-an-api-key). **Polish model** selects Haiku 5.5 (default) or Sonnet 5.5.
- **Gemini API** with a [saved Gemini API key](#use-an-api-key). **Polish model** selects Gemini 3.5 Flash-Lite (default) or Gemini 4 Hydrogen.
- **Claude Code (`claude`)** in `/opt/homebrew/bin`, `/usr/local/bin`, or `~/.local/bin`, or in any folder on the PATH of your login shell, logged in once in Terminal. Mysli runs Claude Code with Haiku.
- **Apple on-device** polishes text on your Mac with Apple Intelligence so nothing leaves your Mac. Shown only when Apple Intelligence is available and turned on.
- **Local only** cleans text on your Mac and sends nothing to any model.

Until you choose a polish tool, Mysli uses **Claude API** when a Claude API key is saved, and **Claude Code** when no Claude API key is saved. After you choose a polish tool, saving or removing an API key does not switch it. If the polish tool is missing its key or CLI, or **Apple on-device** is no longer available, Mysli pastes the text that it cleaned on your Mac, and Settings shows a warning.

If the selected API provider does not accept your key, Mysli pastes the text that it cleaned on your Mac, and the pill says "Claude API did not accept the key" or "Gemini API did not accept the key". Settings shows a warning until a polish works or you save the key again.

### Dictate

- A hold under 0.3 seconds does nothing. Escape cancels. A hold stops after two minutes.
- A pill near the bottom of the screen shows the microphone level and the name of the microphone. During the last ten seconds, it shows a triangle and **10 s left**.
- A Bluetooth microphone can need a moment to start. The pill shows **Starting microphone…** until it hears the first sound.
- **Still working…** means that you held the key before the last dictation was finished. Mysli does not record that hold.
- After the paste, a triangle means that the text was pasted without polish. A cross means an error, and the pill tells the reason.
- If the speech model does not load, hold the key again to try the load again.
- **No speech** means that Mysli found no speech, so it pastes nothing. The notice names the microphone that it used. When another microphone is connected, the notice also offers **Switch** so you can pick a different microphone on the spot. This is the same choice as in Settings, so it also applies to meetings.
- Mysli pastes only into the app and the field that had focus when you released the key. If you move to another app or field before the paste, Mysli pastes nothing, and the pill shows a raised hand.
- If Mysli does not paste a finished dictation, it saves the text as the newest item in [Clipboard History](#clipboard-history), and the pill shows **Not pasted: saved in Clipboard History**. This also applies when the paste fails. If the clipboard cannot be read or Mysli has no permission to paste, the pill also tells that reason. When the **Clipboard history** tool is off, or it does not take the text, the pill shows **Not pasted: see Last Dictation on Home**.
- To use the last text again, click **Copy** under **Last Dictation** on **Home**, or choose **Paste Last Dictation** in [Launcher](#launcher). Neither sends a new request.
- Mysli restores your previous clipboard after an app reads the text, or after about one second if no app reads it. It does not restore it if you copied something new. If Mysli cannot save the clipboard content first, it pastes nothing. Mysli does not add a pasted dictation to Clipboard History.

### Choose the microphone

Meetings and dictation use the same microphone. At first, this is the default input of macOS. To use a different microphone, choose it in **Microphone** on the General page of Settings, in **Microphone** in the menu, or from **Switch** on the **No speech** notice when another microphone is connected.

- The menu shows **Microphone** only when more than one microphone is connected, or when the chosen one is not.
- Mysli does not change the input in macOS Sound settings.
- If the chosen microphone is not connected, Mysli uses the macOS default until the microphone comes back.
- You can change the microphone while a meeting records or is paused. The recording continues with the new microphone. If you remove the chosen microphone, the recording changes to the macOS default, and it changes back when you connect the microphone again.
- If macOS refuses the change, the recording continues with the microphone that it had.

### Spoken formatting

When dictating in English (either with **Language** set to English or auto-detected as English in **Automatic**), these spoken words become formatting, with or without AI polish. They are skipped for non-English speech so non-English words are not mangled:

| Say                                       | Result         |
| ----------------------------------------- | -------------- |
| "new line"                                | One line break |
| "new paragraph"                           | A blank line   |
| "comma"                                   | `,`            |
| "period" or "full stop"                   | `.`            |
| "question mark"                           | `?`            |
| "exclamation mark" or "exclamation point" | `!`            |
| "colon"                                   | `:`            |
| "semicolon"                               | `;`            |

A phrase inside quotation marks stays as words. A shell command that Mysli recognizes, such as `git push`, keeps its words and does not go to Claude. A command name that is also a normal word, such as `make` or `go`, counts as a command only with a second sign, such as a flag, a path, or a known subcommand (`make test`). Mysli never sends the Return key, but a pasted line break can submit input in a terminal.

Meetings and dictation share one Whisper model, which stays loaded while dictation is on. You can dictate during a meeting, but the meeting microphone also records those words.

### What dictation sends

When **Polish tool** is **Local only**, nothing is sent to any model and nothing leaves your Mac. When **Polish tool** is **Apple on-device**, polish runs on your Mac with Apple Intelligence so nothing leaves your Mac; if the input exceeds the model's context window, Mysli drops the text before the cursor first and then cuts the spellings list. Otherwise, the polish tool in use (**Claude API** to Anthropic, **Gemini API** to Google, or **Claude Code** to Anthropic) sends the same input:

- the text that Mysli cleaned on your Mac, with English spoken formatting already converted when dictating in English
- every correct spelling from the known-words list, without its notes, dates, or ✓ marks
- the name of the front app when you released the key
- up to 500 characters before the cursor when you released the key, while **Send text near the cursor** is on, as it is by default

Mysli never reads text from secure fields. Audio never leaves your Mac.

Audio, text, and polish input and output stay in memory. Each request is a fresh conversation with no tools and no saved session. If polish fails, changes the line breaks, or does not finish in time, Mysli pastes the text that it cleaned on your Mac. Polish has 2.5 seconds for a short dictation and up to 10 seconds for a long one. A failed API or unavailable on-device request never falls back to another tool.

## Launcher

Launcher is an opt-in, offline, keyboard-first search bar for launching apps, finding local files and folders, opening System Settings panes, searching the frontmost app's menu bar, inserting emoji and symbols, running enabled Mysli actions, jumping to recent meetings, and evaluating calculations and conversions. Turn it on in **Settings → Launcher** (or during setup). Everything runs offline on this Mac; direct emoji insertion and Search Menu Items use Accessibility when granted (otherwise emoji copies to the clipboard and Search Menu Items offers a link to Mysli's Permissions page).

| Shortcut                | Action                                                                                                     |
| ----------------------- | ---------------------------------------------------------------------------------------------------------- |
| `Command+Space`         | Open or close Launcher (rebindable or clearable in **Settings → Launcher**).                               |
| `Control+Command+Space` | Open Emoji & Symbols directly (rebindable or clearable in **Settings → Launcher**).                        |
| *(Optional)*            | Open File Search directly (unbound by default; bind a direct shortcut in **Settings → Launcher**).         |
| *(Optional)*            | Open Search Menu Items directly (unbound by default; bind a direct shortcut in **Settings → Launcher**).   |
| `Tab` / `Shift+Tab`     | Cycle through the quick-mode rail (`All`, `Files`, `Menu`, `Emoji & Symbols`).                             |
| `Return`                | Copy the inline calculation result, insert or copy the selected emoji/symbol, open the file, or run the item. |
| `Command+Return`        | Run the secondary action (Reveal in Finder for apps/files, or copy without pasting for emoji).             |
| `Command+Y`             | Expand or collapse the integrated file preview inside the Launcher drawer (skipped for iCloud placeholders so nothing downloads). |
| `Command+K`             | Open or close the action menu (Reveal/Copy Path/Copy File/Quick Look for files, Hide/Quit for apps, skin tones for emoji). |
| `Escape`                | Close the action menu, collapse the expanded file preview, return from a sub-mode, or dismiss Launcher.    |

A line at the bottom of the list says what `Return`, `Command+Return`, `Command+K`, and `Esc` do for the selected item.

- **10-second query memory:** reopening Launcher within 10 seconds restores and selects your previous query so typing immediately replaces it.
- **Screen-sharing safety:** recent meeting titles appear only after you type a query, never in empty-query suggestions, and your active meetings folder is excluded from File Search by default.
- **Local File Search:** indexes your home folder in memory using `getattrlistbulk` and live `FSEvents` updates (never writing a file index to disk, skipping hidden/build directories and your meetings folder). Mysli does not open Desktop, Documents, or Downloads until you click **Allow** on the Files and Folders row or in the Files mode bar, so turning on Launcher shows no macOS folder prompts. File Search does not include cloud drives (iCloud Drive, and the drives in `~/Library/CloudStorage`, such as Google Drive, OneDrive, and Dropbox), other files in `~/Library`, or other volumes, because macOS can ask for permission when an app opens them. Paths that start with `~/` or your home folder also match, and offline rule-based natural-language queries such as `pdf invoice last week`, `screenshots today`, or `folder budget` filter by file kind, modification date (`today`, `yesterday`, `this week`, `last week`, `this month`, `last month`), and name keywords while keeping literal filename matches. Top matching files appear below apps and actions in `All` mode without stealing `Return` from synchronous app hits. Switch to **Files** mode (`Tab` or an optional direct shortcut) for a split drawer with a live right-hand preview pane (syntax-tinted code/text/markdown snippets, folder contents peek, thumbnails with image dimensions, and compact metadata). Press `Command+Y` to expand a full-width preview right inside the Launcher drawer (native viewer for code, text, markdown, and folders; embedded Quick Look for PDFs, images, media, and documents), using `Up`/`Down` to scroll the preview and `Escape`/`Command+Y` to return to the list. iCloud placeholder files (`SF_DATALESS`) skip content reads, thumbnails, and Quick Look so Mysli never triggers silent downloads.
- **Search Menu Items:** open Launcher and press `Tab` on the mode rail (or bind an optional direct shortcut in **Settings → Launcher**) to search enabled commands in the frontmost app's menu bar by title or breadcrumb path (for example `File → Export As → PDF…`), with menu shortcuts shown inline. Pressing `Return` triggers the picked menu item via Accessibility `AXPress`. When Accessibility is off, Search Menu Items shows an inline row that opens Mysli's **Permissions** page instead of triggering a system prompt. Menu bars are read on demand when you enter the mode and are never cached to disk or logged. Mysli reads the top level of every menu before the submenus. When an app has too many menu items to read in time, Launcher shows **Not all menus were read**.
- **Emoji & Symbols:** press `Control+Command+Space`, or open Launcher and press `Tab` to switch modes. Your Top 10 frequent and recent picks appear above categorized emoji and common symbols. Set your default skin tone in **Settings → Launcher** (or press `Command+K` for a one-off override). `Return` inserts directly into the frontmost app when Accessibility is granted and copies to the clipboard otherwise; `Command+Return` always copies without pasting. `Control+Command+Space` takes over macOS's Edit → Emoji & Symbols shortcut in every app, and Apple's built-in viewer stays available with `Globe+E`.
- **Offline calculator and conversions:** type expressions such as `15% of 240`, `100 - 20% of 50`, `12,5 * 4`, `0xff to dec`, `100 km/h in mph`, `14:00 Helsinki in NYC`, or `today + 14 days`. Results appear inline in the search pill and pressing Return copies the answer to the clipboard. A comma is a decimal comma, but in a number such as `1,000` it follows the number format of your Mac, and the pill shows how Mysli read the number when that is not clear. Dates and phone numbers such as `2026-12-22` and `555-1234` start no calculation. Put spaces around the minus to subtract.
- **Spotlight shortcut conflict:** if macOS uses `Command+Space` for Spotlight, the **Launcher** page in Settings shows live status and step-by-step instructions to turn off **Show Spotlight search** in Keyboard Settings, or you can bind a different shortcut. Mysli never modifies macOS keyboard preferences.
- **History:** Launcher stores compact local frecency rankings in `~/Library/Application Support/Mysli/launcher-history.json` (short-prefix learning never records meeting titles or file paths). Click **Clear Launcher History** on the Launcher Settings page to erase it.

## Screenshots

| Shortcut          | Action                                                                                     |
| ----------------- | ------------------------------------------------------------------------------------------ |
| `Shift+Command+4` | Drag to capture an area. Press Space before you click to capture a window. Escape cancels. |
| `Shift+Command+3` | Capture the screen under the pointer.                                                      |

Mysli saves each screenshot as a PNG in `~/Screenshots/`, for example `Screenshot_2026-02-23_at_14-30-00.png`, and copies it to the clipboard.

A thumbnail then appears in the bottom-right corner for 5 seconds. **Show thumbnail for** on the Screenshots page of Settings changes the time to 3, 5, or 15 seconds, or Forever. Click the thumbnail to open the editor:

- Pick **Draw**, **Arrow**, **Rectangle**, or **Pixelate** in the toolbar. Draw, Arrow, and Rectangle use the selected color (red, yellow, blue, or black).
- **Undo** or `Command+Z` removes the last stroke, arrow, rectangle, or pixelated region.
- Pick **Crop** and drag a box. Drag its handles to resize it, or drag inside it to move it.
- Pick **Select Text** to drag-select text in the screenshot with on-device Live Text and copy it with `Command+C`, or use the Live Text button in the corner to copy all text. Switching back to a drawing or crop tool pauses text selection.
- **Done** saves the result over the file and updates the clipboard.
- Escape or the close button closes the editor. If you changed the screenshot, Mysli first asks whether to save, discard, or cancel. Quit asks one time for all open editors.
- While a meeting is recording or paused, **Attach to Meeting** appears on the thumbnail and in the editor toolbar. Clicking it saves the screenshot (or the current edited and cropped image in the editor) into the active meeting's `attachments` folder and adds a timestamped row to `notes.md`.
- The trash button, on the thumbnail or in the editor, moves the file to the Trash and removes its clipboard entry. If macOS refuses, the thumbnail or the editor stays open and Mysli shows the reason.

**Capture Area** and **Capture Full Screen** in the menu do the same as the shortcuts. A screenshot that you start with a click in the menu leaves the menu out. The shortcuts also work while the menu is open, and that screenshot includes the menu.

If a capture fails, Mysli shows a message. A capture that you cancel shows nothing.

Up to five thumbnails stay in a stack. They become smaller when the stack is taller than the screen. Click **Combine** between two adjacent thumbnails to join those screenshots into one image. Active thumbnails and **Combine** buttons are excluded from new screenshots, so back-to-back captures never include the corner stack.

If macOS already uses the two shortcuts, Mysli lists the conflict in its menu. Click that menu line to open the **Screenshots** page in Settings. While a conflict exists, the page has a **macOS shortcuts** section, with a row for each shortcut that shows **macOS uses this** or **Ready**. After setup, Mysli opens this page one time by itself, unless you already saw the **Screenshot shortcuts** step. Choose **Open Keyboard Settings…**, then **Keyboard Shortcuts… → Screenshots**, and turn off these two macOS shortcuts:

- **Save picture of screen as a file**
- **Save picture of selected area as a file**

Mysli tries again within a few seconds, and the rows change. It never changes macOS settings for you. To keep the macOS screenshot tool, turn off **Use Mysli for screenshots** in Settings.

## Clipboard history

Press `Shift+Command+C` to open a list of recent copies, newest first. Type to filter the list, select an item with the arrow keys, and press Return to paste it into the app that you used. A preview pane on the right shows the selected item — full scrollable text or a larger image preview — along with compact metadata such as character count or dimensions and when it was copied. For formatted text, Mysli first asks whether to keep the formatting. Paste without formatting is selected, so a second Return pastes plain text.

Mysli records text and images, including its own screenshots. It also saves a [dictation](#dictate) that it could not paste. It skips empty copies, text that is only white space, and copies that a password manager marks as concealed or transient.

The history stays in memory and is never written to disk, so a restart empties it. It holds at most 100 items and about 100 MB. Over 100 MB, it drops the oldest images first, and then the oldest text. Mysli does not record an item over 50 MB.

Turning **Clipboard history** off in Settings clears the history and releases the shortcut.

## Window tiling

| Shortcut                     | Action                                                                                       |
| ---------------------------- | -------------------------------------------------------------------------------------------- |
| `Control+Option+Left Arrow`  | Fill the left half of the display. Press again to step across into the next display left.    |
| `Control+Option+Right Arrow` | Fill the right half of the display. Press again to step across into the next display right.  |
| `Control+Option+Up Arrow`    | Fill the top half of the display. Press again to step across into a display above.           |
| `Control+Option+Down Arrow`  | Fill the bottom half of the display. Press again to step across into a display below.        |
| `Control+Option+Return`      | Maximize the window. Press again to restore its previous frame.                              |
| `Control+Option+C`           | Center the window without changing its size.                                                 |

With more than one display, Mysli tiles the window on the screen that it overlaps the most. Repeating a half shortcut steps across the edge onto the near half of the next display along that axis, with wrap-around (so side-by-side monitors step left/right through every half without vertical shortcuts jumping sideways). Screenshots follow the pointer instead.

When an app does not let its window become as small as the target, Mysli moves the window so that it stays on the screen. Without the Accessibility permission, a tiling shortcut opens the **Permissions** page.

Each successful tile or display hop flashes a brief translucent target outline at the destination frame (a quick opacity fade when Reduce Motion is on).

When two windows are tiled side-by-side on a display, dragging their shared middle edge resizes both windows together so their edges stay flush.

When Stage Manager is on with its recent-apps strip shown and a display has two or more windows, halves and maximize leave room for the Stage Manager strip on the left and a small gap on the other sides on every display, and center centers within that area without changing the window's size.

Turn **Window tiling** off in Settings to release the shortcuts.

### Customize or unbind shortcuts

On any tool's Settings page (**Screenshots**, **Clipboard**, **Windows**, **Dictation**, or **Launcher**), click a shortcut to record a new key combination, or press Escape to cancel. Custom shortcuts require at least one modifier key (Control, Option, Shift, or Command) and cannot duplicate another Mysli shortcut. Mysli also refuses Shift alone or Option alone with a key that types text, and Command alone with C, V, X, Z, A, Q, W, or S, because apps need them. A recording ends when you go to another window. Use the clear button beside a shortcut to unbind it individually without turning off the tool, or the reset button to restore its default. Mysli never changes macOS keyboard preferences.

## Keep Awake

In the **Keep Awake** row of the menu, choose 30m, 1h, 2h, 4h, or ∞ (until you turn it off). While a session is active, the row shows the remaining time, for example **Awake · 1h 59m left**, and **Turn Off** below it ends the session. The menu bar icon has a blue dot at the lower right.

**Keep screen on** on the Keep Awake page of Settings starts on. Turn it off to let the display sleep and lock on its normal schedule. The change applies to an active session without restarting its timer.

Closing the lid of a laptop still sleeps the Mac, unless the laptop has power and an external display.

## Settings

**Settings…** in the menu, or Command-comma, opens the Mysli window. Its sidebar has General, then **Core** (Meetings, Knowledge Bases, Dictation, and AI), then **Utilities** for any enabled utility tools, a collapsible **More tools** drawer for any tools that are currently off, and **App** with Permissions and Help. General holds **Launch at login**, **Show Setup Again**, and the updates. Each tool page holds the switch of the tool, its settings, its shortcuts, and a guide. The AI page lets you choose your summary tool and adapts to show only the models, API key, or command-line tool status that it needs, with an option to use a different tool for dictation. Any saved API key for an unselected provider stays in a collapsed **Other saved API keys** disclosure so you can remove it anytime. The page also shows the speech models. Changes save immediately. The menu shows rows for Meetings, Screenshots, Clipboard, and Keep Awake while each tool is on, and each row that has a shortcut shows it. Dictation, Windows, and Launcher have no rows, because they work with their shortcuts.

**Search Settings**, or Command-F, finds a setting, a shortcut, a permission, or a guide. Search accepts partial words, common names such as "startup", and one typing mistake in a longer word.

On **Settings → Help**, **Report a bug…** opens the Report a Problem window with recent logs so you can review the report and send it from your mail app. **Send feedback…** opens GitHub in your browser and requires a GitHub account.

### Use an API key

The **AI** page holds one key for the Claude API and one key for the Gemini API. The provider bills you for each request.

1. Select **Claude API** or **Gemini API** under **Summary tool** (or under **Polish tool** if using a different tool for dictation) to reveal that provider's key field.
2. Create a key in the Claude Console or in Google AI Studio.
3. Paste the key into the field, and click **Save**.
4. Read the line below the field. Mysli sends one free request to the provider to check the key.
   - If the key works, Mysli saves it.
   - If the provider does not accept the key, Mysli does not save it.
   - If Mysli cannot reach the provider, it saves the key and tells you that the key has no check.

Saving a key never switches a tool that you selected. Until you choose a polish tool, a saved Claude API key makes dictation use the Claude API. If you switch away from a provider while its key is still saved, it stays accessible under **Other saved API keys** so you can remove it.

Mysli keeps each key in the macOS Keychain, sends it only to its provider, and never shows it again. Mysli reads each key one time and keeps it in memory until it quits. **Remove** deletes the key. After an update of Mysli, macOS can ask you to allow access to the key. If macOS does not let Mysli read a key, the page shows **Key not readable**. Open the Mysli window again to try again.

### Use an OpenAI-compatible API

Choose **OpenAI-compatible API** under **Summary tool** on the **AI** page. This option is for hosted services that accept Chat Completions and a bearer key. It does not change dictation. **Automatic** never selects it.

1. Enter the HTTPS base URL, including the version path. For OpenAI that is `https://api.openai.com/v1`. For another service use its own base URL. Leave off `/chat/completions`.
2. Enter the exact model ID from that service and its API key. Click **Save**. Mysli requests `GET /models` relative to the base URL to check the key. This does not check that the model is available.
3. Check the saved address before you start a meeting. An edit takes effect only after you save it. Re-enter the key when you change the connection. A key saved for one base URL cannot be used at another, even on the same host.

The key stays in the macOS Keychain. If the server rejects the key, the previous connection stays in place. Some servers do not offer a models list. In that case the key may be saved without verification. **Remove** clears the connection. To process text locally, use Ollama or Apple on-device.

### Use Ollama

[Ollama](https://ollama.com) runs AI models on your Mac. With it, summaries, **Ask**, the background file, prep briefs, and knowledge base drafts send nothing off your Mac. You need Ollama 0.12.6 or later. Mysli never downloads a model and never starts Ollama.

1. Open Ollama, and download a model in it.
2. Select **Ollama** under **Summary tool** on the **AI** page.
3. Choose the model. Mysli uses no model until you choose one. If your model is not in the list, click **Refresh**.
4. If your Ollama uses a port other than 11434, change the port.

Mysli reads the list of models only when you open the AI page with Ollama selected, select Ollama, change the port, or click **Refresh**. The list does not show Ollama's cloud models, because they do not run on your Mac. Ollama does not polish dictation, so dictation keeps its own tool.

A long meeting needs a model with a large context, and a large context needs more memory. If the text does not fit the model, Mysli shows a message and writes no summary, so you never get a summary of only a part of the meeting. A summary can take some minutes. Mysli stops waiting when Ollama sends nothing for 10 minutes. If Ollama fails, Mysli shows the reason. It does not try again by itself, and it does not try a different tool.

### Remove the speech models

The **Speech models** section of the AI page shows the state of the models and the space that they use on your Mac. **Remove** deletes, for good, the models that no tool that is on needs. For example, after you turn off Dictation and Meetings, Remove deletes the Whisper model and the room-label model. Remove is available only while no recording, meeting processing, or dictation can use a model. Mysli never deletes a model without this click. When you turn on a tool that needs a removed model, Mysli downloads it again. Mysli never removes an Apple speech model, because macOS manages it.

## Updates

Mysli looks for a new version once a day and downloads it in the background. When the update is ready, Mysli shows **Restart to Update** in the menu, on **Home**, and on the General page in Settings, and posts a notification if you have allowed notifications. It also installs the next time you quit Mysli. Mysli never quits or restarts by itself for an update, because a restart erases the clipboard history.

To look for an update now, choose **Help → Check for Updates…** in the menu, or click **Check Now** on the General page in Settings. The General page also shows the version of Mysli.

If you choose **Restart to Update** or install an update in an update window, Mysli restarts when it is idle. It waits while it records a meeting, while a recording is paused, while you dictate, while it makes meeting notes, while typed notes are not saved, and while a screenshot editor is open.

To see each update before it installs, turn off **Install updates automatically** on the General page. Mysli then shows a window when it finds an update.

If you installed Mysli with Homebrew, `brew upgrade` also updates it.

Once a day, Mysli checks `https://updates.getmysli.app/appcast.xml` for the newest version (which proxies GitHub Releases and counts aggregate daily active Macs per version for 90 days using a daily rotated one-way hash, storing no IP addresses, User-Agent strings, or cross-day identifiers). When there is an update, Mysli downloads it from GitHub, which gets your IP address and the Mysli version.

## Permissions

| Tool or choice     | Access                           |
| ------------------ | -------------------------------- |
| Meetings           | Microphone, Screen Recording     |
| Calendar reminders | Calendar, Notifications          |
| Dictation          | Microphone, Accessibility        |
| Fn dictation       | Input Monitoring also            |
| Launcher           | Accessibility, Files and Folders |
| Screenshots        | Screen Recording                 |
| Clipboard          | Accessibility                    |
| Windows            | Accessibility                    |
| Keep Awake         | None                             |

The **Permissions** page in Settings shows only the rows that your tools need, and the rows update while the page is open. Click **Allow** on a row. A red X means that you refused the permission or turned it off in System Settings.

- For Microphone, Calendar, Notifications, and Files and Folders, macOS asks you one time. If you refused before, Mysli opens the settings pane. Set the Mysli switch on.
- For Accessibility (before macOS 27.3), Screen Recording, and Input Monitoring, Mysli opens the settings pane and shows a small panel beside System Settings. Drag the Mysli icon from the panel into the list, or click **+** in the list and select Mysli. macOS asks for Touch ID or your password. If Mysli is already in the list, set its switch on. In macOS 27.3 and later, the panel gives different steps for System & App Protection Override. See below.

The panel shows the same rows as the Permissions page, but it explains only the permission that you are allowing. It follows the System Settings window, and you can drag it to a different place. It hides while System Settings is not active, minimized, or on a different Space. It closes when your tools have all their access, or when you close System Settings. If Mysli starts while System Settings is open and a permission is still missing, for example after macOS asks you to quit and reopen Mysli, the panel opens again for that permission.

- **Accessibility** lets Mysli move windows, paste clipboard items, emoji, and dictation, search the menus of the front app, and read text near the cursor. Mysli detects the grant without a restart. If you paste from the clipboard history without this permission, Mysli leaves the item on the clipboard and opens the **Permissions** page.
- **In macOS 27.3 and later, this permission has a new name: System & App Protection Override.** The list that is now named Accessibility is only for tools such as screen readers. You cannot drag Mysli into the new list, and the list has no switches. Click **+**, select Mysli, and then click **Override System Protections**. macOS shows a long warning about everything that an app with this access could do. Click **OK** on each item, and then click **Allow System & App Protection Override**. The warning is about the access, not about what Mysli does. Mysli uses this access only for the tasks in the line above, and for speaker names in Teams if you turn that on. Meetings, Screenshots, and Keep Awake work without it. With **Choose Apps**, paste does not work, so Mysli counts the permission as missing. If you already added Mysli with **Choose Apps**, remove it from the list and add it again. If you allowed Mysli before macOS 27.3, look at the **Permissions** page. Do these steps only if the permission is missing there.
- **Files and Folders** lets Launcher search Desktop, Documents, and Downloads. Mysli never opens those folders before you click **Allow**. Launcher searches your other home folders without asking.
- **Screen Recording** allows screenshots and the Mac audio track of a meeting. macOS can ask you to quit and reopen Mysli.
- **Calendar** lets Mysli read event titles and times. Mysli also looks in the notes, location, and URL of an event for a video link, and keeps only a yes or no. It never changes your calendar.
- **Notifications** is required only for calendar reminders. Other tools ask when you first start something that notifies.
- Teams speaker names use Accessibility when it is allowed, without adding a required row. When it is missing, the Meetings page says so below **Teams speaker names**, with a button that opens the permission guide.

A red dot with a white bar at the lower left of the menu bar icon means that Mysli could not register a shortcut. An orange triangle in the same place means that the Accessibility or Screen Recording permission is missing. VoiceOver and the tooltip of the icon name each problem.

The menu lists each missing permission that a turned-on tool needs. Click its line to allow it. Files and Folders shows there only after you refuse it. The menu also lists each shortcut that Mysli could not register. The other shortcuts keep working.

## Logs

**Help → Show Log…** in the menu opens a log window that updates while it is open. Select this launch, Today, Last 7 days, or Everything kept, and filter by app area or show only errors. The window shows the newest 5,000 matching lines. Command-F opens the find bar.

**Copy All** and **Save…** export the lines that the window shows. **Delete All Logs** removes the daily files of Mysli, but not the macOS unified log.

The daily files are in `~/Library/Logs/Mysli/`, readable only by your account. Mysli removes files older than 14 days, and the oldest files above 20 MB in total.

At launch and after a change, the log also gets the state of Mysli: the permissions, the tools that are on, the AI tools and languages that you chose, whether each API key is saved, the speech model state, the size of the displays, and the type of the default microphone.

Logs replace private values with `<private>`. Participant names, transcript text, known words, meeting context, file paths, meeting folder names, error descriptions, and summary tool output are private. If initial processing fails, the meeting's `error.md` records the reason.

**Help → Report a Problem…** in the menu makes a plain-text report. You can also open it from these places:

- **Settings → Help → Report a bug…**
- The **Recording stopped** notice on the meeting panel. While your notes are not saved, the notice has **Open Notes** instead.
- The alert that a recording did not start. When a permission is missing, the alert offers **Open Permissions** instead.

The report has your optional note, a short summary of the system and your settings, and the newest 500 log lines from the last 24 hours, also from earlier launches. If a recording stopped or did not start, the summary gives the cause and the time, until the next recording starts.

You see the full report before you click **Email Report…** or **Copy Report**. When Apple Mail is your default mail app, Mysli opens a Mail draft with the full report attached as a `.txt` file. For other mail apps, Mysli copies the full report to the clipboard and opens a draft where you can paste it. That draft starts with your note, and a long text is cut at the end. If no mail app can open, or if Mail reports a failure, Mysli copies the report and shows the address (`christian@getmysli.app`). Mysli never sends anything by itself.

To watch the messages in the macOS log, run:

```bash
/usr/bin/log stream --predicate 'subsystem == "io.github.christianvilen.mysli"' --info
```

## Known limitations

- Mysli takes its shortcuts in every app while the tool is on, also in apps that use the same keys. Turn the tool off to give the keys back.
- With the macOS screenshot shortcuts off, `Shift+Command+3` and `Shift+Command+4` do nothing after you quit Mysli. Turn them on again in System Settings.
- Password fields and apps that block simulated paste can prevent automatic paste. For clipboard history, the selected item stays on the clipboard, so you can press Command-V. For dictation, Mysli restores the previous clipboard contents. Mysli cannot see that the app blocked the paste, so it does not save the text in Clipboard History. To get the dictated text, click **Copy** under **Last Dictation** on **Home**.
- Some windows cannot be tiled: windows of apps that refuse Accessibility moves, and the panels of Mysli. The shortcut then does nothing.
- On speakers, a repeated line of fewer than 3 words can stay in the transcript as yours.
- A meeting recording is tied to a display. If that display goes away, the recording stops and Mysli makes notes from what it has.
- While `agy` is not logged in, it waits about 60 seconds before it fails, so the summary comes later.
- `agy` has no option that turns its tools off. Mysli runs it with `--sandbox` and tells it not to use tools, but only your own `agy` configuration can block them. `claude` runs with every tool off, and without your own `CLAUDE.md`, settings, hooks, and skills. A Claude Code login that comes only from your `settings.json` therefore does not work for Mysli.

## Build and test

Open `Mysli.xcodeproj` in Xcode 26 or later, select the `Mysli` scheme, and press Command-R. From Terminal:

```bash
xcodebuild -project Mysli.xcodeproj -scheme Mysli build
xcodebuild -project Mysli.xcodeproj -scheme Mysli test
```

The tests use fakes and temporary folders. They never capture the screen, touch your meetings folder, or download a model. The `Real*Tests` classes and the picture tests run only when you set their environment variables. The comment above each one gives its command.

`just release` makes a release. First it uses your local `claude` (or `agy`) CLI to draft a plain-English entry in `site/src/data/changelog.json` (if you have not already prepared one with `just changelog`), lets you review or edit it, and commits and pushes it to `main`. Then it tests, builds, signs, and notarizes that commit on your Mac, in a copy in `~/Library/Caches/mysli-release`, so you can keep working. After that, it publishes `Mysli.dmg`, `Mysli.zip`, and `appcast.xml` with those same plain-English release notes, updates the Homebrew cask and `getmysli.app`, and checks the public files.

- It raises the patch number of the version. To raise the minor or the major number, run `just release minor` or `just release major`.
- A failed test on your Mac stops the release before it publishes a file. The release does not wait for tests on GitHub.
- After a stop, run `just release` again on the same commit. It keeps the version and does only the missing steps.
- `just release --dry-run` makes the signed and notarized files, but publishes nothing.
- It copies the window picture and the Finder layout of `Mysli.dmg` from `scripts/dmg/`. After a change of that design, run `scripts/dmg/make.sh` to make both files again, and commit them.
- It needs the Developer ID certificate, the Sparkle key (account `mysli`), and the notary profile `mysli-notary` in your keychain, and `gh` with write access to both repositories.

A push to `main` makes no release. When your Mac cannot make a release, start `.github/workflows/release.yml` by hand. It runs the tests itself. The Tests workflow runs only for pull requests and when you start it by hand.

To test a branch without a release, `just install-local` builds the current checkout as a separate app, Mysli RC, and installs it as `/Applications/Mysli RC.app`, next to Mysli. It needs the Developer ID certificate in your keychain. Mysli RC has its own preferences, so a `defaults write` for it uses `io.github.christianvilen.mysli.rc`, and macOS asks again for its permissions. Its log files are in `~/Library/Logs/Mysli RC/`. It shares the downloaded models, the saved API keys, and by default the meetings folder with Mysli. Both apps use the same shortcuts and the Fn key, so run only one of them at a time. A build without a release version, from `just install-local` or from Xcode, shows the newest tag plus `-local`, for example `1.2.0-local`, and never looks for updates.

`AGENTS.md` holds the rules for contributors, `CONTEXT.md` defines the terms, and `docs/` holds deep-dive feature notes.

## Acknowledgements

Meeting notes and dictation transcribe with [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift), under the MIT License.

Room labels use SpeakerKit from the same package and its models, [`argmaxinc/speakerkit-coreml`](https://huggingface.co/argmaxinc/speakerkit-coreml) by Argmax, under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The models are built from [pyannote segmentation-3.0](https://huggingface.co/pyannote/segmentation-3.0), [WeSpeaker](https://github.com/wenet-e2e/wespeaker), and [VBx](https://github.com/BUTSpeechFIT/VBx). Mysli downloads them unchanged.

Updates use [Sparkle](https://sparkle-project.org), under the MIT License.
