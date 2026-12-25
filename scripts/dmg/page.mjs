// The window of the disk image as an HTML page. All sizes are points of the content area of the Finder window.
// The CSS variable --t goes from 0 to 1 in one loop of the light.
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { bowlArt, pieceArt } from "../../site/src/art/pieces.ts";

export const width = 660;
export const height = 440;

// The centre of the Mysli icon. Keep it in sync with icon_locations in settings.py.
const app = { x: 142, y: 226 };

// The colours of MeetingAuroraRimView in the app.
const spectrum = ["#38e8ff", "#6382ff", "#c26bff", "#ff6b9e", "#ffb86b"];

// Astro names a font file after its content, so a new version of a font needs a new name here.
const font = (family, file) => {
	const path = fileURLToPath(new URL(`../../site/node_modules/.astro/fonts/${file}`, import.meta.url));
	if (!existsSync(path)) {
		console.error(
			`error: the ${family} font is missing: ${path}\nRun \`pnpm install\` and \`pnpm run build\` in site/. If it is still missing, put its new name in scripts/dmg/page.mjs.`,
		);
		process.exit(1);
	}
	const data = readFileSync(path).toString("base64");
	return `@font-face { font-family: "${family}"; src: url(data:font/woff2;base64,${data}) format("woff2"); font-weight: 400 700; }`;
};

// Finder draws black labels over a background picture, also in dark mode. So the paper must stay light.
const css = `
${font("DM Sans", "765d66fbb0991791.woff2")}
${font("Caveat", "dfc45ecdf7556d36.woff2")}
:root { --t: 0; --paper: #f7f7f5; }
* { margin: 0; box-sizing: border-box; }
html, body { width: ${width}px; height: ${height}px; overflow: hidden; }
/* The font also sets the baseline of the inline SVG in each .piece, so another font moves the pieces. */
body { position: relative; background: var(--paper); font-family: "DM Sans"; -webkit-font-smoothing: antialiased; }
/* The encoder compares these two states to find the pixels of the drawing. */
body.still :is(.sky, .halo) { display: none; }
body.bare > * { display: none; }

h1 { position: absolute; left: 40px; top: 28px; color: #272b2c; font: 650 27px/1.1 "DM Sans"; letter-spacing: -0.05em; white-space: nowrap; }
h1 i { font-style: normal; color: #3d4ab8; }
.hint { position: absolute; left: 42px; top: 66px; color: #687a82; font: 500 23px/1 Caveat; white-space: nowrap; transform: rotate(-1.5deg); transform-origin: left; }
.arrow { position: absolute; inset: 0; width: ${width}px; height: ${height}px; fill: none; stroke-width: 3; stroke-linecap: round; stroke-linejoin: round; }

.halo, .hole { position: absolute; left: ${app.x}px; top: ${app.y}px; translate: -50% -50%; }
.halo { width: 110px; height: 110px; border-radius: 30px; background: conic-gradient(from calc(180deg + var(--t) * 360deg), ${[...spectrum, spectrum[0]].join(", ")}); }
.halo.near { filter: blur(7px); opacity: .5; }
.halo.far { filter: blur(22px); opacity: .42; }
.hole { width: 94px; height: 94px; border-radius: 24px; background: var(--paper); }

.sky { position: absolute; }
.sky div { position: absolute; inset: 0; background: linear-gradient(90deg, ${spectrum.join(", ")}); mask-composite: intersect; }
.glow { left: 292px; top: -40px; width: 380px; height: 400px; opacity: .4; filter: blur(14px); }
.glow div { mask-image: radial-gradient(50% 72% at 50% 70%, #000 15%, transparent 100%), linear-gradient(#000 58%, transparent 80%); }
.curtain { left: 308px; top: -20px; width: 348px; height: 380px; transform: perspective(500px) rotateX(-16deg); transform-origin: 50% 72%; }

.stage { position: absolute; left: 296px; top: 118px; width: 372px; aspect-ratio: 640 / 500; }
.bowl { position: absolute; left: 0; bottom: 0; width: 100%; }
.bowl svg { display: block; width: 100%; height: auto; overflow: visible; }
.bowl text { display: none; }
.bowl-shadow { fill: #1e2a2d1f; filter: blur(8px); }
.piece { position: absolute; aspect-ratio: 1; width: 21%; transform: translate(-50%, -50%) rotate(var(--turn)); filter: drop-shadow(2px 4px 2px #25353b29); }
.piece svg { width: 100%; height: 100%; overflow: visible; }
`;

// Long vertical streaks, as in a real aurora: noise that changes fast from left to right and slowly from top to bottom.
// The tile repeats without a seam, so one shift by its width is a complete loop.
const streaks = (seed, frequency, tile) =>
	`url('data:image/svg+xml,${encodeURIComponent(
		`<svg xmlns="http://www.w3.org/2000/svg" width="${tile}" height="380"><filter id="s" x="0" y="0" width="100%" height="100%"><feTurbulence type="fractalNoise" baseFrequency="${frequency} .0016" numOctaves="3" seed="${seed}" stitchTiles="stitch"/><feColorMatrix values="0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 3.4 0 0 0 -1.15"/></filter><rect width="${tile}" height="380" filter="url(#s)"/></svg>`,
	)}')`;

// The direction is 1 for a drift to the right and -1 for a drift to the left.
const curtain = ({ seed, frequency, tile, direction, blur, opacity }) =>
	`<div class="sky curtain" style="opacity:${opacity};filter:blur(${blur}px)"><div style="mask-image:radial-gradient(50% 74% at 50% 72%, #000 20%, transparent 96%), linear-gradient(#000 56%, transparent 77%), ${streaks(seed, frequency, tile)};mask-size:100% 100%, 100% 100%, ${tile}px 100%;mask-position:0 0, 0 0, calc(var(--t) * ${direction * tile}px) 0;mask-repeat:no-repeat, no-repeat, repeat-x"></div></div>`;

const piece = (id, left, top, turn) =>
	`<div class="piece" style="left:${left}%;top:${top}%;--turn:${turn}deg">${pieceArt(id)}</div>`;

export const html = `<!doctype html><meta charset="utf-8"><style>${css}</style><body>
<div class="sky glow"><div></div></div>
${curtain({ seed: 11, frequency: 0.022, tile: 300, direction: 1, blur: 2.5, opacity: 0.44 })}
${curtain({ seed: 29, frequency: 0.016, tile: 240, direction: -1, blur: 5, opacity: 0.4 })}
<div class="halo far"></div><div class="halo near"></div><div class="hole"></div>
<h1>Add Mysli to the mix<i>.</i></h1>
<p class="hint">drag it into your Applications folder</p>
<div class="stage">
<div class="bowl">${bowlArt("back")}</div>
${piece("screenshots", 24, 42, -17)}${piece("clipboard", 34, 33, -14)}${piece("awake", 67, 33, 16)}${piece("launcher", 77, 42, -14)}
<div class="bowl">${bowlArt("front")}</div>
</div>
<svg class="arrow"><defs><linearGradient id="arrow" gradientUnits="userSpaceOnUse" x1="208" y1="0" x2="441" y2="0"><stop stop-color="#3f6bf0"/><stop offset=".55" stop-color="#a04fe6"/><stop offset="1" stop-color="#ee4b86"/></linearGradient></defs><g stroke="url(#arrow)"><path d="M208 172C250 116 366 98 440 154"/><path d="M432 131 441 155 416 153"/></g></svg>
</body>`;
