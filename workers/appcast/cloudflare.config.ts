import { bindings, defineConfig, triggers } from "cf/config";

export default defineConfig({
	worker: {
		name: "mysli-appcast",
		compatibilityDate: "2026-01-01",
		entrypoint: "src/index.ts",
		domains: ["updates.getmysli.app"],
		triggers: [
			triggers.scheduled({
				schedule: "0 3 * * *",
			}),
		],
		env: {
			DB: bindings.d1({
				name: "mysli-appcast",
				id: "6dea5821-1203-4ca7-a112-e0b13166aef8",
			}),
		},
	},
});
