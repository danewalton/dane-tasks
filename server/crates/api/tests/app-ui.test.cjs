const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const page = readFileSync(join(__dirname, "../src/routes/app.html"), "utf8");
const script = page.match(/<script>([\s\S]*?)<\/script>/)[1];

function app() {
  const elements = new Map();
  const listeners = new Map();
  function node(tagName = "DIV", id = "") {
    const handlers = new Map();
    return {
      id, tagName: tagName.toUpperCase(), checked: false, value: "", textContent: "",
      dataset: {}, childNodes: [], attributes: {}, classList: { remove() {} },
      addEventListener(type, handler) { handlers.set(type, handler); },
      fire(type, event = {}) { return handlers.get(type)?.({ preventDefault() {}, ...event }); },
      setAttribute(key, value) { this.attributes[key] = value; },
      append(...children) { this.childNodes.push(...children); },
      prepend(...children) { this.childNodes.unshift(...children); },
      replaceChildren(...children) { this.childNodes = children; },
      get firstChild() { return this.childNodes[0]; },
      get lastChild() { return this.childNodes.at(-1); },
      focus() { document.activeElement = this; },
      showModal() { this.open = true; },
      close() { this.open = false; },
      closest() { return this.editable ? this : null; },
    };
  }
  const document = {
    activeElement: { id: "task-options-a" },
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, node("DIV", id));
      return elements.get(id);
    },
    createElement: node,
    querySelectorAll: () => [],
    querySelector: () => [...elements.values()].find((element) => element.open),
    addEventListener(type, handler) { listeners.set(type, handler); },
  };
  const context = vm.createContext({ document, console });
  // Keep the real page logic, but do not prompt for credentials or start network requests.
  vm.runInContext(script.slice(0, script.indexOf('act(null).then(')), context);
  vm.runInContext("const renderPage = render; render = () => {};", context);
  return {
    run: (code) => vm.runInContext(code, context),
    set: (key, value) => { context[key] = value; },
    element: (id) => document.getElementById(id),
    document,
    fire: (type, event) => listeners.get(type)?.(event),
  };
}

function item(id, extra = {}) {
  return {
    id, title: id, notes: "", priority: 0, list_id: "inbox", section_id: null, sort_order: 0,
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

function descendants(node) {
  return [node, ...(node.childNodes || []).filter((child) => typeof child === "object").flatMap(descendants)];
}

function texts(node) {
  return descendants(node).map((child) => child.textContent).join(" ");
}

test("search trims and URL-encodes a literal server query without replacing the state cache", async () => {
  const ui = app();
  seed(ui, [item("cached")]);
  const paths = [];
  ui.set("record", (method, path) => {
    paths.push({ method, path });
    return { items: [item("notes-only", { list_id: "work", notes: "a%_+'\\&" })] };
  });
  ui.run("api = async (method, path) => record(method, path);");
  ui.element("search-text").value = "  a%_+'\\&  ";
  ui.element("search-text").fire("input");
  await ui.run("Promise.resolve()");
  assert.deepEqual(paths, [{ method: "GET", path: "/api/items?q=" + encodeURIComponent("a%_+'\\&") }]);
  assert.deepEqual(plain(ui.run("search.items.map(i => i.id)")), ["notes-only"]);
  assert.deepEqual(plain(ui.run("data.items.map(i => i.id)")), ["cached"]);
  ui.element("search-text").value = "  ";
  ui.element("search-text").fire("input");
  assert.equal(ui.run("search.query"), "");
  assert.equal(paths.length, 1, "blank queries must not be sent");
});

test("search ignores stale responses and errors after newer queries, clear, and navigation", async () => {
  const ui = app();
  seed(ui, []);
  const pending = [];
  ui.set("request", () => new Promise((resolve, reject) => pending.push({ resolve, reject })));
  ui.run("api = request;");
  const first = ui.run('search.query = "first"; refreshSearch()');
  const second = ui.run('search.query = "second"; refreshSearch()');
  pending[1].resolve({ items: [item("second")] });
  await second;
  pending[0].reject(new Error("stale error"));
  await first;
  assert.deepEqual(plain(ui.run("search.items.map(i => i.id)")), ["second"]);
  assert.equal(ui.run("search.error"), "");
  const cleared = ui.run('search.query = "clear"; refreshSearch()');
  ui.run("clearSearch()");
  pending[2].resolve({ items: [item("stale")] });
  await cleared;
  assert.equal(ui.run("search.query"), "");
  assert.deepEqual(plain(ui.run("search.items")), []);
  const navigated = ui.run('search.query = "leave"; refreshSearch()');
  ui.run("renderPage()");
  descendants(ui.element("views")).find((node) => node.id === "nav-today").fire("click");
  pending[3].resolve({ items: [item("stale")] });
  await navigated;
  assert.equal(ui.run("view"), "today");
  assert.equal(ui.run("search.query"), "");
  assert.equal(ui.element("search-text").value, "");
});

test("search displays completed server results in server order with safe actions, and distinguishes errors", async () => {
  const ui = app();
  seed(ui, [item("cached")]);
  ui.set("results", [
    item("z", { list_id: "work", notes: "matching note" }),
    item("a"),
    item("done", { list_id: "work", section_id: "calls", completed_at: "2026-12-10T01:00:00Z" }),
  ]);
  ui.run('view = "inbox"; search = { query: "match", items: results, loading: false, error: "" }; renderPage();');
  assert.equal(ui.element("show-completed").checked, false);
  assert.equal(ui.element("completed-control").hidden, true);
  assert.equal(ui.element("new-item").hidden, true);
  const nodes = descendants(ui.element("content"));
  const rows = nodes.filter((node) => node.dataset?.item);
  assert.deepEqual(rows.map((node) => node.dataset.item), ["z", "a", "done"]);
  assert.match(texts(rows[2]), /Work \/ Calls.*Done /);
  assert.equal(nodes.some((node) => node.draggable), false);
  assert.doesNotMatch(texts(ui.element("content")), /Move up|Move down/);
  assert.doesNotMatch(texts(rows[2]), /\+1h|Tomorrow/);
  assert.equal(descendants(rows[2]).find((node) => node.id === "check-done").attributes["aria-label"], "Reopen done");
  const writes = [];
  ui.set("record", (method, path, patch) => writes.push({ method, path, patch: plain(patch) }));
  ui.run("api = async (method, path, patch) => record(method, path, patch); load = async () => {};");
  descendants(rows[2]).find((node) => node.id === "check-done").fire("change");
  await ui.run("Promise.resolve()");
  await ui.run("Promise.resolve()");
  assert.deepEqual(writes, [{ method: "PATCH", path: "/api/items/done", patch: { completed_at: null } }]);
  ui.run('api = async () => { throw new Error("Search service unavailable"); };');
  await ui.run("refreshSearch()");
  ui.run("renderPage()");
  assert.match(texts(ui.element("content")), /Search service unavailable/);
  assert.doesNotMatch(texts(ui.element("content")), /No matching tasks/);
  assert.equal(ui.element("content").firstChild.role, "alert");
  ui.run('api = async () => ({ items: [] });');
  await ui.run("refreshSearch()");
  ui.run("renderPage()");
  assert.match(texts(ui.element("content")), /No matching tasks/);
  ui.run("clearSearch(); renderPage();");
  assert.equal(ui.element("view-title").textContent, "Inbox");
  assert.equal(ui.element("completed-control").hidden, false);
  assert.deepEqual(descendants(ui.element("content")).filter((node) => node.dataset?.item).map((node) => node.dataset.item), ["cached"]);
});

test("mutations reload both normal state and active search, preserving server order and ignoring pre-save responses", async () => {
  const ui = app();
  seed(ui, [item("cached")]);
  const calls = [];
  let release;
  ui.set("request", async (method, path) => {
    calls.push({ method, path });
    if (calls.length === 1) return new Promise((resolve) => { release = resolve; });
    if (path === "/api/state") return { lists: plain(ui.run("data.lists")), sections: [], items: [item("fresh")] };
    if (path.startsWith("/api/items?q=")) return { items: [item("z"), item("a", { completed_at: "2026-12-10T00:00:00Z" })] };
    return item("saved");
  });
  ui.run("api = request;");
  const stale = ui.run('search.query = "find"; refreshSearch()');
  assert.equal(await ui.run('act(() => api("POST", "/api/items/saved/complete"))'), true);
  release({ items: [item("stale")] });
  await stale;
  assert.deepEqual(calls, [
    { method: "GET", path: "/api/items?q=find" },
    { method: "POST", path: "/api/items/saved/complete" },
    { method: "GET", path: "/api/state" },
    { method: "GET", path: "/api/items?q=find" },
  ]);
  assert.deepEqual(plain(ui.run("data.items.map(i => i.id)")), ["fresh"]);
  assert.deepEqual(plain(ui.run("search.items.map(i => i.id)")), ["z", "a"]);
});

test("editing a completed search-only item moves it without reordering a partial cached group", async () => {
  const ui = app();
  seed(ui, [item("cached", { list_id: "work", completed_at: "2026-12-10T00:00:00Z" })]);
  ui.set("result", item("search-only", { completed_at: "2026-12-09T00:00:00Z" }));
  ui.run('search.query = "search"; openEditor(result);');
  ui.element("edit-list").value = "work";
  ui.element("edit-title").value = "Updated";
  const calls = [];
  ui.set("record", (method, path, patch) => calls.push({ method, path, patch: plain(patch) }));
  ui.run("api = async (method, path, patch) => record(method, path, patch); load = async () => {};");
  await ui.element("edit-form").fire("submit");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].path, "/api/items/search-only");
  assert.equal(calls[0].patch.list_id, "work");
  assert.equal("sort_order" in calls[0].patch, false);
  assert.equal("completed_at" in calls[0].patch, false);
  assert.equal(ui.element("editor").open, false);
  await ui.run('moveTask("cached", "inbox", null)');
  assert.equal(calls.length, 1);
});

test("failed state reconciliation stops search loading, blocks writes, and Refresh retries search", async () => {
  const ui = app();
  seed(ui, []);
  ui.run('search.query = "find"; api = async () => { throw new Error("Offline"); };');
  assert.equal(await ui.run('act(() => api("DELETE", "/api/items/a"))'), false);
  assert.equal(ui.run("search.loading"), false);
  assert.match(ui.run("search.error"), /Offline/);
  assert.equal(ui.run("needsRefresh"), true);
  ui.set("snapshot", plain(ui.run("data")));
  ui.run('api = async (method, path) => path === "/api/state" ? snapshot : { items: [] };');
  assert.equal(await ui.run("act(null)"), true);
  assert.equal(ui.run("search.error"), "");
  assert.equal(ui.run("needsRefresh"), false);
});

function key(ui, key, extra = {}) {
  const event = {
    key, target: ui.element("page"), defaultPrevented: false,
    preventDefault() { this.defaultPrevented = true; }, ...extra,
  };
  ui.fire("keydown", event);
  return event;
}

test("shortcuts focus capture/search, navigate from search, and open dismissible help", () => {
  const ui = app();
  seed(ui, []);
  assert.equal(key(ui, "n").defaultPrevented, true);
  assert.equal(ui.document.activeElement.id, "capture-text");
  assert.equal(key(ui, "/").defaultPrevented, true);
  assert.equal(ui.document.activeElement.id, "search-text");
  ui.run('search.query = "find";');
  key(ui, "g");
  assert.equal(key(ui, "t").defaultPrevented, true);
  assert.equal(ui.run("view"), "today");
  assert.equal(ui.run("search.query"), "");
  key(ui, "g");
  key(ui, "i");
  assert.equal(ui.run("view"), "inbox");
  key(ui, "?", { shiftKey: true });
  assert.equal(ui.element("shortcut-help").open, true);
  assert.equal(key(ui, "/").defaultPrevented, false);
  ui.element("close-shortcuts").fire("click");
  assert.equal(ui.element("shortcut-help").open, false);
  key(ui, "?", { shiftKey: true });
  assert.equal(key(ui, "Escape").defaultPrevented, true);
  assert.equal(ui.element("shortcut-help").open, false);
  assert.equal(key(ui, "Escape").defaultPrevented, false);
});

test("shortcuts ignore typing, modifiers, IME, repeats, busy state, dialogs, and broken or expired chords", () => {
  const ui = app();
  seed(ui, []);
  const editable = ui.element("typing");
  editable.editable = true;
  for (const extra of [
    { target: editable }, { ctrlKey: true }, { metaKey: true }, { altKey: true },
    { shiftKey: true }, { isComposing: true }, { keyCode: 229 }, { repeat: true }, { defaultPrevented: true },
  ]) {
    ui.document.activeElement = null;
    key(ui, "n", extra);
    assert.equal(ui.document.activeElement, null);
    key(ui, "g");
    key(ui, "i", extra);
    assert.equal(ui.run("view"), null);
  }
  ui.run("busy = true;");
  assert.equal(key(ui, "/").defaultPrevented, false);
  ui.run("busy = false;");
  ui.element("editor").open = true;
  assert.equal(key(ui, "n").defaultPrevented, false);
  ui.element("editor").open = false;
  key(ui, "g");
  ui.run("goStarted = Date.now() - 1001;");
  key(ui, "i");
  assert.equal(ui.run("view"), null);
  key(ui, "g");
  key(ui, "x");
  key(ui, "i");
  assert.equal(ui.run("view"), null);
  key(ui, "g");
  ui.fire("pointerdown");
  key(ui, "i");
  assert.equal(ui.run("view"), null);
});
