import { BuildConfig } from "std/build";

const config: BuildConfig = {
	entry: "./src/index.ms",
	fmt: {
		useTabs: true,
	},
	package: {
		name: "@metascript/surreal",
		version: "0.1.0",
		description: "SurrealDB driver for MetaScript: async, typed records over CBOR, live queries",
		files: ["src/**/*.ms"],
	},
};

export default config;
