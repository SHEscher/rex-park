-- Park idle Rex sessions on disk and bring them back later.
--
-- Parking saves a session's tabs, splits, pane folders and agent resume commands to
-- ~/.local/share/rex/parked/<name>.json and then closes the session. Unparking rebuilds the session
-- and resumes each agent (Claude Code, pi, or anything else Rex keeps a resume record for) in its pane.
--
-- Written for Rex 1.0.1 (server and CLI, API revision 31).
--
-- Actions (bind them to keys in init.lua, or run them with rex do):
--   park    rex do park session=NAME [yes=true] [force=true]   (no session: pick in the app)
--   unpark  rex do unpark name=NAME                            (no name: pick in the app)
--   parked         rex do parked --json          (in the app: view-only list)
--   open_sessions  rex do open_sessions --json   (in the app: view-only list)

local TERM = "com.superlogical.terminal"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"
local HOME = os.getenv("HOME")
local PARK_DIR = HOME .. "/.local/share/rex/parked"
local ARCHIVE_DIR = PARK_DIR .. "/.archive"

-- Fallback for an agent that runs in a pane without a resume record. Rex records Claude Code (through
-- its hook) and pi (from 1.6.1 on) by itself; this only continues the latest conversation in the folder.
local FALLBACK_RESUME = {
  claude = { "claude", "--continue" },
  pi = { "pi", "--continue" },
}

local SHELLS = { zsh = true, bash = true, fish = true, sh = true, dash = true, nu = true, ksh = true, tcsh = true }

-- Helpers -------------------------------------------------------------------------------------------

local function fail(msg)
  error(msg, 0)
end

local function basename(path)
  return (tostring(path or ""):match("([^/]+)$")) or ""
end

local function plural(n, word)
  return n .. " " .. word .. (n == 1 and "" or "s")
end

local function shell_quote(s)
  s = tostring(s)
  if s:match("^[%w%._/:=@,+%-]+$") then
    return s
  end
  return "'" .. (s:gsub("'", [['\'']])) .. "'"
end

local function command_line(argv)
  local parts = {}
  for i, a in ipairs(argv) do
    parts[i] = shell_quote(a)
  end
  return table.concat(parts, " ")
end

local function short_command(argv)
  local s = command_line(argv)
  if #s > 40 then
    s = s:sub(1, 39) .. "…"
  end
  return s
end

local function home_short(path)
  if path and path:sub(1, #HOME) == HOME then
    return "~" .. path:sub(#HOME + 1)
  end
  return path
end

-- Parked files are named after the session label, reduced to characters that are safe in a file name.
local function file_name(label)
  return (tostring(label or "session"):gsub("[^%w%._%-]", "_"))
end

local function now_local()
  return os.date("%Y-%m-%dT%H:%M:%S")
end

local function stamp()
  return os.date("%Y%m%d-%H%M%S")
end

local function ensure_dirs()
  local r, err = rex.exec({ "mkdir", "-p", ARCHIVE_DIR })
  if r == nil or not r.ok then
    fail("cannot create " .. ARCHIVE_DIR .. ": " .. tostring(err or r.stderr))
  end
end

local function dir_exists(path)
  local r = rex.exec({ "test", "-d", path })
  return r ~= nil and r.ok
end

local function read_json(path)
  local f, err = io.open(path, "r")
  if not f then
    return nil, err
  end
  local text = f:read("*a")
  f:close()
  return rex.json.decode(text)
end

local function write_json(path, value)
  local text, err = rex.json.encode(value, { indent = true })
  if not text then
    fail("cannot encode " .. path .. ": " .. tostring(err))
  end
  local tmp = path .. ".tmp"
  local f, ferr = io.open(tmp, "w")
  if not f then
    fail("cannot write " .. tmp .. ": " .. tostring(ferr))
  end
  f:write(text, "\n")
  f:close()
  local ok, rerr = os.rename(tmp, path)
  if not ok then
    fail("cannot move " .. tmp .. " to " .. path .. ": " .. tostring(rerr))
  end
end

local function each_pane(node, fn)
  if node.pane then
    fn(node.pane)
  elseif node.split then
    each_pane(node.split.before, fn)
    each_pane(node.split.after, fn)
  end
end

-- Sessions ------------------------------------------------------------------------------------------

local function list_sessions()
  local res, err = rex.call("session.list", {})
  if not res then
    fail("session.list: " .. tostring(err))
  end
  return res.sessions or {}
end

-- Find an open session by exact label, full ID or ID suffix.
local function find_session(name)
  local sessions = list_sessions()
  local matches = {}
  for _, s in ipairs(sessions) do
    if s.label == name then
      table.insert(matches, s)
    end
  end
  if #matches == 0 then
    for _, s in ipairs(sessions) do
      local id = s.session_id or ""
      if id == name or (#name >= 6 and id:sub(-#name) == name) then
        table.insert(matches, s)
      end
    end
  end
  if #matches == 1 then
    return matches[1]
  elseif #matches > 1 then
    fail("'" .. name .. "' matches more than one session; pass its full ID")
  end
  fail("no open session named '" .. name .. "'")
end

-- Capture -------------------------------------------------------------------------------------------

-- An action can only read sessions it is attached to, and starts attached to its own one only.
local function view_session(sid)
  local view, err = rex.session.view({ session_id = sid })
  if not view and tostring(err):find("not attached", 1, true) then
    rex.call("session.attach", { session_id = sid })
    view, err = rex.session.view({ session_id = sid })
  end
  return view, err
end

local function term_call(sid, bid, method)
  local res = rex.block.call(TERM, method, { session_id = sid, block_id = bid })
  return res or {}
end

-- Describe one pane: its folder, the command that resumes its agent, and whether it is busy.
local function inspect_pane(sid, blk)
  local pane = {}
  if blk.flavor ~= SHELL_FLAVOR then
    pane.cwd = HOME
    pane.note = "a " .. tostring(blk.flavor) .. " pane comes back as a shell"
    return pane
  end

  local fg = term_call(sid, blk.block_id, "process").foreground or {}
  local fg_name = basename(fg.name)
  local is_shell = SHELLS[fg_name] or (fg.argv0 or ""):sub(1, 1) == "-"
  pane.cwd = fg.cwd

  for _, r in ipairs(term_call(sid, blk.block_id, "program_resume_records").records or {}) do
    if r.chosen and r.trusted and r.command and #r.command > 0 then
      pane.resume = r.command
      pane.program = r.program or r.rule or basename(r.command[1])
      if r.cwd and r.cwd ~= "" then
        pane.cwd = r.cwd
      end
      break
    end
  end

  if not pane.resume and not is_shell and fg_name ~= "" then
    local program = fg_name
    if program == "node" and (term_call(sid, blk.block_id, "title").title or ""):match("^π") then
      program = "pi"
    end
    if FALLBACK_RESUME[program] then
      pane.resume = FALLBACK_RESUME[program]
      pane.program = program
      pane.guessed = true
    else
      pane.note = program .. " is running and comes back as a shell"
    end
  end

  for _, r in ipairs(term_call(sid, blk.block_id, "program_status").records or {}) do
    if r.state == "working" or r.state == "blocked" then
      local who = pane.program or r.app or fg_name
      pane.busy = who .. (r.state == "blocked" and " is waiting for your answer" or " is working")
    end
  end

  pane.cwd = pane.cwd or HOME
  return pane
end

local function capture_layout(node, sid, blocks)
  if node.block_id then
    local blk = blocks[node.block_id] or { block_id = node.block_id, flavor = SHELL_FLAVOR }
    return { pane = inspect_pane(sid, blk) }
  end
  local s = node.split
  if not s then
    fail("unknown layout node in session " .. sid)
  end
  return {
    split = {
      direction = s.direction,
      ratio = s.ratio,
      before = capture_layout(s.before, sid, blocks),
      after = capture_layout(s.after, sid, blocks),
    },
  }
end

-- Snapshot a session and summarise what parking it would save.
local function prepare(sess)
  local sid = sess.session_id
  local view, err = view_session(sid)
  if not view then
    fail("cannot read session " .. tostring(sess.label) .. ": " .. tostring(err))
  end

  local snap = { version = 1, label = view.label or sess.label, parked_at = now_local(), windows = {} }
  local floating = 0
  for _, win in ipairs(view.windows or {}) do
    local w = {}
    if win.label and not win.label:match("^Window %x+$") then
      w.label = win.label
    end
    for _, layer in ipairs(win.layers or {}) do
      local blocks = {}
      for _, b in ipairs(layer.blocks or {}) do
        blocks[b.block_id] = b
      end
      if layer.kind == "tiled" and layer.layout and not w.layout then
        w.layout = capture_layout(layer.layout, sid, blocks)
      else
        floating = floating + #(layer.blocks or {})
      end
    end
    if w.layout then
      table.insert(snap.windows, w)
      if win.window_id == view.active_window_id then
        snap.active_window = #snap.windows
      end
    end
  end

  local panes, resumes, programs, busy, notes = 0, {}, {}, {}, {}
  for _, w in ipairs(snap.windows) do
    each_pane(w.layout, function(p)
      panes = panes + 1
      if p.resume then
        table.insert(resumes, short_command(p.resume) .. (p.guessed and " (guessed)" or ""))
        table.insert(programs, p.program)
      end
      if p.busy then
        table.insert(busy, p.busy)
      end
      if p.note then
        table.insert(notes, p.note)
      end
    end)
  end
  if floating > 0 then
    table.insert(notes, plural(floating, "floating pane") .. " not saved")
  end

  local lines = { string.format("%s: %s, %s", snap.label, plural(#snap.windows, "tab"), plural(panes, "pane")) }
  for _, r in ipairs(resumes) do
    table.insert(lines, "  resumes " .. r)
  end
  for _, b in ipairs(busy) do
    table.insert(lines, "  BUSY: " .. b)
  end
  for _, n in ipairs(notes) do
    table.insert(lines, "  note: " .. n)
  end

  return {
    session = sess,
    snap = snap,
    busy = #busy > 0,
    summary = {
      session = snap.label,
      session_id = sid,
      tabs = #snap.windows,
      panes = panes,
      agents = table.concat(programs, ", "),
      busy = #busy > 0,
      text = table.concat(lines, "\n"),
    },
  }
end

-- Save the snapshot, check it reads back, then close the session.
local function commit(prep)
  local snap = prep.snap
  if #snap.windows == 0 then
    fail(snap.label .. ": nothing to save")
  end
  ensure_dirs()
  local base = file_name(snap.label)
  local path = PARK_DIR .. "/" .. base .. ".json"
  local old = io.open(path, "r")
  if old then
    old:close()
    os.rename(path, ARCHIVE_DIR .. "/" .. base .. "-replaced-" .. stamp() .. ".json")
  end
  write_json(path, snap)

  local check = read_json(path)
  if not check or not check.windows or #check.windows ~= #snap.windows then
    fail(path .. " doesn't read back; " .. snap.label .. " was left open")
  end

  local ok, err = rex.call("session.destroy", { session_id = prep.session.session_id, undoable = true })
  if not ok then
    fail("saved " .. path .. " but closing " .. snap.label .. " failed: " .. tostring(err))
  end
  local result = prep.summary
  result.file = path
  return result
end

-- Restore -------------------------------------------------------------------------------------------

local function build_layout(node)
  if node.pane then
    local p = node.pane
    local options = { cwd = HOME }
    if p.cwd and dir_exists(p.cwd) then
      options.cwd = p.cwd
      if p.resume then
        options.initial_input = command_line(p.resume) .. "\r"
      end
    end
    return rex.layout.block({ flavor = SHELL_FLAVOR, options = options })
  end
  local s = node.split
  local make = (s.direction == "vertical") and rex.layout.vertical or rex.layout.horizontal
  return make(s.ratio or 0.5, build_layout(s.before), build_layout(s.after))
end

local function list_parked()
  local items = {}
  local r = rex.exec({ "/bin/ls", "-1", PARK_DIR })
  if not r or not r.ok then
    return items
  end
  for line in r.stdout:gmatch("[^\n]+") do
    local name = line:match("^(.+)%.json$")
    local snap = name and read_json(PARK_DIR .. "/" .. line)
    if snap and snap.windows then
      local panes, agents = 0, {}
      for _, w in ipairs(snap.windows) do
        each_pane(w.layout, function(p)
          panes = panes + 1
          if p.program then
            table.insert(agents, p.program)
          end
        end)
      end
      table.insert(items, {
        name = name,
        label = snap.label or name,
        parked_at = snap.parked_at or "",
        tabs = #snap.windows,
        panes = panes,
        agents = table.concat(agents, ", "),
      })
    end
  end
  table.sort(items, function(a, b)
    return a.parked_at > b.parked_at
  end)
  return items
end

local function unpark_one(name)
  local base = file_name(name)
  local path = PARK_DIR .. "/" .. base .. ".json"
  local snap, err = read_json(path)
  if not snap or not snap.windows then
    fail("no parked session '" .. name .. "' (" .. tostring(err or "unreadable file") .. ")")
  end
  for _, s in ipairs(list_sessions()) do
    if s.label == snap.label then
      fail("a session named '" .. snap.label .. "' is already open")
    end
  end

  local windows = {}
  for _, w in ipairs(snap.windows) do
    table.insert(windows, { window_label = w.label, layout = build_layout(w.layout) })
  end
  local res, cerr = rex.call("session.create", { label = snap.label, initial_windows = windows })
  if not res then
    fail("cannot create session '" .. snap.label .. "': " .. tostring(cerr))
  end

  local created = res.initial_windows or {}
  local active = snap.active_window and created[snap.active_window]
  if active then
    rex.session.focus_window({ session_id = res.session_id, window_id = active.window_id })
  end

  ensure_dirs()
  os.rename(path, ARCHIVE_DIR .. "/" .. base .. "-unparked-" .. stamp() .. ".json")
  return { session = snap.label, session_id = res.session_id }
end

-- Picker rows for the parked sessions, newest first.
local function parked_items()
  local items = {}
  for _, p in ipairs(list_parked()) do
    local sub = plural(p.tabs, "tab") .. " · " .. plural(p.panes, "pane")
    if p.agents ~= "" then
      sub = sub .. " · " .. p.agents
    end
    table.insert(items, { id = p.name, title = p.label, subtitle = sub, detail = p.parked_at:sub(1, 10), icon = "folder" })
  end
  return items
end

-- True when the action was started from the app (a key or the palette), not with `rex do`.
local function from_app(ctx)
  return ctx.client_id ~= nil and ctx.origin ~= "api"
end

-- Actions -------------------------------------------------------------------------------------------

rex.action({
  name = "park",
  title = "Park Sessions…",
  description = "Save sessions (tabs, splits, folders, Claude and pi conversations) to disk and close them.",
  category = "Sessions",
  keywords = "archive close hide save hibernate",
  args = { session = "string?", yes = "boolean?", force = "boolean?" },
  run = function(ctx, args)
    -- From the CLI: without yes=true this only reports what would be saved.
    if args.session then
      local prep = prepare(find_session(args.session))
      if not args.yes then
        prep.summary.dry_run = true
        return prep.summary
      end
      if prep.busy and not args.force then
        fail(prep.summary.text .. "\nNot parked: an agent is busy. Wait until it's idle, or pass force=true.")
      end
      return commit(prep)
    end

    -- From a key or the palette: choose sessions, then confirm.
    local sessions = list_sessions()
    local items = {}
    for _, s in ipairs(sessions) do
      table.insert(items, {
        id = s.session_id,
        title = s.label or s.session_id,
        icon = "terminal",
        detail = (s.session_id == ctx.session_id) and "this session" or nil,
      })
    end
    local picked = rex.ui.pick({
      title = "Park which sessions?",
      placeholder = "Filter sessions",
      multiple = true,
      confirm = "Next",
      items = items,
    })
    if picked == nil or #picked == 0 then
      return
    end

    local by_id = {}
    for _, s in ipairs(sessions) do
      by_id[s.session_id] = s
    end
    local ready, rows = {}, {}
    for _, id in ipairs(picked) do
      local prep = prepare(by_id[id])
      local first, rest = prep.summary.text:match("^([^\n]*)\n?(.*)$")
      table.insert(rows, {
        id = "info:" .. id,
        title = first,
        subtitle = rest ~= "" and rest:gsub("\n%s*", " · "):gsub("^%s+", "") or nil,
        icon = prep.busy and "clock" or "folder",
        detail = prep.busy and "busy, skipped" or nil,
      })
      if not prep.busy then
        table.insert(ready, prep)
      end
    end
    if #ready == 0 then
      fail("Nothing parked: every chosen session has a busy agent.")
    end
    table.insert(rows, 1, { id = "park", title = "Park and close " .. plural(#ready, "session"), icon = "star" })
    table.insert(rows, { id = "cancel", title = "Cancel" })

    local choice = rex.ui.pick({ title = "Park these sessions?", items = rows })
    if choice ~= "park" then
      return
    end
    -- Close the session this action came from last, so the others are done first.
    table.sort(ready, function(a, b)
      return a.session.session_id ~= ctx.session_id and b.session.session_id == ctx.session_id
    end)
    local done = {}
    for _, prep in ipairs(ready) do
      table.insert(done, commit(prep).session)
    end
    return { parked = table.concat(done, ", ") }
  end,
})

rex.action({
  name = "unpark",
  title = "Unpark Session…",
  description = "Reopen a parked session with its tabs and splits, and resume its agents.",
  category = "Sessions",
  keywords = "restore reopen resume archive",
  args = { name = "string?" },
  run = function(ctx, args)
    local name = args.name
    if not name then
      local items = parked_items()
      if #items == 0 then
        fail("No parked sessions.")
      end
      name = rex.ui.pick({ title = "Unpark which session?", placeholder = "Filter parked sessions", confirm = "Unpark", items = items })
      if name == nil then
        return
      end
    end
    local res = unpark_one(name)
    if from_app(ctx) then
      rex.client.queue("session.select", { session_id = res.session_id })
    end
    return res
  end,
})

-- The two list actions return data for `rex do ... --json`. The app doesn't show return values, so
-- from a key or the palette they show the list in a picker instead. The picker is view only: Enter
-- just closes it, so nothing gets unparked or switched by accident.

rex.action({
  name = "parked",
  title = "List Parked Sessions",
  description = "Show parked sessions (view only; use Unpark Session… to reopen one).",
  category = "Sessions",
  keywords = "archive hibernate saved",
  run = function(ctx)
    if not from_app(ctx) then
      return { parked = list_parked(), dir = home_short(PARK_DIR) }
    end
    local items = parked_items()
    local count = #items
    if count == 0 then
      items = { { id = "", title = "No parked sessions", subtitle = home_short(PARK_DIR) .. " is empty", icon = "folder" } }
    end
    rex.ui.pick({
      title = "Parked sessions (" .. count .. "), view only",
      placeholder = "Filter · Enter closes · reopen with Unpark Session… (⌥⌘O)",
      confirm = "Close",
      items = items,
    })
  end,
})

rex.action({
  name = "open_sessions",
  title = "List Open Sessions",
  description = "Show open sessions with their tabs, panes and agents (view only).",
  category = "Sessions",
  keywords = "agents claude pi overview",
  run = function(ctx)
    local out = {}
    for _, s in ipairs(list_sessions()) do
      local ok, prep = pcall(prepare, s)
      local row = { session = s.label or s.session_id, session_id = s.session_id, here = s.session_id == ctx.session_id }
      if ok then
        row.tabs, row.panes = prep.summary.tabs, prep.summary.panes
        row.agents, row.busy = prep.summary.agents, prep.summary.busy
      else
        row.error = tostring(prep)
      end
      table.insert(out, row)
    end
    if not from_app(ctx) then
      return { sessions = out }
    end

    local items = {}
    for _, row in ipairs(out) do
      local sub
      if row.error then
        sub = "error: " .. row.error
      else
        sub = plural(row.tabs, "tab") .. " · " .. plural(row.panes, "pane")
        if row.agents ~= "" then
          sub = sub .. " · " .. row.agents .. (row.busy and " (busy)" or " (idle)")
        end
      end
      table.insert(items, {
        id = row.session_id,
        title = row.session,
        subtitle = sub,
        detail = row.here and "this session" or nil,
        icon = row.busy and "clock" or "terminal",
      })
    end
    rex.ui.pick({
      title = "Open sessions (" .. #items .. "), view only",
      placeholder = "Filter · Enter closes",
      confirm = "Close",
      items = items,
    })
  end,
})
