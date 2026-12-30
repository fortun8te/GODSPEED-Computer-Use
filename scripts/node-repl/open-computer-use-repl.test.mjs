import assert from "node:assert/strict";
import test from "node:test";
import { EventEmitter } from "node:events";
import { PassThrough } from "node:stream";
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { JsonLinePeer, PersistentJavaScriptSession, WorkerJavaScriptSession, parseListApps, toolDefinitions, computerUseGuidance, virtualDisplayEnabled } from "./open-computer-use-repl.mjs";

function textResult(text, isError = false, image) {
  const content = [{ type: "text", text }];
  if (image) content.push({ type: "image", mimeType: image.mimeType, data: image.data });
  return { content, isError };
}

function mockNative() {
  const calls = [];
  const native = {
    calls,
    async request(method, params) {
      assert.equal(method, "tools/call");
      calls.push(params);
      switch (params.name) {
        case "list_apps": return textResult('[{"id":"com.example.Text","displayName":"Text"}]');
        case "get_app_state": return textResult(`state:${params.arguments.app}`, false, { mimeType: "image/png", data: Buffer.from([0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]).toString("base64") });
        case "click": return textResult("clicked");
        case "type_text": return params.arguments.text === "fail" ? textResult("typing failed", true) : textResult("typed");
        default: return textResult(params.name);
      }
    },
  };
  return native;
}

test("advertises only js and js_reset", () => {
  assert.deepEqual(toolDefinitions().map(tool => tool.name), ["js", "js_reset"]);
  assert.deepEqual(toolDefinitions()[0].inputSchema.required, ["code"]);
  assert.equal(toolDefinitions()[0].inputSchema.properties.timeout_ms.maximum, 300_000);
});

test("the REPL routes clipboard operations to the same native peer as browser actions", async () => {
  const native = mockNative();
  const session = new PersistentJavaScriptSession({ native });
  const result = await session.run(`
    await cua.clipboard("write", "fixture text");
    await cua.browser("paste", { tab_id: 7, label: "Editor" }, { emit: false });
    await cua.clipboard("clear");
  `);
  assert.equal(result.isError, false);
  assert.deepEqual(native.calls, [
    { name: "clipboard", arguments: { action: "write", text: "fixture text" } },
    { name: "browser", arguments: { action: "paste", tab_id: 7, label: "Editor" } },
    { name: "clipboard", arguments: { action: "clear" } },
  ]);
});

test("REPL forwards strict background requests and preserves the native refusal code", async () => {
  const calls = [];
  const native = { async request(method, params) {
    assert.equal(method, "tools/call");
    calls.push(params);
    return { ...textResult("Approval is required.", true), _meta: { "godspeed/error_code": "APPROVAL_REQUIRED" } };
  } };
  const session = new PersistentJavaScriptSession({ native });
  const result = await session.run(`
    try {
      const app = await cua.getApp("com.example.Text", { initialState: false });
      await app.click(1, { strictBackground: true });
    } catch (error) {
      nodeRepl.write(error.code);
    }
    const batch = await cua.batch([{ tool: "press_key", key: "Return" }], { strictBackground: true, emit: false });
    nodeRepl.write(batch.errorCode);
    const web = await cua.browser("read", { tab_id: 4 }, { strictBackground: true, emit: false });
    nodeRepl.write(web.errorCode);
  `);
  assert.equal(result.isError, false);
  assert.deepEqual(calls.map(({ name, arguments: args }) => [name, args.strict_background]), [
    ["click", true], ["batch", true], ["browser", true],
  ]);
  assert.equal(result.content.filter(item => item.text === "APPROVAL_REQUIRED").length, 3);
});

test("normalizes native app-list text across macOS, Linux, and Windows", () => {
  assert.deepEqual(parseListApps([
    "TextEdit — com.apple.TextEdit [frontmost, running, last-used=2026-09-22, uses=42]",
    "Google Chrome — com.google.Chrome [last-used=2026-09-21, uses=7]",
  ].join("\n")), [
    { id: "com.apple.TextEdit", displayName: "TextEdit", isRunning: true, lastUsedDate: "2026-09-22", useCount: 42 },
    { id: "com.google.Chrome", displayName: "Google Chrome", lastUsedDate: "2026-09-21", useCount: 7 },
  ]);
  assert.deepEqual(parseListApps("gedit -- gedit [running, pid=42, window=Draft, notes]"), [
    { id: "gedit", displayName: "gedit", isRunning: true },
  ]);
  assert.deepEqual(parseListApps("No running top-level apps are visible to this Linux runtime."), []);
});

test("cua.listApps returns structured apps for the native text protocol", async () => {
  const native = mockNative();
  native.request = async (method, params) => {
    assert.equal(method, "tools/call");
    native.calls.push(params);
    return textResult("TextEdit — com.apple.TextEdit [running, last-used=2026-09-22, uses=4]");
  };
  const session = new PersistentJavaScriptSession({ native });
  const result = await session.run(`
    var apps = await cua.listApps({ emit: false });
    nodeRepl.write(JSON.stringify(apps));
  `);
  assert.equal(result.isError, false);
  assert.deepEqual(JSON.parse(result.content.at(-1).text), [
    { id: "com.apple.TextEdit", displayName: "TextEdit", isRunning: true, lastUsedDate: "2026-09-22", useCount: 4 },
  ]);
});

test("top-level await and lexical bindings persist until reset", async () => {
  const session = new PersistentJavaScriptSession({ native: mockNative() });
  let result = await session.run("var answer = await Promise.resolve(41); nodeRepl.write(answer);");
  assert.equal(result.isError, false);
  assert.equal(result.content.at(-1).text, "41");
  result = await session.run("answer += 1; nodeRepl.write(answer);");
  assert.equal(result.content.at(-1).text, "42");
  session.reset();
  result = await session.run("nodeRepl.write(typeof answer);");
  assert.equal(result.content.at(-1).text, "undefined");
});

test("return values are not implicitly serialized into MCP output", async () => {
  const session = new PersistentJavaScriptSession({ native: mockNative() });
  const result = await session.run("({ huge: 'intermediate-only' })");
  assert.equal(result.isError, false);
  assert.equal(result.content.at(-1).text, "(no output)");
});

test("app-bound API composes actions and state in one js call", async () => {
  const native = mockNative();
  const session = new PersistentJavaScriptSession({ native });
  const result = await session.run(`
    var app = await cua.getApp("Text");
    await app.click(7, { clickMethod: "accessibility" });
    await app.typeText("hello");
    await app.getAXState();
  `);
  assert.equal(result.isError, false);
  assert.deepEqual(native.calls.map(call => call.name), ["get_app_state", "click", "type_text", "get_app_state"]);
  assert.equal(native.calls[1].arguments.element_index, 7);
  assert.equal(native.calls[1].arguments.click_method, "accessibility");
  assert.ok(result.content.some(item => item.type === "text" && item.text === "state:Text"));
});

test("routes exact native refs and preserves typed errors", async t => {
  const calls = [];
  const native = {
    async request(method, params) {
      assert.equal(method, "tools/call");
      calls.push(params);
      if (params.arguments.ref === "expired") {
        return { ...textResult("Read the intended window again.", true), _meta: { "godspeed/error_code": "STALE_REF" } };
      }
      return textResult(params.name);
    },
  };
  const session = new PersistentJavaScriptSession({ native });
  t.after(() => session.close?.());
  const result = await session.run(`
    var refApp = await cua.getApp("Text", { initialState: false });
    await refApp.getAXState({ includeRefs: true, windowId: 17, emit: false });
    await refApp.click({ ref: "current" }, { windowId: 17 });
    await refApp.hover({ ref: "current" });
    await refApp.scroll({ ref: "current" }, "down", 2);
    await refApp.performSecondaryAction({ ref: "current" }, "AXShowMenu");
    await refApp.setValue({ ref: "current" }, "Example");
    await refApp.selectText({ ref: "current" }, "Example");
    try { await refApp.click({ ref: "expired" }); }
    catch (error) { nodeRepl.write(error.code); }
  `);
  assert.equal(result.isError, false, result.content.at(-1)?.text);
  assert.equal(result.content.at(-1).text, "STALE_REF");
  assert.deepEqual(calls, [
    { name: "get_app_state", arguments: { app: "Text", include_screenshot: false, include_refs: true, window_id: 17 } },
    { name: "click", arguments: { app: "Text", ref: "current", window_id: 17 } },
    { name: "hover", arguments: { app: "Text", ref: "current" } },
    { name: "scroll", arguments: { app: "Text", ref: "current", direction: "down", pages: 2 } },
    { name: "perform_secondary_action", arguments: { app: "Text", ref: "current", action: "AXShowMenu" } },
    { name: "set_value", arguments: { app: "Text", ref: "current", value: "Example" } },
    { name: "select_text", arguments: { app: "Text", ref: "current", text: "Example", prefix: undefined, suffix: undefined, selection: undefined } },
    { name: "click", arguments: { app: "Text", ref: "expired" } },
  ]);

  for (const code of [
    'await refApp.click({ ref: "current", element_index: 3 })',
    'await refApp.getAXState({ includeRefs: true, includeAX: false })',
  ]) {
    const refused = await session.run(code);
    assert.equal(refused.isError, true);
  }
  assert.equal(calls.length, 8);
});

for (const Session of [PersistentJavaScriptSession, WorkerJavaScriptSession]) {
  test(`${Session.name}: AX state skips the screenshot unless explicitly requested`, async t => {
    const native = mockNative();
    const session = new Session({ native });
    t.after(() => session.close?.());
    const result = await session.run(`
      var selectiveApp = await cua.getApp("Text", { initialState: false });
      await selectiveApp.getScreenshot({ includeAX: false, emit: false });
      await selectiveApp.getAXState({ includeScreenshot: false, emit: false });
      await selectiveApp.getScreenshot({ emit: false });
      await selectiveApp.getAXState({ emit: false });
      await selectiveApp.getAXState({ includeScreenshot: true, emit: false });
    `);
    assert.equal(result.isError, false);
    assert.deepEqual(native.calls.map(call => call.arguments), [
      { app: "Text", include_ax: false, text_limit: 1 },
      { app: "Text", include_screenshot: false },
      { app: "Text", text_limit: 1 },
      { app: "Text", include_screenshot: false },
      { app: "Text", include_screenshot: true },
    ]);
    const count = native.calls.length;
    for (const code of [
      'await selectiveApp.getScreenshot({ includeAX: "false" })',
      'await selectiveApp.getAXState({ includeScreenshot: null })',
    ]) {
      const invalid = await session.run(code);
      assert.equal(invalid.isError, true);
      assert.match(invalid.content.at(-1).text, /must be a boolean/);
    }
    assert.equal(native.calls.length, count);
    const empty = await session.run('await selectiveApp.getAXStateAndScreenshot({ includeAX: false, includeScreenshot: false })');
    assert.equal(empty.isError, true);
    assert.match(empty.content.at(-1).text, /At least one/);
    assert.equal(native.calls.length, count);
  });
}

test("app-bound API forwards explicitly enabled background-operation options", async t => {
  const previous = process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED;
  process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED = "true";
  t.after(() => {
    if (previous === undefined) delete process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED;
    else process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED = previous;
  });
  if (process.platform !== "darwin") { t.skip("virtual displays are macOS-only"); return; }
  const native = mockNative();
  const session = new PersistentJavaScriptSession({ native });
  const result = await session.run(`
    var backgroundApp = await cua.getApp("Text");
    await backgroundApp.getAXState({ emit: false, textLimit: "max", maxTreeNodes: 42, maxTreeDepth: 7, windowPlacement: "agent_display", settleMs: 300 });
    await backgroundApp.getScreenshot({ emit: false, windowPlacement: "keep" });
    await backgroundApp.getAXStateAndScreenshot({ emit: false, windowPlacement: "restore" });
    await backgroundApp.typeText("hello", { keyMethod: "sky_key" });
    await backgroundApp.pressKey("cmd+a", { keyMethod: "sky_key" });
    await backgroundApp.pressKey("ctrl+a", { keyMethod: "global" });
  `);

  assert.equal(result.isError, false);
  assert.deepEqual(native.calls[1], {
    name: "get_app_state",
    arguments: {
      app: "Text",
      include_screenshot: false,
      text_limit: "max",
      max_tree_nodes: 42,
      max_tree_depth: 7,
      window_placement: "agent_display",
      settle_ms: 300,
    },
  });
  assert.deepEqual(native.calls[2], {
    name: "get_app_state",
    arguments: { app: "Text", window_placement: "keep", text_limit: 1 },
  });
  assert.deepEqual(native.calls[3], {
    name: "get_app_state",
    arguments: { app: "Text", window_placement: "restore" },
  });
  assert.deepEqual(native.calls[4], {
    name: "type_text",
    arguments: { app: "Text", text: "hello", key_method: "sky_key" },
  });
  assert.deepEqual(native.calls[5], {
    name: "press_key",
    arguments: { app: "Text", key: "cmd+a", key_method: "sky_key" },
  });
  assert.deepEqual(native.calls[6], {
    name: "press_key",
    arguments: { app: "Text", key: "ctrl+a", key_method: "global" },
  });
});

test("tool errors are catchable in JavaScript", async () => {
  const session = new PersistentJavaScriptSession({ native: mockNative() });
  const result = await session.run(`
    var badApp = await cua.getApp("Text");
    try { await badApp.typeText("fail"); } catch (error) { nodeRepl.write("caught: " + error.message); }
  `);
  assert.equal(result.isError, false);
  assert.equal(result.content.at(-1).text, "caught: typing failed");
});

test("thrown errors settle the call and keep bindings", async () => {
  const session = new PersistentJavaScriptSession({ native: mockNative() });
  await session.run("var kept = 1;");
  let result = await session.run("nodeRepl.write('before'); null[1];", 1000);
  assert.equal(result.isError, true);
  assert.match(result.content.at(-1).text, /^Error: Cannot read properties of null/);
  result = await session.run("await 1; throw new Error('after await');", 1000);
  assert.equal(result.isError, true);
  assert.equal(result.content.at(-1).text, "Error: after await");
  result = await session.run("nodeRepl.write(kept);");
  assert.equal(result.content.at(-1).text, "1");
});

for (const Session of [PersistentJavaScriptSession, WorkerJavaScriptSession]) {
  test(`${Session.name}: a late throw from a finished call does not reach the next call`, async () => {
    const session = new Session({ native: mockNative() });
    try {
      let result = await session.run(`var kept = 1; setTimeout(() => { throw new Error("late"); }, 20);
        setTimeout(() => nodeRepl.write("late write"), 20);`, 1000);
      assert.equal(result.isError, false);
      result = await session.run(`await new Promise(resolve => setTimeout(resolve, 100)); nodeRepl.write("next " + kept);`, 1000);
      assert.deepEqual(result, { content: [{ type: "text", text: "next 1" }], isError: false });
      result = await session.run(`nodeRepl.write("after");`, 1000);
      assert.deepEqual(result, { content: [{ type: "text", text: "after" }], isError: false });
    } finally {
      await session.close?.();
    }
  });
}

test("screenshots emit binary image content", async () => {
  const session = new PersistentJavaScriptSession({ native: mockNative() });
  const result = await session.run(`
    var imageApp = await cua.getApp("Text");
    var imageBytes = await imageApp.getScreenshot();
    nodeRepl.write(imageBytes.length);
  `);
  assert.equal(result.isError, false);
  assert.ok(result.content.some(item => item.type === "image" && item.mimeType === "image/png"));
  assert.equal(result.content.at(-1).text, "8");
});

test("JsonLinePeer initializes and correlates native MCP responses", async () => {
  const child = new EventEmitter();
  child.stdout = new PassThrough(); child.stderr = new PassThrough(); child.stdin = new PassThrough();
  child.kill = () => {};
  let input = "";
  child.stdin.setEncoding("utf8");
  child.stdin.on("data", chunk => {
    input += chunk;
    for (;;) {
      const newline = input.indexOf("\n"); if (newline < 0) break;
      const request = JSON.parse(input.slice(0, newline)); input = input.slice(newline + 1);
      if (request.id !== undefined) child.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id: request.id, result: request.method === "initialize" ? { ok: true } : { content: [] } })}\n`);
    }
  });
  const peer = new JsonLinePeer({ child });
  assert.deepEqual(await peer.initialize(), { ok: true });
  assert.deepEqual(await peer.request("tools/call", { name: "list_apps" }), { content: [] });
  peer.closed = true;
});

test("worker session terminates CPU-bound code and recovers with a fresh kernel", async () => {
  const session = new WorkerJavaScriptSession({ native: mockNative() });
  let result = await session.run("while (true) {}", 100);
  assert.equal(result.isError, true);
  assert.match(result.content[0].text, /timed out/);
  result = await session.run("nodeRepl.write(21 * 2);", 5_000);
  assert.equal(result.isError, false);
  assert.equal(result.content.at(-1).text, "42");
  await session.close();
});

test("worker session returns a structured error for invalid source input", async () => {
  const session = new WorkerJavaScriptSession({ native: mockNative() });
  const result = await session.run(undefined, 5_000);
  assert.equal(result.isError, true);
  assert.match(result.content[0].text, /non-empty JavaScript source/);
  const recovered = await session.run("nodeRepl.write('ready');", 5_000);
  assert.equal(recovered.isError, false);
  assert.equal(recovered.content.at(-1).text, "ready");
  await session.close();
});

test("worker session serializes concurrent callers", async () => {
  const session = new WorkerJavaScriptSession({ native: mockNative() });
  const first = session.run("await new Promise(resolve => setTimeout(resolve, 40)); var order = ['first']; nodeRepl.write(order.join(','));", 5_000);
  const second = session.run("order.push('second'); nodeRepl.write(order.join(','));", 5_000);
  assert.equal((await first).content.at(-1).text, "first");
  assert.equal((await second).content.at(-1).text, "first,second");
  await session.close();
});

test("native session end rejects pending work and initializes a fresh child without replay", async () => {
  const source = `
    let buffer = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', chunk => {
      buffer += chunk;
      for (;;) {
        const end = buffer.indexOf('\\n'); if (end < 0) break;
        const request = JSON.parse(buffer.slice(0, end)); buffer = buffer.slice(end + 1);
        if (request.id === undefined || request.method === 'stall') continue;
        process.stdout.write(JSON.stringify({jsonrpc:'2.0', id:request.id, result:{pid:process.pid}}) + '\\n');
      }
    });
  `;
  const peer = new JsonLinePeer({ command: process.execPath, args: ["--input-type=module", "-e", source] });
  try {
    const first = await peer.initialize();
    const old = peer.child;
    const pending = peer.request("stall", {}, 5_000);
    const rejected = assert.rejects(pending, /session ended/);
    peer.endSession();
    await rejected;
    const next = await peer.request("ping", {}, 5_000);
    assert.notEqual(next.pid, first.pid);
    old.emit("exit", 1, null);
    assert.equal(peer.closed, false);
    await assert.rejects(peer.request("stall", {}, 20), /timed out/);
    assert.equal(peer.closed, true);
    const recovered = await peer.request("ping", {}, 5_000);
    assert.notEqual(recovered.pid, next.pid);
  } finally { peer.close(); }
});

test("worker reset and timeout end the native GUI lease", async () => {
  const native = mockNative();
  let ended = 0;
  native.endSession = () => { ended += 1; };
  const session = new WorkerJavaScriptSession({ native });
  try {
    await session.reset();
    assert.equal(ended, 1);
    const result = await session.run("while (true) {}", 100);
    assert.equal(result.isError, true);
    assert.equal(ended, 2);
  } finally { await session.close(); }
});


test("reset drops old worker native requests before a replacement kernel starts", async () => {
  const native = mockNative();
  const session = new WorkerJavaScriptSession({ native });
  try {
    const old = session.worker;
    const resetting = session.reset();
    old.emit("message", { type: "native_request", id: 1, method: "tools/call", params: { name: "click", arguments: {} } });
    await resetting;
    assert.equal(native.calls.length, 0);
    old.emit("message", { type: "native_request", id: 2, method: "tools/call", params: { name: "click", arguments: {} } });
    assert.equal(native.calls.length, 0);
  } finally { await session.close(); }
});

test("a timed out turn drops queued actions and the next turn can send input", async t => {
  const native = mockNative();
  const request = native.request;
  let release;
  native.request = async (method, params, timeoutMs) => {
    if (params.name !== "click") return request(method, params);
    assert.ok(timeoutMs > 0 && timeoutMs < 600);
    native.calls.push(params);
    return new Promise(resolve => { release = resolve; });
  };
  native.endSession = () => release?.(textResult("interrupted", true));
  const session = new WorkerJavaScriptSession({ native });
  t.after(() => session.close());
  assert.equal((await session.run("nodeRepl.write('ready');", 5_000)).isError, false);
  const expired = await session.run(`
    var target = await cua.getApp('com.example.Text', { initialState: false });
    await Promise.all([target.click(1), target.click(2)]);
  `, 600);
  assert.match(expired.content.at(-1).text, /execution timed out/);
  assert.deepEqual(native.calls.map(call => call.arguments.element_index), [1]);
  const next = await session.run("var nextApp = await cua.getApp('com.example.Text', { initialState: false }); await nextApp.typeText('ready');", 5_000);
  assert.equal(next.isError, false);
  assert.deepEqual(native.calls.map(call => call.name), ["click", "type_text"]);
});

test("lightweight app binding queries and acts across persistent JS calls without a snapshot", async () => {
  const native = mockNative();
  const request = native.request;
  native.request = async (method, params) => {
    if (params.name !== "query") return request(method, params);
    native.calls.push(params);
    return textResult(JSON.stringify({ matches: [{ index: 1000001, title: "Send" }], truncated: false, stop_reason: "complete", visited_nodes: 3, window_id: 12 }));
  };
  const session = new PersistentJavaScriptSession({ native });
  let result = await session.run(`var queriedApp = await cua.getApp("Text", { initialState: false }); var found = await queriedApp.query({ text: "Send", role: "button", exact: true, maxNodes: 50, windowId: 12 }); nodeRepl.write(found);`);
  assert.equal(result.isError, false, result.content.at(-1).text);
  assert.deepEqual(native.calls.map(c => c.name), ["query"]);
  assert.deepEqual(native.calls[0].arguments, { app: "Text", text: "Send", role: "button", exact: true, limit: undefined, max_nodes: 50, window_id: 12 });
  result = await session.run(`await queriedApp.click(found.matches[0].index);`);
  assert.equal(result.isError, false);
  assert.equal(native.calls.at(-1).arguments.element_index, 1000001);
  assert.equal(native.calls.some(c => c.name === "get_app_state"), false);
});

test("query rejects invalid options and preserves native errors", async () => {
  const native = mockNative(), session = new PersistentJavaScriptSession({ native });
  await session.run(`var queriedApp = await cua.getApp("Text", { initialState: false });`);
  for (const options of [`{}`, `{text: "Send", windowId: -1}`, `{text: "Send", windowId: 4294967296}`, `{text: "Send", exact: 1}`, `{text: 3}`, `{role: "button", maxNodes: 1.5}`, `{text: "Send", typo: true}`]) {
    const result = await session.run(`await queriedApp.query(${options});`);
    assert.equal(result.isError, true, options);
  }
  assert.equal(native.calls.length, 0);
  native.request = async () => textResult("query is unavailable on this platform", true);
  const result = await session.run(`await queriedApp.query({text: "Send"});`);
  assert.equal(result.isError, true);
  assert.match(result.content.at(-1).text, /unavailable on this platform/);
});

test("query returns truncation metadata and rejects malformed native responses", async () => {
  const native = mockNative(), session = new PersistentJavaScriptSession({ native });
  native.request = async () => textResult(JSON.stringify({ matches: [], truncated: true, stop_reason: "timeout" }));
  const result = await session.run(`var queriedApp = await cua.getApp("Text", { initialState: false }); nodeRepl.write(JSON.stringify(await queriedApp.query({role: "button"})));`);
  assert.equal(result.isError, false);
  assert.equal(JSON.parse(result.content.at(-1).text).stop_reason, "timeout");
  native.request = async () => textResult("[]");
  const bad = await session.run(`await queriedApp.query({role: "button"});`);
  assert.equal(bad.isError, true);
  assert.match(bad.content.at(-1).text, /Invalid query response/);
});


for (const Session of [PersistentJavaScriptSession, WorkerJavaScriptSession]) {
  test(`${Session.name}: selectText forwards all selection modes without a snapshot`, async t => {
    const native = mockNative(), session = new Session({ native });
    t.after(() => session.close?.());
    let result = await session.run(`var selectionApp = await cua.getApp("Text", { initialState: false }); await selectionApp.selectText(1000001, "中文🙂", {prefix: "before ", suffix: " after"});`);
    assert.equal(result.isError, false, result.content.at(-1).text);
    assert.deepEqual(native.calls[0], { name: "select_text", arguments: { app: "Text", element_index: 1000001, text: "中文🙂", prefix: "before ", suffix: " after", selection: undefined } });
    for (const mode of ["text", "cursor_before", "cursor_after"]) {
      result = await session.run(`await selectionApp.selectText("5", "target", {selection: "${mode}"});`);
      assert.equal(result.isError, false, result.content.at(-1).text);
      assert.equal(native.calls.at(-1).arguments.selection, mode);
    }
    assert.equal(native.calls.some(call => call.name === "get_app_state"), false);
  });

  test(`${Session.name}: selectText rejects invalid inputs before native calls`, async t => {
    const native = mockNative(), session = new Session({ native });
    t.after(() => session.close?.());
    await session.run(`var selectionApp = await cua.getApp("Text", { initialState: false });`);
    for (const args of [`-1,"x"`, `1.5,"x"`, `true,"x"`, `"bad","x"`, `[],"x"`, `0,""`, `0,3`, `0,"x",null`, `0,"x",[]`, `0,"x",{prefix:2}`, `0,"x",{suffix:null}`, `0,"x",{selection:"after"}`, `0,"x",{selection:""}`, `0,"x",{typo:true}`]) {
      const result = await session.run(`await selectionApp.selectText(${args});`);
      assert.equal(result.isError, true, args);
    }
    assert.equal(native.calls.length, 0);
  });

  test(`${Session.name}: selectText preserves native verification and platform failures`, async t => {
    const native = mockNative(), session = new Session({ native });
    t.after(() => session.close?.());
    await session.run(`var selectionApp = await cua.getApp("Text", { initialState: false });`);
    for (const message of ["select_text could not verify the requested range", 'unsupportedTool("select_text")']) {
      native.request = async () => textResult(message, true);
      const result = await session.run(`await selectionApp.selectText(0,"target");`);
      assert.equal(result.isError, true);
      assert.ok(result.content.at(-1).text.includes(message), result.content.at(-1).text);
    }
  });
}


test("virtual display guidance follows explicit host configuration", () => {
  const env = { OPEN_COMPUTER_USE_CONFIG_FILE: "/nonexistent/ocu-test-config.json" };
  assert.equal(virtualDisplayEnabled(env, "darwin"), false);
  assert.doesNotMatch(computerUseGuidance(env, "darwin"), /windowPlacement/);
  const enabled = { ...env, OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED: "true" };
  assert.match(computerUseGuidance(enabled, "darwin"), /windowPlacement/);
  assert.equal(virtualDisplayEnabled({ ...enabled, OPEN_COMPUTER_USE_CONFIG_FILE: "relative" }, "darwin"), true);
  assert.equal(virtualDisplayEnabled({ ...enabled, OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED: "1" }, "darwin"), false);
  assert.doesNotMatch(computerUseGuidance(enabled, "linux"), /windowPlacement/);
  assert.doesNotMatch(computerUseGuidance(enabled, "win32"), /windowPlacement/);
});

test("disabled virtual displays reject stale JS options before native dispatch", async t => {
  const previous = process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED;
  process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED = "false";
  t.after(() => {
    if (previous === undefined) delete process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED;
    else process.env.OPEN_COMPUTER_USE_VIRTUAL_DISPLAY_ENABLED = previous;
  });
  const native = mockNative();
  const session = new PersistentJavaScriptSession({ native });
  const result = await session.run(`
    var app = await cua.getApp("Text", { initialState: false });
    await app.getAXState({ windowPlacement: "agent_display" });
  `);
  assert.equal(result.isError, true);
  assert.match(result.content.at(-1).text, /disabled by virtualDisplay.enabled/);
  assert.equal(native.calls.length, 0);
  const restored = await session.run('await app.getAXState({ windowPlacement: "restore", emit: false });');
  assert.equal(restored.isError, false);
  assert.equal(native.calls.at(-1).arguments.window_placement, "restore");
});
for (const Session of [PersistentJavaScriptSession, WorkerJavaScriptSession]) {
  test(`${Session.name}: pressMenu forwards the path without a snapshot and preserves native errors`, async t => {
    const native = mockNative(), session = new Session({ native });
    t.after(() => session.close?.());
    let result = await session.run(`var menuApp = await cua.getApp("Text", { initialState: false }); await menuApp.pressMenu("Format > Font > Show Fonts");`);
    assert.equal(result.isError, false, result.content.at(-1).text);
    assert.deepEqual(native.calls, [{ name: "press_menu", arguments: { app: "Text", path: "Format > Font > Show Fonts" } }]);
    for (const args of [``, `""`, `"  "`, `["File", "Save"]`]) {
      result = await session.run(`await menuApp.pressMenu(${args});`);
      assert.equal(result.isError, true, args);
    }
    assert.equal(native.calls.length, 1);
    native.request = async () => textResult("No menu item 'Nope' in File. Items: New, Open…", true);
    result = await session.run(`await menuApp.pressMenu("File > Nope");`);
    assert.equal(result.isError, true);
    assert.match(result.content.at(-1).text, /Items: New, Open…/);
  });
}

test("startup guidance stays brief and the full API remains available on demand", async () => {
  const session = new PersistentJavaScriptSession({ native: mockNative() });
  const first = await session.run('await cua.getApp("Text", { initialState: false });');
  const brief = first.content.find(item => item._meta?.id === "cua.core")?.text;
  assert.ok(brief?.includes("cua.rewriteDocumentation()"));
  assert.ok(Buffer.byteLength(brief) < Buffer.byteLength(computerUseGuidance()) / 3);
  const again = await session.run('await cua.getApp("Text", { initialState: false });');
  assert.ok(!again.content.some(item => item._meta?.id === "cua.core"));
  const requested = await session.run("await cua.rewriteDocumentation();");
  assert.equal(requested.content.find(item => item._meta?.id === "cua.core")?.text, computerUseGuidance());
});

for (const Session of [PersistentJavaScriptSession, WorkerJavaScriptSession]) {
  test(`${Session.name} keeps its bindings when a script reports that something else timed out`, async t => {
    const session = new Session({ native: mockNative() });
    t.after(() => session.close?.());
    await session.run("var kept = 7;", 5_000);
    const failed = await session.run("throw new Error('waiting for the page timed out');", 5_000);
    assert.equal(failed.isError, true);
    const after = await session.run("nodeRepl.write(kept);", 5_000);
    assert.equal(after.content.at(-1).text, "7");
  });
}

for (const code of [0, 3]) {
  test(`a script that ends its own kernel with code ${code} gets an answer and the next call works`, async t => {
    const native = mockNative();
    let ended = 0;
    native.endSession = () => { ended += 1; };
    const session = new WorkerJavaScriptSession({ native });
    t.after(() => session.close());
    const died = await session.run(`(await import("node:process")).default.exit(${code});`, 5_000);
    assert.equal(died.isError, true);
    assert.match(died.content.at(-1).text, new RegExp(`exited with code ${code}`));
    assert.equal(ended, 1);
    const next = await session.run("nodeRepl.write('back');", 5_000);
    assert.equal(next.content.at(-1).text, "back");
  });
}

// The whole server against a stand-in driver that writes every line it reads to a file.
function startServer(t) {
  const folder = mkdtempSync(path.join(tmpdir(), "ocu-repl-"));
  const log = path.join(folder, "driver.log");
  const driver = `
    const fs = require("node:fs"); let buffer = "";
    process.stdin.setEncoding("utf8"); process.stdin.on("data", chunk => { buffer += chunk;
      for (;;) { const end = buffer.indexOf("\\n"); if (end < 0) break;
        const request = JSON.parse(buffer.slice(0, end)); buffer = buffer.slice(end + 1);
        fs.appendFileSync(process.argv[1], (request.params?.name ?? request.method) + "\\n");
        if (request.id !== undefined) process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: request.id, result: { content: [{ type: "text", text: "ok" }] } }) + "\\n"); } });`;
  const child = spawn(process.execPath, [fileURLToPath(new URL("./open-computer-use-repl.mjs", import.meta.url)), "--", process.execPath, "-e", driver, log], { stdio: ["pipe", "pipe", "inherit"] });
  t.after(() => { child.kill("SIGKILL"); rmSync(folder, { recursive: true, force: true }); });
  const replies = [], watchers = new Set();
  let buffer = "";
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", chunk => {
    buffer += chunk;
    for (;;) {
      const end = buffer.indexOf("\n"); if (end < 0) break;
      replies.push(JSON.parse(buffer.slice(0, end))); buffer = buffer.slice(end + 1);
      for (const watcher of [...watchers]) watcher();
    }
  });
  return {
    replies,
    seen: () => readFileSync(log, "utf8").split("\n"),
    send: message => child.stdin.write(`${typeof message === "string" ? message : JSON.stringify({ jsonrpc: "2.0", ...message })}\n`),
    js: (id, code) => ({ id, method: "tools/call", params: { name: "js", arguments: { code, timeout_ms: 20_000 } } }),
    answer: id => new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`no answer to ${id}`)), 6_000);
      const look = () => {
        const found = replies.find(reply => reply.id === id);
        if (found) { clearTimeout(timer); watchers.delete(look); resolve(found); }
      };
      watchers.add(look); look();
    }),
  };
}

const LOOP = "var app = cua.app('Text'); for (;;) { await app.typeText('x'); await new Promise(resolve => setTimeout(resolve, 10)); }";

test("the end of a turn stops the running script and drops the calls behind it", async t => {
  const server = startServer(t);
  server.send(server.js(1, "nodeRepl.write('ready');"));
  await server.answer(1);
  server.send(server.js(2, LOOP));
  server.send(server.js(3, "await cua.app('Text').click(5);"));
  while (!server.seen().includes("type_text")) await new Promise(resolve => setTimeout(resolve, 20));
  server.send({ method: "notifications/turn-ended" });
  assert.match((await server.answer(2)).result.content.at(-1).text, /The turn ended; session reset/);
  assert.match((await server.answer(3)).result.content.at(-1).text, /before this call started/);
  server.send(server.js(4, "nodeRepl.write('fresh');"));
  assert.equal((await server.answer(4)).result.content.at(-1).text, "fresh");
  assert.equal(server.seen().includes("click"), false);
});

test("a cancelled call stops, gets no answer, and leaves the next call working", async t => {
  const server = startServer(t);
  server.send(server.js(1, LOOP));
  server.send(server.js(2, "await cua.app('Text').click(5);"));
  server.send(server.js(3, "nodeRepl.write('fresh');"));
  while (!server.replies.length && !server.started) {
    try { server.started = server.seen().includes("type_text"); } catch {}
    await new Promise(resolve => setTimeout(resolve, 20));
  }
  server.send({ method: "notifications/cancelled", params: { requestId: 2 } });
  server.send({ method: "notifications/cancelled", params: { requestId: 1 } });
  assert.equal((await server.answer(3)).result.content.at(-1).text, "fresh");
  assert.deepEqual(server.replies.map(reply => reply.id), [3]);
  assert.equal(server.seen().includes("click"), false);
});

test("the server answers a line that is not a request object", async t => {
  const server = startServer(t);
  server.send("null");
  assert.equal((await server.answer(null)).error.code, -32600);
});
