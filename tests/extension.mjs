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

await fire(
	"session_start",
	{ type: "session_start" },
	{
		model: { provider: "anthropic", id: "claude-sonnet-4-5" },
		sessionManager: {
			getEntries: () => [
				{
					type: "message",
					message: {
						role: "assistant",
						usage: {
							input: 1000,
							output: 200,
							cacheRead: 100,
							cacheWrite: 0,
							cost: { input: 0.1, output: 0.05, cacheRead: 0.01, cacheWrite: 0, total: 0.16 },
						},
					},
				},
			],
		},
	},
);
await new Promise((r) => setTimeout(r, 50));

// 工具只供上下文（nvim 读态、权限闸门），不提供 agent 主动提问的出口：
// 提问属于对话本身，卡片会把「为什么问」的上下文一并藏起来。
assert(!tools.has("nvim_ask"), "nvim_ask 不该存在");
assert(tools.has("nvim"), "nvim 没注册");
const first = await read();
assert(first.pid === pid, `pid 不对: ${first.pid}`);
assert(first.rex?.block === "block:test", `rex.block 丢了: ${JSON.stringify(first.rex)}`);
assert(first.busy === false, "刚启动不该 busy");
assert(first.model === "anthropic/claude-sonnet-4-5", `模型丢了: ${first.model}`);
assert(first.provider === "anthropic", "provider 丢了");
assert(first.usage?.input === 1000 && first.usage?.output === 200, `历史用量没累计: ${JSON.stringify(first.usage)}`);
assert(Math.abs(first.usage?.cost - 0.16) < 1e-9, `历史成本没累计: ${JSON.stringify(first.usage)}`);
await stat(sock);

await fire("agent_start");
await new Promise((r) => setTimeout(r, 50));
assert((await read()).busy === true, "agent_start 后 busy 应为 true");

// 阻塞式弹框：nvim 靠 registry 的 waiting 区分“在跑工具”和“在等你选”
// ts 是进程启动时间，后续刷新不能变（nvim 用它和 pid 一起认实例）
await new Promise((r) => setTimeout(r, 1100));
await fire("model_select", { type: "model_select", model: { provider: "openai", id: "gpt-5" } });
await new Promise((r) => setTimeout(r, 50));
const afterModel = await read();
assert(afterModel.model === "openai/gpt-5", "model_select 后应更新模型");
assert(afterModel.ts === first.ts, `刷新不应改 ts: ${first.ts} -> ${afterModel.ts}`);

await fire("message_end", {
	type: "message_end",
	message: {
		role: "assistant",
		content: "hi",
		usage: { input: 10, output: 5, cacheRead: 0, cacheWrite: 0, cost: { total: 0.01 } },
	},
});
await new Promise((r) => setTimeout(r, 50));
const afterUsage = await read();
assert(afterUsage.usage?.input === 1010 && afterUsage.usage?.output === 205, `message_end 用量没累计: ${JSON.stringify(afterUsage.usage)}`);
assert(Math.abs(afterUsage.usage?.cost - 0.17) < 1e-9, `message_end 成本没累计: ${JSON.stringify(afterUsage.usage)}`);

await fire("ui_prompt_start", { type: "ui_prompt_start", reason: "ui_prompt", kind: "select", title: "Which plan?" });
await new Promise((r) => setTimeout(r, 50));
const asked = await read();
assert(asked.waiting?.kind === "select", `waiting.kind 丢了: ${JSON.stringify(asked.waiting)}`);
assert(asked.waiting?.title === "Which plan?", `waiting.title 丢了: ${JSON.stringify(asked.waiting)}`);
assert(typeof asked.waiting?.since === "number", "waiting.since 应该是毫秒时间戳");

await fire("ui_prompt_end", { type: "ui_prompt_end", reason: "ui_prompt", kind: "select", title: "Which plan?" });
await new Promise((r) => setTimeout(r, 50));
assert((await read()).waiting === undefined, "弹框关闭后 waiting 应该被清掉");

// 没有标题的 custom 弹框也要登记，kind 兜底为 custom
await fire("ui_prompt_start", { type: "ui_prompt_start", kind: "custom" });
await new Promise((r) => setTimeout(r, 50));
assert((await read()).waiting?.kind === "custom", "非 tui 标题的 waiting 也要写");
await fire("ui_prompt_end", { type: "ui_prompt_end", kind: "custom" });
await new Promise((r) => setTimeout(r, 50));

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
