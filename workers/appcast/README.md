# Mysli appcast proxy (`updates.getmysli.app`)

Cloudflare Worker + D1 proxy for Mysli's Sparkle `appcast.xml`. It edge-caches the latest signed appcast from GitHub Releases for 5 minutes and counts daily unique update checks without storing IP addresses or User-Agent strings.

## Privacy design

- On each `GET /appcast.xml` with a `Mysli/<version>` User-Agent, the Worker derives a UTC-day key `HMAC-SHA256(HASH_PEPPER, YYYY-MM-DD)` and computes a truncated `HMAC-SHA256(dailyKey, ip + "|" + ua)` digest. Requests to `/` and non-Mysli scanners still receive the cached XML without writing to D1.
- Only `(day, daily_hash, app_version)` is written to D1 via `INSERT OR IGNORE`, inside `ctx.waitUntil(...)` wrapped in `try/catch`.
- Raw IPs and User-Agent strings never reach storage or logs. The same Mac produces a different hash on each UTC day, so counts are unlinkable across days.
- A daily cron trigger (`0 3 * * *` UTC) deletes rows older than 90 days.
- If D1 fails or hits a quota, `appcast.xml` still returns `200 OK` without delay.

## Endpoints

- `GET /appcast.xml` and `GET /` (plus `HEAD`): returns the latest signed appcast XML from GitHub Releases, cached for 5 minutes with `Content-Type: application/xml; charset=utf-8`.
- `GET /stats`: requires `Authorization: Bearer <STATS_TOKEN>`. Returns JSON with daily active Mac counts, 7-day and 30-day per-version check totals, and total stored days. Returns `503` if `STATS_TOKEN` is unset and `401` if the token is missing or invalid.

## Local tests

Requires Node 22.6+ (tested on Node 24) with zero runtime dependencies:

```bash
just worker-test
# or: cd workers/appcast && node --test test/*.test.ts
```

## Deploy and maintain with `cf`

Configuration lives in `cloudflare.config.ts` and uses Cloudflare's `cf` CLI via `pnpm`:

```bash
cd workers/appcast
pnpm install

# Authenticate once
pnpm exec cf auth login

# Apply D1 migrations (defaults to ./migrations)
pnpm run migrate:remote

# Build and deploy
pnpm run build
pnpm run deploy
```

To set or rotate the Worker secrets (`HASH_PEPPER` or `STATS_TOKEN`):

```bash
TOKEN=$(openssl rand -hex 32)
pnpm exec cf workers secrets update STATS_TOKEN --worker mysli-appcast --type secret_text --text "$TOKEN"
```

## Verify the live deployment

```bash
curl -fsSL https://updates.getmysli.app/appcast.xml | head -n 20
curl -fsSL -H "Authorization: Bearer $STATS_TOKEN" https://updates.getmysli.app/stats
```
