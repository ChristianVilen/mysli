import raw from "./changelog.json";

export type ChangeItem = {
	lead: string;
	text: string;
};

export type ChangeSection = {
	heading: "New" | "Improved" | "Fixed";
	items: ChangeItem[];
};

export type ReleaseNote = {
	version: string;
	tag: string;
	date: string;
	title: string;
	summary: string;
	sections: ChangeSection[];
};

export type EarlierHighlights = {
	range: string;
	dateRange: string;
	title: string;
	summary: string;
	items: ChangeItem[];
};

export type ChangelogData = {
	releases: ReleaseNote[];
	earlierHighlights: EarlierHighlights;
};

const data = raw as ChangelogData;

export const releases = data.releases;
export const latestRelease = data.releases[0];
export const earlierHighlights = data.earlierHighlights;

export function releaseAnchor(version: string) {
	return `v${version.replaceAll(".", "-")}`;
}

export function formatReleaseDate(isoDate: string) {
	const [year, month, day] = isoDate.split("-").map(Number);
	const date = new Date(Date.UTC(year, (month ?? 1) - 1, day ?? 1));
	return new Intl.DateTimeFormat("en-US", {
		month: "long",
		day: "numeric",
		year: "numeric",
		timeZone: "UTC",
	}).format(date);
}
