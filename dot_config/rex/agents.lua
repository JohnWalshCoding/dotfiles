-- A list of the coding agents on every connected machine, whoever needs an answer first.
-- Choosing one goes to its tab. It only reads and jumps; it never types into an agent.
--
-- This file is used in two ways. init.lua loads it to define the action. The action then runs it
-- once per machine with `rex -S MACHINE do`, side by side, so that one that doesn't answer can be
-- given up on. (Calls through rex.server() wait their turn, and up to 10 seconds each.)
--
-- In an action, rex.call goes to the server of the session the app is showing, which may be another
-- machine's. rex.exec always runs on this one. So anything about this machine goes through rex.exec.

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

-- ---------------------------------------------------------------- run by `rex do`: one machine's agents

local function collect()
  local all, err = rex.call("session.attach_all", { event_scope = "session" })
  if not all then error(err, 0) end
  local agents = {}
  for _, session in ipairs(all.sessions or {}) do
    -- A session or terminal may close while we look. Leave it out.
    local view = rex.call("session.view", { session_id = session.session_id }) or {}
    for _, window in ipairs(view.windows or {}) do
      for _, layer in ipairs(window.layers or {}) do
        for _, block in ipairs(layer.blocks or {}) do
          local where = { session_id = session.session_id, block_id = block.block_id }
          local status = block.creator_name == terminal and rex.block.call(terminal, "program_status", where)
          local record = status and main_record(status.records or {})
          if record then
            -- Rex calls a tab nobody named "Window 1a2b3c4d". The agent's directory says more.
            local name = window.label or ""
            if name == "" or name:match("^Window %x+$") then
              local process = rex.block.call(terminal, "process", where) or {}
              local cwd = (process.foreground or process.child or {}).cwd
              name = cwd ~= process.home and basename(cwd) or session.label
            end
            agents[#agents + 1] = {
              name = name, project = session.label, record = record,
              session_id = session.session_id, window_id = window.window_id, block_id = block.block_id,
              focused = window.focused_block_id == block.block_id,
            }
          end
        end
      end
    end
  end
  return { agents = agents }
end

-- Only scripts have rex.sleep.
if rex.sleep then return collect() end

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

-- Every agent, and the machines that couldn't be asked. Waits about `patience` seconds for them at most.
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

  local agents, waited = {}, patience
  for _, machine in ipairs(asked) do
    local answer, why, reason = answer_of(machine.handle, patience)
    if answer then
      for _, agent in ipairs(answer.agents or {}) do
        agent.host = machine.host
        agent.rank = order[agent.record.state] or order.idle
        agent.since = parse_time(agent.record.updated_at) or 0
        agents[#agents + 1] = agent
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
  return agents, missing
end

local function rows(agents, missing)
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
  for _, m in ipairs(missing) do
    items[#items + 1] = { id = "missing " .. m.host, title = m.host .. " " .. m.why,
                          subtitle = "Its agents aren't in this list. Choose this to see why." }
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

rex.action{
  name        = "agents",
  title       = "Go to Agent…",
  description = "List the coding agents on every connected machine, whoever needs you first",
  category    = "Agents",
  keywords    = "claude codex status blocked waiting done switch",
  args        = { list = "boolean?" },  -- return the rows instead of asking
  run         = function(ctx, args)
    local agents, missing = gather(2)
    if args.list then return rows(agents, missing) end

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
          agents, missing = gather(6)
          for _, m in ipairs(missing) do
            if m.host == host then problem = m end
          end
        end
      else
        local notes = {}
        for i, m in ipairs(missing) do notes[i] = m.host .. " " .. m.why end
        local id = pick{ title = "Agents" .. (#notes > 0 and " (" .. table.concat(notes, ", ") .. ")" or ""),
                         placeholder = "Go to agent", items = rows(agents, missing) }
        if id == nil or id == "none" then return end
        if agents[tonumber(id)] then return go_to(agents[tonumber(id)]) end
        tried = false
        for _, m in ipairs(missing) do
          if id == "missing " .. m.host then problem = m end
        end
      end
    end
  end,
}
