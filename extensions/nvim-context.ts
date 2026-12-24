/**
 * Neovim Context Bridge (pi extension)
 *
 * 让 pi 读取"活着的 nvim"的上下文：未保存 buffer、光标位置、visual 选区、
 * LSP 诊断、quickfix。数据来自 nvim 侧的 lua/lua/ask_agent/bridge.lua（dotfiles 里），
 * 它把 RPC socket 登记在 ~/.cache/nvim/pi-ctx/<pid>.json。
 *
 * 绑定实例：`/nvim-pin`（手动选）。未 pin 时若只有一个候选会自动绑定。
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { execFile } from "node:child_process";
import { mkdir, readdir, readFile, rename, unlink, writeFile } from "node:fs/promises";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";

type Instance = {
	pid: number;
	sock: string;
	cwd: string;
	name?: string;
	file?: string;
	ts: number;
};

const CACHE_ROOT = process.env.XDG_CACHE_HOME || path.join(os.homedir(), ".cache");
const REG_DIR = path.join(CACHE_ROOT, "nvim", "pi-ctx");
/** nvim 侧 lua/ask_agent/init.lua 往里写问题；本扩展在此监听 */
const ASK_DIR = path.join(CACHE_ROOT, "pi-agent", "ask");
const PID = process.pid;
/** 进程启动时间（秒），不是每次写 registry 的当前时间：nvim 用 pid + ts 认实例。 */
const START_TS = Math.floor(Date.now() / 1000);
const ASK_SOCK = path.join(ASK_DIR, `${PID}.sock`);
const ASK_REG = path.join(ASK_DIR, `${PID}.json`);
/** 与 nvim 侧 integrations.PROTOCOL 对齐的协议版本；新字段只增不改，旧版可忽略。 */
const PROTOCOL = 1;
/**
 * 这个 pi 是被 ACP/RPC 客户端（codecompanion 经 pi-acp 用 `pi --mode rpc` 拉起）托管的吗？
 * 是的话会话归那个客户端所有：往这里 sendUserMessage，回复只会流向它，
 * 不会出现在 nvim 里 —— 登记时标出来，让 nvim 侧默认跳过（backends/init.lua 的 avoid）。
 */
const EMBEDDED = process.argv.some((a, i, argv) => a === "--mode" && argv[i + 1] === "rpc");
/**
 * rex 的终端 block 与 session：跑在 rex 分屏里时才有，nvim 侧据 block 定位这个实例
 * 在地图上的格子。session 常常缺（嵌入/嵌套的编辑器只继承 block），所以只要求 block。
 */
const REX_BLOCK = process.env.REX_BLOCK;
const REX_SESSION = process.env.REX_SESSION;

/** nvim 的 context.capture 抓下来的锚点（结构见 lua/ask_agent/context.lua） */
type AnchorPayload = {
	/** 抓取问题时所在 nvim 实例的进程号，用于多实例时定位目标 */
	pid?: number;
	cwd?: string;
	root?: string;
	/** 相对 root 的路径；有它就不用 cwd 相对路径 */
	rel?: string;
	branch?: string;
	tab?: number;
	path?: string;
	/** 非文件 buffer 的 scheme（codediff://、fugitive:// …） */
	virtual?: string;
	bufname?: string;
	/** 从 diff 里抽出来的临时文件 */
	snapshot?: string;
	line?: number;
	col?: number;
	filetype?: string;
	modified?: boolean;
	visual?: {
		mode?: string;
		start_line: number;
		end_line: number;
		start_col?: number;
		end_col?: number;
		lines?: string[];
		clipped?: boolean;
	};
	selection?: {
		mode?: string;
		start_line: number;
		end_line: number;
		start_col?: number;
		end_col?: number;
		lines?: string[];
		clipped?: boolean;
	};
	context?: { start_line: number; end_line: number; lines?: string[]; clipped?: boolean };
	diagnostics?: { line?: number; severity?: string; source?: string; message?: string }[];
	/** 项目概览摘要（project-overview.nvim 提供），"这是什么项目" */
	digest?: string;
};

type AskPayload = {
	/** 问题正文（新协议里不含上下文块，块由本扩展按 anchor 渲染） */
	text?: string;
	/**
	 * nvim 生成的、不透明的任务 id：结束一轮时原样带回（bridge 的 action=result），
	 * 让问题和答案配对，不必解析 transcript。旧协议没有这个字段。
	 */
	task_id?: string;
	/** 旧协议：问题正文 + 锚点，由本扩展拼装 */
	prompt?: string;
	anchor?: AnchorPayload;
};

/** 一条 assistant 消息里的可见文本（content 可能是字符串或 part 数组） */
function assistantText(message: any): string | undefined {
	if (!message || message.role !== "assistant") return undefined;
	const content = message.content;
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return undefined;
	const text = content
		.filter((p: any) => p?.type === "text" && typeof p.text === "string")
		.map((p: any) => p.text)
		.join("");
	return text === "" ? undefined : text;
}

/**
 * 把结构化锚点渲染成 <nvim-context> 块（可能带 <project-overview>）。
 * 与 lua/ask_agent/message.lua 的 M.block 保持同一格式：锚点走协议字段，
 * 排版只在这里和那里各一份。
 */
function renderBlock(a: AnchorPayload): string {
	const out: string[] = [];
	if (typeof a.digest === "string" && a.digest.trim() !== "") {
		out.push("<project-overview>", ...a.digest.replace(/\n+$/, "").split("\n"), "</project-overview>", "");
	}
	const where: string[] = [];
	if (a.rel) where.push(`${a.rel}:${a.line ?? 1}`);
	else if (a.path) where.push(`${a.path}:${a.line ?? 1}`);
	else if (a.virtual) where.push(a.bufname ?? a.virtual + "://");
	else where.push("<无文件名>");
	if (a.snapshot) where.push(`a diff snapshot of ${a.snapshot}`);
	if (a.branch) where.push(`branch ${a.branch}`);
	if (a.tab) where.push(`tab ${a.tab}`);
	if (a.modified) where.push("unsaved");

	out.push(`<nvim-context ${where.join(" · ")}>`);
	if (a.cwd) out.push(`cwd: ${a.cwd}`);
	if (a.root) out.push(`root: ${a.root}`);
	if (a.pid != null) out.push(`pid: ${a.pid}`);
	if (a.snapshot) {
		out.push("note: that path is a copy extracted for a diff, not the file in the project — read it, don't edit it");
	}
	if (a.diagnostics && a.diagnostics.length > 0) {
		out.push("diagnostics:");
		for (const d of a.diagnostics) {
			out.push(`  ${d.source ?? "lsp"}:${d.line ?? 0}: ${d.severity ?? "warn"}: ${d.message ?? ""}`);
		}
	}
	const fence = a.filetype && a.filetype !== "" ? a.filetype : "";
	if (a.context && (a.context.lines?.length ?? 0) > 0) {
		out.push(
			`context (lines ${a.context.start_line}-${a.context.end_line}${a.context.clipped ? ", clipped" : ""}):`,
		);
		out.push("```" + fence, ...(a.context.lines ?? []), "```");
	}
	const sel = a.visual ?? a.selection;
	if (sel && (sel.lines?.length ?? 0) > 0) {
		const range =
			sel.start_col != null
				? `${sel.start_line}:${sel.start_col}-${sel.end_line}:${sel.end_col}`
				: `${sel.start_line}-${sel.end_line}`;
		out.push(`selection ${range}${sel.clipped ? " (clipped)" : ""}:`);
		out.push("```" + fence, ...(sel.lines ?? []), "```");
	}
	out.push("</nvim-context>");
	return out.join("\n");
}

async function instances(): Promise<Instance[]> {
	let names: string[];
	try {
		names = await readdir(REG_DIR);
	} catch {
		return [];
	}
	const out: Instance[] = [];
	for (const name of names) {
		if (!name.endsWith(".json")) continue;
		try {
			const entry = JSON.parse(await readFile(path.join(REG_DIR, name), "utf8"));
			if (typeof entry?.sock === "string") out.push(entry as Instance);
		} catch {
			// 半写入 / 残留文件，忽略
		}
	}
	return out.sort((a, b) => (b.ts ?? 0) - (a.ts ?? 0));
}

/** 调 nvim 侧 ask_agent.bridge.handle(base64(json))；socket 死了就抛错 */
function rpc<T = any>(sock: string, request: Record<string, unknown>, timeoutMs = 8000): Promise<T> {
	const b64 = Buffer.from(JSON.stringify(request), "utf8").toString("base64");
	const expr = `v:lua.require("ask_agent.bridge").handle("${b64}")`;
	return new Promise<T>((resolve, reject) => {
		execFile(
			"nvim",
			["--server", sock, "--remote-expr", expr],
			{ timeout: timeoutMs, maxBuffer: 32 * 1024 * 1024 },
			(err, stdout, stderr) => {
				if (err) {
					const msg = String(stderr || err.message || "").trim();
					reject(new Error(msg || "nvim rpc failed"));
					return;
				}
				try {
					resolve(JSON.parse(stdout.trim()) as T);
				} catch {
					reject(new Error(`unexpected nvim reply: ${stdout.slice(0, 300)}`));
				}
			},
		);
	});
}

function label(i: Instance): string {
	const f = i.file ? ` (${i.file})` : "";
	return `pid ${i.pid} · ${i.cwd}${f}`;
}

type UsageTotals = {
	input: number;
	output: number;
	cacheRead: number;
	cacheWrite: number;
	cost: number;
};

/** pi 的 Usage 或 StudyDeck 风格的不同命名，统一累加到会话总计 */
function addUsage(total: UsageTotals, usage: any): void {
	if (!usage || typeof usage !== "object") return;
	const num = (...values: any[]): number | undefined => {
		for (const value of values) {
			const n = Number(value);
			if (Number.isFinite(n)) return n;
		}
		return undefined;
	};
	const cost = typeof usage.cost === "object" && usage.cost
		? num(usage.cost.total, usage.cost.input, usage.cost.output)
		: num(usage.cost, usage.total_cost, usage.cost_total);
	total.input += num(usage.input, usage.input_tokens, usage.prompt_tokens) ?? 0;
	total.output += num(usage.output, usage.output_tokens, usage.completion_tokens) ?? 0;
	total.cacheRead += num(usage.cacheRead, usage.cache_read, usage.cache_read_input_tokens) ?? 0;
	total.cacheWrite += num(usage.cacheWrite, usage.cache_write, usage.cache_creation_input_tokens) ?? 0;
	total.cost += cost ?? 0;
}

/** 模型标签：`provider/id`，缺失时退回 id */
function modelInfo(model: any): { model?: string; provider?: string } {
	if (!model) return {};
	if (typeof model === "string") return { model };
	if (typeof model !== "object") return {};
	const provider = typeof model.provider === "string" ? model.provider : undefined;
	const id = typeof model.id === "string" ? model.id : typeof model.name === "string" ? model.name : undefined;
	const label = provider && id ? `${provider}/${id}` : id;
	return { model: label, provider };
}

/** 从 session 历史重建当前会话的累计用量（恢复/切换会话时重置） */
function usageFromEntries(entries: any): { totals: UsageTotals; model?: string; provider?: string } {
	const totals: UsageTotals = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0 };
	let model: string | undefined;
	let provider: string | undefined;
	if (!Array.isArray(entries)) return { totals, model, provider };
	for (const entry of entries) {
		if (!entry || typeof entry !== "object") continue;
		if (entry.type === "message" && entry.message?.role === "assistant") {
			addUsage(totals, entry.message.usage);
		} else if (entry.type === "usage") {
			addUsage(totals, entry.usage);
		} else if (entry.type === "compaction" || entry.type === "branch_summary") {
			addUsage(totals, entry.usage);
		} else if (entry.type === "model_change") {
			const info = modelInfo({ provider: entry.provider, id: entry.modelId });
			if (info.model) {
				model = info.model;
				provider = info.provider;
			}
		}
	}
	return { totals, model, provider };
}

export default function nvimContextExtension(pi: ExtensionAPI) {
	let pinned: Instance | undefined;

	// ---- 反向通道：nvim 浮窗 (`<leader>aq`) 把「问题 + 锚点」发进来 ----
	let inbox: net.Server | undefined;
	let busy = false;
	/** 发出、但还没把答案带回 nvim 的任务（按发送时间先进先出） */
	let pending: { task_id: string; at: number }[] = [];
	/** 当前这一轮里最后一条 assistant 文本，`agent_start` 清空 */
	let runText: string | undefined;
	/** 这一轮何时开始：只认开始之后才发出的任务，避免把上一轮的答案记到新问题上 */
	let runStartedAt = 0;
	/**
	 * 正在等待用户回答的阻塞式 ctx.ui 弹框（pi 自己的选择框、别的扩展、项目信任框）。
	 * pi 在深度 0→1 时发 `ui_prompt_start`、关闭时发 `ui_prompt_end`，nvim 侧据此
	 * 把实例标成 blocked —— 光看 busy 的话，“等你选方案”和“在跑工具”长得一样。
	 */
	let waiting: { kind: string; title?: string; since: number } | undefined;
	/** 当前模型与会话累计用量：写进 registry，侧栏副行据此显示 model / tokens / cost */
	let model: string | undefined;
	let provider: string | undefined;
	let totals: UsageTotals = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0 };

	async function handleAsk(line: string, socket: net.Socket): Promise<void> {
		let payload: AskPayload;
		try {
			payload = JSON.parse(line) as AskPayload;
		} catch {
			socket.write(JSON.stringify({ ok: false, error: "bad json" }) + "\n");
			return;
		}
		try {
			// 正文是问题（旧协议是整条渲染好的消息）；上下文块按结构化锚点在这里渲染，
			// 这样 agent 的 transcript 里问题本身是干净的。
			const question =
				typeof payload.text === "string" ? payload.text : (payload.prompt ?? "").trim() || "(空问题)";
			const block = payload.anchor ? renderBlock(payload.anchor) : "";
			const text = block ? `${question}\n\n${block}` : question;
			if (typeof payload.task_id === "string" && payload.task_id !== "") {
				pending.push({ task_id: payload.task_id, at: Date.now() });
			}
			// busy 时当跟进消息排队，避免打断当前工具链
			await pi.sendUserMessage(text, busy ? { deliverAs: "followUp" } : undefined);
			socket.write(JSON.stringify({ ok: true }) + "\n");
		} catch (e) {
			socket.write(JSON.stringify({ ok: false, error: e instanceof Error ? e.message : String(e) }) + "\n");
		}
	}

	/**
	 * 重写登记文件：`busy` 是 nvim 判断“这一轮还在跑”的唯一依据 —— 没有它，
	 * 每个 pi 实例永远被看成 idle，面板里的任务就永远停在运行态。`waiting`
	 * 报告阻塞式弹框，nvim 据此把 blocked 与 working 区分开。
	 * 先写临时文件再 rename，免得 nvim 读到写了一半的 JSON。
	 */
	async function writeRegistry(): Promise<void> {
		const tmp = `${ASK_REG}.tmp`;
		try {
			const entry = {
				protocol: PROTOCOL,
				pid: PID,
				sock: ASK_SOCK,
				cwd: process.cwd(),
				ts: START_TS,
				embedded: EMBEDDED,
				busy,
				// {kind, title, since} while a ctx.ui dialog blocks the agent, else omitted
				waiting,
				// 跑在 rex 里时把所在 block 一起登记：nvim 侧据此把这个实例映射到终端
				// 分屏里的具体位置（浮窗地图选目标用）。
				rex: REX_BLOCK ? { block: REX_BLOCK, session: REX_SESSION } : undefined,
				// 会话元信息：模型与累计用量（有数据才写，旧版本 nvim 会直接忽略）
				model,
				provider,
				usage:
					totals.input || totals.output || totals.cacheRead || totals.cacheWrite || totals.cost
						? {
								input: totals.input,
								output: totals.output,
								cache_read: totals.cacheRead,
								cache_write: totals.cacheWrite,
								cost: totals.cost,
							}
						: undefined,
			};
			await writeFile(tmp, JSON.stringify(entry));
			await rename(tmp, ASK_REG);
		} catch {
			// 登记失败只是让 nvim 看不见这个实例，绝不打断 session。整个构造也放在
			// try 里：这里抛出的任何错误都会顺着 agent_start 变成未捕获异常，直接
			// 结束用户的 pi 进程。
		}
	}

	async function startInbox(): Promise<void> {
		await mkdir(ASK_DIR, { recursive: true });
		// 清理已死实例的登记文件
		for (const name of await readdir(ASK_DIR).catch(() => [] as string[])) {
			if (!name.endsWith(".json")) continue;
			const file = path.join(ASK_DIR, name);
			try {
				const entry = JSON.parse(await readFile(file, "utf8"));
				if (typeof entry?.pid === "number") process.kill(entry.pid, 0);
			} catch {
				await unlink(file).catch(() => {});
			}
		}
		await unlink(ASK_SOCK).catch(() => {});
		inbox = net.createServer((socket) => {
			let buffer = "";
			socket.setEncoding("utf8");
			socket.on("error", () => {});
			socket.on("data", (chunk: string) => {
				buffer += chunk;
				let idx: number;
				while ((idx = buffer.indexOf("\n")) >= 0) {
					const line = buffer.slice(0, idx);
					buffer = buffer.slice(idx + 1);
					if (line.trim()) void handleAsk(line, socket);
				}
			});
		});
		await new Promise<void>((resolve, reject) => {
			inbox!.once("error", reject);
			inbox!.listen(ASK_SOCK, () => resolve());
		});
		await writeRegistry();
	}

	async function stopInbox(): Promise<void> {
		if (heartbeat) {
			clearInterval(heartbeat);
			heartbeat = undefined;
		}
		inbox?.close();
		inbox = undefined;
		await unlink(ASK_REG).catch(() => {});
		await unlink(ASK_SOCK).catch(() => {});
	}

	/**
	 * 登记文件可能被别处清掉（清理脚本、手滑 rm、崩溃清理），而 socket 还活着：那样 nvim
	 * 就再也看不见这个实例，直到它跑完一轮。心跳把它重新写回来，代价是每 30 秒一个
	 * 几百字节的文件 —— 比"面板里凭空少一个 agent"便宜得多。
	 * `.catch` 不是多余的：裸的 `void writeRegistry()` 一旦 reject 就是未捕获异常，
	 * 会直接把 pi 带走。
	 */
	const refresh = () => void writeRegistry().catch(() => {});
	let heartbeat: ReturnType<typeof setInterval> | undefined;

	pi.on("session_start", async (_event: any, ctx: any) => {
		try {
			// 恢复会话时从历史消息重建累计用量，模型以当前 ctx.model 为准
			const info = modelInfo(ctx?.model);
			model = info.model;
			provider = info.provider;
			const restored = usageFromEntries(ctx?.sessionManager?.getEntries?.());
			totals = restored.totals;
			if (!model && restored.model) {
				model = restored.model;
				provider = restored.provider;
			}
			await startInbox();
			if (!heartbeat) {
				heartbeat = setInterval(refresh, 30_000);
			}
		} catch (e) {
			// socket 起不来不该阻断 session
			console.error(`[nvim-context] inbox failed: ${e instanceof Error ? e.message : String(e)}`);
		}
	});
	pi.on("session_shutdown", async () => {
		await stopInbox();
	});
	pi.on("agent_start", () => {
		busy = true;
		runText = undefined;
		runStartedAt = Date.now();
		refresh();
	});
	pi.on("model_select", (event: any) => {
		const info = modelInfo(event?.model);
		if (info.model) {
			model = info.model;
			provider = info.provider;
			refresh();
		}
	});
	// 收集中间消息：最后一轮的 assistant 文本就是这个任务的答案
	pi.on("message_end", (event: any) => {
		const text = assistantText(event?.message);
		if (text !== undefined) runText = text;
		if (event?.message?.role === "assistant" && event.message.usage) {
			addUsage(totals, event.message.usage);
			refresh();
		}
	});
	// 一轮结束：把答案交回原来的 nvim 实例。失败只是没有记录，从不打断 agent。
	pi.on("agent_end", async (event: any) => {
		const idx = pending.findIndex((p) => p.at <= runStartedAt);
		if (idx < 0) return;
		// `agent_end.messages` 是本轮的权威消息，优先用它；没有就退回 message_end 攒下的
		const messages: any[] = Array.isArray(event?.messages) ? event.messages : [];
		let text = runText;
		for (const message of messages) {
			const candidate = assistantText(message);
			if (candidate !== undefined) text = candidate;
		}
		const [done] = pending.splice(idx, 1);
		// 没有 assistant 文本也要把“这轮结束了”交回去：nvim 靠它把任务收尾，
		// 否则那一行会一直转圈（答案为空时 results 只是不存文本）
		text = text ?? "";
		try {
			const inst = await resolve();
			if (!inst) {
				// 没有实例可送：留着，下一轮再试（答案总比没有强）
				pending.splice(idx, 0, done);
				return;
			}
			const reply = await rpc<{ ok?: boolean; error?: string }>(
				inst.sock,
				// history caps it anyway; this only keeps the RPC small
				{ action: "result", task_id: done.task_id, text: text.slice(0, 20000), ts: Date.now() },
				8000,
			);
			// `ok=false` is the normal answer when the user did not opt into results
			if (reply?.ok === false && reply.error && !reply.error.includes("disabled")) {
				console.error(`[nvim-context] result rejected: ${reply.error}`);
			}
		} catch (e) {
			// nvim 关了/重启了：这条答案就没了，但别把它算到下一个任务头上
			console.error(`[nvim-context] result not delivered: ${e instanceof Error ? e.message : String(e)}`);
		}
	});
	pi.on("agent_settled", () => {
		busy = false;
		refresh();
	});
	// 阻塞式弹框打开/关闭：这是 nvim 唯一能知道“agent 正在等你选”的信号。
	// 只认最外层（pi 已经把嵌套压平成一次 start/end），标题可能没有。
	pi.on("ui_prompt_start", (event: any) => {
		waiting = {
			kind: typeof event?.kind === "string" ? event.kind : "custom",
			title: typeof event?.title === "string" && event.title !== "" ? event.title : undefined,
			since: Date.now(),
		};
		refresh();
	});
	pi.on("ui_prompt_end", () => {
		waiting = undefined;
		refresh();
	});

	async function pickInteractive(ctx: any): Promise<Instance | undefined> {
		const list = await instances();
		if (list.length === 0) {
			ctx.ui.notify(`没有发现活着的 nvim（${REG_DIR} 为空）`, "warning");
			return undefined;
		}
		const items = list.map(label);
		const choice = await ctx.ui.select("选择 nvim 实例", items);
		if (!choice) return undefined;
		const idx = items.indexOf(choice);
		return idx >= 0 ? list[idx] : undefined;
	}

	/** 未 pin 时的兜底：cwd 匹配优先，多个歧义就报错 */
	async function resolve(): Promise<Instance | undefined> {
		if (pinned) return pinned;
		const list = await instances();
		const cwd = process.cwd();
		const exact = list.filter((i) => i.cwd === cwd);
		if (exact.length === 1) {
			pinned = exact[0];
			return pinned;
		}
		const related = list.filter((i) => cwd.startsWith(i.cwd) || i.cwd.startsWith(cwd));
		if (related.length === 1) {
			pinned = related[0];
			return pinned;
		}
		if (list.length === 1) {
			pinned = list[0];
			return pinned;
		}
		return undefined;
	}

	async function needInstance(): Promise<{ instance?: Instance; error?: string }> {
		const found = await resolve();
		if (found) return { instance: found };
		const list = await instances();
		if (list.length === 0) {
			return {
				error: `没有发现活着的 nvim 实例（登记目录 ${REG_DIR}）。请先在 nvim 里打开文件（启动时会自动开 RPC socket）。`,
			};
		}
		return {
			error: [
				"有多个 nvim 实例，无法确定读哪一个。请先用 /nvim-pin 选择：",
				...list.map((i) => `- ${label(i)}`),
			].join("\n"),
		};
	}

	function formatLines(lines: string[], from: number): string {
		const width = String(from + lines.length - 1).length;
		return lines
			.map((l, i) => `${String(from + i).padStart(width, " ")}  ${l}`)
			.join("\n");
	}

	const params = Type.Object({
		action: Type.Union(
			[
				Type.Literal("state"),
				Type.Literal("buffer"),
				Type.Literal("diagnostics"),
				Type.Literal("quickfix"),
				Type.Literal("list"),
				Type.Literal("project"),
			],
			{
				description:
					"state=光标/选区/最近文件, buffer=代码内容, diagnostics=LSP, quickfix=列表, list=所有 nvim 实例, project=项目概览摘要（规模/目录/热点/构建，~400 token）",
			},
		),
		path: Type.Optional(Type.String({ description: "buffer 动作的文件路径（相对 nvim cwd 或绝对）；省略=当前 buffer" })),
		from: Type.Optional(Type.Number({ description: "buffer 动作起始行（1-based）" })),
		to: Type.Optional(Type.Number({ description: "buffer 动作结束行（含）" })),
		root: Type.Optional(Type.String({ description: "project 动作的根目录；省略=当前 buffer 所在项目（或 nvim cwd）" })),
		full: Type.Optional(Type.Boolean({ description: "project 动作：完整采集（多跑 git grep TODO）" })),
	});

	pi.registerTool({
		name: "nvim",
		label: "Neovim Context",
		description:
			"Read context from the user's live Neovim instance: current cursor/visual selection, buffer contents (including unsaved changes), LSP diagnostics, quickfix list, and a compact project overview (size/dirs/hot files/build). Prefer this over read/bash when the user refers to what they are looking at in their editor, and over find/grep for repo-level orientation.",
		promptSnippet: "Read the live Neovim editor state (unsaved buffers, cursor, visual selection, diagnostics, quickfix)",
		promptGuidelines: [
			"Call nvim with action=state first when the user says things like \"this function\", \"my selection\", \"what I'm looking at\" — it reveals the file, cursor line, and visual selection.",
			"Call nvim with action=project BEFORE any find/glob/grep sweep when asked about a repo's structure, size, entry points, where a feature lives, or how a project is organized — it returns a ~400 token overview (dirs/sizes/hot files/build) that replaces most exploration rounds.",
		],
		parameters: params,
		async execute(_toolCallId, p) {
			if (p.action === "list") {
				const list = await instances();
				return {
					content: [
						{
							type: "text",
							text:
								list.length === 0
									? `没有发现活着的 nvim（${REG_DIR}）`
									: list.map((i) => `${pinned?.pid === i.pid ? "* " : "- "}${label(i)}`).join("\n"),
						},
					],
					details: { instances: list, pinned: pinned?.pid },
				};
			}

			const { instance, error } = await needInstance();
			if (!instance) {
				return { content: [{ type: "text", text: error! }], details: { error: error! }, isError: true };
			}

			const req: Record<string, unknown> = { action: p.action };
			if (p.path) req.path = p.path;
			if (p.from) req.from = p.from;
			if (p.to) req.to = p.to;
			if (p.root) req.root = p.root;
			if (p.full) req.full = p.full;

			let res: any;
			try {
				// project 动作首次可能真跑 tokei（大仓库几秒），给它更长的窗口
				res = await rpc(instance.sock, req, p.action === "project" ? 60000 : 8000);
			} catch (e) {
				const msg = e instanceof Error ? e.message : String(e);
				if (pinned?.pid === instance.pid) pinned = undefined;
				return {
					content: [
						{
							type: "text",
							text: `nvim RPC 失败（${instance.sock}）：${msg}\n该实例可能已退出，或 nvim 侧没有加载 lua/lua/ask_agent/bridge.lua。`,
						},
					],
					details: { error: msg },
					isError: true,
				};
			}

			if (res?.ok === false) {
				return { content: [{ type: "text", text: `nvim: ${res.error}` }], details: res, isError: true };
			}

			let text: string;
			if (p.action === "project") {
				text = [
					`# 项目概览（来源 nvim · ${res.root} · ~${res.tokens} token · ${res.origin === "fresh" ? "刚采集" : "复用缓存"}）`,
					"",
					res.digest,
					"",
					"（这是索引，不是源码。结构/规模/归属类问题可以据此直接回答；需要细节时用 read 定点读，带行范围；不要用 find/grep 全库探查。）",
				].join("\n");
			} else if (p.action === "buffer") {
				const head = `${res.path}${res.modified ? " [未保存修改]" : ""} 行 ${res.from}-${res.to}/${res.total_lines ?? "?"}${
					res.truncated ? " (已截断)" : ""
				}`;
				text = `${head}\n${formatLines(res.lines ?? [], res.from ?? 1)}`;
			} else if (p.action === "state") {
				const bits: string[] = [];
				if (res.cwd && path.resolve(res.cwd) !== path.resolve(process.cwd())) {
					bits.push(
						`⚠️ nvim 当前项目 ${res.cwd} ≠ pi cwd ${process.cwd()} — 改文件请用绝对路径（或先向用户确认是哪个项目）`,
					);
				}
				bits.push(`cwd: ${res.cwd}`);
				bits.push(`file: ${res.path ?? "<none>"}${res.modified ? " [未保存]" : ""}`);
				bits.push(`cursor: ${res.cursor?.line}:${res.cursor?.col}  mode: ${res.mode}`);
				if (res.visual) {
					bits.push(`visual (${res.visual.kind}): ${res.visual.start_line}-${res.visual.end_line}`);
					bits.push(formatLines(res.visual.lines ?? [], res.visual.start_line));
				}
				bits.push(`diagnostics: ${res.diagnostic_count}`);
				if (res.quickfix?.size) bits.push(`quickfix: ${res.quickfix.size} 项${res.quickfix.title ? ` (${res.quickfix.title})` : ""}`);
				if (res.buffers?.length) {
					bits.push(`最近 buffer: ${res.buffers.map((b: any) => b.path).join(", ")}`);
				}
				if (res.tabs?.length > 1) {
					bits.push(
						"打开的 tab: " +
							res.tabs
								.map((t: any) => `${t.index}${t.active ? "*" : ""} ${t.cwd ?? "?"}${t.file ? ` (${t.file})` : ""}`)
								.join(" | "),
					);
				}
				text = bits.join("\n");
			} else if (p.action === "diagnostics") {
				if (res.clean) text = "没有诊断信息。";
				else
					text = res.files
						.map(
							(f: any) =>
								`${f.path}\n` +
								f.items
									.map((d: any) => `  ${d.line}:${d.col} ${d.severity} ${d.message}${d.source ? ` (${d.source})` : ""}`)
									.join("\n"),
						)
						.join("\n");
			} else {
				text = res.size
					? `${res.title || "quickfix"} (${res.size})\n` +
						res.items.map((i: any) => `${i.path ?? "<no file>"}:${i.line}:${i.col} ${i.text}`).join("\n")
					: "quickfix 为空。";
			}

			return { content: [{ type: "text", text }], details: { ...res, sock: instance.sock, pid: instance.pid } };
		},
	});

	// ---- 权限闸门：destructive 命令在 pi 自己的 TUI 里确认，nvim 只看镜像 ----
	// 确认框是 pi 自己的阻塞式弹框：registry 的 waiting 让 nvim 把实例标成 blocked，
	// 面板/自动弹窗里打开它的终端镜像，用户在镜像里确认后弹框关闭、镜像自动关闭。
	// `ASK_AGENT_PERM=off` 关掉。非 TUI（rpc/print）没有人能确认，直接放行。
	const DANGEROUS: RegExp[] = [
		/\brm\s+(-[A-Za-z]*[rf][A-Za-z]*\s+)+/,
		/\bgit\s+(push\s+(--force|-f)\b|reset\s+--hard\b|clean\s+-[A-Za-z]*f)/,
		/\b(mkfs|dd)\s/,
		/\bchmod\s+(-R\s+)?777\b/,
		/\bchown\s+-R\b/,
		/\b(curl|wget)\b[^|]*\|\s*(ba|z|da)?sh\b/,
		/\bsudo\b/,
		/\b(DROP|TRUNCATE)\s+(TABLE|DATABASE)\b/i,
		/\bnpm\s+publish\b/,
		/\b(shutdown|reboot|halt)\b/,
		/>\s*\/dev\/(sd|nvme|disk)/,
	];
	const PERM_TIMEOUT = 120_000;

	pi.on("tool_call", async (event, ctx) => {
		const perm = (process.env.ASK_AGENT_PERM ?? "nvim").toLowerCase();
		if (perm === "off" || perm === "0" || perm === "false") return;
		if (event.toolName !== "bash") return;
		const input = event.input as { command?: unknown } | undefined;
		const command = typeof input?.command === "string" ? input.command : "";
		if (!command || !DANGEROUS.some((re) => re.test(command))) return;
		if (ctx.mode !== "tui") return;

		let allowed = true;
		try {
			allowed = (await ctx.ui.confirm("Allow this command?", command, { timeout: PERM_TIMEOUT })) === true;
		} catch {
			// 连终端确认都弹不出来：fail open，别让确认机制本身成为故障点
			allowed = true;
		}
		if (!allowed) {
			return {
				block: true,
				reason:
					"The user refused this command in their editor. Do not retry it as-is; ask what they want, or propose a safer alternative.",
			};
		}
	});

	pi.registerCommand("nvim-pin", {
		description: "绑定一个活着的 nvim 实例（不给参数时弹出选择列表）",
		handler: async (args, ctx) => {
			const query = (args ?? "").trim();
			const list = await instances();
			if (list.length === 0) {
				ctx.ui.notify(`没有发现活着的 nvim（${REG_DIR} 为空）`, "warning");
				return;
			}
			if (!query) {
				const picked = await pickInteractive(ctx);
				if (!picked) return;
				pinned = picked;
				ctx.ui.notify(`已绑定 ${label(picked)}`, "info");
				return;
			}
			const hit = list.find(
				(i) => String(i.pid) === query || i.cwd.includes(query) || (i.name ?? "").includes(query) || i.sock.includes(query),
			);
			if (!hit) {
				ctx.ui.notify(`没有匹配 "${query}" 的实例。候选：\n${list.map(label).join("\n")}`, "warning");
				return;
			}
			pinned = hit;
			ctx.ui.notify(`已绑定 ${label(hit)}`, "info");
		},
	});

	pi.registerCommand("nvim-status", {
		description: "查看当前绑定的 nvim 实例",
		handler: async (_args, ctx) => {
			const list = await instances();
			const head = pinned ? `已绑定: ${label(pinned)}` : "未绑定（只有一个候选时会自动绑定）";
			ctx.ui.notify([head, "", `可用实例 (${list.length}):`, ...list.map((i) => `- ${label(i)}`)].join("\n"), "info");
		},
	});
}
