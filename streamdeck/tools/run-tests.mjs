// Compiles the SDK-free modules and tests to CommonJS, then runs them with node:test.
// CommonJS because the sources use extensionless imports, which Node's ESM loader rejects.
import { execFileSync } from "node:child_process";
import { mkdirSync, readdirSync, writeFileSync } from "node:fs";

execFileSync("npx", ["tsc", "-p", "tsconfig.test.json"], { stdio: "inherit" });
mkdirSync(".test-build", { recursive: true });
writeFileSync(".test-build/package.json", '{"type":"commonjs"}\n');
const files = readdirSync(".test-build/test").filter((f) => f.endsWith(".test.js")).map((f) => `.test-build/test/${f}`);
execFileSync(process.execPath, ["--test", ...files], { stdio: "inherit" });
