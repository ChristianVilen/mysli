export type D1BindValue = string | number | null;

export interface D1Result<T = Record<string, unknown>> {
	results: T[];
	success: boolean;
}

export interface D1PreparedStatement {
	bind(...values: D1BindValue[]): D1PreparedStatement;
	run(): Promise<D1Result>;
	all<T = Record<string, unknown>>(): Promise<D1Result<T>>;
}

export interface D1Database {
	prepare(query: string): D1PreparedStatement;
}

export interface ExecutionContext {
	waitUntil(promise: Promise<unknown>): void;
}

export interface ScheduledController {
	scheduledTime: number;
	cron: string;
}

export interface CacheLike {
	match(request: Request): Promise<Response | undefined>;
	put(request: Request, response: Response): Promise<void>;
}

export interface Env {
	DB?: D1Database;
	HASH_PEPPER?: string;
	STATS_TOKEN?: string;
	UPSTREAM_APPCAST_URL?: string;
}

export interface WorkerDeps {
	fetch?: typeof fetch;
	cache?: CacheLike;
	now?: () => Date;
}

export interface DailyVersionStatRow {
	day: string;
	app_version: string;
	active_macs: number;
}

export interface DailyStatRow {
	day: string;
	active_macs: number;
}

export interface VersionStatRow {
	app_version: string;
	daily_checks: number;
}

export interface StatsResponse {
	generated_at: string;
	retention_days: number;
	total_days_stored: number;
	daily: DailyStatRow[];
	versions_last_7_days: VersionStatRow[];
	versions_last_30_days: VersionStatRow[];
}
