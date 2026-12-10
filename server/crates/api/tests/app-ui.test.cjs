const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const page = readFileSync(join(__dirname, "../src/routes/app.html"), "utf8");
const script = page.match(/<script>([\s\S]*?)<\/script>/)[1];

function app() {
  const elements = new Map();
  const document = {
    activeElement: { id: "task-options-a" },
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, {
        id, checked: false, textContent: "", addEventListener() {}, setAttribute() {}, focus() {},
      });
      return elements.get(id);
    },
    querySelectorAll: () => [],
    addEventListener() {},
  };
  const context = vm.createContext({ document, console });
  // Keep the real page logic, but do not prompt for credentials or start network requests.
  vm.runInContext(script.slice(0, script.indexOf('act(null).then(')), context);
  vm.runInContext("render = () => {};", context);
  return {
    run: (code) => vm.runInContext(code, context),
    set: (key, value) => { context[key] = value; },
    element: (id) => document.getElementById(id),
  };
}

function item(id, extra = {}) {
  return {
    id, list_id: "inbox", section_id: null, sort_order: 0,
    created_at: "2026-12-10T00:00:00Z", completed_at: null,
    due_at: null, remind_at: null, ...extra,
  };
}

function seed(ui, items) {
  ui.set("fixture", {
    lists: [
      { id: "inbox", name: "Inbox", sort_order: 0, created_at: "2026-12-09T00:00:00Z" },
      { id: "work", name: "Work", sort_order: 0, created_at: "2026-12-10T00:00:00Z" },
      { id: "home", name: "Home", sort_order: 0, created_at: "2026-12-10T00:00:00Z" },
    ],
    sections: [{ id: "calls", name: "Calls", list_id: "work" }],
    items,
  });
  ui.run("data = fixture;");
}

function plain(value) {
  return JSON.parse(JSON.stringify(value));
}

test("manual order beats due dates; Today retains chronological sorting and deterministic ties", () => {
  const ui = app();
  seed(ui, [
    item("b", { due_at: "2026-12-10T09:00:00Z", sort_order: -1 }),
    item("a", { due_at: "2026-12-10T18:00:00Z", sort_order: -2 }),
    item("c", { completed_at: "2026-12-10T01:00:00Z", sort_order: -3 }),
  ]);
  assert.deepEqual(plain(ui.run("[...data.items].sort(byItem).map(i => i.id)")), ["a", "b", "c"]);
  assert.deepEqual(plain(ui.run("[...data.items].sort(byDate).map(i => i.id)")), ["b", "a", "c"]);
  ui.run("data.items.forEach(i => i.sort_order = 0);");
  assert.deepEqual(plain(ui.run("[...data.items].sort(byItem).map(i => i.id)")), ["a", "b", "c"]);
});

test("first/last moves normalize equal ranks, preserve no-ops, and leave new tasks at the end", () => {
  const ui = app();
  seed(ui, [item("a"), item("b"), item("c")]);
  const changes = plain(ui.run('orderChanges(data.items, data.items[2], "a")'));
  assert.deepEqual(changes, [
    { id: "c", patch: { sort_order: -3 } },
    { id: "a", patch: { sort_order: -2 } },
    { id: "b", patch: { sort_order: -1 } },
  ]);
  assert.deepEqual(plain(ui.run('orderChanges(data.items, data.items[0], "b")')), []);
  assert.deepEqual(plain(ui.run('orderChanges(data.items, data.items[0], "a")')), []);
  assert.deepEqual(plain(ui.run("orderChanges(data.items, data.items[2], null)")), []);
  assert.equal(ui.run('stepBefore(data.items, "a", -1)'), undefined);
  assert.equal(ui.run('stepBefore(data.items, "c", 1)'), undefined);
  assert.equal(ui.run('stepBefore(data.items, "a", 1)'), "c");
  assert.equal(ui.run('stepBefore(data.items, "b", 1)'), null);
  ui.set("changes", changes);
  ui.run("for (const change of changes) Object.assign(data.items.find(i => i.id === change.id), change.patch);");
  ui.set("newItem", item("d"));
  assert.deepEqual(plain(ui.run("[...data.items, newItem].sort(byItem).map(i => i.id)")), ["c", "a", "b", "d"]);
});

test("cross-list and empty-section moves persist placement without touching completion or reminders", async () => {
  const ui = app();
  seed(ui, [
    item("a", { list_id: "work", section_id: "calls", completed_at: "2026-12-10T01:00:00Z",
      remind_at: "2026-12-11T09:00:00Z" }),
    item("b"), item("c", { completed_at: "2026-12-10T01:00:00Z" }),
  ]);
  const calls = [];
  ui.set("record", (path, patch) => calls.push({ path, patch: plain(patch) }));
  ui.run('api = async (method, path, patch) => record(path, patch); load = async () => {};');
  await ui.run('moveTask("a", "inbox", null)');
  assert.deepEqual(calls, [
    { path: "/api/items/c", patch: { sort_order: -2 } },
    { path: "/api/items/a", patch: { list_id: "inbox", section_id: null, sort_order: -1 } },
  ]);
  calls.length = 0;
  await ui.run('moveTask("b", "work", "calls")');
  assert.deepEqual(calls, [
    { path: "/api/items/b", patch: { list_id: "work", section_id: "calls", sort_order: -1 } },
  ]);
  calls.length = 0;
  await ui.run('moveTask("b", "inbox", "calls")');
  assert.deepEqual(calls, []);
  assert.match(ui.element("status").textContent, /destination/);
});

test("sidebar ordering excludes Inbox and changes only custom-list ranks", async () => {
  const ui = app();
  seed(ui, []);
  const calls = [];
  ui.set("record", (path, patch) => calls.push({ path, patch: plain(patch) }));
  ui.run('api = async (method, path, patch) => record(path, patch); load = async () => {};');
  await ui.run('moveList("work", "home")');
  assert.deepEqual(calls, [
    { path: "/api/lists/work", patch: { sort_order: -2 } },
    { path: "/api/lists/home", patch: { sort_order: -1 } },
  ]);
  calls.length = 0;
  await ui.run('moveList("inbox", null)');
  assert.deepEqual(calls, []);
});

test("partial saves stop on error, reload saved state, and serialize competing writes", async () => {
  const ui = app();
  seed(ui, [item("a"), item("b"), item("c")]);
  const writes = [];
  let release;
  let reloads = 0;
  ui.element("editor").open = true;
  ui.set("wait", () => new Promise((resolve) => { release = resolve; }));
  ui.set("record", (path) => writes.push(path));
  ui.set("reloaded", () => { reloads++; });
  ui.run(`api = async (method, path) => {
    record(path);
    if (path.endsWith("/c")) await wait();
    else throw new Error("Rejected");
  }; load = async () => reloaded();`);
  const pending = ui.run('moveTask("c", "inbox", null, "a")');
  assert.equal(ui.element("workspace").disabled, true);
  await ui.run('moveTask("b", "inbox", null, "a")');
  assert.deepEqual(writes, ["/api/items/c"]);
  release();
  await pending;
  assert.deepEqual(writes, ["/api/items/c", "/api/items/a"]);
  assert.equal(reloads, 1);
  assert.equal(ui.element("workspace").disabled, false);
  assert.match(ui.element("status").textContent, /not fully saved.*Showing the saved state/);
  assert.equal(ui.element("status").className, "error");
  assert.equal(ui.element("edit-status").textContent, ui.element("status").textContent);
  assert.equal(ui.element("edit-status").className, "error");
});

test("failed reconciliation blocks writes until Refresh succeeds", async () => {
  const ui = app();
  seed(ui, [item("a"), item("b")]);
  ui.run('api = async () => { throw new Error("Offline"); }; load = async () => { throw new Error("Offline"); };');
  await ui.run('moveTask("b", "inbox", null, "a")');
  assert.match(ui.element("status").textContent, /Could not reload/);
  ui.run('api = async () => { throw new Error("Must not write"); };');
  assert.equal(await ui.run('act(() => api())'), false);
  assert.match(ui.element("status").textContent, /Refresh/);
  ui.run('load = async () => {};');
  assert.equal(await ui.run('act(null, "Up to date.")'), true);
  assert.equal(ui.run("needsRefresh"), false);
});
