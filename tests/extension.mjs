// tests/extension.mjs — 把打包后的 pi 扩展对着一个假的 pi host 跑一遍。
//
// 为什么要有它：扩展里任何一个 handler 抛错（比如引用了不存在的变量），pi 会当成
// uncaughtException 直接退出用户的会话 —— 这正是 `REX_BLOCK is not defined` 干的
// 事。TypeScript 编译/打包查不出未定义标识符，所以这里真的把它们跑起来。
//
// 由 tests/run.sh 调用：先 esbuild 打包到临时文件，再用 EXT_BUNDLE 指过来。
import { readFile, rm, stat } from "node:fs/promises";
import { mkdtemp } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const bundle = process.env.EXT_BUNDLE;
if (!bundle) {
	console.error("EXT_BUNDLE is not set");
	process.exit(2);
}

const cache = await mkdtemp(path.join(os.tmpdir(), "pi-ext-"));
process.env.XDG_CACHE_HOME = cache;
// 跑在 rex 里、只有 block 没有 session 的情况（就是用户的真实环境）
process.env.REX_BLOCK = "block:test";
delete process.env.REX_SESSION;

const failures = [];
process.on("unhandledRejection", (e) => failures.push(`unhandledRejection: ${e}`));
process.on("uncaughtException", (e) => failures.push(`uncaughtException: ${e}`));
// 一个没关掉的 server 会让 node 永远不退出：卡住也算失败，别让 CI 干等
const watchdog = setTimeout(() => {
	console.error(`extension test timed out (an inbox socket was left open?) ${failures.join("; ")}`);
	process.exit(1);
}, 20_000);
watchdog.unref();

const handlers = new Map();
const tools = new Set();
const api = {
	on: (name, fn) => {
		const list = handlers.get(name) ?? [];
		list.push(fn);
		handlers.set(name, list);
	},
	registerTool: (tool) => tools.add(tool?.name),
	registerCommand: (name) => tools.add(`command:${name}`),
};

const mod = await import(bundle);
mod.default(api);

const fire = async (name, ...args) => {
	for (const fn of handlers.get(name) ?? []) {
		await fn(...args);
	}
};

const dir = path.join(cache, "pi-agent", "ask");
const pid = process.pid;
const reg = path.join(dir, `${pid}.json`);
const sock = path.join(dir, `${pid}.sock`);
const read = async () => JSON.parse(await readFile(reg, "utf8"));

await fire("session_start", { type: "session_start" }, {});
await new Promise((r) => setTimeout(r, 50));

assert(tools.has("nvim_ask"), "nvim_ask 没注册");
const first = await read();
assert(first.pid === pid, `pid 不对: ${first.pid}`);
assert(first.rex?.block === "block:test", `rex.block 丢了: ${JSON.stringify(first.rex)}`);
assert(first.busy === false, "刚启动不该 busy");
await stat(sock);

await fire("agent_start");
await new Promise((r) => setTimeout(r, 50));
assert((await read()).busy === true, "agent_start 后 busy 应为 true");

await fire("agent_settled");
await new Promise((r) => setTimeout(r, 50));
assert((await read()).busy === false, "agent_settled 后 busy 应为 false");

// 一轮结束但没有任何 pending 任务：什么都不该发，也不该抛
await fire("agent_end", { type: "agent_end", messages: [] });

await fire("session_shutdown", { type: "session_shutdown" });
await new Promise((r) => setTimeout(r, 50));
await assertMissing(reg);
await assertMissing(sock);

if (failures.length > 0) {
	throw new Error(failures.join("; "));
}
console.log("EXTENSION OK");
await rm(cache, { recursive: true, force: true });
process.exit(0);

function assert(cond, message) {
	if (!cond) throw new Error(message);
}

async function assertMissing(file) {
	try {
		await stat(file);
	} catch {
		return;
	}
	throw new Error(`${path.basename(file)} 关闭后仍然存在`);
}
