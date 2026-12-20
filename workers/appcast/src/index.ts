import type {
	CacheLike,
	D1Database,
	DailyStatRow,
	DailyVersionStatRow,
	Env,
	ExecutionContext,
	ScheduledController,
	StatsResponse,
	VersionStatRow,
	WorkerDeps,
} from "./types.ts";

export const DEFAULT_UPSTREAM_APPCAST_URL =
	"https://github.com/ChristianVilen/mysli/releases/latest/download/appcast.xml";
export const CACHE_TTL_SECONDS = 300;
export const RETENTION_DAYS = 90;

const APP_VERSION_PATTERN =
	/(?:^|\s)Mysli\/([0-9]+(?:\.[0-9]+){1,3}(?:-[0-9A-Za-z.-]+)?)(?=$|\s)/;
const MAX_VERSION_LENGTH = 32;
const DAILY_HASH_BYTES = 16;

const encoder = new TextEncoder();

export function parseAppVersion(userAgent: string | null | undefined): string {
	if (!userAgent) {
		return "unknown";
	}
	const match = APP_VERSION_PATTERN.exec(userAgent);
	return match && match[1].length <= MAX_VERSION_LENGTH ? match[1] : "unknown";
}

export function utcDay(date: Date): string {
	return date.toISOString().slice(0, 10);
}

export function utcDayOffset(date: Date, deltaDays: number): string {
	const shifted = new Date(
		Date.UTC(
			date.getUTCFullYear(),
			date.getUTCMonth(),
			date.getUTCDate() + deltaDays,
		),
	);
	return utcDay(shifted);
}

function toHex(bytes: Uint8Array): string {
	let hex = "";
	for (const byte of bytes) {
		hex += byte.toString(16).padStart(2, "0");
	}
	return hex;
}

async function hmacSha256(
	keyBytes: BufferSource,
	message: string,
): Promise<ArrayBuffer> {
	const key = await crypto.subtle.importKey(
		"raw",
		keyBytes,
		{ name: "HMAC", hash: "SHA-256" },
		false,
		["sign"],
	);
	return crypto.subtle.sign("HMAC", key, encoder.encode(message));
}

/**
 * Derives a per-day key from HASH_PEPPER and hashes `ip|ua` with it.
 * Never persists raw IPs or User-Agent strings, and produces unlinkable hashes across UTC days.
 */
export async function computeDailyHash(params: {
	pepper: string;
	day: string;
	ip: string;
	userAgent: string;
}): Promise<string> {
	const dailyKey = await hmacSha256(encoder.encode(params.pepper), params.day);
	const digest = await hmacSha256(
		dailyKey,
		`${params.ip}|${params.userAgent}`,
	);
	return toHex(new Uint8Array(digest, 0, DAILY_HASH_BYTES));
}

/**
 * Compares two secrets in constant time by hashing both to fixed 32-byte digests
 * and XOR-accumulating every byte without early return.
 */
export async function constantTimeEqual(
	provided: string,
	expected: string,
): Promise<boolean> {
	const [providedDigest, expectedDigest] = await Promise.all([
		crypto.subtle.digest("SHA-256", encoder.encode(provided)),
		crypto.subtle.digest("SHA-256", encoder.encode(expected)),
	]);
	const a = new Uint8Array(providedDigest);
	const b = new Uint8Array(expectedDigest);
	let diff = 0;
	for (let i = 0; i < a.length; i += 1) {
		diff |= a[i] ^ b[i];
	}
	return diff === 0;
}

export async function recordDailyCheckSafe(params: {
	db: D1Database | undefined;
	pepper: string | undefined;
	ip: string;
	userAgent: string;
	now: Date;
}): Promise<void> {
	try {
		if (!params.db || !params.pepper) {
			return;
		}
		const appVersion = parseAppVersion(params.userAgent);
		if (appVersion === "unknown") {
			return;
		}
		const day = utcDay(params.now);
		const dailyHash = await computeDailyHash({
			pepper: params.pepper,
			day,
			ip: params.ip,
			userAgent: params.userAgent,
		});
		await params.db
			.prepare(
				"INSERT OR IGNORE INTO daily_checks (day, daily_hash, app_version) VALUES (?, ?, ?)",
			)
			.bind(day, dailyHash, appVersion)
			.run();
	} catch {
		// Stats recording is strictly best-effort and must never surface errors or leak headers.
	}
}

export async function pruneOldChecks(
	db: D1Database | undefined,
	now: Date,
	retentionDays: number = RETENTION_DAYS,
): Promise<void> {
	if (!db) {
		return;
	}
	const cutoffDay = utcDayOffset(now, -retentionDays);
	await db
		.prepare("DELETE FROM daily_checks WHERE day < ?")
		.bind(cutoffDay)
		.run();
}

const NOOP_CACHE: CacheLike = {
	match: async () => undefined,
	put: async () => {},
};

function safeCache(cache: CacheLike): CacheLike {
	return {
		async match(key: Request): Promise<Response | undefined> {
			try {
				return await cache.match(key);
			} catch {
				return undefined;
			}
		},
		async put(key: Request, response: Response): Promise<void> {
			try {
				await cache.put(key, response);
			} catch {
				// Cache writes are best-effort.
			}
		},
	};
}

function resolveCache(override?: CacheLike): CacheLike {
	const candidate =
		override ??
		(globalThis as { caches?: { default?: CacheLike } }).caches?.default;
	return candidate ? safeCache(candidate) : NOOP_CACHE;
}

function jsonResponse(
	body: unknown,
	status: number,
	extraHeaders?: Record<string, string>,
): Response {
	return new Response(JSON.stringify(body), {
		status,
		headers: {
			"Content-Type": "application/json; charset=utf-8",
			"Cache-Control": "no-store",
			...extraHeaders,
		},
	});
}

function textResponse(
	body: string,
	status: number,
	extraHeaders?: Record<string, string>,
): Response {
	return new Response(body, {
		status,
		headers: {
			"Content-Type": "text/plain; charset=utf-8",
			"Cache-Control": "no-store",
			...extraHeaders,
		},
	});
}

async function fetchUpstreamAppcast(
	url: string,
	fetchFn: typeof fetch,
): Promise<Response | null> {
	try {
		const upstream = await fetchFn(url, {
			redirect: "follow",
			headers: { "User-Agent": "mysli-appcast-proxy/1.0" },
		});
		if (!upstream.ok) {
			void upstream.body?.cancel();
			return null;
		}
		const body = await upstream.arrayBuffer();
		if (body.byteLength === 0) {
			return null;
		}
		const headers = new Headers({
			"Content-Type": "application/xml; charset=utf-8",
			"Cache-Control": `public, max-age=${CACHE_TTL_SECONDS}`,
		});
		const etag = upstream.headers.get("ETag");
		if (etag) {
			headers.set("ETag", etag);
		}
		const lastModified = upstream.headers.get("Last-Modified");
		if (lastModified) {
			headers.set("Last-Modified", lastModified);
		}
		return new Response(body, { status: 200, headers });
	} catch {
		return null;
	}
}

async function handleAppcast(
	request: Request,
	env: Env,
	ctx: ExecutionContext,
	deps: Required<WorkerDeps>,
): Promise<Response> {
	if (request.method !== "GET" && request.method !== "HEAD") {
		return textResponse("Method Not Allowed", 405, { Allow: "GET, HEAD" });
	}

	const url = new URL(request.url);
	const cacheKey = new Request(`${url.origin}/appcast.xml`, { method: "GET" });

	let response = await deps.cache.match(cacheKey);
	if (!response) {
		const upstreamUrl =
			env.UPSTREAM_APPCAST_URL || DEFAULT_UPSTREAM_APPCAST_URL;
		const fetched = await fetchUpstreamAppcast(upstreamUrl, deps.fetch);
		if (!fetched) {
			return textResponse("Upstream appcast unavailable", 502);
		}
		response = fetched;
		ctx.waitUntil(deps.cache.put(cacheKey, response.clone()));
	}

	if (request.method === "GET") {
		if (url.pathname === "/appcast.xml") {
			const ip = request.headers.get("CF-Connecting-IP") ?? "";
			const userAgent = request.headers.get("User-Agent") ?? "";
			ctx.waitUntil(
				recordDailyCheckSafe({
					db: env.DB,
					pepper: env.HASH_PEPPER,
					ip,
					userAgent,
					now: deps.now(),
				}),
			);
		}
		return response;
	}

	void response.body?.cancel();
	return new Response(null, {
		status: response.status,
		headers: response.headers,
	});
}

function extractBearerToken(request: Request): string | null {
	const header = request.headers.get("Authorization");
	if (!header || !header.startsWith("Bearer ")) {
		return null;
	}
	const token = header.slice("Bearer ".length).trim();
	return token.length > 0 ? token : null;
}

function compareDesc(a: string, b: string): number {
	return a < b ? 1 : a > b ? -1 : 0;
}

function toVersionRows(totals: Map<string, number>): VersionStatRow[] {
	return [...totals.entries()]
		.map(([app_version, daily_checks]) => ({ app_version, daily_checks }))
		.sort(
			(a, b) =>
				b.daily_checks - a.daily_checks ||
				compareDesc(a.app_version, b.app_version),
		);
}

export function summarizeStats(
	rows: ReadonlyArray<DailyVersionStatRow>,
	now: Date,
): StatsResponse {
	const last7Start = utcDayOffset(now, -6);
	const last30Start = utcDayOffset(now, -29);
	const dailyTotals = new Map<string, number>();
	const versions7 = new Map<string, number>();
	const versions30 = new Map<string, number>();

	for (const row of rows) {
		const day = String(row.day);
		const appVersion = String(row.app_version);
		const count = Number(row.active_macs);
		dailyTotals.set(day, (dailyTotals.get(day) ?? 0) + count);
		if (day >= last7Start) {
			versions7.set(appVersion, (versions7.get(appVersion) ?? 0) + count);
		}
		if (day >= last30Start) {
			versions30.set(appVersion, (versions30.get(appVersion) ?? 0) + count);
		}
	}

	const daily: DailyStatRow[] = [...dailyTotals.entries()]
		.map(([day, active_macs]) => ({ day, active_macs }))
		.sort((a, b) => compareDesc(a.day, b.day));

	return {
		generated_at: now.toISOString(),
		retention_days: RETENTION_DAYS,
		total_days_stored: daily.length,
		daily,
		versions_last_7_days: toVersionRows(versions7),
		versions_last_30_days: toVersionRows(versions30),
	};
}

async function handleStats(
	request: Request,
	env: Env,
	deps: Required<WorkerDeps>,
): Promise<Response> {
	if (request.method !== "GET") {
		return textResponse("Method Not Allowed", 405, { Allow: "GET" });
	}

	const expectedToken = env.STATS_TOKEN?.trim();
	if (!expectedToken) {
		return jsonResponse({ error: "Stats endpoint is not configured" }, 503);
	}

	const provided = extractBearerToken(request);
	if (!provided || !(await constantTimeEqual(provided, expectedToken))) {
		return jsonResponse(
			{ error: "Unauthorized" },
			401,
			{ "WWW-Authenticate": "Bearer" },
		);
	}

	if (!env.DB) {
		return jsonResponse({ error: "Database binding is not configured" }, 503);
	}

	let statsResult: { results: DailyVersionStatRow[] };
	try {
		statsResult = await env.DB.prepare(
			"SELECT day, app_version, COUNT(*) AS active_macs FROM daily_checks GROUP BY day, app_version ORDER BY day DESC",
		).all<DailyVersionStatRow>();
	} catch {
		return jsonResponse({ error: "Stats query failed" }, 503);
	}

	return jsonResponse(summarizeStats(statsResult.results, deps.now()), 200);
}

export async function handleRequest(
	request: Request,
	env: Env,
	ctx: ExecutionContext,
	overrides: WorkerDeps = {},
): Promise<Response> {
	const deps: Required<WorkerDeps> = {
		fetch: overrides.fetch ?? globalThis.fetch,
		cache: resolveCache(overrides.cache),
		now: overrides.now ?? (() => new Date()),
	};

	const { pathname } = new URL(request.url);
	if (pathname === "/appcast.xml" || pathname === "/") {
		return handleAppcast(request, env, ctx, deps);
	}
	if (pathname === "/stats") {
		return handleStats(request, env, deps);
	}

	return textResponse("Not Found", 404);
}

export async function handleScheduled(
	controller: ScheduledController,
	env: Env,
	ctx: ExecutionContext,
): Promise<void> {
	const now = new Date(controller.scheduledTime);
	ctx.waitUntil(
		pruneOldChecks(env.DB, now, RETENTION_DAYS).catch(() => {
			// Cron pruning retries on the next daily run.
		}),
	);
}

export default {
	fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
		return handleRequest(request, env, ctx);
	},
	scheduled(
		controller: ScheduledController,
		env: Env,
		ctx: ExecutionContext,
	): Promise<void> {
		return handleScheduled(controller, env, ctx);
	},
};
