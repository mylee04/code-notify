#!/usr/bin/env node
// Loads a generated omp extension under a fake pi API and asserts the runtime
// contract shared by the bash and Windows notifiers.
//
// Usage: node tests/omp-extension-harness.mjs <extension.js> [bash|windows]

import { pathToFileURL } from "node:url";
import { resolve, basename } from "node:path";

const [extensionPath, platform = "bash"] = process.argv.slice(2);
if (!extensionPath) {
  console.error("usage: node tests/omp-extension-harness.mjs <extension.js> [bash|windows]");
  process.exit(2);
}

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

for (const event of ["agent_end", "tool_approval_requested"]) {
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
  ...overrides,
});

const subCtx = (overrides = {}) =>
  mainCtx({ agent: { kind: "sub" }, ...overrides });

try {
  reset();
  await invoke("agent_end", { messages: [] }, mainCtx());
  expectCall(["omp", "agent_end", "stop"], "normal completion");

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
    { messages: [{ role: "assistant", stopReason: "aborted" }] },
    mainCtx(),
  );
  expectCall(["omp", "agent_end", "aborted"], "aborted completion");

  reset();
  await invoke("agent_end", { messages: [] }, mainCtx({ hasUI: false }));
  expectNoCall("headless default");

  process.env.OMP_NOTIFY_ALL = "1";
  reset();
  await invoke("agent_end", { messages: [] }, mainCtx({ hasUI: false }));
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

  throwNext = true;
  reset();
  await invoke("agent_end", { messages: [] }, mainCtx());
} finally {
  delete process.env.OMP_NOTIFY_ALL;
}

console.log("HARNESS OK");
