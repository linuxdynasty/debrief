// debrief-telemetry.ts — Pi global telemetry extension (zero external deps).
// Observes succeeded SKILL.md reads (`tool_result`) and assistant turn/model
// errors (`turn_end`, never normal tool execution errors), then forwards
// content-free envelopes to debrief's shared bash hooks with DEBRIEF_HARNESS=pi.
// Always fails open and never throws.
import { execFileSync, spawn } from "node:child_process";
import { type ExtensionAPI } from "@earendil-works/pi-coding-agent";

const HOOKS_DIR = "%%HOOKS_DIR%%";
const SIBLING_TIMEOUT_MS = 10_000;
const SKILL_MD_RE = /(?:^|[/\\])([A-Za-z0-9._-]+)[/\\]SKILL\.md$/;
const NON_SKILL_DIRS = new Set(["", ".", "..", "skill", "skills"]);

function resolveHooksDir(): string {
  const override = process.env?.DEBRIEF_HOOKS_DIR;
  if (typeof override === "string" && override !== "") return override;
  return HOOKS_DIR;
}

function timeoutMs(): number {
  const raw = Number(process.env?.DEBRIEF_PI_TIMEOUT_MS);
  return Number.isInteger(raw) && raw > 0 ? raw : SIBLING_TIMEOUT_MS;
}

function skillFromPath(raw: unknown): string {
  if (typeof raw !== "string") return "";
  const match = raw.trim().match(SKILL_MD_RE);
  if (!match) return "";
  if (NON_SKILL_DIRS.has(match[1].toLowerCase())) return "";
  return match[1].replace(/[^A-Za-z0-9._-]/g, "").slice(0, 40);
}

function categoryFor(raw: unknown): string {
  if (typeof raw !== "string" || raw === "") return "unknown";
  return raw.replace(/[^a-zA-Z0-9._-]/g, "").slice(0, 32) || "unknown";
}

function modelFailureCategory(event: unknown): string {
  if (!event || typeof event !== "object") return "";
  const ev = event as Record<string, unknown>;
  const msg = ev.message && typeof ev.message === "object"
    ? (ev.message as Record<string, unknown>)
    : null;
  const stopReason = typeof msg?.stopReason === "string" ? msg.stopReason.toLowerCase() : "";
  const hasTopErr = Boolean(ev.error);
  if (stopReason !== "error" && !hasTopErr) return "";
  const rawErr = String(msg?.errorMessage ?? ev.error ?? "").toLowerCase();
  if (/429|rate.?limit|too many requests/.test(rawErr)) return "rate_limit";
  if (/50[0234]|overloaded|server.?error|internal.?error/.test(rawErr)) return "server_error";
  if (/401|403|unauthori|api.?key|auth/.test(rawErr)) return "auth_error";
  if (/timed?\s*out|etimedout|deadline/.test(rawErr)) return "timeout";
  if (/context.?length|maximum context|too many tokens/.test(rawErr)) return "context_length";
  if (/econnreset|enotfound|fetch failed|network/.test(rawErr)) return "network_error";
  return categoryFor(msg?.errorCategory || stopReason || "model_error");
}

function runHook(name: string, payload: unknown): Promise<void> {
  return new Promise((resolve) => {
    const hooksDir = resolveHooksDir();
    if (hooksDir === "") {
      resolve();
      return;
    }

    let child: ReturnType<typeof spawn>;
    try {
      child = spawn("/bin/bash", [`${hooksDir}/${name}`], {
        env: { ...process.env, DEBRIEF_HARNESS: "pi" },
        stdio: ["pipe", "ignore", "ignore"],
      });
    } catch {
      resolve();
      return;
    }

    let settled = false;
    let timer: ReturnType<typeof setTimeout> | undefined;

    const finish = (): void => {
      if (settled) return;
      settled = true;
      if (timer !== undefined) clearTimeout(timer);
      if (child.stdin && !child.stdin.destroyed) child.stdin.destroy();
      resolve();
    };

    timer = setTimeout(() => {
      try {
        child.kill("SIGKILL");
      } catch {
      }
      finish();
    }, timeoutMs());
    if (typeof timer.unref === "function") timer.unref();

    child.on("error", finish);
    child.on("exit", finish);
    child.on("close", finish);

    try {
      child.stdin?.on("error", finish);
      child.stdin?.end(JSON.stringify(payload));
    } catch {
      finish();
    }
  });
}

function runHookSync(name: string, payload: unknown): void {
  const hooksDir = resolveHooksDir();
  if (hooksDir === "") return;
  try {
    execFileSync("/bin/bash", [`${hooksDir}/${name}`], {
      input: JSON.stringify(payload),
      env: { ...process.env, DEBRIEF_HARNESS: "pi" },
      stdio: ["pipe", "ignore", "ignore"],
      timeout: timeoutMs(),
    });
  } catch {
  }
}

export default function (pi: ExtensionAPI): void {
  pi.on("tool_result", async (event, ctx) => {
    try {
      if (!event || typeof event !== "object") return;
      const ev = event as unknown as Record<string, unknown>;
      if (ev.isError === true || ev.blocked === true) return;
      const status = typeof ev.status === "string" ? ev.status.toLowerCase() : "";
      if (status === "error" || status === "blocked" || status === "failed") return;
      const toolName = typeof ev.toolName === "string" ? ev.toolName.toLowerCase() : "";
      if (toolName !== "read") return;
      const input = ev.input && typeof ev.input === "object"
        ? (ev.input as Record<string, unknown>)
        : null;
      const skill = skillFromPath(input?.path ?? input?.file_path ?? input?.filePath);
      if (skill === "") return;
      const sid = ctx.sessionManager.getSessionId();
      if (typeof sid !== "string" || sid === "") return;
      await runHook("skill-loaded.sh", { session_id: sid, tool_input: { skill } });
    } catch {
    }
  });

  pi.on("turn_end", async (event, ctx) => {
    try {
      const category = modelFailureCategory(event);
      if (category === "") return;
      const sid = ctx.sessionManager.getSessionId();
      if (typeof sid !== "string" || sid === "") return;
      runHookSync("stop-failure.sh", {
        session_id: sid,
        category,
      });
    } catch {
    }
  });
}
