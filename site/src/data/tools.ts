export type ToolId =
	| "screenshots"
	| "clipboard"
	| "windows"
	| "awake"
	| "meetings"
	| "dictation"
	| "launcher";

export type Tool = {
	id: ToolId;
	name: string;
	description: string;
	/** The handwritten line on the tool's paper sheet. */
	note: string;
	/** The friendlier description on the tool's paper sheet. */
	pitch: string;
	/** The shortcut or entry point in words. Screen readers read this instead of the keycaps. */
	shortcut: string;
	/** Each inner list is one key combination, drawn as keycaps. */
	keys?: string[][];
	limit: string;
	color: string;
};

export const tools: Tool[] = [
	{
		id: "screenshots",
		name: "Screenshots",
		description: "Capture a screen, a window or a region. Annotate, pixelate, copy text and share.",
		note: "Keep the good bit.",
		pitch:
			"A screen, a window or just the useful bit. Draw arrows, pixelate private details, copy text with Live Text, or attach straight to a meeting.",
		shortcut: "Shift Command 3 or Shift Command 4",
		keys: [
			["⇧", "⌘", "3"],
			["⇧", "⌘", "4"],
		],
		limit: "Crop, draw, arrows, boxes, pixelate and Live Text; no full image editor.",
		color: "#d8aa47",
	},
	{
		id: "clipboard",
		name: "Clipboard history",
		description: "Search and preview text and images you copied earlier. Paste them again.",
		note: "A second helping.",
		pitch:
			"The words and images you copied earlier, with a full preview pane and plain-text paste when you want it.",
		shortcut: "Shift Command C",
		keys: [["⇧", "⌘", "C"]],
		limit: "In memory only, up to 100 items. Clears when you quit and skips password managers.",
		color: "#8da876",
	},
	{
		id: "windows",
		name: "Window tiling",
		description: "Snap windows to halves, drag their shared edge together, or hop across displays.",
		note: "Room to think.",
		pitch:
			"Give your windows a little order. Halves, full screen, center, Stage Manager room, and side-by-side edges that resize together.",
		shortcut: "Control Option Arrow keys or Return",
		keys: [
			["⌃", "⌥", "←"],
			["⌃", "⌥", "→"],
			["⌃", "⌥", "↑"],
			["⌃", "⌥", "↓"],
			["⌃", "⌥", "↩"],
		],
		limit: "A small set of fixed layouts. You can customize or clear any shortcut in Settings.",
		color: "#7699b9",
	},
	{
		id: "awake",
		name: "Keep Awake",
		description: "Keep your Mac awake while a long task finishes.",
		note: "One more cup.",
		pitch: "A little company for the long build. Your Mac stays awake until the work is done.",
		shortcut: "From the menu bar, for 30 minutes to 4 hours, or until off",
		limit: "Closing the lid still sleeps a laptop, unless it has power and an external display.",
		color: "#855c43",
	},
	{
		id: "meetings",
		name: "Meeting notes",
		description: "Record a call, write notes, translate live, and get a searchable summary.",
		note: "Good thoughts, kept.",
		pitch:
			"Stay in the conversation. Mysli transcribes and cancels speaker echo on your Mac, translates live if you need it, and summarizes in the style you pick.",
		shortcut: "Start from the menu bar",
		limit: "Local transcription and live translation. AI summaries use an external provider.",
		color: "#ba3851",
	},
	{
		id: "dictation",
		name: "Dictation",
		description: "Hold a key and speak in any language. Let go, and Mysli pastes clean text.",
		note: "Speak your mind.",
		pitch:
			"Hold a key and say what you mean. Your Mac writes it down, cleans it locally or with your chosen AI, and pastes right where you were typing.",
		shortcut: "Hold Fn, or hold Control Option D",
		keys: [["fn"], ["⌃", "⌥", "D"]],
		limit:
			"Local transcription. Works offline in Local only mode, or polishes with Claude or Gemini.",
		color: "#8b72b6",
	},
	{
		id: "launcher",
		name: "Launcher",
		description: "Find apps, files, app menus, emoji and quick conversions from one search bar.",
		note: "Ask and you shall find.",
		pitch:
			"One shortcut for apps, local files with live previews, menu bar commands, emoji, quick math and time zones. Offline and instant.",
		shortcut: "Command Space, or Control Command Space for Emoji and Symbols",
		keys: [
			["⌘", "Space"],
			["⌃", "⌘", "Space"],
		],
		limit:
			"Runs offline on your Mac. Menu search and direct emoji paste use Accessibility; Desktop, Documents and Downloads stay closed until you allow them.",
		color: "#c9764a",
	},
];
