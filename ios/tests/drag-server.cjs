// Synthetic, loopback-only backend for the iOS gesture tests. Never points at a real server.
const http = require("node:http");

const PORT = Number(process.env.PORT || 18092);
const time = "2026-12-01T08:00:00Z";
let state, patches, failNext, reads, subtasks, nextSubtask;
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
  subtasks = new Map();
  nextSubtask = 0;
}

// Richer data for visual review: colored lists, folders, sections, and due dates around now.
function seedDemo() {
  const at = (days, hour, minute = 0) => {
    const date = new Date();
    date.setDate(date.getDate() + days);
    date.setHours(hour, minute, 0, 0);
    return date.toISOString();
  };
  const list = (id, name, color, icon, sort_order, folder_id = null) =>
    ({ id, name, color, icon, sort_order, folder_id, created_at: time });
  state.folders = [
    { id: "personal", name: "Personal", sort_order: 1, created_at: time },
    { id: "projects", name: "Projects", sort_order: 3, created_at: time },
  ];
  state.lists = [
    list("inbox", "Inbox", null, null, 0),
    list("groceries", "Groceries", "green", "cart.fill", 0),
    list("fitness", "Fitness", "red", "figure.run", 0, "personal"),
    list("reading", "Reading", "purple", "book.fill", 1, "personal"),
    list("travel", "Travel", "orange", "airplane", 2, "personal"),
    list("work", "Work", "blue", "briefcase.fill", 2),
    list("side", "Side Project", "indigo", "hammer.fill", 0, "projects"),
    list("reno", "Home Reno", "brown", "house.fill", 1, "projects"),
    list("ideas", "Ideas", "yellow", "lightbulb.fill", 4),
    list("finance", "Finance", "teal", "creditcard.fill", 5),
  ];
  state.sections = [
    { id: "produce", list_id: "groceries", name: "Produce", sort_order: 0, created_at: time },
    { id: "dairy", list_id: "groceries", name: "Dairy", sort_order: 1, created_at: time },
    { id: "now", list_id: "work", name: "This Week", sort_order: 0, created_at: time },
    { id: "later", list_id: "work", name: "Later", sort_order: 1, created_at: time },
  ];
  const rows = [
    ["call-dentist", "Call the dentist", "inbox", null, "Ask about the cleaning on the 14th", null, 0],
    ["passport", "Renew passport", "inbox", null, "", at(9, 12), 2],
    ["desk", "Look into a standing desk", "inbox", null, "", null, 0],
    ["birthday", "Plan Sam's birthday dinner", "inbox", null, "Somewhere with a patio. Four people, maybe five.", at(3, 18), 1],
    ["priya", "Reply to Priya about the roadmap", "inbox", null, "", at(0, 15), 3],
    ["bananas", "Bananas", "groceries", null, "", null, 0],
    ["spinach", "Baby spinach", "groceries", "produce", "", null, 0],
    ["limes", "Limes", "groceries", "produce", "", null, 0],
    ["milk", "Oat milk", "groceries", "dairy", "The barista one", null, 0],
    ["yogurt", "Greek yogurt", "groceries", "dairy", "", null, 0],
    ["run", "Long run", "fitness", null, "10 miles, easy pace", at(0, 7), 1],
    ["stretch", "Stretch for 15 minutes", "fitness", null, "", at(0, 21), 0],
    ["book", "Finish the chapter", "reading", null, "Chapter 9", null, 0],
    ["flights", "Book flights to Lisbon", "travel", null, "Check points first", at(-1, 17), 2],
    ["roadmap", "Draft the Q1 roadmap", "work", "now", "Three themes, one page", at(0, 11), 3],
    ["review", "Review Alex's design doc", "work", "now", "", at(0, 16, 30), 2],
    ["offsite", "Book the offsite venue", "work", "later", "", at(6, 10), 0],
    ["landing", "Sketch the landing page", "side", null, "", null, 0],
    ["tile", "Pick bathroom tile", "reno", null, "Samples are on the counter", at(2, 10), 0],
    ["idea", "Habit tracker with widgets", "ideas", null, "", null, 0],
    ["taxes", "Gather tax documents", "finance", null, "1099s and receipts", at(-2, 9), 3],
    ["done1", "Pay electric bill", "finance", null, "", null, 0, at(-1, 10)],
  ];
  state.items = rows.map(([id, title, list_id, section_id, notes, due_at, priority, completed_at], index) => ({
    id, title, list_id, section_id, sort_order: index - rows.length, notes,
    raw_input: null, due_at, remind_at: null, priority, completed_at: completed_at || null,
    notified_at: null, created_at: time, updated_at: time,
  }));
}

function tomorrowAt(timeZone, hour) {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "numeric",
    day: "numeric",
  }).formatToParts(new Date());
  const values = Object.fromEntries(parts.map(part => [part.type, part.value]));
  const localDate = new Date(Date.UTC(
    Number(values.year),
    Number(values.month) - 1,
    Number(values.day) + 1,
    hour,
  ));
  const offsetName = new Intl.DateTimeFormat("en-US", {
    timeZone,
    timeZoneName: "longOffset",
  }).formatToParts(localDate).find(part => part.type === "timeZoneName")?.value;
  const offset = offsetName?.match(/^GMT([+-])(\d{2}):(\d{2})$/);
  if (offsetName !== "GMT" && !offset) {
    throw new Error(`Could not determine UTC offset for ${timeZone}`);
  }
  const offsetMinutes = offset
    ? (offset[1] === "+" ? 1 : -1) * (Number(offset[2]) * 60 + Number(offset[3]))
    : 0;
  return new Date(localDate.getTime() - offsetMinutes * 60_000).toISOString();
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
    if (body.demo) seedDemo();
    if (body.detailLong) {
      const workItems = state.items.filter(item => item.list_id === "work");
      const template = workItems[workItems.length - 1];
      for (let i = 1; i <= 20; i++) {
        state.items.push({
          ...template,
          id: `long-work-${i}`,
          title: `Prepare work item ${i}`,
          sort_order: state.items.length,
        });
      }
    }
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
  if (req.method === "GET" && new URL(req.url, "http://localhost").pathname === "/api/items") {
    const query = new URL(req.url, "http://localhost").searchParams.get("q")?.toLowerCase() || "";
    const items = state.items.filter(item => `${item.title} ${item.notes}`.toLowerCase().includes(query));
    return reply(200, { items });
  }
  if (req.method === "POST" && req.url === "/api/capture/preview") {
    return reply(200, {
      items: [{
        list_id: "work", section_id: null, title: "Reviewed task", notes: "",
        due_at: "2026-12-13T17:00:00Z", remind_at: null, recurrence: null, priority: 0,
      }],
      warning: null,
    });
  }
  const checklist = req.url.match(/^\/api\/items\/([^/]+)\/subtasks(?:\/([^/]+))?$/);
  if (checklist) {
    const [, parent, id] = checklist;
    const missing = { error: { code: "not_found", message: "Missing test row" } };
    if (!state.items.some(item => item.id === parent)) return reply(404, missing);
    if (!subtasks.has(parent)) subtasks.set(parent, []);
    const rows = subtasks.get(parent);
    if (!id && req.method === "GET") return reply(200, rows);
    if (!id && req.method === "POST") {
      const row = { id: `step-${++nextSubtask}`, title: body.title, completed: false };
      rows.push(row);
      return reply(201, row);
    }
    const index = rows.findIndex(row => row.id === id);
    if (index < 0) return reply(404, missing);
    if (req.method === "PATCH") return reply(200, Object.assign(rows[index], body));
    if (req.method === "DELETE") {
      rows.splice(index, 1);
      return reply(204);
    }
  }
  const create = req.url.match(/^\/api\/(items|lists|folders|sections)$/);
  if (req.method === "POST" && create) {
    const defaults = {
      items: { section_id: null, notes: "", raw_input: null, due_at: null, remind_at: null, priority: 0, sort_order: 0, completed_at: null, notified_at: null },
      lists: { color: null, icon: null, sort_order: 0, folder_id: null },
      folders: { sort_order: 0 },
      sections: { sort_order: 0 },
    }[create[1]];
    const record = { id: `new-${create[1]}-${state[create[1]].length}`, ...defaults, ...body, created_at: time, updated_at: time };
    state[create[1]].push(record);
    return reply(201, record);
  }
  if (req.method === "POST" && req.url === "/api/capture") {
    if (Array.isArray(body.preview_items)) {
      const records = body.preview_items.map((item, index) => ({
        id: `captured-${state.items.length + index}`,
        list_id: item.list_id, section_id: item.section_id ?? null,
        title: item.title, notes: item.notes ?? "", raw_input: body.text,
        due_at: item.due_at ?? null, remind_at: item.remind_at ?? null,
        recurrence: item.recurrence ?? null, priority: item.priority ?? 0,
        sort_order: state.items.length + index, completed_at: null, notified_at: null,
        created_at: time, updated_at: time,
      }));
      state.items.push(...records);
      return reply(201, { items: records, warning: null });
    }
    const parsedMilkExample = body.text?.trim().toLowerCase().replace(/\s+/g, " ") === "buy milk tomorrow at 5pm";
    const record = {
      id: `captured-${state.items.length}`,
      title: parsedMilkExample ? "Buy milk" : body.text,
      list_id: "inbox", section_id: null, notes: "", raw_input: body.text,
      due_at: parsedMilkExample ? tomorrowAt(body.timezone || "UTC", 17) : null,
      remind_at: null, priority: 0, sort_order: 0, completed_at: null,
      notified_at: null, created_at: time, updated_at: time,
    };
    state.items.push(record);
    return reply(200, { items: [record], warning: null });
  }
  const snooze = req.url.match(/^\/api\/items\/([^/]+)\/snooze$/);
  if (req.method === "POST" && snooze) {
    const item = state.items.find(value => value.id === snooze[1]);
    if (!item) return reply(404, { error: { code: "not_found", message: "Missing test row" } });
    item.remind_at = body.until || new Date(Date.now() + (body.minutes || 60) * 60000).toISOString();
    return reply(200, item);
  }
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
}).listen(PORT, "127.0.0.1", () => console.log(`iOS drag fixture listening on 127.0.0.1:${PORT}`));
