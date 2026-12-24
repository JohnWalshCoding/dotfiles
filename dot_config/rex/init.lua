-- Clear the terminal on cmd+k; the session picker moves to shift+cmd+k.
rex.bind("cmd+k", "com.superlogical.terminal.clear")
rex.bind("shift+cmd+k", "session.switch")

-- tmux-style prefix: ctrl+space. Press it twice (or then a) to send it to a program.
rex.bind("ctrl+space>ctrl+space", "pane.send_key", { key = "ctrl+space" })
rex.bind("ctrl+space>a", "pane.send_key", { key = "ctrl+space" })
rex.bind("ctrl+space>ctrl+l", "pane.send_key", { key = "ctrl+l" })
rex.bind("ctrl+space>r", "client.config.reload")

-- Tabs
rex.bind("ctrl+space>c", "client.tab.new")
rex.bind("ctrl+space>shift+n", "client.tab.new")
rex.bind("ctrl+space>n", "client.tab.next")
rex.bind("ctrl+space>ctrl+h", "client.tab.previous")
rex.bind("ctrl+space>,", "client.tab.rename")
rex.bind("ctrl+shift+left", "client.tab.move", { direction = "backward" })
rex.bind("ctrl+shift+right", "client.tab.move", { direction = "forward" })
for i = 1, 9 do
  rex.bind("ctrl+space>" .. i, "client.tab.goto", { index = i })
end

-- Panes
rex.bind("ctrl+space>shift+\\", "pane.split", { direction = "right" })
rex.bind("ctrl+space>-", "pane.split", { direction = "down" })
rex.bind("ctrl+space>z", "pane.zoom")
rex.bind("ctrl+space>up", "pane.zoom")
rex.bind("ctrl+space>down", "pane.zoom")

local directions = { h = "left", j = "down", k = "up", l = "right" }
for key, direction in pairs(directions) do
  rex.bind("ctrl+space>" .. key, "pane.focus", { direction = direction })
  rex.bind("ctrl+space>shift+" .. key, "pane.resize", { amount = 10, direction = direction })
  rex.bind("repeat/shift+" .. key, "pane.resize", { amount = 10, direction = direction })
end

-- Repeated resizing: ctrl+space ctrl+r, then H/J/K/L; enter or esc leaves.
rex.mode("repeat", { exclusive = true })
rex.bind("ctrl+space>ctrl+r", "client.mode.enter", { name = "repeat" })
rex.bind("repeat/enter", "client.mode.exit")
rex.bind("repeat/esc", "client.mode.exit")

-- Copy mode and paste
rex.bind("ctrl+space>esc", "pane.copy_mode.enter")
rex.bind("ctrl+space>p", "pane.paste")

-- Coding agents on every connected machine, whoever needs an answer first (agents.lua)
require("agents")
rex.bind("ctrl+space>space", "agents")
