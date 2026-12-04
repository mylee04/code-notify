#!/usr/bin/env node
// Loads a generated omp extension under a fake pi API and asserts the runtime
// contract shared by the bash and Windows notifiers.
//
// Usage: node tests/omp-extension-harness.mjs <extension.js> [bash|windows]

import { pathToFileURL } from "node:url";
import { resolve, basename, join } from "node:path";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";

const [extensionPath, platform = "bash"] = process.argv.slice(2);
if (!extensionPath) {
  console.error("usage: node tests/omp-extension-harness.mjs <extension.js> [bash|windows]");
  process.exit(2);
}

// The extension reads this per event, so the harness can toggle events live.
const eventsDir = mkdtempSync(join(tmpdir(), "code-notify-omp-"));
const eventsFile = join(eventsDir, "events-omp");
process.env.CODE_NOTIFY_OMP_EVENTS_FILE = eventsFile;
const writeEvents = (content) => writeFileSync(eventsFile, content, "utf8");
const clearEvents = () => rmSync(eventsFile, { force: true });

const mod = await import(pathToFileURL(resolve(extensionPath)).href);
if (typeof mod.default !== "function") {
  throw new Error("extension has no default factory");
}

const handlers = Object.create(null);
let calls = [];
let throwNext = false;

const fakePi = {
  on(event, handler) {
    handlers[event] = handler;
  },
  async exec(cmd, args, opts) {
    if (throwNext) throw new Error("spawn ENOENT");
    calls.push({ cmd, args, opts });
  },
  logger: { debug() {} },
};

mod.default(fakePi);

for (const event of ["agent_end", "session_stop", "tool_approval_requested", "tool_call"]) {
  if (typeof handlers[event] !== "function") {
    throw new Error(`extension did not register ${event}`);
  }
}

const invoke = (event, payload, ctx) => handlers[event](payload, ctx);

const reset = () => {
  calls = [];
};

const expectCall = (wantTail, label) => {
  if (calls.length !== 1) {
    throw new Error(`${label}: expected 1 exec call, got ${calls.length}`);
  }

  const { cmd, args, opts } = calls[0];
  const tail = args.slice(-wantTail.length);
  if (JSON.stringify(tail) !== JSON.stringify(wantTail)) {
    throw new Error(`${label}: expected args ${JSON.stringify(wantTail)}, got ${JSON.stringify(args)}`);
  }

  if (opts?.cwd !== "/work/myrepo") {
    throw new Error(`${label}: expected cwd /work/myrepo, got ${opts?.cwd}`);
  }

  if (platform === "bash") {
    if (basename(cmd) !== "notifier.sh") {
      throw new Error(`${label}: expected notifier.sh, got ${cmd}`);
    }
    if (args.length !== wantTail.length) {
      throw new Error(`${label}: unexpected extra args ${JSON.stringify(args)}`);
    }
  } else if (platform === "windows") {
    if (!/(^|[\\/])(powershell|pwsh)(\.exe)?$/i.test(cmd)) {
      throw new Error(`${label}: expected powershell, got ${cmd}`);
    }
    const fileIndex = args.indexOf("-File");
    if (fileIndex < 0 || !/notify\.ps1$/i.test(args[fileIndex + 1] || "")) {
      throw new Error(`${label}: expected -File notify.ps1, got ${JSON.stringify(args)}`);
    }
  } else {
    throw new Error(`unknown platform: ${platform}`);
  }
};

const expectNoCall = (label) => {
  if (calls.length !== 0) {
    throw new Error(`${label}: expected no exec call, got ${JSON.stringify(calls)}`);
  }
};

const mainCtx = (overrides = {}) => ({
  hasUI: true,
  cwd: "/work/myrepo",
  agent: { kind: "main" },
  setTimeout: (fn) => {
    fn();
    return 0;
  },
  ...overrides,
});

const subCtx = (overrides = {}) =>
  mainCtx({ agent: { kind: "sub" }, ...overrides });

try {
  reset();
  await invoke("agent_end", { messages: [] }, mainCtx());
  expectNoCall("main agent_end waits for session_stop");

  reset();
  await invoke("session_stop", {}, mainCtx());
  expectCall(["omp", "agent_end", "stop"], "session_stop completion");

  reset();
  await invoke(
    "agent_end",
    { messages: [{ role: "assistant", stopReason: "error" }] },
    mainCtx(),
  );
  expectCall(["omp", "agent_end", "error"], "error completion");

  reset();
  await invoke(
    "agent_end",
    { messages: [{ role: "assistant", stopReason: "aborted", errorMessage: "Interrupted by user" }] },
    mainCtx(),
  );
  expectCall(["omp", "agent_end", "aborted"], "operator cancel");

  reset();
  await invoke("session_stop", {}, mainCtx());
  expectNoCall("cancel does not also report completion");

  // Rules interrupt the stream programmatically; that is not an operator cancel.
  reset();
  await invoke(
    "agent_end",
    { messages: [{ role: "assistant", stopReason: "aborted", errorMessage: "TTSR matched rule: no-grep-for-symbols" }] },
    mainCtx(),
  );
  expectNoCall("rule injection abort stays silent");

  reset();
  await invoke("session_stop", {}, mainCtx());
  expectCall(["omp", "agent_end", "stop"], "completion still reported after a rule abort");

  reset();
  await invoke("agent_end", { messages: [{ role: "assistant", stopReason: "aborted" }] }, mainCtx());
  expectNoCall("bare abort stays silent");

  reset();
  await invoke("agent_end", { messages: [] }, mainCtx({ hasUI: false }));
  expectNoCall("headless default");

  reset();
  await invoke("session_stop", {}, mainCtx({ hasUI: false }));
  expectNoCall("headless session_stop");

  process.env.OMP_NOTIFY_ALL = "1";
  reset();
  await invoke("session_stop", {}, mainCtx({ hasUI: false }));
  expectCall(["omp", "agent_end", "stop"], "headless with OMP_NOTIFY_ALL");
  delete process.env.OMP_NOTIFY_ALL;

  reset();
  await invoke("agent_end", { messages: [] }, subCtx());
  expectNoCall("subagent default");

  process.env.OMP_NOTIFY_ALL = "1";
  reset();
  await invoke("agent_end", { messages: [] }, subCtx());
  expectCall(["omp", "subagent_end"], "subagent with OMP_NOTIFY_ALL");
  delete process.env.OMP_NOTIFY_ALL;

  reset();
  await invoke("tool_approval_requested", {}, mainCtx());
  expectCall(["omp", "approval"], "approval request");

  reset();
  await invoke("tool_approval_requested", {}, mainCtx({ hasUI: false }));
  expectNoCall("headless approval");

  // omp's ask tool waits for an answer even under approvalMode: yolo.
  reset();
  await invoke("tool_call", { toolName: "ask" }, mainCtx());
  expectCall(["omp", "approval"], "ask tool question");

  reset();
  await invoke("tool_call", { toolName: "AskUserQuestion" }, mainCtx());
  expectCall(["omp", "approval"], "AskUserQuestion alias");

  reset();
  await invoke("tool_call", { toolName: "bash", input: {} }, mainCtx());
  expectNoCall("unrelated tool call");

  // A present file defines the enabled set exactly.
  writeEvents("error");
  reset();
  await invoke("agent_end", { messages: [] }, mainCtx());
  expectNoCall("stop disabled by events file");

  reset();
  await invoke("session_stop", {}, mainCtx());
  expectNoCall("session_stop respects the stop switch");

  reset();
  await invoke("agent_end", { messages: [{ role: "assistant", stopReason: "error" }] }, mainCtx());
  expectCall(["omp", "agent_end", "error"], "error enabled by events file");

  reset();
  await invoke("tool_approval_requested", {}, mainCtx());
  expectNoCall("approval disabled by events file");

  reset();
  await invoke("agent_end", { messages: [] }, subCtx());
  expectNoCall("subagent disabled by events file");

  writeEvents("stop|error|approval|subagent");
  reset();
  await invoke("agent_end", { messages: [] }, subCtx());
  expectCall(["omp", "subagent_end"], "subagent enabled by events file");

  // Unknown entries are ignored; an empty file means everything is off.
  writeEvents("bogus|approval");
  reset();
  await invoke("tool_approval_requested", {}, mainCtx());
  expectCall(["omp", "approval"], "unknown events ignored");

  writeEvents("");
  reset();
  await invoke("session_stop", {}, mainCtx());
  expectNoCall("empty events file disables stop");

  process.env.OMP_NOTIFY_ALL = "1";
  reset();
  await invoke("session_stop", {}, mainCtx({ hasUI: false }));
  expectNoCall("empty events file filters headless stop");
  delete process.env.OMP_NOTIFY_ALL;

  clearEvents();
  reset();
  await invoke("session_stop", {}, mainCtx());
  expectCall(["omp", "agent_end", "stop"], "defaults restored after removing the file");

  throwNext = true;
  reset();
  await invoke("session_stop", {}, mainCtx());
} finally {
  delete process.env.OMP_NOTIFY_ALL;
  delete process.env.CODE_NOTIFY_OMP_EVENTS_FILE;
  rmSync(eventsDir, { recursive: true, force: true });
}

console.log("HARNESS OK");
