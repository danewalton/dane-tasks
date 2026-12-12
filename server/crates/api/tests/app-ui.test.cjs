const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const page = readFileSync(join(__dirname, "../src/routes/app.html"), "utf8");
const script = page.match(/<script>([\s\S]*?)<\/script>/)[1];

function app({ storage = {} } = {}) {
  const elements = new Map();
  const listeners = new Map();
  const on = (map, type, handler) => map.set(type, [...(map.get(type) || []), handler]);
  const adopt = (parent, child) => {
    if (typeof child !== "object") return;
    child.remove();
    child.parentNode = parent;
  };
  function node(tagName = "DIV", id = "") {
    const handlers = new Map();
    const element = {
      id, tagName: tagName.toUpperCase(), checked: false, value: "", textContent: "", className: "",
      dataset: {}, childNodes: [], attributes: {}, parentNode: null,
      // Rows default to 20px tall at the top of the viewport; tests set `rect` when position matters.
      rect: { top: 0, bottom: 20, height: 20 },
      classList: {
        add: (...names) => { element.className = [...new Set([...element.className.split(" "), ...names])].filter(Boolean).join(" "); },
        remove: (...names) => { element.className = element.className.split(" ").filter((name) => !names.includes(name)).join(" "); },
        contains: (name) => element.className.split(" ").includes(name),
      },
      addEventListener(type, handler) { on(handlers, type, handler); },
      fire(type, event = {}) {
        event.preventDefault ||= () => {};
        let result;
        for (const handler of handlers.get(type) || []) result = handler(event);
        return result;
      },
      setAttribute(key, value) { this.attributes[key] = value; },
      append(...children) { for (const child of children) { adopt(this, child); this.childNodes.push(child); } },
      prepend(...children) { for (const child of children) adopt(this, child); this.childNodes.unshift(...children); },
      replaceChildren(...children) {
        for (const child of this.childNodes) if (typeof child === "object") child.parentNode = null;
        this.childNodes = [];
        this.append(...children);
      },
      insertBefore(child, anchor) {
        adopt(this, child);
        const index = anchor ? this.childNodes.indexOf(anchor) : -1;
        this.childNodes.splice(index < 0 ? this.childNodes.length : index, 0, child);
        return child;
      },
      remove() {
        if (this.parentNode) this.parentNode.childNodes.splice(this.parentNode.childNodes.indexOf(this), 1);
        this.parentNode = null;
      },
      getBoundingClientRect() { return this.rect; },
      get firstChild() { return this.childNodes[0]; },
      get lastChild() { return this.childNodes.at(-1); },
      focus() { document.activeElement = this; },
      showModal() { this.open = true; },
      close() { this.open = false; },
      closest() { return this.editable ? this : null; },
    };
    return element;
  }
  const localStorage = {
    getItem: (key) => (key in storage ? storage[key] : null),
    setItem: (key, value) => { storage[key] = String(value); },
    removeItem: (key) => { delete storage[key]; },
  };
  const document = {
    activeElement: { id: "task-options-a" },
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, node("DIV", id));
      return elements.get(id);
    },
    createElement: node,
    querySelectorAll: () => [],
    querySelector: () => [...elements.values()].find((element) => element.open),
    addEventListener(type, handler) { on(listeners, type, handler); },
  };
  const context = vm.createContext({ document, console, localStorage });
  // Keep the real page logic, but do not prompt for credentials or start network requests.
  vm.runInContext(script.slice(0, script.indexOf('act(null).then(')), context);
  vm.runInContext("const renderPage = render; render = () => {};", context);
  return {
    run: (code) => vm.runInContext(code, context),
    set: (key, value) => { context[key] = value; },
    element: (id) => document.getElementById(id),
    document,
    storage,
    fire: (type, event) => { for (const handler of listeners.get(type) || []) handler(event); },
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
  await ui.run('moveList("work", null, "home")');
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

test("repeat edits require a due date and clearing the schedule sends null", async () => {
  const ui = app();
  seed(ui, [item("task")]);
  const calls = [];
  ui.set("save", (method, path, body) => calls.push({ method, path, body: plain(body) }));
  ui.run("api = save; load = async () => {}; openEditor(data.items[0]);");
  ui.element("edit-repeat").value = "weekly";
  await ui.element("edit-form").fire("submit");
  assert.equal(calls.length, 0);
  assert.match(ui.element("edit-status").textContent, /due date/);
  ui.element("edit-due").value = "2026-12-14T09:00";
  await ui.element("edit-form").fire("submit");
  assert.equal(calls[0].body.recurrence, "weekly");
  ui.run('openEditor({...data.items[0], recurrence: "weekly", due_at: "2026-12-14T17:00:00Z"});');
  ui.element("edit-repeat").value = "";
  await ui.element("edit-form").fire("submit");
  assert.equal(calls[1].body.recurrence, null);
});

test("subtasks save on the selected parent and reload before retrying an unconfirmed write", async () => {
  const ui = app();
  seed(ui, [item("parent")]);
  const calls = [];
  let child;
  ui.set("request", async (method, path, body) => {
    calls.push({ method, path });
    if (method === "GET") return child ? [child] : [];
    if (method === "POST") return child = { id: "step", title: body.title, completed: false };
    if (method === "DELETE") throw new Error("Offline");
    return child = { ...child, ...body };
  });
  await ui.run("api = request; openSubtasks(data.items[0]);");
  assert.match(ui.element("subtask-status").textContent, /No subtasks/);
  ui.element("subtask-title").value = " First step ";
  await ui.element("subtask-form").fire("submit");
  assert.equal(child.title, "First step");
  let row = ui.element("subtask-list").firstChild;
  row.childNodes[1].fire("click");
  ui.element("subtask-title").value = "Renamed";
  await ui.element("subtask-form").fire("submit");
  row = ui.element("subtask-list").firstChild;
  const check = row.firstChild.firstChild;
  check.checked = true;
  await check.fire("change");
  assert.match(ui.element("subtask-status").textContent, /1 of 1 complete/);
  await ui.run('saveSubtask("DELETE", "step")');
  assert.equal(ui.element("subtask-fields").disabled, true);
  assert.match(ui.element("subtask-status").textContent, /Offline/);
  await ui.element("subtask-retry").fire("click");
  assert.equal(ui.element("subtask-fields").disabled, false);
  assert.match(texts(ui.element("subtask-list")), /Renamed/);
  assert.deepEqual(calls.map(c => [c.method, c.path]), [
    ["GET", "/api/items/parent/subtasks"], ["POST", "/api/items/parent/subtasks"],
    ["PATCH", "/api/items/parent/subtasks/step"], ["PATCH", "/api/items/parent/subtasks/step"],
    ["DELETE", "/api/items/parent/subtasks/step"], ["GET", "/api/items/parent/subtasks"],
  ]);
});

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

// ---- Folders, list placement, and drag-and-drop previews ----

const at = (time) => "2026-12-10T00:00:0" + time + "Z";

// Top level: Work, [Errands: Shop, Bank], Home, [Someday (empty)].
function seedFolders(ui, items = [], extra = {}) {
  ui.set("fixture", {
    folders: [
      { id: "errands", name: "Errands", sort_order: -3, created_at: at(1) },
      { id: "someday", name: "Someday", sort_order: -1, created_at: at(2) },
    ],
    lists: [
      { id: "inbox", name: "Inbox", sort_order: 0, created_at: at(0), folder_id: null },
      { id: "work", name: "Work", sort_order: -4, created_at: at(1), folder_id: null },
      { id: "home", name: "Home", sort_order: -2, created_at: at(2), folder_id: null },
      { id: "shop", name: "Shop", sort_order: -2, created_at: at(3), folder_id: "errands" },
      { id: "bank", name: "Bank", sort_order: -1, created_at: at(4), folder_id: "errands" },
    ],
    sections: [
      { id: "calls", name: "Calls", list_id: "work", sort_order: 0, created_at: at(1) },
      { id: "email", name: "Email", list_id: "work", sort_order: 1, created_at: at(1) },
      { id: "later", name: "Later", list_id: "work", sort_order: 2, created_at: at(1) },
    ],
    items,
    ...extra,
  });
  ui.run("data = fixture;");
}

function recorder(ui) {
  const calls = [];
  ui.set("record", (method, path, body) => {
    calls.push(body === undefined ? { method, path } : { method, path, body: plain(body) });
    return { id: "created" };
  });
  ui.run("api = async (method, path, body) => record(method, path, body); load = async () => {};");
  return calls;
}

const settle = async (ui) => { for (let i = 0; i < 5; i++) await ui.run("Promise.resolve()"); };
const sidebar = (ui) => ui.element("lists").childNodes.map((row) => row.dnd.type === "gap" ? "<gap>" : row.dnd.id);
const navRow = (ui, id) => ui.element("lists").childNodes.concat(ui.element("views").childNodes).find((row) => row.dnd?.id === id);
const group = (ui, sectionId) => ui.run("taskGroups").find((g) => g.sectionId === sectionId);
const taskRow = (ui, id) => ui.run("taskGroups").flatMap((g) => g.rows).find((row) => row.item.id === id).node;
const findNode = (root, predicate) => descendants(root).find(predicate);

function startDrag(ui, kind, id) {
  const root = kind === "task" ? ui.element("content") : ui.element("lists");
  const handle = findNode(root, (node) => node.id === "drag-" + kind + "-" + id);
  handle.fire("dragstart", { dataTransfer: { setData() {} } });
  return handle;
}

// Fires dragover (or drop) on a page zone as if the pointer were at clientY over `target`.
function dragAt(ui, zone, target, clientY, type = "dragover") {
  const event = {
    target, clientY, dataTransfer: {}, defaultPrevented: false,
    preventDefault() { this.defaultPrevented = true; }, stopPropagation() {},
  };
  ui.element(zone).fire(type, event);
  return event;
}

function gap(ui) {
  const node = ui.run("dropGap");
  if (!node) return null;
  return { node, parent: node.parentNode, index: node.parentNode.childNodes.indexOf(node),
    inner: node.className.includes("inner"), label: texts(node).trim() };
}

test("folders and top-level lists render as one mixed sequence, with per-device collapse", () => {
  const ui = app();
  seedFolders(ui);
  ui.run('view = "inbox"; renderPage();');
  assert.deepEqual(ui.element("views").childNodes.map((row) => row.dnd.id), ["inbox", "today"]);
  assert.deepEqual(sidebar(ui), ["work", "errands", "shop", "bank", "home", "someday"]);
  assert.match(navRow(ui, "shop").className, /nested/);
  assert.doesNotMatch(navRow(ui, "work").className, /nested/);
  const toggle = findNode(navRow(ui, "errands"), (node) => node.id === "folder-errands");
  assert.equal(toggle.attributes["aria-expanded"], "true");
  assert.ok(findNode(navRow(ui, "errands"), (node) => node.attributes?.["aria-label"] === "Folder options for Errands"));
  assert.ok(findNode(navRow(ui, "errands"), (node) => node.attributes?.["aria-label"] === "Move folder Errands"));
  toggle.fire("click");
  assert.deepEqual(sidebar(ui), ["work", "errands", "home", "someday"]);
  assert.deepEqual(JSON.parse(ui.storage["dane-tasks-collapsed-folders"]), ["errands"]);
  const again = app({ storage: ui.storage });
  seedFolders(again);
  again.run('view = "inbox"; renderPage();');
  assert.deepEqual(sidebar(again), ["work", "errands", "home", "someday"]);
  assert.equal(findNode(navRow(again, "errands"), (node) => node.id === "folder-errands").attributes["aria-expanded"], "false");
  // State from an older server has no folders: every custom list is top level.
  const old = app();
  seed(old, []);
  old.run('view = "inbox"; renderPage();');
  assert.deepEqual(sidebar(old), ["home", "work"]);
});

test("folder create, rename, delete, and reorder send folder requests", async () => {
  const ui = app();
  seedFolders(ui);
  ui.run('view = "inbox"; renderPage();');
  const calls = recorder(ui);
  ui.element("new-folder-name").value = " Trips ";
  await ui.element("new-folder").fire("submit");
  assert.deepEqual(calls, [{ method: "POST", path: "/api/folders", body: { name: "Trips", sort_order: 1 } }]);
  calls.length = 0;
  ui.element("new-list-folder").value = "someday";
  ui.element("new-list-name").value = "Read";
  await ui.element("new-list").fire("submit");
  assert.deepEqual(calls, [{ method: "POST", path: "/api/lists", body: { name: "Read", sort_order: 0, folder_id: "someday" } }]);
  calls.length = 0;
  ui.element("new-list-folder").value = "";
  ui.element("new-list-name").value = "Top";
  await ui.element("new-list").fire("submit");
  assert.deepEqual(calls, [{ method: "POST", path: "/api/lists", body: { name: "Top", sort_order: 1 } }]);
  calls.length = 0;

  const action = (label) => findNode(navRow(ui, "errands"), (node) => node.tagName === "BUTTON" && node.textContent === label);
  ui.set("prompt", () => " Chores ");
  action("Rename folder").fire("click");
  await settle(ui);
  assert.deepEqual(calls, [{ method: "PATCH", path: "/api/folders/errands", body: { name: "Chores" } }]);
  calls.length = 0;
  let question = "";
  ui.set("confirm", (text) => { question = text; return true; });
  action("Delete folder").fire("click");
  await settle(ui);
  assert.match(question, /Its 2 lists move to the top level, keeping all sections and tasks/);
  assert.deepEqual(calls, [{ method: "DELETE", path: "/api/folders/errands" }]);
  calls.length = 0;
  ui.set("confirm", () => false);
  action("Delete folder").fire("click");
  await settle(ui);
  assert.deepEqual(calls, []);

  action("Move up").fire("click");
  await settle(ui);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/folders/errands", body: { sort_order: -4 } },
    { method: "PATCH", path: "/api/lists/work", body: { sort_order: -3 } },
  ]);
  calls.length = 0;
  await ui.run('moveFolder("someday", "work")');
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/folders/someday", body: { sort_order: -4 } },
    { method: "PATCH", path: "/api/lists/work", body: { sort_order: -3 } },
    { method: "PATCH", path: "/api/folders/errands", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/lists/home", body: { sort_order: -1 } },
  ]);
});

test("lists move into, out of, and between folders with folder_id and sibling ranks", async () => {
  const ui = app();
  seedFolders(ui);
  ui.run('view = "inbox"; renderPage();');
  const calls = recorder(ui);
  await ui.run('moveList("home", "errands", "bank")');
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/lists/shop", body: { sort_order: -3 } },
    { method: "PATCH", path: "/api/lists/home", body: { folder_id: "errands", sort_order: -2 } },
  ]);
  calls.length = 0;
  await ui.run('moveList("shop", null, "home")');
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/lists/work", body: { sort_order: -5 } },
    { method: "PATCH", path: "/api/folders/errands", body: { sort_order: -4 } },
    { method: "PATCH", path: "/api/lists/shop", body: { folder_id: null, sort_order: -3 } },
  ]);
  calls.length = 0;
  await ui.run('moveList("bank", "someday", null)');
  assert.deepEqual(calls, [{ method: "PATCH", path: "/api/lists/bank", body: { folder_id: "someday", sort_order: -1 } }]);
  calls.length = 0;
  await ui.run('moveList("inbox", "errands", null)');
  assert.deepEqual(calls, []);

  // The non-drag "Move to folder…" control appends to the chosen folder.
  findNode(navRow(ui, "home"), (node) => node.textContent === "Move to folder…").fire("click");
  assert.equal(ui.element("list-mover").open, true);
  assert.deepEqual(ui.element("list-mover-folder").childNodes.map((option) => option.textContent), ["Top level", "Errands", "Someday"]);
  assert.equal(ui.element("list-mover-folder").value, "");
  ui.element("list-mover-folder").value = "errands";
  ui.element("list-mover-form").fire("submit");
  await settle(ui);
  assert.equal(ui.element("list-mover").open, false);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/lists/shop", body: { sort_order: -3 } },
    { method: "PATCH", path: "/api/lists/bank", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/lists/home", body: { folder_id: "errands", sort_order: -1 } },
  ]);
  calls.length = 0;
  // Move up/down for a list stays within its folder.
  findNode(navRow(ui, "bank"), (node) => node.textContent === "Move up").fire("click");
  await settle(ui);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/lists/bank", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/lists/shop", body: { sort_order: -1 } },
  ]);
  assert.equal(findNode(navRow(ui, "shop"), (node) => node.textContent === "Move up").disabled, true);
});

function workView(ui, items) {
  seedFolders(ui, items);
  ui.run('view = "work"; renderPage();');
  return recorder(ui);
}

const workItems = () => [
  item("x", { list_id: "work" }),
  item("b", { list_id: "work", section_id: "calls", sort_order: -2 }),
  item("c", { list_id: "work", section_id: "calls", sort_order: -1 }),
  item("e", { list_id: "work", section_id: "email" }),
];

test("tasks dropped on list or section names append there; folders and Today reject tasks", async () => {
  const ui = app();
  const calls = workView(ui, workItems());
  startDrag(ui, "task", "b");
  const onList = dragAt(ui, "lists", findNode(navRow(ui, "home"), (n) => n.className === "nav-name"), 10);
  assert.equal(onList.defaultPrevented, true);
  assert.equal(ui.run("dropInto"), navRow(ui, "home"));
  assert.match(navRow(ui, "home").className, /drop-into/);
  assert.equal(gap(ui), null);
  dragAt(ui, "lists", navRow(ui, "home"), 10, "drop");
  await settle(ui);
  assert.doesNotMatch(navRow(ui, "home").className, /drop-into/);
  assert.deepEqual(calls, [{ method: "PATCH", path: "/api/items/b", body: { list_id: "home", section_id: null, sort_order: -1 } }]);
  calls.length = 0;

  startDrag(ui, "task", "x");
  const heading = group(ui, "calls").heading;
  assert.equal(dragAt(ui, "content", heading.firstChild, 10).defaultPrevented, true);
  assert.equal(ui.run("dropInto"), heading);
  dragAt(ui, "content", heading, 10, "drop");
  await settle(ui);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/items/b", body: { sort_order: -3 } },
    { method: "PATCH", path: "/api/items/c", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/items/x", body: { list_id: "work", section_id: "calls", sort_order: -1 } },
  ]);
  calls.length = 0;

  startDrag(ui, "task", "x");
  for (const id of ["errands", "today"]) {
    const event = dragAt(ui, id === "today" ? "views" : "lists", navRow(ui, id), 10);
    assert.equal(event.defaultPrevented, false, id + " must reject tasks");
    assert.equal(ui.run("dropInto"), null);
    assert.equal(gap(ui), null);
  }
  dragAt(ui, "lists", navRow(ui, "errands"), 10, "drop");
  await settle(ui);
  assert.deepEqual(calls, []);
});

test("task gaps below a section's last task stay inside when indented and fall out when flush", async () => {
  const ui = app();
  const calls = workView(ui, workItems());
  const calls_ = group(ui, "calls");
  startDrag(ui, "task", "b");
  dragAt(ui, "content", taskRow(ui, "c"), 12);
  let shown = gap(ui);
  assert.equal(shown.parent, calls_.ul);
  assert.equal(shown.index, 2);
  assert.equal(shown.inner, true);
  assert.equal(shown.label, "Calls");
  dragAt(ui, "content", shown.node, 12, "drop");
  await settle(ui);
  assert.equal(gap(ui), null);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/items/c", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/items/b", body: { sort_order: -1 } },
  ]);
  calls.length = 0;

  startDrag(ui, "task", "b");
  dragAt(ui, "content", taskRow(ui, "c"), 18);
  shown = gap(ui);
  assert.equal(shown.parent, calls_.ul);
  assert.equal(shown.inner, false);
  assert.equal(shown.label, "No section");
  dragAt(ui, "content", shown.node, 18, "drop");
  await settle(ui);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/items/x", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/items/b", body: { list_id: "work", section_id: null, sort_order: -1 } },
  ]);
  calls.length = 0;

  // Upper half of a row: the gap opens before it, inside that row's group.
  startDrag(ui, "task", "x");
  dragAt(ui, "content", taskRow(ui, "e"), 2);
  shown = gap(ui);
  assert.equal(shown.parent, group(ui, "email").ul);
  assert.equal(shown.index, 0);
  assert.equal(shown.inner, true);
  dragAt(ui, "content", taskRow(ui, "e"), 2, "drop");
  await settle(ui);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/items/x", body: { list_id: "work", section_id: "email", sort_order: -2 } },
    { method: "PATCH", path: "/api/items/e", body: { sort_order: -1 } },
  ]);
  calls.length = 0;

  // Empty sections: the empty list area shows an indented gap; the heading highlights.
  startDrag(ui, "task", "x");
  const later = group(ui, "later");
  assert.equal(later.ul.childNodes.length, 0);
  dragAt(ui, "content", later.ul, 30);
  shown = gap(ui);
  assert.equal(shown.parent, later.ul);
  assert.equal(shown.inner, true);
  dragAt(ui, "content", later.heading, 10);
  assert.equal(gap(ui), null);
  assert.equal(later.ul.childNodes.length, 0);
  assert.equal(ui.run("dropInto"), later.heading);
  dragAt(ui, "content", later.heading, 10, "drop");
  await settle(ui);
  assert.deepEqual(calls, [{ method: "PATCH", path: "/api/items/x", body: { list_id: "work", section_id: "later", sort_order: -1 } }]);
});

test("list gaps near folder boundaries choose inside or top level; folder names accept lists", async () => {
  const ui = app();
  seedFolders(ui);
  ui.run('view = "inbox"; renderPage();');
  const calls = recorder(ui);
  const drop = async (target, y) => { dragAt(ui, "lists", target, y, "drop"); await settle(ui); };

  startDrag(ui, "list", "work");
  dragAt(ui, "lists", navRow(ui, "bank"), 12);
  let shown = gap(ui);
  assert.equal(shown.inner, true);
  assert.deepEqual(sidebar(ui), ["work", "errands", "shop", "bank", "<gap>", "home", "someday"]);
  await drop(shown.node, 12);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/lists/shop", body: { sort_order: -3 } },
    { method: "PATCH", path: "/api/lists/bank", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/lists/work", body: { folder_id: "errands", sort_order: -1 } },
  ]);
  calls.length = 0;

  startDrag(ui, "list", "work");
  dragAt(ui, "lists", navRow(ui, "bank"), 18);
  shown = gap(ui);
  assert.equal(shown.inner, false);
  assert.deepEqual(sidebar(ui), ["work", "errands", "shop", "bank", "<gap>", "home", "someday"]);
  await drop(shown.node, 18);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/folders/errands", body: { sort_order: -4 } },
    { method: "PATCH", path: "/api/lists/work", body: { sort_order: -3 } },
  ]);
  calls.length = 0;

  startDrag(ui, "list", "home");
  dragAt(ui, "lists", navRow(ui, "shop"), 2);
  shown = gap(ui);
  assert.equal(shown.inner, true);
  assert.deepEqual(sidebar(ui), ["work", "errands", "<gap>", "shop", "bank", "home", "someday"]);
  await drop(shown.node, 2);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/lists/home", body: { folder_id: "errands", sort_order: -3 } },
  ]);
  calls.length = 0;

  startDrag(ui, "list", "home");
  assert.equal(dragAt(ui, "lists", navRow(ui, "someday"), 10).defaultPrevented, true);
  assert.equal(ui.run("dropInto"), navRow(ui, "someday"));
  assert.equal(gap(ui), null);
  await drop(navRow(ui, "someday"), 10);
  assert.deepEqual(calls, [{ method: "PATCH", path: "/api/lists/home", body: { folder_id: "someday", sort_order: -1 } }]);
  calls.length = 0;

  // A collapsed folder's name still accepts lists; below it the gap is top level.
  findNode(navRow(ui, "errands"), (node) => node.id === "folder-errands").fire("click");
  assert.deepEqual(sidebar(ui), ["work", "errands", "home", "someday"]);
  startDrag(ui, "list", "home");
  dragAt(ui, "lists", navRow(ui, "errands"), 18);
  assert.equal(gap(ui).inner, false);
  dragAt(ui, "lists", navRow(ui, "errands"), 10);
  assert.equal(gap(ui), null);
  assert.equal(ui.run("dropInto"), navRow(ui, "errands"));
  await drop(navRow(ui, "errands"), 10);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/lists/shop", body: { sort_order: -3 } },
    { method: "PATCH", path: "/api/lists/bank", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/lists/home", body: { folder_id: "errands", sort_order: -1 } },
  ]);
  calls.length = 0;

  // Below every row: the end of the top level. Lists never drop on Inbox or Today.
  startDrag(ui, "list", "work");
  dragAt(ui, "lists", ui.element("lists"), 100);
  assert.deepEqual([gap(ui).index, gap(ui).inner], [4, false]);
  assert.equal(dragAt(ui, "views", navRow(ui, "inbox"), 10).defaultPrevented, false);
  assert.equal(gap(ui), null);
  dragAt(ui, "lists", ui.element("lists"), 100);
  await drop(ui.element("lists"), 100);
  assert.deepEqual(calls, [
    { method: "PATCH", path: "/api/folders/errands", body: { sort_order: -4 } },
    { method: "PATCH", path: "/api/lists/home", body: { sort_order: -3 } },
    { method: "PATCH", path: "/api/folders/someday", body: { sort_order: -2 } },
    { method: "PATCH", path: "/api/lists/work", body: { sort_order: -1 } },
  ]);
});

test("folders drag only between top-level rows and never nest", async () => {
  const ui = app();
  seedFolders(ui);
  ui.run('view = "inbox"; renderPage();');
  const calls = recorder(ui);
  startDrag(ui, "folder", "someday");
  dragAt(ui, "lists", navRow(ui, "errands"), 10);
  assert.equal(ui.run("dropInto"), null);
  assert.equal(gap(ui).inner, false);
  assert.deepEqual(sidebar(ui), ["work", "errands", "shop", "bank", "<gap>", "home", "someday"]);
  dragAt(ui, "lists", navRow(ui, "shop"), 2);
  assert.deepEqual(sidebar(ui), ["work", "errands", "shop", "bank", "<gap>", "home", "someday"]);
  dragAt(ui, "lists", navRow(ui, "work"), 2);
  assert.deepEqual(sidebar(ui), ["<gap>", "work", "errands", "shop", "bank", "home", "someday"]);
  dragAt(ui, "lists", navRow(ui, "work"), 2, "drop");
  await settle(ui);
  assert.deepEqual(calls.map((call) => call.path), ["/api/folders/someday", "/api/lists/work", "/api/folders/errands", "/api/lists/home"]);
});

test("canceling a drag clears the preview and saves nothing; outside drags are ignored", async () => {
  const ui = app();
  const calls = workView(ui, workItems());
  const ul = group(ui, "calls").ul;
  const handle = startDrag(ui, "task", "x");
  dragAt(ui, "content", taskRow(ui, "c"), 12);
  assert.equal(ul.childNodes.length, 3);
  ui.fire("keydown", { key: "Escape", target: ui.element("page"), preventDefault() {} });
  assert.equal(ul.childNodes.length, 2);
  assert.equal(ui.run("dragging"), null);
  assert.equal(dragAt(ui, "content", taskRow(ui, "c"), 12, "drop").defaultPrevented, false);

  startDrag(ui, "task", "x");
  dragAt(ui, "lists", navRow(ui, "home"), 10);
  assert.match(navRow(ui, "home").className, /drop-into/);
  handle.fire("dragend");
  assert.doesNotMatch(navRow(ui, "home").className, /drop-into/);
  assert.equal(ui.run("dragging"), null);

  // Moving to an area that rejects the drag clears the preview, so a drop there does nothing.
  startDrag(ui, "task", "x");
  dragAt(ui, "content", taskRow(ui, "c"), 12);
  assert.ok(gap(ui));
  ui.fire("dragover", { defaultPrevented: false });
  assert.equal(gap(ui), null);
  handle.fire("dragend");

  // Drags from other pages or apps never start here.
  assert.equal(dragAt(ui, "lists", navRow(ui, "home"), 10).defaultPrevented, false);
  assert.equal(dragAt(ui, "lists", navRow(ui, "home"), 10, "drop").defaultPrevented, false);
  await settle(ui);
  assert.deepEqual(calls, []);
  assert.equal(ul.childNodes.length, 2);
});

test("no permanent drop rows exist; the Inbox is one flat queue without sections", async () => {
  assert.doesNotMatch(page, /drop here/i);
  const ui = app();
  seedFolders(ui, [
    item("a"), item("stale", { section_id: "old" }), item("w", { list_id: "work" }),
  ], { sections: [
    { id: "old", name: "Old Inbox section", list_id: "inbox", sort_order: 0, created_at: at(0) },
    { id: "calls", name: "Calls", list_id: "work", sort_order: 0, created_at: at(1) },
  ] });
  ui.run('view = "work"; renderPage();');
  const all = [...descendants(ui.element("content")), ...descendants(ui.element("lists"))];
  assert.equal(all.some((node) => /drop-gap|drop-into/.test(node.className || "")), false);
  assert.equal(ui.element("new-section").hidden, false);

  ui.run('view = "inbox"; renderPage();');
  const content = descendants(ui.element("content"));
  assert.equal(content.some((node) => node.tagName === "H3"), false);
  assert.doesNotMatch(texts(ui.element("content")), /No section|Old Inbox section/);
  assert.deepEqual(content.filter((node) => node.dataset?.item).map((node) => node.dataset.item), ["a", "stale"]);
  assert.equal(ui.element("new-section").hidden, true);

  const calls = recorder(ui);
  ui.set("prompt", () => "Nope");
  ui.element("new-section").fire("click");
  await settle(ui);
  assert.deepEqual(calls, []);

  ui.run('openEditor(data.items.find(i => i.id === "stale"));');
  assert.equal(ui.element("edit-section-field").hidden, true);
  assert.deepEqual(ui.element("edit-section").childNodes.map((option) => option.textContent), ["(none)"]);
  const choices = ui.element("edit-list").childNodes;
  assert.deepEqual(choices.map((node) => node.textContent || node.label), ["Inbox", "Work", "Errands", "Home", "Someday"]);
  assert.deepEqual(choices[2].childNodes.map((option) => option.textContent), ["Shop", "Bank"]);
  ui.element("edit-list").value = "work";
  ui.element("edit-list").fire("change");
  assert.equal(ui.element("edit-section-field").hidden, false);
  assert.deepEqual(ui.element("edit-section").childNodes.map((option) => option.textContent), ["(none)", "Calls"]);
  ui.element("edit-list").value = "inbox";
  ui.element("edit-list").fire("change");
  ui.element("edit-section").value = "old";
  await ui.element("edit-form").fire("submit");
  assert.equal(calls[0].path, "/api/items/stale");
  assert.equal(calls[0].body.section_id, null);
  assert.equal(calls[0].body.list_id, "inbox");
});
