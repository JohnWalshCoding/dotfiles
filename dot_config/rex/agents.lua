-- A list of the coding agents on every connected machine, whoever needs an answer first, and then of
-- the projects that have none. Choosing an agent goes to its tab. Choosing a project starts a
-- coordinator there and goes to it. It never types into an agent.
--
-- This file is used in three ways. init.lua loads it to define the action. The action then runs it
-- once per machine with `rex -S MACHINE do`, side by side, so that one that doesn't answer can be
-- given up on. (Calls through rex.server() wait their turn, and up to 10 seconds each.) To start a
-- coordinator, it runs it on that project's machine with a `start` argument.
--
-- In an action, rex.call goes to the server of the session the app is showing, which may be another
-- machine's. rex.exec always runs on this one. So anything about this machine goes through rex.exec.

-- Settings. They apply on every machine, and ~ is the home directory there.
local projects_folder = "~/projects"   -- each Git checkout in it is a project
local claude = "claude"                -- looked for in ~/.local/bin and on the login shell's PATH
local coordinator = "coordinator"      -- the agent to start, if ~/.claude/agents has it
-- Seconds to wait after creating a session on another machine. Rex 1.0.1 learns of it over a separate
-- connection. Asked to go there within about 50 ms, it gave up 5 seconds later ("no host lists it"),
-- though it had already attached to the session. Rex has no way to ask whether it lists a session.
local new_session_pause = 1

local terminal = "com.superlogical.terminal"

local function basename(path)
  return path and path:match("([^/\\]+)[/\\]*$")
end

-- One record to stand for the terminal: a prompt anywhere in it, then unfinished work, then the main record.
local function main_record(records)
  local rank = { blocked = 1, working = 2 }
  local best
  for _, r in ipairs(records) do
    local a, b = rank[r.state] or 3, best and (rank[best.state] or 3)
    if not best or a < b or (a == b and #(r.id or "") < #(best.id or "")) then best = r end
  end
  return best
end

-- ---------------------------------------------------------------- run by `rex do`: on one machine

local function sessions()
  local all, err = rex.call("session.attach_all", { event_scope = "session" })
  if not all then error(err, 0) end
  return all.sessions or {}
end

-- A session's terminals, each with its window. None if the session has closed.
local function terminals(session)
  local found, view = {}, rex.call("session.view", { session_id = session.session_id }) or {}
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.creator_name == terminal then
          found[#found + 1] = { window = window, label = block.label,
                                where = { session_id = session.session_id, block_id = block.block_id } }
        end
      end
    end
  end
  return found
end

local function place(term)
  return { session_id = term.where.session_id, window_id = term.window.window_id, block_id = term.where.block_id,
           focused = term.window.focused_block_id == term.where.block_id }
end

-- The projects with no agent running. Rex lists folders through a terminal; `where` says which.
local function idle_projects(where, agents, open)
  local function list(path, prefix)
    local found = rex.block.call(terminal, "list_dir", {
      session_id = where.session_id, block_id = where.block_id, path = path, prefix = prefix, files = prefix ~= nil })
    return found and found.status == "ok" and found or { entries = {} }
  end
  local function has(path, name)
    for _, entry in ipairs(list(path, name).entries or {}) do
      if entry.name == name then return true end
    end
    return false
  end

  local folder = list(projects_folder)
  local busy = {}
  for _, agent in ipairs(agents) do
    if agent.running then
      busy[agent.project] = true
      local inside = folder.path and agent.cwd and agent.cwd:sub(1, #folder.path + 1) == folder.path .. "/"
      if inside then busy[agent.cwd:sub(#folder.path + 2):match("^[^/]+") or ""] = true end
    end
  end

  local projects = {}
  for _, entry in ipairs(folder.entries or {}) do
    local name = entry.name
    if name:sub(1, 1) ~= "." and not busy[name] and has(folder.path .. "/" .. name, ".git") then
      projects[#projects + 1] = { name = name, path = folder.path .. "/" .. name, open = open[name] or false }
    end
  end
  if #projects > 0 then
    local agent = has("~/.claude/agents", coordinator .. ".md")
    for _, project in ipairs(projects) do project.coordinator = agent end
  end
  return projects
end

local function collect()
  local agents, open, somewhere = {}, {}, nil
  for _, session in ipairs(sessions()) do
    open[session.label] = true
    -- A session or terminal may close while we look. Leave it out.
    for _, term in ipairs(terminals(session)) do
      somewhere = somewhere or term.where
      local status = rex.block.call(terminal, "program_status", term.where)
      local record = status and main_record(status.records or {})
      if record then
        local process = rex.block.call(terminal, "process", term.where) or {}
        local cwd = (process.foreground or process.child or {}).cwd
        -- Rex calls a tab nobody named "Window 1a2b3c4d". The agent's directory says more.
        local name = term.window.label or ""
        if name == "" or name:match("^Window %x+$") then
          name = cwd ~= process.home and basename(cwd) or session.label
        end
        local agent = place(term)
        agent.name, agent.project, agent.record, agent.cwd = name, session.label, record, cwd
        -- "Finished" and "Failed" stay after the program quits, when something else is in the foreground.
        agent.running = not (record.owner and process.foreground) or record.owner.pid == process.foreground.pid
        agents[#agents + 1] = agent
      end
    end
  end

  local projects
  if somewhere then
    projects = idle_projects(somewhere, agents, open)
  else
    -- Nothing is open here, so there's no terminal to list folders through. Open one for a moment.
    local made = rex.call("session.create", { label = "looking for projects", initial_windows = { {
      layout = rex.layout.block{ flavor = terminal .. ".shell",
                                 options = { shell = "none", login = false, command = { "/bin/sh" } } } } } })
    if made then
      sessions()  -- attaches to it
      projects = idle_projects({ session_id = made.session_id, block_id = made.initial_windows[1].block_ids[1] }, {}, {})
      rex.call("session.destroy", { session_id = made.session_id })
    end
  end
  return { agents = agents, projects = projects }
end

-- Runs Claude and then becomes an ordinary shell. Rex starts this directly, so the terminal's own process
-- is /bin/sh until Claude quits. It runs with -i, so Claude is the foreground program, as it is when typed
-- at a prompt, and `fg` brings it back if it is suspended. (On a Mac, `set -m` isn't enough for that.)
-- The printf takes Claude's last status off the agent list.
local wrapper = [[
PATH="$HOME/.local/bin:$PATH"
"$SHELL" -lc "exec $*"
while fg 2>/dev/null; do :; done
printf '\033]7501;state=clear\033\\'
exec "$SHELL" -l]]

-- Starts Claude in a project, in its session if that is open, and says where. If a tab started here is
-- still running Claude, which may not have reported its status yet, says where that is instead.
-- Only a new session on another machine needs the pause. In an open one the app already lists the session,
-- and the new tab is its active tab.
local function start_in(project)
  local name = project.coordinator and coordinator or "claude"
  local command = { "/bin/sh", "-ic", wrapper, "sh", claude }
  if project.coordinator then command[6], command[7] = "--agent", coordinator end
  local layout = rex.layout.block{
    flavor = terminal .. ".shell",
    options = { shell = "none", login = false, cwd = project.path, command = command },
  }
  layout.block.label = name

  -- Two of these at once use the same key, so Rex makes one tab and tells both about it. Rex remembers
  -- keys for a while, so after a quick restart it may name an old tab. Then try the next key.
  local problem
  for attempt = 1, 20 do
    local session, before = nil, {}
    for _, s in ipairs(sessions()) do
      if s.label == project.name then
        session = session or s
        for _, term in ipairs(terminals(s)) do
          before[term.window.window_id] = true
          if term.label == name then
            local process = rex.block.call(terminal, "process", term.where) or {}
            -- A terminal that is only just starting has no foreground program yet.
            if not process.foreground or (process.child or {}).argv0 == "/bin/sh" then return place(term) end
          end
        end
      end
    end

    local key = "start " .. attempt .. " " .. project.path:sub(-100)
    local window, made = { window_label = name, layout = layout }, nil
    local new_session = not session
    if session then
      window.session_id, window.idempotency_key = session.session_id, key
      made, problem = rex.call("session.new_window", window)
    else
      made, problem = rex.call("session.create",
        { label = project.name, idempotency_key = key, initial_windows = { window } })
      session = made
      made = made and made.initial_windows[1]
    end
    if not made then break end
    if not before[made.window_id] then
      for _, term in ipairs(terminals(session)) do
        if term.window.window_id == made.window_id then
          if new_session and project.host then rex.sleep(new_session_pause) end
          return place(term)
        end
      end
    end
  end
  error(problem or "Rex didn't open a new tab", 0)
end

-- Only scripts have rex.sleep.
if rex.sleep then
  if rex.args and rex.args.start then return start_in(rex.args.start) end
  return collect()
end

-- ---------------------------------------------------------------- loaded by init.lua: the action

local this_file = debug.getinfo(1, "S").source:gsub("^@", "")

local order = { blocked = 1, error = 1, done = 2, working = 3, idle = 4 }
local words = { error = "Failed", done = "Finished", working = "Working", idle = "Idle" }
local asks = { permission = "Needs your OK", question = "Has a question", auth = "Needs a login" }

-- Seconds since 1970 for a time such as 2026-01-31T09:30:00.123-06:00.
local function parse_time(text)
  local y, mo, d, h, mi, s, zone = (text or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)%.?%d*(.*)$")
  if not y then return nil end
  y, mo = tonumber(y), tonumber(mo)
  if mo <= 2 then y, mo = y - 1, mo + 12 end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
    + math.floor((153 * (mo - 3) + 2) / 5) + d - 719469
  local sign, zh, zm = zone:match("^([+-])(%d+):(%d+)$")
  local offset = sign and (zh * 3600 + zm * 60) * (sign == "-" and -1 or 1) or 0
  return days * 86400 + h * 3600 + mi * 60 + s - offset
end

local function ago(seconds)
  seconds = math.max(0, seconds)
  if seconds < 60 then return seconds .. "s" end
  if seconds < 3600 then return math.floor(seconds / 60) .. "m" end
  if seconds < 86400 then return math.floor(seconds / 3600) .. "h" end
  return math.floor(seconds / 86400) .. "d"
end

local function describe(record, now)
  local text = record.state == "blocked" and (asks[record.kind] or "Waiting for you")
    or words[record.state] or words.idle
  if record.progress then text = text .. " " .. record.progress .. "%" end
  local since = parse_time(record.updated_at)
  if not since then return text end
  -- Rex only knows when the last report came, and a working agent keeps reporting.
  local time = ago(now - since)
  return text .. " · " .. (record.state == "working" and "updated " .. time .. " ago" or time)
end

-- Starts a rex command. `host` is a label from Rex's host list, or nil for this machine.
local function start(host, ...)
  local args = { "--autostart=false", ... }
  if host then table.insert(args, 1, host); table.insert(args, 1, "-S") end
  -- Without these, rex uses this machine's own server and its host list.
  local opts = { env = { REX_SERVER = false, REX_BLOCK = false, REX_SESSION = false } }
  local home = os.getenv("HOME") or ""
  local handle, err
  for _, program in ipairs{
    "rex",
    home .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
    home .. "/.local/bin/rex",
  } do
    handle, err = rex.exec.start({ program, unpack(args) }, opts)
    if handle then return handle end
  end
  error("couldn't run the rex command: " .. tostring(err), 0)
end

-- What a command started above returned, or nil and why there's nothing.
local function answer_of(handle, patience)
  local result = handle:wait(patience)
  if not result then
    handle:kill()
    return nil, "didn't answer"
  end
  local answer = result.ok and rex.json.decode(result.stdout)
  if answer then return answer end
  return nil, "couldn't be read", result.stderr:match("[^\n]+") or "The rex command gave no reason"
end

-- Every agent, the projects without one, and the machines that couldn't be asked. Waits about `patience`
-- seconds for them at most.
local function gather(patience)
  local this, problem, reason = answer_of(start(nil, "do", "--json", "-e",
    "return { host_id = rex.call('server.status').host_id, hosts = (rex.call('hosts.list') or {}).hosts }"), patience)
  if not this then
    error("this Mac's Rex server " .. problem .. (reason and ": " .. reason or ""), 0)
  end

  local connected = {}
  for _, label in ipairs(rex.servers()) do connected[label] = true end
  local asked, missing = { { handle = start(nil, "do", this_file, "--json") } }, {}
  for _, host in ipairs(this.hosts or {}) do
    if host.host_id and host.host_id == this.host_id then
      -- This machine, saved as a host.
    elseif connected[host.label] then
      asked[#asked + 1] = { host = host.label, handle = start(host.label, "do", this_file, "--json") }
    else
      missing[#missing + 1] = { host = host.label, why = "isn't connected",
                                reason = "To connect it, run Connect Host… from the command palette" }
    end
  end

  local agents, projects, waited = {}, {}, patience
  for _, machine in ipairs(asked) do
    local answer, why, reason = answer_of(machine.handle, patience)
    if answer then
      for _, agent in ipairs(answer.agents or {}) do
        agent.host = machine.host
        agent.rank = order[agent.record.state] or order.idle
        agent.since = parse_time(agent.record.updated_at) or 0
        agents[#agents + 1] = agent
      end
      local here = answer.projects or {}
      table.sort(here, function(a, b)
        local x, y = a.name:lower(), b.name:lower()
        if x ~= y then return x < y end
        return a.name < b.name
      end)
      for _, project in ipairs(here) do
        project.host = machine.host
        projects[#projects + 1] = project
      end
    else
      missing[#missing + 1] = { host = machine.host or "This Mac", why = why,
                                reason = reason or "No answer in " .. waited .. " seconds" }
      -- They all started together, so the rest have had their time too.
      if not reason then patience = 0.05 end
    end
  end

  table.sort(agents, function(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.since ~= b.since then
      -- Whoever has waited longest for an answer comes first. Otherwise, the latest news does.
      if a.rank == 1 then return a.since < b.since end
      return a.since > b.since
    end
    return a.block_id < b.block_id
  end)
  return agents, projects, missing
end

local function rows(agents, projects, missing)
  local now, items = os.time(), {}
  for i, agent in ipairs(agents) do
    local title = agent.name
    if agent.project ~= "" and agent.project ~= agent.name then title = title .. " · " .. agent.project end
    if agent.host then title = title .. " · on " .. agent.host end
    items[i] = { id = tostring(i), title = title, detail = describe(agent.record, now),
                 subtitle = agent.record.msg or agent.record.title or agent.record.effective_app }
  end
  if #agents == 0 then
    items[1] = { id = "none", title = "No agents are running",
                 subtitle = "An agent is listed once it reports its status to Rex" }
  end
  for i, project in ipairs(projects) do
    items[#items + 1] = {
      id = "start " .. i,
      title = project.name .. (project.host and " · on " .. project.host or ""),
      detail = project.coordinator and "Start a coordinator" or "Start plain Claude",
      subtitle = (project.open and "New tab in its open session" or "Not open yet")
        .. (project.coordinator and "" or ". This machine has no coordinator agent file"),
    }
  end
  for _, m in ipairs(missing) do
    items[#items + 1] = { id = "missing " .. m.host, title = m.host .. " " .. m.why,
                          subtitle = "Its agents and projects aren't in this list. Choose this to see why." }
  end
  return items
end

-- Shows a list. Returns the chosen row's id, or nil if it was closed.
local function pick(question)
  local id, why, detail = rex.ui.pick(question)
  if id == nil and why ~= "cancelled" and why ~= "timeout" then
    error("couldn't show the list: " .. (detail or why), 0)
  end
  return id
end

local function go_to(agent)
  if not agent.focused then
    -- One pane of several. session.select only takes a tab, so focus the pane first. If that fails, the tab will do.
    local pane = { session_id = agent.session_id, block_id = agent.block_id }
    if agent.host then
      rex.server(agent.host).call("session.focus_block", pane)
    else
      answer_of(start(nil, "api", "call", "session.focus_block", rex.json.encode(pane)), 2)
    end
  end
  rex.client.queue("session.select", { session_id = agent.session_id, window_id = agent.window_id })
end

local function start_and_go(project)
  local place, why, reason = answer_of(start(project.host, "do", this_file, "--json",
    "--args", rex.json.encode({ start = project })), 10)
  if not place then
    error("couldn't start Claude in " .. project.name .. ": " .. (reason or "Rex " .. why), 0)
  end
  place.host = project.host
  go_to(place)
end

rex.action{
  name        = "agents",
  title       = "Go to Agent…",
  description = "List the coding agents on every connected machine, whoever needs you first, or start one in a project",
  category    = "Agents",
  keywords    = "claude codex status blocked waiting done switch project start coordinator",
  args        = { list = "boolean?" },  -- return the rows instead of asking
  run         = function(ctx, args)
    local agents, projects, missing = gather(2)
    if args.list then return rows(agents, projects, missing) end

    local problem, tried  -- the machine being explained, and whether we just tried it again
    while true do
      if problem then
        local id = pick{
          title = problem.host .. (tried and " still " or " ") .. problem.why,
          items = { { id = "back", title = "Back to the list", subtitle = problem.reason },
                    { id = "again", title = "Try again", subtitle = "Waits up to 6 seconds" } },
        }
        if id == nil then return end
        local host = problem.host
        problem, tried = nil, id == "again"
        if tried then
          agents, projects, missing = gather(6)
          for _, m in ipairs(missing) do
            if m.host == host then problem = m end
          end
        end
      else
        local notes = {}
        for i, m in ipairs(missing) do notes[i] = m.host .. " " .. m.why end
        local id = pick{ title = "Agents" .. (#notes > 0 and " (" .. table.concat(notes, ", ") .. ")" or ""),
                         placeholder = "Go to agent or project", items = rows(agents, projects, missing) }
        if id == nil or id == "none" then return end
        if agents[tonumber(id)] then return go_to(agents[tonumber(id)]) end
        local project = projects[tonumber(id:match("^start (%d+)$"))]
        if project then return start_and_go(project) end
        tried = false
        for _, m in ipairs(missing) do
          if id == "missing " .. m.host then problem = m end
        end
      end
    end
  end,
}
