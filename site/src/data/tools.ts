export type ToolId =
	| "meetings"
	| "dictation"
	| "launcher"
	| "screenshots"
	| "clipboard"
	| "windows"
	| "awake";

export type ToolTier = "core" | "utility";

export type Tool = {
	id: ToolId;
	tier: ToolTier;
	name: string;
	description: string;
	/** The handwritten line on the tool's paper sheet and card. */
	note: string;
	/** The friendlier description on the tool's paper sheet and utility card. */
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
		id: "meetings",
		tier: "core",
		name: "Meetings and knowledge bases",
		description:
			"Record calls on your Mac, summarize with Claude or Gemini and your own docs, and approve every page before saving.",
		note: "Good thoughts, kept where you work.",
		pitch:
			"Mysli records and transcribes your calls on your Mac. Claude or Gemini writes the summary with context from your knowledge base, and you approve every page before it is saved.",
		shortcut: "Start from the menu bar",
		limit:
			"Recording, transcription, and live translation run on your Mac. Summaries can run on your Mac with Apple on-device AI, or send text to Claude or Gemini. Ask and knowledge base drafts use Claude or Gemini.",
		color: "#ba3851",
	},
	{
		id: "dictation",
		tier: "core",
		name: "Dictation",
		description: "Hold a key and speak in any language. Let go, and Mysli pastes clean text.",
		note: "Speak your mind.",
		pitch:
			"Hold a key and say what you mean. Your Mac writes it down, cleans it locally or with your chosen AI, and pastes right where you were typing.",
		shortcut: "Hold Fn, or hold Control Option D",
		keys: [["fn"], ["⌃", "⌥", "D"]],
		limit:
			"Speech recognition runs on your Mac. Polish uses Apple on-device AI, Claude, or Gemini. Local only mode sends nothing.",
		color: "#8b72b6",
	},
	{
		id: "launcher",
		tier: "utility",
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
	{
		id: "screenshots",
		tier: "utility",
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
		tier: "utility",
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
		tier: "utility",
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
		tier: "utility",
		name: "Keep Awake",
		description: "Keep your Mac awake while a long task finishes.",
		note: "One more cup.",
		pitch: "A little company for the long build. Your Mac stays awake until the work is done.",
		shortcut: "From the menu bar, for 30 minutes to 4 hours, or until off",
		limit: "Closing the lid still sleeps a laptop, unless it has power and an external display.",
		color: "#855c43",
	},
];

export const coreTools = tools.filter((tool) => tool.tier === "core");
export const utilityTools = tools.filter((tool) => tool.tier === "utility");
/** Paint order in the bowl: utilities form the back arc, then Dictation, then Meetings in front. */
export const bowlTools = [...utilityTools, ...[...coreTools].reverse()];
