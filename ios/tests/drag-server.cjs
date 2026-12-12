// Synthetic, loopback-only backend for the iOS gesture tests. Never points at a real server.
const http = require("node:http");

const time = "2026-12-01T08:00:00Z";
let state, patches, failNext, reads;
function reset() {
  state = {
    folders: [{ id: "home", name: "Home", sort_order: 1, created_at: time }],
    lists: [
      { id: "inbox", name: "Inbox", sort_order: 0, folder_id: null },
      { id: "errands", name: "Errands", sort_order: 0, folder_id: null },
      { id: "groceries", name: "Groceries", sort_order: 0, folder_id: "home" },
      { id: "work", name: "Work", sort_order: 2, folder_id: null },
    ].map(list => ({ ...list, color: null, icon: null, created_at: time })),
    sections: [
      { id: "dairy", list_id: "groceries", name: "Dairy", sort_order: 0, created_at: time },
      { id: "produce", list_id: "groceries", name: "Produce", sort_order: 1, created_at: time },
    ],
    items: [
      ["alpha", "Alpha", "inbox", null],
      ["bravo", "Bravo", "inbox", null],
      ["charlie", "Charlie", "inbox", null],
      ["bread", "Bread", "groceries", null],
      ["milk", "Milk", "groceries", "dairy"],
      ["cheese", "Cheese", "groceries", "dairy"],
    ].map(([id, title, list_id, section_id], sort_order) => ({
      id, title, list_id, section_id, sort_order, notes: "Keep these notes",
      raw_input: null, due_at: null, remind_at: null, priority: 0,
      completed_at: null, notified_at: null, created_at: time, updated_at: time,
    })),
    server_time: time,
  };
  patches = [];
  failNext = false;
  reads = 0;
}
reset();

http.createServer(async (req, res) => {
  res.setHeader("Content-Type", "application/json");
  const reply = (status, body) => { res.writeHead(status); res.end(JSON.stringify(body)); };
  let raw = "";
  for await (const chunk of req) raw += chunk;
  let body;
  try { body = raw ? JSON.parse(raw) : {}; }
  catch { return reply(400, { error: { code: "invalid_json", message: "Invalid JSON" } }); }
  if (req.url === "/reset" && req.method === "POST") {
    reset();
    if (body.long) {
      const template = state.items[0];
      for (let i = 0; i < 40; i++) {
        state.items.push({ ...template, id: `long-${i}`, title: `Task ${i}`, sort_order: 10 + i });
      }
    }
    return reply(200, state);
  }
  if (req.url === "/fail-next" && req.method === "POST") { failNext = true; return reply(200, {}); }
  if (req.url === "/inspect") return reply(200, { ...state, patches, reads });
  if (req.headers.authorization !== "Bearer ios-drag-test") return reply(401, { error: { code: "unauthorized", message: "Test token required" } });
  if (req.method === "GET" && req.url.startsWith("/api/state")) { reads++; return reply(200, state); }
  const completion = req.url.match(/^\/api\/items\/([^/]+)\/complete$/);
  if (req.method === "POST" && completion) {
    const item = state.items.find(value => value.id === completion[1]);
    if (!item) return reply(404, { error: { code: "not_found", message: "Missing test row" } });
    item.completed_at = time;
    return reply(200, item);
  }
  const match = req.url.match(/^\/api\/(items|lists|folders)\/([^/]+)$/);
  if (req.method === "PATCH" && match) {
    if (failNext) {
      failNext = false;
      return reply(503, { error: { code: "unavailable", message: "Test save failed" } });
    }
    const item = state[match[1]].find(value => value.id === match[2]);
    if (!item) return reply(404, { error: { code: "not_found", message: "Missing test row" } });
    patches.push({ id: item.id, ...body });
    Object.assign(item, body);
    return reply(200, item);
  }
  if (req.method === "DELETE" && match) {
    state[match[1]] = state[match[1]].filter(value => value.id !== match[2]);
    res.writeHead(204);
    return res.end();
  }
  return reply(404, { error: { code: "not_found", message: `${req.method} ${req.url}` } });
}).listen(18092, "127.0.0.1", () => console.log("iOS drag fixture listening on 127.0.0.1:18092"));
