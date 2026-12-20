import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import {
	computeDailyHash,
	constantTimeEqual,
	handleRequest,
	handleScheduled,
	parseAppVersion,
} from "../src/index.ts";
import type {
	CacheLike,
	D1BindValue,
	D1Database,
	D1PreparedStatement,
	D1Result,
	Env,
	ExecutionContext,
	StatsResponse,
} from "../src/types.ts";

const MIGRATION_SQL = readFileSync(
	new URL("../migrations/0001_init.sql", import.meta.url),
	"utf8",
);

const SAMPLE_APPCAST_XML = `<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Mysli</title>
    <item>
      <title>1.3.0</title>
      <sparkle:version>1.3.0</sparkle:version>
    </item>
  </channel>
</rss>`;

function createSqliteD1(): { db: D1Database; sqlite: DatabaseSync } {
	const sqlite = new DatabaseSync(":memory:");
	sqlite.exec(MIGRATION_SQL);

	const db: D1Database = {
		prepare(query: string): D1PreparedStatement {
			let boundValues: D1BindValue[] = [];
			const stmt: D1PreparedStatement = {
				bind(...values: D1BindValue[]) {
					boundValues = values;
					return stmt;
				},
				async run(): Promise<D1Result> {
					sqlite.prepare(query).run(...boundValues);
					return { results: [], success: true };
				},
				async all<T = Record<string, unknown>>(): Promise<D1Result<T>> {
					const rows = sqlite.prepare(query).all(...boundValues) as T[];
					return { results: rows, success: true };
				},
			};
			return stmt;
		},
	};

	return { db, sqlite };
}

function createMemoryCache(): {
	cache: CacheLike;
	entries: Map<string, { status: number; headers: Headers; body: ArrayBuffer }>;
} {
	const entries = new Map<
		string,
		{ status: number; headers: Headers; body: ArrayBuffer }
	>();
	const cache: CacheLike = {
		async match(request: Request): Promise<Response | undefined> {
			const hit = entries.get(request.url);
			if (!hit) {
				return undefined;
			}
			return new Response(hit.body.slice(0), {
				status: hit.status,
				headers: new Headers(hit.headers),
			});
		},
		async put(request: Request, response: Response): Promise<void> {
			const body = await response.arrayBuffer();
			entries.set(request.url, {
				status: response.status,
				headers: new Headers(response.headers),
				body,
			});
		},
	};
	return { cache, entries };
}

function createTestContext(): {
	ctx: ExecutionContext;
	flush(): Promise<void>;
} {
	const pending: Promise<unknown>[] = [];
	return {
		ctx: {
			waitUntil(promise: Promise<unknown>) {
				pending.push(promise);
			},
		},
		async flush() {
			await Promise.all(pending.splice(0, pending.length));
		},
	};
}

function createStaticFetch(xml = SAMPLE_APPCAST_XML, status = 200): {
	fetch: typeof fetch;
	getCalls(): number;
} {
	let calls = 0;
	const fetchImpl: typeof fetch = async () => {
		calls += 1;
		return new Response(xml, {
			status,
			headers: {
				"Content-Type": "application/octet-stream",
				ETag: '"test-etag"',
			},
		});
	};
	return {
		fetch: fetchImpl,
		getCalls: () => calls,
	};
}

describe("parseAppVersion", () => {
	it("extracts version from standard Sparkle User-Agent", () => {
		assert.equal(parseAppVersion("Mysli/1.3.0 Sparkle/2.10.1"), "1.3.0");
		assert.equal(parseAppVersion("Mysli/1.3.0"), "1.3.0");
		assert.equal(
			parseAppVersion("Mysli/1.4.0-beta.1 Sparkle/2.10.1"),
			"1.4.0-beta.1",
		);
		assert.equal(parseAppVersion("Mysli/2.0 Sparkle/2.10.1"), "2.0");
	});

	it("returns unknown for missing or malformed User-Agent values", () => {
		assert.equal(parseAppVersion(null), "unknown");
		assert.equal(parseAppVersion(undefined), "unknown");
		assert.equal(parseAppVersion(""), "unknown");
		assert.equal(parseAppVersion("curl/8.7.1"), "unknown");
		assert.equal(parseAppVersion("Mysli/"), "unknown");
		assert.equal(parseAppVersion("Mysli/abc Sparkle/2.10.1"), "unknown");
		assert.equal(parseAppVersion("NotMysli/1.3.0 Sparkle/2.10.1"), "unknown");
		assert.equal(parseAppVersion("Mysli/1.3.0/extra"), "unknown");
		assert.equal(
			parseAppVersion(`Mysli/1.0.0-${"a".repeat(40)} Sparkle/2.10.1`),
			"unknown",
		);
	});
});

describe("computeDailyHash", () => {
	it("changes across UTC days for the same IP and UA and never leaks input", async () => {
		const ip = "203.0.113.42";
		const userAgent = "Mysli/1.3.0 Sparkle/2.10.1";
		const pepper = "test-secret-pepper";

		const day1a = await computeDailyHash({
			pepper,
			day: "2026-12-19",
			ip,
			userAgent,
		});
		const day1b = await computeDailyHash({
			pepper,
			day: "2026-12-19",
			ip,
			userAgent,
		});
		const day2 = await computeDailyHash({
			pepper,
			day: "2026-12-20",
			ip,
			userAgent,
		});

		assert.equal(day1a, day1b);
		assert.notEqual(day1a, day2);
		assert.match(day1a, /^[0-9a-f]{32}$/);
		assert.equal(day1a.includes(ip), false);
		assert.equal(day1a.includes("Mysli"), false);
		assert.equal(day1a.includes(pepper), false);
	});
});

describe("constantTimeEqual", () => {
	it("returns true for equal strings and false for different lengths or contents", async () => {
		assert.equal(await constantTimeEqual("secret-token", "secret-token"), true);
		assert.equal(await constantTimeEqual("secret-token", "secret-tokeN"), false);
		assert.equal(await constantTimeEqual("short", "longer-token"), false);
		assert.equal(await constantTimeEqual("", "non-empty"), false);
	});
});

describe("GET /appcast.xml and GET /", () => {
	it("caches upstream XML for 5 minutes with XML Content-Type and records deduplicated daily checks", async () => {
		const { db, sqlite } = createSqliteD1();
		const { cache } = createMemoryCache();
		const upstream = createStaticFetch();
		const env: Env = {
			DB: db,
			HASH_PEPPER: "pepper-123",
			STATS_TOKEN: "stats-secret",
		};
		const now = () => new Date("2026-12-20T10:00:00.000Z");

		const ctx1 = createTestContext();
		const res1 = await handleRequest(
			new Request("https://updates.getmysli.app/appcast.xml", {
				headers: {
					"CF-Connecting-IP": "198.51.100.7",
					"User-Agent": "Mysli/1.3.0 Sparkle/2.10.1",
				},
			}),
			env,
			ctx1.ctx,
			{ fetch: upstream.fetch, cache, now },
		);
		await ctx1.flush();

		assert.equal(res1.status, 200);
		assert.equal(
			res1.headers.get("Content-Type"),
			"application/xml; charset=utf-8",
		);
		assert.equal(res1.headers.get("Cache-Control"), "public, max-age=300");
		assert.equal(await res1.text(), SAMPLE_APPCAST_XML);
		assert.equal(upstream.getCalls(), 1);

		// Second check on `/appcast.xml` hits cache and deduplicates the same Mac on the same day.
		const ctx2 = createTestContext();
		const res2 = await handleRequest(
			new Request("https://updates.getmysli.app/appcast.xml", {
				headers: {
					"CF-Connecting-IP": "198.51.100.7",
					"User-Agent": "Mysli/1.3.0 Sparkle/2.10.1",
				},
			}),
			env,
			ctx2.ctx,
			{ fetch: upstream.fetch, cache, now },
		);
		await ctx2.flush();

		assert.equal(res2.status, 200);
		assert.equal(await res2.text(), SAMPLE_APPCAST_XML);
		assert.equal(upstream.getCalls(), 1);

		// Root `/` also serves the cached XML without recording scanner traffic.
		const ctx3 = createTestContext();
		const res3 = await handleRequest(
			new Request("https://updates.getmysli.app/", {
				headers: {
					"CF-Connecting-IP": "198.51.100.99",
					"User-Agent": "Mysli/1.3.0 Sparkle/2.10.1",
				},
			}),
			env,
			ctx3.ctx,
			{ fetch: upstream.fetch, cache, now },
		);
		await ctx3.flush();

		assert.equal(res3.status, 200);
		assert.equal(await res3.text(), SAMPLE_APPCAST_XML);
		assert.equal(upstream.getCalls(), 1);

		const rows = sqlite
			.prepare("SELECT day, daily_hash, app_version FROM daily_checks")
			.all() as Array<{ day: string; daily_hash: string; app_version: string }>;
		assert.equal(rows.length, 1);
		assert.equal(rows[0].day, "2026-12-20");
		assert.equal(rows[0].app_version, "1.3.0");
		assert.match(rows[0].daily_hash, /^[0-9a-f]{32}$/);
		assert.equal(rows[0].daily_hash.includes("198.51.100.7"), false);
	});

	it("ignores non-Mysli scanners on /appcast.xml without writing to D1", async () => {
		const { db, sqlite } = createSqliteD1();
		const { cache } = createMemoryCache();
		const upstream = createStaticFetch();
		const env: Env = { DB: db, HASH_PEPPER: "pepper-123" };

		for (const userAgent of ["curl/8.7.1", "Mozilla/5.0", ""]) {
			const ctx = createTestContext();
			const res = await handleRequest(
				new Request("https://updates.getmysli.app/appcast.xml", {
					headers: {
						"CF-Connecting-IP": "203.0.113.5",
						"User-Agent": userAgent,
					},
				}),
				env,
				ctx.ctx,
				{ fetch: upstream.fetch, cache, now: () => new Date("2026-12-20T10:00:00Z") },
			);
			await ctx.flush();
			assert.equal(res.status, 200);
		}

		const rows = sqlite.prepare("SELECT * FROM daily_checks").all();
		assert.equal(rows.length, 0);
	});

	it("still returns 200 XML and never rejects waitUntil when D1 throws", async () => {
		const throwingDb: D1Database = {
			prepare() {
				return {
					bind() {
						return this;
					},
					async run() {
						throw new Error("D1 quota exceeded");
					},
					async all() {
						throw new Error("D1 quota exceeded");
					},
				};
			},
		};
		const { cache } = createMemoryCache();
		const upstream = createStaticFetch();
		const ctx = createTestContext();

		const res = await handleRequest(
			new Request("https://updates.getmysli.app/appcast.xml", {
				headers: {
					"CF-Connecting-IP": "198.51.100.8",
					"User-Agent": "Mysli/1.3.0 Sparkle/2.10.1",
				},
			}),
			{ DB: throwingDb, HASH_PEPPER: "pepper-123" },
			ctx.ctx,
			{ fetch: upstream.fetch, cache, now: () => new Date("2026-12-20T10:00:00Z") },
		);

		assert.equal(res.status, 200);
		assert.equal(
			res.headers.get("Content-Type"),
			"application/xml; charset=utf-8",
		);
		assert.equal(await res.text(), SAMPLE_APPCAST_XML);
		await assert.doesNotReject(ctx.flush());
	});

	it("supports HEAD without recording a check", async () => {
		const { db, sqlite } = createSqliteD1();
		const { cache } = createMemoryCache();
		const upstream = createStaticFetch();
		const ctx = createTestContext();

		const res = await handleRequest(
			new Request("https://updates.getmysli.app/appcast.xml", {
				method: "HEAD",
				headers: {
					"CF-Connecting-IP": "198.51.100.9",
					"User-Agent": "Mysli/1.3.0 Sparkle/2.10.1",
				},
			}),
			{ DB: db, HASH_PEPPER: "pepper-123" },
			ctx.ctx,
			{ fetch: upstream.fetch, cache },
		);
		await ctx.flush();

		assert.equal(res.status, 200);
		assert.equal(await res.text(), "");
		const rows = sqlite.prepare("SELECT * FROM daily_checks").all();
		assert.equal(rows.length, 0);
	});

	it("returns 502 and does not cache when upstream fails", async () => {
		const { cache, entries } = createMemoryCache();
		const upstream = createStaticFetch("upstream error", 503);
		const ctx = createTestContext();

		const res = await handleRequest(
			new Request("https://updates.getmysli.app/appcast.xml"),
			{},
			ctx.ctx,
			{ fetch: upstream.fetch, cache },
		);
		await ctx.flush();

		assert.equal(res.status, 502);
		assert.equal(res.headers.get("Content-Type"), "text/plain; charset=utf-8");
		assert.equal(res.headers.get("Cache-Control"), "no-store");
		assert.equal(entries.size, 0);
	});

	it("returns 502 and does not cache when upstream 200 body is empty", async () => {
		const { cache, entries } = createMemoryCache();
		const upstream = createStaticFetch("", 200);
		const ctx = createTestContext();

		const res = await handleRequest(
			new Request("https://updates.getmysli.app/appcast.xml"),
			{},
			ctx.ctx,
			{ fetch: upstream.fetch, cache },
		);
		await ctx.flush();

		assert.equal(res.status, 502);
		assert.equal(res.headers.get("Content-Type"), "text/plain; charset=utf-8");
		assert.equal(res.headers.get("Cache-Control"), "no-store");
		assert.equal(entries.size, 0);
	});

	it("returns 502 and does not cache when upstream body errors mid-stream", async () => {
		const { cache, entries } = createMemoryCache();
		const failingFetch: typeof fetch = async () => {
			const stream = new ReadableStream<Uint8Array>({
				start(controller) {
					controller.enqueue(new TextEncoder().encode("<rss>"));
					controller.error(new Error("connection reset"));
				},
			});
			return new Response(stream, { status: 200 });
		};
		const ctx = createTestContext();

		const res = await handleRequest(
			new Request("https://updates.getmysli.app/appcast.xml"),
			{},
			ctx.ctx,
			{ fetch: failingFetch, cache },
		);
		await ctx.flush();

		assert.equal(res.status, 502);
		assert.equal(res.headers.get("Content-Type"), "text/plain; charset=utf-8");
		assert.equal(res.headers.get("Cache-Control"), "no-store");
		assert.equal(entries.size, 0);
	});
});

describe("GET /stats", () => {
	it("returns 503 when STATS_TOKEN is unset or whitespace-only", async () => {
		const { db } = createSqliteD1();
		const ctx = createTestContext();

		const unset = await handleRequest(
			new Request("https://updates.getmysli.app/stats", {
				headers: { Authorization: "Bearer anything" },
			}),
			{ DB: db },
			ctx.ctx,
		);
		assert.equal(unset.status, 503);
		assert.equal(unset.headers.get("Cache-Control"), "no-store");

		const whitespace = await handleRequest(
			new Request("https://updates.getmysli.app/stats", {
				headers: { Authorization: "Bearer anything" },
			}),
			{ DB: db, STATS_TOKEN: "   \n" },
			ctx.ctx,
		);
		assert.equal(whitespace.status, 503);
		assert.equal(whitespace.headers.get("Cache-Control"), "no-store");
	});

	it("accepts a bearer token when STATS_TOKEN has a trailing newline", async () => {
		const { db } = createSqliteD1();
		const ctx = createTestContext();

		const res = await handleRequest(
			new Request("https://updates.getmysli.app/stats", {
				headers: { Authorization: "Bearer secret-with-newline" },
			}),
			{ DB: db, STATS_TOKEN: "secret-with-newline\n" },
			ctx.ctx,
			{ now: () => new Date("2026-12-20T15:00:00.000Z") },
		);

		assert.equal(res.status, 200);
		assert.equal(res.headers.get("Cache-Control"), "no-store");
	});

	it("returns 401 for missing or invalid bearer tokens", async () => {
		const { db } = createSqliteD1();
		const env: Env = { DB: db, STATS_TOKEN: "correct-token" };
		const ctx = createTestContext();

		const missing = await handleRequest(
			new Request("https://updates.getmysli.app/stats"),
			env,
			ctx.ctx,
		);
		assert.equal(missing.status, 401);
		assert.equal(missing.headers.get("WWW-Authenticate"), "Bearer");

		const wrong = await handleRequest(
			new Request("https://updates.getmysli.app/stats", {
				headers: { Authorization: "Bearer wrong-token" },
			}),
			env,
			ctx.ctx,
		);
		assert.equal(wrong.status, 401);

		const wrongScheme = await handleRequest(
			new Request("https://updates.getmysli.app/stats", {
				headers: { Authorization: "Basic correct-token" },
			}),
			env,
			ctx.ctx,
		);
		assert.equal(wrongScheme.status, 401);
	});

	it("returns daily unique checks, 7/30-day version breakdowns, and total stored days", async () => {
		const { db } = createSqliteD1();
		const { cache } = createMemoryCache();
		const upstream = createStaticFetch();
		const env: Env = {
			DB: db,
			HASH_PEPPER: "pepper-123",
			STATS_TOKEN: "correct-token",
		};

		const checks = [
			// Today (within 7d and 30d): 2 Macs on 1.3.0, 1 on 1.2.1
			{ day: "2026-12-20T09:00:00Z", ip: "198.51.100.1", ua: "Mysli/1.3.0 Sparkle/2.10.1" },
			{ day: "2026-12-20T10:00:00Z", ip: "198.51.100.1", ua: "Mysli/1.3.0 Sparkle/2.10.1" }, // duplicate
			{ day: "2026-12-20T11:00:00Z", ip: "198.51.100.2", ua: "Mysli/1.3.0 Sparkle/2.10.1" },
			{ day: "2026-12-20T12:00:00Z", ip: "198.51.100.3", ua: "Mysli/1.2.1 Sparkle/2.10.1" },
			// 3 days ago (within 7d and 30d): 1 Mac on 1.3.0
			{ day: "2026-12-17T12:00:00Z", ip: "198.51.100.1", ua: "Mysli/1.3.0 Sparkle/2.10.1" },
			// 15 days ago (outside 7d, within 30d): 1 Mac on 1.2.0
			{ day: "2026-12-05T12:00:00Z", ip: "198.51.100.4", ua: "Mysli/1.2.0 Sparkle/2.10.1" },
			// 45 days ago (outside 30d, still stored): 1 Mac on 1.1.0
			{ day: "2026-11-05T12:00:00Z", ip: "198.51.100.5", ua: "Mysli/1.1.0 Sparkle/2.10.1" },
		];

		for (const check of checks) {
			const ctx = createTestContext();
			await handleRequest(
				new Request("https://updates.getmysli.app/appcast.xml", {
					headers: {
						"CF-Connecting-IP": check.ip,
						"User-Agent": check.ua,
					},
				}),
				env,
				ctx.ctx,
				{ fetch: upstream.fetch, cache, now: () => new Date(check.day) },
			);
			await ctx.flush();
		}

		const ctx = createTestContext();
		const res = await handleRequest(
			new Request("https://updates.getmysli.app/stats", {
				headers: { Authorization: "Bearer correct-token" },
			}),
			env,
			ctx.ctx,
			{ now: () => new Date("2026-12-20T15:00:00.000Z") },
		);

		assert.equal(res.status, 200);
		assert.equal(res.headers.get("Cache-Control"), "no-store");
		const body = (await res.json()) as StatsResponse;

		assert.equal(body.generated_at, "2026-12-20T15:00:00.000Z");
		assert.equal(body.retention_days, 90);
		assert.equal(body.total_days_stored, 4);
		assert.deepEqual(body.daily, [
			{ day: "2026-12-20", active_macs: 3 },
			{ day: "2026-12-17", active_macs: 1 },
			{ day: "2026-12-05", active_macs: 1 },
			{ day: "2026-11-05", active_macs: 1 },
		]);
		assert.deepEqual(body.versions_last_7_days, [
			{ app_version: "1.3.0", daily_checks: 3 },
			{ app_version: "1.2.1", daily_checks: 1 },
		]);
		assert.deepEqual(body.versions_last_30_days, [
			{ app_version: "1.3.0", daily_checks: 3 },
			{ app_version: "1.2.1", daily_checks: 1 },
			{ app_version: "1.2.0", daily_checks: 1 },
		]);
	});
});

describe("scheduled retention cleanup", () => {
	it("deletes rows older than 90 days while keeping recent rows", async () => {
		const { db, sqlite } = createSqliteD1();
		sqlite
			.prepare(
				"INSERT INTO daily_checks (day, daily_hash, app_version) VALUES (?, ?, ?)",
			)
			.run("2026-09-20", "old-hash-91-days", "1.0.0");
		sqlite
			.prepare(
				"INSERT INTO daily_checks (day, daily_hash, app_version) VALUES (?, ?, ?)",
			)
			.run("2026-09-21", "boundary-hash-90-days", "1.1.0");
		sqlite
			.prepare(
				"INSERT INTO daily_checks (day, daily_hash, app_version) VALUES (?, ?, ?)",
			)
			.run("2026-12-20", "today-hash", "1.3.0");

		const ctx = createTestContext();
		await handleScheduled(
			{
				scheduledTime: Date.parse("2026-12-20T03:00:00.000Z"),
				cron: "0 3 * * *",
			},
			{ DB: db },
			ctx.ctx,
		);
		await ctx.flush();

		const remaining = (
			sqlite
				.prepare("SELECT day FROM daily_checks ORDER BY day ASC")
				.all() as Array<{ day: string }>
		).map((row) => row.day);
		assert.deepEqual(remaining, ["2026-09-21", "2026-12-20"]);
	});
});
