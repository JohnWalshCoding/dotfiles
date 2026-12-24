#!/usr/bin/env python3
"""Tests for the Rex agent list (dot_config/rex/agents.lua), with real Rex servers and a stand-in for the Mac app.

They start their own servers, with their own sockets and state, and never contact another one.
Run: python3 tests/test_rex_agents.py -v
With --show, print example lists and how long they took instead.
"""
import base64
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

CONFIG = Path(__file__).resolve().parent.parent / "dot_config/rex"
REX = shutil.which("rex")
ENV = {k: v for k, v in os.environ.items() if not k.startswith("REX")}

# Stands in for Claude. It notes how it was started, reports a status unless told not to, and quits on Return.
FAKE_CLAUDE = r"""#!/bin/sh
echo "$PWD: $*" >> "$HOME/started"
[ -e "$HOME/silent" ] || printf '\033]7501;state=done:app=fake\033\\'
[ -e "$HOME/suspend" ] && kill -STOP $$
echo ready
read -r _
"""


class Server:
    """A Rex server of our own, in its own home directory. That is where the rex command looks for the server
    whose host list it uses; REX_SERVER doesn't change that. The time zones vary, because times carry theirs."""

    def __init__(self, root, name, zone, config=""):
        self.home = root / name[0]  # short, because a socket's path can't be long
        self.home.mkdir()
        self.socket = str(self.home / "Library/Application Support/rex/server.sock")
        self.address = "unix://" + self.socket.replace(" ", "%20")
        self.env = ENV | {"HOME": str(self.home), "REX_SERVER": self.address, "TZ": zone}
        conf = root / name
        shutil.copytree(CONFIG, conf)
        # Another name, so that no mistake here can start the real Claude.
        self.agents_lua = conf / "agents.lua"
        code = self.agents_lua.read_text()
        assert code.count('local claude = "claude"') == 1
        self.agents_lua.write_text(code.replace('local claude = "claude"', 'local claude = "fake-claude"'))
        fake = self.home / ".local/bin/fake-claude"
        fake.parent.mkdir(parents=True)
        fake.write_text(FAKE_CLAUDE)
        fake.chmod(0o755)
        with open(conf / "init.lua", "a") as f:
            f.write(config)
        self.log = open(root / f"{name}.log", "w")
        self.proc = subprocess.Popen(
            [REX, "server", "run", "--listen", self.address, "--config", str(conf / "init.lua"), "--no-fs"],
            stdin=subprocess.DEVNULL, stdout=self.log, stderr=self.log, env=self.env, start_new_session=True)
        for _ in range(100):
            if self.rex("whoami", check=False).returncode == 0:
                return
            time.sleep(0.1)
        raise RuntimeError(Path(self.log.name).read_text())

    def stop(self):
        self.proc.terminate()
        self.proc.wait(20)
        self.log.close()

    def rex(self, *args, check=True):
        return subprocess.run([REX, "--autostart=false", *args], check=check, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, env=self.env)

    def call(self, method, args):
        out = self.rex("api", "call", method, json.dumps(args), check=False)
        return ({"result": json.loads(out.stdout)} if out.returncode == 0
                else {"error": {"code": "internal", "message": out.stderr.strip()}})

    def view(self, session):
        return json.loads(self.rex("session", "inspect", session, "--json").stdout)

    def agent(self, project, name, *reports, cwd="/"):
        """Opens a tab whose program sends these reports and then waits. Returns once Rex has them."""
        codes = "".join(report(**r) for r in reports)
        command = ["--", "/bin/sh", "-c", 'printf %s "$1"; exec sleep 600', "agent", codes]
        if project in self.labels():
            made = self.rex("window", "new", "-s", project, "-c", cwd, "--json", *([name] if name else []), *command)
            block = json.loads(made.stdout)["block_ids"][0]
        else:
            made = self.rex("new", project, "-c", cwd, "--json", *(["--window", name] if name else []), *command)
            block = json.loads(made.stdout)["initial_windows"][0]["block_ids"][0]
        self.wait_for_status(project, block)
        return block

    def wait_for_status(self, project, block):
        for _ in range(100):
            out = self.rex("block", "call", "-s", project, "-b", block, "program_status")
            if json.loads(out.stdout)["records"]:
                return
            time.sleep(0.05)
        raise RuntimeError("the fake agent's status never arrived")

    def labels(self):
        return [s["label"] for s in json.loads(self.rex("ls", "--json").stdout).get("sessions") or []]

    def clear(self):
        for session in json.loads(self.rex("ls", "--json").stdout).get("sessions") or []:
            self.rex("kill", session["session_id"])
        shutil.rmtree(self.home / "projects", ignore_errors=True)
        shutil.rmtree(self.home / ".claude", ignore_errors=True)
        for name in ("started", "silent", "suspend"):
            (self.home / name).unlink(missing_ok=True)

    def add_projects(self, *names, coordinator=True):
        for name in names:
            (self.home / "projects" / name / ".git").mkdir(parents=True)
        if coordinator:
            (self.home / ".claude/agents").mkdir(parents=True, exist_ok=True)
            (self.home / ".claude/agents/coordinator.md").touch()

    def started(self):
        """How the fake Claude was started, each time: folder and arguments."""
        log = self.home / "started"
        return [line.replace(str(self.home), "~") for line in log.read_text().splitlines()] if log.exists() else []

    def screen(self, project, block):
        return self.rex("capture", "-s", project, "-b", block, "--trim").stdout


def report(state, msg="", **keys):
    pairs = {"state": state, "app": "fake", **keys}
    if msg:
        pairs["msg"] = base64.b64encode(msg.encode()).decode()
    return "\033]7501;" + ":".join(f"{k}={v}" for k, v in pairs.items()) + "\033\\"


class App:
    """Does the Mac app's part: runs the action, passes its calls on to other servers, and answers its question."""

    def __init__(self, home, servers):
        self.servers = servers  # label -> Server, or None for one whose connection hangs
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(12)
        self.sock.connect(home.socket)
        self.file = self.sock.makefile("rb")
        self.sock.sendall(b"GET /api/control HTTP/1.1\r\nHost: rex\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
                          b"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: rex.control.v1\r\n"
                          b"Sec-WebSocket-Key: " + base64.b64encode(os.urandom(16)) + b"\r\n\r\n")
        while self.file.readline().strip():
            pass
        self.send({"type": "hello", "client": {"kind": "app", "platform": "macos", "name": "test", "version": "1.0.1"},
                   "api_revision": 31})
        self.count = 0
        self.before_choice = {}  # what to do just before a choice is made

    def close(self):
        self.file.close()
        self.sock.close()

    def send(self, message):
        data, mask = json.dumps(message).encode(), os.urandom(4)
        size = bytes([0x80 | len(data)]) if len(data) < 126 else b"\xfe" + struct.pack(">H", len(data))
        self.sock.sendall(b"\x81" + size + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def receive(self):
        data = b""
        while True:
            first, size = self.file.read(2)
            if size == 126:
                size = struct.unpack(">H", self.file.read(2))[0]
            elif size == 127:
                size = struct.unpack(">Q", self.file.read(8))[0]
            part = self.file.read(size)
            if first & 0x0F in (0, 1):
                data += part
                if first & 0x80:
                    message = json.loads(data)
                    return message["payload"] if message["type"] == "event" else message

    def request(self, method, payload):
        self.count += 1
        self.send({"type": "request", "id": f"t-{self.count}", "method": method, "payload": payload})
        return f"t-{self.count}"

    def run_action(self, *choices, showing=None):
        """Presses the key. Each choice is part of a row's title, or None to close the list.
        `showing` is the label of the server whose session the app shows, and that session's name.
        Without it, the app shows a session on the server that runs the action.

        Returns the lists that were shown, the actions the app was asked to perform, and the calls the
        action made to other servers.
        """
        started, prompts, calls, choices = time.monotonic(), [], [], list(choices)
        servers = [{"name": label, "id": label} for label in self.servers]
        where = {}
        if showing:
            view = self.servers[showing[0]].view(showing[1])
            where = {"server": showing[0], "session_id": view["session_id"],
                     "block_id": view["windows"][0]["focused_block_id"]}
        wanted = self.request("client.action", {"action": "agents", "origin": "key", "servers": servers, **where})
        while True:
            message = self.receive()
            payload = message.get("payload") or {}
            if message["type"] == "response" and message["id"] == wanted:
                if message.get("error"):
                    raise RuntimeError(message["error"])
                return prompts, payload, calls
            if message["type"] == "client_prompt_requested":
                prompt = payload["prompt"]
                prompts.append(prompt | {"seconds": time.monotonic() - started})
                choice = choices.pop(0)
                self.before_choice.get(choice, lambda: None)()
                result = {"cancelled": True} if choice is None else {
                    "ids": [next(i["id"] for i in prompt["items"] if choice in i["title"])]}
                started = self.answered = time.monotonic()
                self.request("client.reply", {"call_id": payload["call_id"], "result": result})
            elif message["type"] == "client_call_requested":
                calls.append(payload)
                server = self.servers[payload["server"]]
                if server:
                    answer = server.call(payload["method"], payload.get("args") or {})
                    if payload["method"] == "server.status":  # its socket is on another machine, so not a path here
                        for listener in answer["result"]["listeners"]:
                            listener["endpoint"] = "unix:///elsewhere/server.sock"
                    self.request("client.reply", {"call_id": payload["call_id"], **answer})


def lines(prompt):
    """The list as text, with the times blanked out."""
    return [re.sub(r"\b\d+s\b", "0s", " | ".join(filter(None, (i["title"], i.get("detail"), i.get("subtitle")))))
            for i in prompt["items"]]


@unittest.skipUnless(REX, "the rex command is not installed")
class AgentsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="rxa-", dir="/tmp")).resolve()
        cls.addClassCleanup(shutil.rmtree, cls.root, ignore_errors=True)
        cls.studio = Server(cls.root, "studio", "UTC")
        cls.addClassCleanup(cls.studio.stop)
        addresses = {"studio": cls.studio.address, "attic": f"unix://{cls.root}/attic.sock",
                     "cellar": f"unix://{cls.root}/cellar.sock"}
        cls.home = Server(cls.root, "main", "America/New_York", "".join(
            f'\nrex.host{{ label = "{label}", endpoint = "{address}" }}' for label, address in addresses.items()))
        cls.addClassCleanup(cls.home.stop)
        # attic accepts connections and never says anything. cellar doesn't exist.
        cls.attic = socket.socket(socket.AF_UNIX)
        cls.attic.bind(str(cls.root / "attic.sock"))
        cls.attic.listen()
        cls.addClassCleanup(cls.attic.close)

    def tearDown(self):
        self.home.clear()
        self.studio.clear()

    def open_list(self, servers, *choices, showing=None):
        app = App(self.home, servers)
        try:
            return app.run_action(*choices, showing=showing)
        finally:
            self.took = time.monotonic() - app.answered  # from the last choice to the end of the action
            app.close()

    def one_of_each(self):
        self.home.agent("shop", "tidy", dict(state="idle"))
        self.home.agent("shop", "search", dict(state="working", msg="Running tests", progress=40))
        self.home.agent("shop", "invoices", dict(state="done", msg="All tests pass"))
        self.home.agent("shop", "fix-login", dict(state="blocked", kind="permission", msg="Run: rm -rf build"))
        time.sleep(1.1)  # times are compared in whole seconds
        self.home.agent("blog", "import", dict(state="error", msg="API error"))

    EACH = ["fix-login · shop | Needs your OK · 0s | Run: rm -rf build",
            "import · blog | Failed · 0s | API error",
            "invoices · shop | Finished · 0s | All tests pass",
            "search · shop | Working 40% · updated 0s ago | Running tests",
            "tidy · shop | Idle · 0s | fake"]
    UNCONNECTED = [f"{n} isn't connected | Its agents and projects aren't in this list. Choose this to see why."
                   for n in ("attic", "cellar", "studio")]

    def test_none(self):
        prompts, _, _ = self.open_list({"studio": self.studio}, "No agents")
        self.assertEqual(lines(prompts[0]), [
            "No agents are running | An agent is listed once it reports its status to Rex", *self.UNCONNECTED[:2]])

    def test_one_of_each_state(self):
        self.one_of_each()
        prompts, _, _ = self.open_list({}, None)
        self.assertEqual(lines(prompts[0]), self.EACH + self.UNCONNECTED)

    def test_two_machines(self):
        self.one_of_each()
        time.sleep(1.1)
        self.studio.agent("api", "cache", dict(state="blocked", kind="question", msg="Which one?"))
        self.studio.agent("api", "docs", dict(state="done"))
        prompts, _, _ = self.open_list({"studio": self.studio}, None)
        self.assertEqual(lines(prompts[0]), [
            *self.EACH[:2], "cache · api · on studio | Has a question · 0s | Which one?",
            "docs · api · on studio | Finished · 0s | fake", *self.EACH[2:], *self.UNCONNECTED[:2]])

    def test_machine_that_does_not_answer(self):
        self.one_of_each()
        prompts, _, _ = self.open_list({"attic": None, "studio": self.studio},
                                       "attic", "Back", "attic", "Try again", "Back", None)
        for prompt in (prompts[0], prompts[2], prompts[5]):
            self.assertEqual(lines(prompt), self.EACH + [
                self.UNCONNECTED[1], "attic didn't answer | Its agents and projects aren't in this list. Choose this to see why."])
            self.assertIn("attic didn't answer", prompt["title"])
        self.assertEqual([prompts[i]["title"] for i in (1, 3, 4)],
                         ["attic didn't answer"] * 2 + ["attic still didn't answer"])
        self.assertEqual([prompts[i]["items"][0]["subtitle"] for i in (1, 4)],
                         ["No answer in 2 seconds", "No answer in 6 seconds"])
        self.assertLess(prompts[0]["seconds"], 3)

    def test_machine_that_fails(self):
        prompts, _, _ = self.open_list({"cellar": None}, "cellar", None)
        self.assertRegex(lines(prompts[0])[-1], r"^cellar couldn't be read \| ")
        self.assertRegex(lines(prompts[1])[0], r"^Back to the list \| Error: .+")

    def test_machine_that_is_not_connected(self):
        prompts, _, _ = self.open_list({}, "studio", None)
        self.assertEqual(lines(prompts[1])[0],
                         "Back to the list | To connect it, run Connect Host… from the command palette")

    def test_machine_that_answers_the_second_time(self):
        self.home.agent("shop", "invoices", dict(state="done"))
        servers = {"cellar": None}
        app = App(self.home, servers)
        self.addCleanup(app.close)
        cellar = self.root / "cellar.sock"
        self.addCleanup(cellar.unlink, missing_ok=True)
        self.studio.agent("api", "cache", dict(state="done"))
        # Appears between the first look and the second.
        app.before_choice["Try again"] = lambda: cellar.symlink_to(self.studio.socket)
        prompts, _, _ = app.run_action("cellar", "Try again", None)
        self.assertIn("cache · api · on cellar | Finished · 0s | fake", lines(prompts[2]))
        self.assertNotIn("cellar", prompts[2]["title"])

    def test_go_to_tab_here(self):
        self.one_of_each()
        _, result, calls = self.open_list({}, "invoices")
        view = self.home.view("shop")
        window = next(w["window_id"] for w in view["windows"] if w["label"] == "invoices")
        self.assert_selects(result, view["session_id"], window)
        self.assertEqual(calls, [])

    def test_go_to_pane_on_another_machine(self):
        block = self.studio.agent("api", "cache", dict(state="done"))
        self.studio.rex("split", "-s", "api", "-b", block, "--", "sleep", "600")  # takes the focus
        self.assertNotEqual(self.studio.view("api")["windows"][0]["focused_block_id"], block)
        _, result, calls = self.open_list({"studio": self.studio}, "cache")
        view = self.studio.view("api")
        self.assertEqual(view["windows"][0]["focused_block_id"], block)
        self.assert_selects(result, view["session_id"], view["windows"][0]["window_id"])
        self.assertEqual([c["method"] for c in calls], ["session.focus_block"])

    def split_away_from(self, server, project, block):
        """Splits the agent's tab, so that another pane has the focus."""
        server.rex("split", "-s", project, "-b", block, "--", "sleep", "600")
        self.assertNotEqual(server.view(project)["windows"][0]["focused_block_id"], block)

    def test_same_list_while_showing_another_machine(self):
        self.one_of_each()
        self.studio.agent("api", "cache", dict(state="done"))
        servers = {"studio": self.studio}
        here, _, _ = self.open_list(servers, None)
        there, _, calls = self.open_list(servers, None, showing=("studio", "api"))
        self.assertEqual(lines(there[0]), lines(here[0]))
        self.assertEqual(there[0]["title"], here[0]["title"])
        self.assertEqual(len([line for line in lines(there[0]) if "on studio" in line]), 1)
        self.assertEqual(len(lines(there[0])), len(self.EACH) + 1 + 2)
        self.assertEqual(calls, [])

    def test_go_to_tab_here_while_showing_another_machine(self):
        self.one_of_each()
        self.studio.agent("api", "cache", dict(state="done"))
        _, result, _ = self.open_list({"studio": self.studio}, "invoices", showing=("studio", "api"))
        view = self.home.view("shop")
        window = next(w["window_id"] for w in view["windows"] if w["label"] == "invoices")
        self.assert_selects(result, view["session_id"], window)

    def test_go_to_pane_here_while_showing_another_machine(self):
        self.studio.agent("api", "cache", dict(state="done"))
        block = self.home.agent("shop", "invoices", dict(state="done"))
        self.split_away_from(self.home, "shop", block)
        _, result, _ = self.open_list({"studio": self.studio}, "invoices", showing=("studio", "api"))
        view = self.home.view("shop")
        self.assertEqual(view["windows"][0]["focused_block_id"], block)
        self.assert_selects(result, view["session_id"], view["windows"][0]["window_id"])

    def test_go_to_pane_here(self):
        block = self.home.agent("shop", "invoices", dict(state="done"))
        self.split_away_from(self.home, "shop", block)
        self.open_list({}, "invoices")
        self.assertEqual(self.home.view("shop")["windows"][0]["focused_block_id"], block)

    def test_go_to_other_tab_on_the_machine_being_shown(self):
        self.studio.agent("api", "cache", dict(state="done"))
        self.studio.agent("api", "docs", dict(state="done"))
        _, result, _ = self.open_list({"studio": self.studio}, "docs", showing=("studio", "api"))
        view = self.studio.view("api")
        window = next(w["window_id"] for w in view["windows"] if w["label"] == "docs")
        self.assert_selects(result, view["session_id"], window)

    def assert_selects(self, result, session, window):
        self.assertIn({"action": "session.select", "args": {"session_id": session, "window_id": window}},
                      [{k: a.get(k) for k in ("action", "args")} for a in result.get("client_actions") or [result]])

    def test_unnamed_tab_and_several_records(self):
        cwd = self.root / "checkout"
        cwd.mkdir()
        self.home.agent("shop", None, dict(state="done", msg="main part"), cwd=str(cwd))
        self.home.agent("blog", None, dict(state="idle"), cwd=str(self.home.home))
        self.home.agent("shop", "workers", dict(state="done", msg="main part"),
                        dict(state="blocked", id="w1", msg="worker's question"))
        prompts, _, _ = self.open_list({}, None)
        self.assertEqual(lines(prompts[0])[:3], [
            "workers · shop | Waiting for you · 0s | worker's question",
            "checkout · shop | Finished · 0s | main part",
            "blog | Idle · 0s | fake"])

    # ---- projects

    NEW = "Start a coordinator | Not open yet"
    TAB = "Start a coordinator | New tab in its open session"

    def project_rows(self, servers=None, **keys):
        prompts, _, _ = self.open_list(servers or {}, None, **keys)
        return [line for line in lines(prompts[0]) if "| Start " in line]

    def until(self, check):
        for _ in range(100):
            if check():
                return
            time.sleep(0.05)
        self.fail("it never happened")

    def tab(self, server, project, name="coordinator"):
        """The session's ID, the tab's ID and its pane's ID. There must be one tab with this name."""
        view = server.view(project)
        window, = [w for w in view["windows"] if w["label"] == name]
        return view["session_id"], window["window_id"], window["focused_block_id"]

    def assert_started(self, server, result, project, times=1):
        session, window, block = self.tab(server, project)
        self.assert_selects(result, session, window)
        self.until(lambda: "ready" in server.screen(project, block))
        self.assertEqual(server.started(), [f"~/projects/{project}: --agent coordinator"] * times)
        return block

    def quit_claude(self, server, project, block):
        server.rex("send-key", "-s", project, "-b", block, "enter")
        self.until(lambda: json.loads(server.rex("block", "call", "-s", project, "-b", block, "process").stdout)
                   ["child"]["argv0"] != "/bin/sh")

    def test_start_in_a_project_that_is_not_open(self):
        self.home.add_projects("shop", "Blog", "api")
        prompts, result, calls = self.open_list({}, "shop")
        self.assertEqual(lines(prompts[0]), [
            "No agents are running | An agent is listed once it reports its status to Rex",
            f"api | {self.NEW}", f"Blog | {self.NEW}", f"shop | {self.NEW}", *self.UNCONNECTED])
        self.assert_started(self.home, result, "shop")
        self.assertEqual(self.home.labels(), ["shop"])
        self.assertEqual(len(self.home.view("shop")["windows"]), 1)
        self.assertEqual(calls, [])

    def test_start_in_an_open_session(self):
        self.home.add_projects("shop")
        self.home.rex("new", "shop", "--window", "notes")
        self.assertEqual(self.project_rows(), [f"shop | {self.TAB}"])
        _, result, _ = self.open_list({}, "shop")
        self.assert_started(self.home, result, "shop")
        self.assertEqual(self.home.labels(), ["shop"])
        self.assertEqual([w["label"] for w in self.home.view("shop")["windows"]], ["notes", "coordinator"])

    def test_no_start_row_where_an_agent_is_running(self):
        self.home.add_projects("shop", "blog", "api")
        self.home.agent("shop", "fix-login", dict(state="done"))
        self.home.agent("scratch", "draft", dict(state="idle"), cwd=str(self.home.home / "projects/blog"))
        prompts, _, _ = self.open_list({}, None)
        self.assertEqual(sorted(lines(prompts[0])[:2]),
                         ["draft · scratch | Idle · 0s | fake", "fix-login · shop | Finished · 0s | fake"])
        self.assertEqual(lines(prompts[0])[2:], [f"api | {self.NEW}", *self.UNCONNECTED])

    def test_start_row_when_only_the_status_of_an_agent_is_left(self):
        self.home.add_projects("shop")
        # A job of its own, as when typed at a prompt. It reports and quits.
        made = self.home.rex("new", "shop", "--window", "old", "--json", "--", "/bin/sh", "-c",
                             'set -m; /bin/sh -c "printf %s \'$1\'; sleep 0.2"; exec sleep 600', "sh", report("done"))
        block = json.loads(made.stdout)["initial_windows"][0]["block_ids"][0]
        self.home.wait_for_status("shop", block)
        self.until(lambda: self.project_rows() == [f"shop | {self.TAB}"])

    def test_shell_and_second_start_after_quitting(self):
        self.home.add_projects("shop")
        _, result, _ = self.open_list({}, "shop")
        first = self.assert_started(self.home, result, "shop")
        self.assertEqual(self.project_rows(), [])
        self.quit_claude(self.home, "shop", first)
        self.home.rex("send", "-s", "shop", "-b", first, 'echo "in ${PWD##*/}, $((6 * 7))"')
        self.home.rex("send-key", "-s", "shop", "-b", first, "enter")
        self.until(lambda: "in shop, 42" in self.home.screen("shop", first))
        prompts, _, _ = self.open_list({}, None)
        self.assertEqual(lines(prompts[0])[1:2], [f"shop | {self.TAB}"])  # and no agent row

        # Rex still remembers the first request. This must not lead to the old tab.
        self.open_list({}, "shop")
        self.until(lambda: len(self.home.started()) == 2)
        self.assertEqual([w["label"] for w in self.home.view("shop")["windows"]], ["coordinator"] * 2)

        # The same after the session is closed.
        self.home.rex("kill", "shop")
        _, result, _ = self.open_list({}, "shop")
        self.assert_started(self.home, result, "shop", times=3)

    def test_choosing_twice_starts_one(self):
        self.home.add_projects("shop")
        (self.home.home / "silent").touch()  # as in the seconds before Claude's first report
        _, first, _ = self.open_list({}, "shop")
        self.assert_started(self.home, first, "shop")
        _, second, _ = self.open_list({}, "shop")
        self.assert_started(self.home, second, "shop")

    def test_starting_twice_at_once_starts_one(self):
        for already_open in (False, True):
            with self.subTest(already_open=already_open):
                self.home.add_projects("shop")
                if already_open:
                    self.home.rex("new", "shop", "--window", "notes")
                project = {"name": "shop", "path": str(self.home.home / "projects/shop"), "coordinator": True}
                runs = [subprocess.Popen(
                    [REX, "--autostart=false", "do", str(self.home.agents_lua), "--args", json.dumps({"start": project})],
                    env=self.home.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True) for _ in range(6)]
                places = {run.communicate()[0] for run in runs}
                self.assertEqual(len(places), 1)
                self.assertEqual(json.loads(places.pop())["window_id"], self.tab(self.home, "shop")[1])
                self.until(self.home.started)
                self.assertEqual(len(self.home.started()), 1)
                self.home.clear()

    def test_start_on_another_machine(self):
        self.home.add_projects("shop")
        self.studio.add_projects("shop", "api")
        self.studio.rex("new", "api", "--window", "notes")
        servers = {"studio": self.studio}
        self.assertEqual(self.project_rows(servers), [
            f"shop | {self.NEW}", f"api · on studio | {self.TAB}", f"shop · on studio | {self.NEW}"])
        _, result, _ = self.open_list(servers, "shop · on studio")
        self.assert_started(self.studio, result, "shop")
        self.assertEqual((self.home.labels(), self.home.started()), ([], []))

    def test_start_while_showing_another_machine(self):
        self.home.add_projects("shop")
        self.studio.add_projects("api", "docs")
        self.studio.rex("new", "api", "--window", "notes")
        servers, showing = {"studio": self.studio}, ("studio", "api")
        self.assertEqual(self.project_rows(servers, showing=showing), self.project_rows(servers))
        _, result, _ = self.open_list(servers, "shop", showing=showing)  # on this Mac
        self.assert_started(self.home, result, "shop")
        _, result, _ = self.open_list(servers, "api", showing=showing)  # on the machine being shown
        self.assert_started(self.studio, result, "api")
        self.assertEqual((self.home.labels(), self.studio.labels()), (["shop"], ["api"]))

    def test_pause_only_after_creating_a_session_on_another_machine(self):
        self.home.add_projects("shop")
        self.studio.add_projects("api", "docs")
        self.studio.rex("new", "api", "--window", "notes")
        (self.studio.home / "silent").touch()
        servers = {"studio": self.studio}
        for what, choice, server, project, pauses in (
                ("new session on another machine", "docs", self.studio, "docs", True),
                ("tab that is already there", "docs", self.studio, "docs", False),
                ("new tab in an open session there", "api", self.studio, "api", False),
                ("new session on this Mac", "shop", self.home, "shop", False),
                ("agent on this Mac", "coordinator · shop", self.home, "shop", False)):
            with self.subTest(what):
                _, result, _ = self.open_list(servers, choice)
                (self.assertGreaterEqual if pauses else self.assertLess)(self.took, 1)
                session, window, block = self.tab(server, project)
                self.assert_selects(result, session, window)
                self.until(lambda: "ready" in server.screen(project, block))
        self.studio.agent("api", "cache", dict(state="done"))
        with self.subTest("agent on another machine"):
            self.open_list(servers, "cache")
            self.assertLess(self.took, 1)

    def test_looking_leaves_nothing_behind(self):
        self.studio.add_projects("api")
        self.assertEqual(self.project_rows({"studio": self.studio}), [f"api · on studio | {self.NEW}"])
        self.assertEqual((self.home.labels(), self.studio.labels()), ([], []))

    def test_no_projects_folder(self):
        self.home.add_projects()
        self.home.agent("shop", "invoices", dict(state="done"))
        prompts, _, _ = self.open_list({}, None)
        self.assertEqual(lines(prompts[0]), ["invoices · shop | Finished · 0s | fake", *self.UNCONNECTED])

    def test_no_coordinator_file(self):
        self.home.add_projects("shop", coordinator=False)
        prompts, result, _ = self.open_list({}, "shop")
        self.assertEqual(lines(prompts[0])[1],
                         "shop | Start plain Claude | Not open yet. This machine has no coordinator agent file")
        session, window, _ = self.tab(self.home, "shop", "claude")
        self.assert_selects(result, session, window)
        self.until(self.home.started)
        self.assertEqual(self.home.started(), ["~/projects/shop: "])

    def test_folders_that_are_not_projects(self):
        self.home.add_projects("shop", ".hidden", "two words")
        (self.home.home / "projects/downloads").mkdir()
        (self.home.home / "projects/lookalike/.github").mkdir(parents=True)
        (self.home.home / "projects/notes.txt").touch()
        self.assertEqual(self.project_rows(), [f"shop | {self.NEW}", f"two words | {self.NEW}"])
        self.open_list({}, "two words")
        self.until(self.home.started)
        self.assertEqual(self.home.started(), ["~/projects/two words: --agent coordinator"])

    def test_suspending_claude_does_not_lose_it(self):
        self.home.add_projects("shop")
        (self.home.home / "suspend").touch()
        _, result, _ = self.open_list({}, "shop")
        self.assert_started(self.home, result, "shop")  # "ready" comes after it was suspended

    def test_start_that_fails(self):
        self.home.add_projects("shop")
        app = App(self.home, {})
        self.addCleanup(app.close)
        broken = self.home.agents_lua.read_text()
        self.addCleanup(self.home.agents_lua.write_text, broken)
        app.before_choice["shop"] = lambda: self.home.agents_lua.write_text('error("no room", 0)')
        with self.assertRaisesRegex(RuntimeError, "couldn't start Claude in shop: .*no room"):
            app.run_action("shop")


def show():
    AgentsTest.setUpClass()
    test = AgentsTest()
    try:
        test.one_of_each()
        test.studio.agent("api", "cache", dict(state="blocked", kind="question", msg="Which one?"))
        test.home.add_projects("shop", "garden", "recipes")
        test.studio.add_projects("api", "garden", "weather", coordinator=False)
        for name, servers in (("This machine only", {}), ("Two machines", {"studio": test.studio}),
                              ("One doesn't answer", {"studio": test.studio, "attic": None})):
            runs = [test.open_list(servers, None)[0][0] for _ in range(5)]
            print(f"\n{name}: {', '.join(format(r['seconds'], '.2f') for r in runs)} s\n  [{runs[0]['title']}]")
            for item in runs[0]["items"]:
                print(f"  {item['title']:<34}{item.get('detail', ''):>32}\n      {item['subtitle']}")
    finally:
        AgentsTest.doClassCleanups()


if __name__ == "__main__":
    show() if "--show" in sys.argv else unittest.main()
