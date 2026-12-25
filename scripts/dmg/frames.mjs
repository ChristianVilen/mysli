// Renders one loop of page.mjs to PNG files: node frames.mjs <folder>
// One headless Chrome renders all frames, because a new Chrome for each frame is slow.
import { spawn } from "node:child_process";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { height, html, width } from "./page.mjs";

const count = 120;
const folder = path.resolve(process.argv[2]);
const pause = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

mkdirSync(`${folder}/frames`, { recursive: true });
const page = `${folder}/page.html`;
writeFileSync(page, html);

const profile = `${folder}/chrome`;
// Chrome writes the port that it chose to this file. A file from an earlier run has the wrong port.
const portFile = `${profile}/DevToolsActivePort`;
rmSync(portFile, { force: true });
const chrome = spawn(
	process.env.CHROME,
	["--headless=new", `--user-data-dir=${profile}`, "--hide-scrollbars", "--remote-debugging-port=0", "about:blank"],
	{ stdio: "ignore" },
);

async function pageSocket() {
	for (let attempt = 0; attempt < 60; attempt++) {
		await pause(250);
		try {
			const port = readFileSync(portFile, "utf8").split("\n")[0];
			const targets = await (await fetch(`http://127.0.0.1:${port}/json`)).json();
			const target = targets.find((entry) => entry.type === "page");
			if (target) return new WebSocket(target.webSocketDebuggerUrl);
		} catch {
			// Chrome is not ready yet.
		}
	}
	throw new Error("Chrome did not start in 15 seconds");
}

try {
	const socket = await pageSocket();
	await new Promise((resolve, reject) => {
		socket.onopen = resolve;
		socket.onerror = reject;
	});
	const waiting = new Map();
	let id = 0;
	socket.onmessage = ({ data }) => {
		const { id, result, error } = JSON.parse(data);
		const call = waiting.get(id);
		waiting.delete(id);
		if (error) call?.reject(new Error(error.message));
		else call?.resolve(result);
	};
	const send = (method, params) =>
		new Promise((resolve, reject) => {
			waiting.set(++id, { resolve, reject });
			socket.send(JSON.stringify({ id, method, params }));
		});
	const run = (expression) => send("Runtime.evaluate", { expression, awaitPromise: true });
	const capture = async (change, file) => {
		// The second animation frame starts after Chrome has painted the change.
		await run(`${change}; new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)))`);
		const { data } = await send("Page.captureScreenshot", { format: "png" });
		writeFileSync(`${folder}/${file}.png`, Buffer.from(data, "base64"));
	};

	await send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 2, mobile: false });
	await send("Page.navigate", { url: pathToFileURL(page).href });
	await pause(1000);
	await run("document.fonts.ready");

	await capture(`document.body.className = "still"`, "still");
	await capture(`document.body.className = "bare"`, "bare");
	await run(`document.body.className = ""`);
	for (let i = 0; i < count; i++) {
		await capture(
			`document.documentElement.style.setProperty("--t", ${i / count})`,
			`frames/${String(i).padStart(3, "0")}`,
		);
	}
	socket.close();
} finally {
	chrome.kill();
}
