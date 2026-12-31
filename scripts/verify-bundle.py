#!/usr/bin/env python3
"""Exercise a signed macOS executable from a disposable local workspace, without activating its windows."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import select
import shutil
import sqlite3
import statistics
import subprocess
import tempfile
import time
import uuid

GIT = "/usr/bin/git"
OWNER = "electron-owner-atoms:" + "e" * 64


def percentile(values):
    ordered = sorted(values)
    return dict(n=len(values), median=round(statistics.median(values), 2),
                p95=round(ordered[math.ceil(.95 * len(values)) - 1], 2), max=round(max(values), 2))


def git(path, *args):
    environment = dict(HOME=str(path), PATH="/usr/bin:/bin", LC_ALL="C", GIT_CONFIG_NOSYSTEM="1",
                       GIT_CONFIG_GLOBAL="/dev/null", GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="",
                       GIT_AUTHOR_NAME="GitScope Tests", GIT_AUTHOR_EMAIL="fixture@example.invalid",
                       GIT_COMMITTER_NAME="GitScope Tests", GIT_COMMITTER_EMAIL="fixture@example.invalid")
    subprocess.run([GIT, "--no-optional-locks", "-C", str(path), "-c", "core.hooksPath=/dev/null",
                    "-c", "commit.gpgSign=false", *args], check=True, env=environment,
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, timeout=15)


def timeline(interval, limit):
    lines = [f"let interval = {interval}", f"let limit = {limit}"]
    for index in range(48):
        if limit == 42 and index % 5 == 3:
            if index == 3:
                lines.append("let added = true")
            value = "👨‍👩‍👧‍👧 播放进度 e\u0301 " * 8
        else:
            value = str(index)
        lines.append(f'let label{index} = "{value}"')
    return "\n".join(lines) + "\n"


def repository(path, branch="main"):
    path.mkdir(parents=True)
    git(path, "init", "-q", "-b", branch)
    (path / "Timeline.swift").write_text(timeline(300, 20))
    (path / "README.md").write_text("# Aurora\n\n本地应用示例\n")
    git(path, "add", ".")
    git(path, "commit", "-qm", "feat: add local timeline")
    return path


def digest(*paths):
    # Include the working directory, index, refs, hooks, configuration and object bytes.
    result = hashlib.sha256()
    for root in paths:
        for path in sorted(root.rglob("*")):
            if path.is_file():
                result.update(os.fsencode(path.relative_to(root)))
                result.update(b"\0")
                result.update(hashlib.sha256(path.read_bytes()).digest())
    return result.hexdigest()


class Fixture:
    def __init__(self, root):
        self.root = root
        (root / "fixture").write_text("isolated-gitscope")
        (root / "suite-id").write_text(str(uuid.uuid4()))
        self.a = repository(root / "Aurora")
        self.main = repository(root / "Atlas", "trunk")
        self.b = root / "Atlas-work"
        git(self.main, "worktree", "add", "-qb", "feature/layout", str(self.b))
        self.clones = {"E": root / "1a4e" / "Atlas", "F": root / "29b0" / "Atlas"}
        for path in self.clones.values():
            git(self.main, "worktree", "add", "-q", "--detach", str(path))
        (self.clones["E"] / "left-only.txt").write_text("untracked")
        git(self.a, "switch", "-qc", "feature/time")
        (self.a / "Clock.swift").write_text("let tz = \"Asia/Shanghai\"\n")
        git(self.a, "add", "Clock.swift")
        git(self.a, "commit", "-qm", "feat(clock): display the local time")
        git(self.a, "switch", "-q", "main")
        (self.a / "README.md").write_text("# Aurora\n\n时间轴中的本地项目\n")
        git(self.a, "commit", "-qam", "docs: explain timeline behavior")
        git(self.a, "merge", "--no-ff", "-q", "-m", "Merge clock support", "feature/time")
        # A divergent topic exercises the graph's local-branch mode and pagination.
        git(self.a, "switch", "-qc", "topic/日历", "feature/time")
        for index in range(125):
            git(self.a, "commit", "-q", "--allow-empty", "-m", "perf: 索引历史记录 %03d" % index)
        (self.a / "Calendar.swift").write_text("struct CalendarState {}\n")
        git(self.a, "add", "Calendar.swift")
        git(self.a, "commit", "-qm", "优化日历视图在不同工作树间切换时的刷新体验", "-m", "仅更新当前选中的工作树。\n保留其他项目未读的提交。")
        git(self.a, "tag", "v1.2-preview")
        git(self.a, "switch", "-q", "main")
        self.calendar = root / "Calendar"
        git(self.a, "worktree", "add", "-q", str(self.calendar), "topic/日历")
        (self.a / "Timeline.swift").write_text(timeline(400, 20))
        git(self.a, "add", "Timeline.swift")
        (self.a / "Timeline.swift").write_text(timeline(400, 42))
        (self.a / "README.md").write_text("# Aurora\n\n在本机整理项目\n+ 支持独立工作树\n")
        (self.a / "说明 · 新增.md").write_text("untracked content never shown")
        self.parent = root / "Projects"
        for name in ["AuroraUI", "CloudBridge", "CodexTools", "Library", "MicroServer", "Reader", "WebFront"]:
            repository(self.parent / name)
        self.large = repository(root / "Wide")
        for n in range(5000):
            (self.large / ("new-%05d.txt" % n)).touch()
        (self.large / "Timeline.swift").write_text("let interval = 300\n" + "  修改预览\n" * 67000)
        self.meta = root / "metadata"
        self.meta.mkdir()
        self.route_db = sqlite3.connect(str(self.meta / ".codex-global-state.sqlite"))
        self.route_db.execute("CREATE TABLE settings (scope TEXT, key TEXT, value TEXT)")
        self.route_db.execute("INSERT INTO settings VALUES (?, 'desktop-last-route-v1', '')", (OWNER,))
        self.thread_db = sqlite3.connect(str(self.meta / "state_5.sqlite"))
        self.thread_db.execute("CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, name TEXT, archived INTEGER)")
        self.thread_db.execute("CREATE TABLE thread_attachments(thread_id TEXT, attachment_type TEXT, payload TEXT)")
        self.ids = {}
        for key, repo in [("A", self.a), ("B", self.b), ("C", self.parent), ("D", self.parent),
                          ("E", self.main), ("F", self.main), ("L", self.large), ("H", self.calendar)]:
            thread = str(uuid.uuid4())
            self.ids[key] = thread
            self.thread_db.execute("INSERT INTO threads VALUES (?, ?, ?, 0)", (thread, str(repo), "改进时间轴的本地刷新"))
        self.thread_db.commit()
        for key, path in self.clones.items():
            self.simulate_attachment(key, path)
        self.select("A")

    def simulate_attachment(self, thread, target):
        self.thread_db.execute("DELETE FROM thread_attachments WHERE thread_id = ?", (self.ids[thread],))
        if target:
            workspace = self.main if thread in self.clones else self.a
            payload = json.dumps({"root": str(target), "workspaceRoot": str(workspace)})
            self.thread_db.execute("INSERT INTO thread_attachments VALUES (?, 'worktree', ?)",
                                   (self.ids[thread], payload))
        self.thread_db.commit()

    def select(self, key, location=None):
        value = "/local/" + self.ids[key] if key in self.ids else key
        if key == "B" and location is None:
            location = "custom:%s:%s" % (uuid.uuid4(), uuid.uuid4())
        if location is not None:
            value = {"route": value, "row": {"sidebarThreadLocationId": location}}
        self.route_db.execute("UPDATE settings SET value = ? WHERE scope = ?", (json.dumps(value), OWNER))
        self.route_db.commit()

    def close(self):
        self.thread_db.close()
        self.route_db.close()


class Client:
    def __init__(self, executable, fixture):
        self.root = fixture.root
        self.stderr = open(self.root / "stderr.log", "ab")
        self.start_time = time.monotonic()
        self.process = subprocess.Popen([str(executable), "--verify-bundle", str(self.root)],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr,
                                        text=True, encoding="utf-8", cwd=self.root, bufsize=1)
        self.ready = self.response()
        assert self.ready["ready"]

    def response(self):
        if not select.select([self.process.stdout], [], [], 20)[0]:
            raise TimeoutError("packaged GitScope did not respond within 20 seconds")
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError("GitScope closed its output; exit code %s" % self.process.poll())
        result = json.loads(line)
        if result.get("activated") or "failure" in result:
            raise RuntimeError(result)
        return result

    def query(self, command="inspect"):
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()
        return self.response()

    def wait(self, predicate, timeout=10, audit=None):
        end = time.monotonic() + timeout
        while True:
            info = self.query()
            if audit:
                audit(info)
            if predicate(info):
                return info
            if time.monotonic() > end:
                raise AssertionError("timeout, last response " + str(info))
            time.sleep(.012)

    def target(self, name, branch=None, audit=None):
        info = self.wait(lambda r: r["targets"] == [name] and r["confirmed"] == [name] and
                          name in r["visibleLabel"] and not r["loading"], audit=audit)
        if branch:
            assert info["branches"] == [branch], info
        assert info["watching"] and not info["errors"], info
        return info

    def usage(self):
        cpu, rss = subprocess.check_output(["/bin/ps", "-p", str(self.process.pid), "-o", "time=,rss="],
                                            text=True).strip().split()
        seconds = 0.0
        for value in cpu.split(":"):
            seconds = seconds * 60 + float(value)
        return seconds, int(rss) / 1024

    def finish(self):
        if self.process.poll() is None:
            try:
                assert self.query("quit")["quit"]
                assert self.process.wait(8) == 0
            finally:
                if self.process.poll() is None:
                    self.process.terminate()
                    self.process.wait(8)
        self.stderr.close()


def memory(client):
    data = client.query("memory")
    return dict(footprintMiB=round(data["footprint"], 2), rssMiB=round(data["rss"], 2),
                peakRSSMiB=round(data["residentPeak"], 2), cachedFiles=data["cachedFiles"],
                menuRetained=data["menuRetained"], windowRetained=data["overviewRetained"],
                settingsRetained=data["settingsRetained"],
                historyRows=data["historyRows"])


def quiet_idle(client, seconds):
    # No UI windows, frame probe, screenshots, polling client or transient render buffers.
    start = client.query("pause-probe")
    try:
        before = memory(client)
        cpu, _ = client.usage()
        mark = time.monotonic()
        time.sleep(seconds)
        after, _ = client.usage()
        duration = time.monotonic() - mark
        end = client.query()
        return dict(seconds=round(duration, 2), cpuPercent=round((after - cpu) * 100 / duration, 3),
                    git=end["commands"] - start["commands"], before=before, after=memory(client))
    finally:
        client.query("resume-probe")


def measure_idle(client, seconds):
    time.sleep(.7)
    client.query("metrics")
    start = client.query()
    cpu, first = client.usage()
    before = time.monotonic()
    time.sleep(seconds)
    after, last = client.usage()
    duration = time.monotonic() - before
    end = client.query("metrics")
    return dict(seconds=round(duration, 2), cpuPercent=round((after - cpu) * 100 / duration, 3),
                rssMiB=[round(first, 2), round(last, 2)], git=end["commands"] - start["commands"],
                timer={k: end[k] for k in ["samples", "maxInterval", "p95Interval", "over50", "over100"]})


def sidebar_routes(client, fixture):
    """Start on A so every sidebar selection must replace the previous target."""
    fixture.select("A")
    client.target("Aurora", "main")
    checked = {}
    for location in ("chats", f"custom:{uuid.uuid4()}:{uuid.uuid4()}", f"unified-project:{uuid.uuid4()}"):
        entry = location.split(":", 1)[0]
        checked[entry] = []
        for key, tree, branch in [("B", "Atlas-work", "feature/layout"), ("A", "Aurora", "main")]:
            fixture.select(key, location)
            info = client.target(tree, branch)
            assert info["session"] == fixture.ids[key] and not info["pinned"], (entry, key, info)
            checked[entry].append(dict(session=key, worktree=info["confirmed"][0], branch=info["branches"][0]))
    return checked


def fault_checks(client, fixture):
    """Only update the synthetic fixture. The app has no write connection."""
    def unavailable(info):
        return info["phase"] == "unavailable" and not info["confirmed"] and not info["targets"]

    fixture.select("A")
    client.target("Aurora", "main")
    # Remove a route's ownership evidence, then restore it, without restarting the client.
    other = "electron-owner-atoms:" + "b" * 64
    with fixture.route_db:
        fixture.route_db.execute("INSERT INTO settings VALUES (?,?,?)", (other, "desktop-last-route-v1",
                                                                         json.dumps("/local/" + fixture.ids["B"])))
    client.wait(unavailable)
    with fixture.route_db:
        fixture.route_db.execute("DELETE FROM settings WHERE scope = ?", (other,))
    client.target("Aurora", "main")

    fixture.route_db.execute("BEGIN EXCLUSIVE")
    try:
        client.wait(unavailable)
    finally:
        fixture.route_db.rollback()
    client.target("Aurora", "main")
    fixture.simulate_attachment("A", fixture.root / "removed")
    client.wait(lambda r: r["phase"] == "choice" and r["candidates"] == ["Aurora"]
                and not r["confirmed"] and not r["targets"])
    fixture.simulate_attachment("A", None)
    client.target("Aurora", "main")
    fixture.simulate_attachment("A", fixture.b)
    client.wait(lambda r: r["phase"] == "choice" and set(r["candidates"]) == {"Aurora", "Atlas-work"}
                and not r["confirmed"])
    fixture.simulate_attachment("A", None)
    client.target("Aurora", "main")
    fixture.select("/remote/test")
    client.wait(lambda r: r["phase"] == "inactive" and not r["targets"])
    fixture.select("A")
    client.target("Aurora", "main")
    # Force multiple observations during A/B/A bursts. Very short routes may be coalesced.
    observed = 0
    for i in range(36):
        key = "B" if i % 2 == 0 else "A"
        fixture.select(key)
        sample = client.query("refresh")
        time.sleep(.018 + (i % 5) * .017)
        for sample in (sample, client.query()):
            if sample["confirmed"]:
                expected = {"Aurora": fixture.ids["A"], "Atlas-work": fixture.ids["B"]}
                assert len(sample["confirmed"]) == 1 and sample["session"] == expected[sample["confirmed"][0]], sample
                observed += 1
    client.target("Aurora", "main")
    return {"recovered": ["ambiguous-owner", "locked-store", "stale-attachment", "conflicting-attachment",
                          "remote-page"], "burstWrites": 36, "stableBurstSamples": observed}


def detached_twins(client, fixture, key, choose=False, capture_to=None):
    fixture.select(key)
    if choose:
        ambiguous = client.wait(lambda r: r["phase"] == "choice" and len(r["candidates"]) == 2 and not r["loading"])
        assert ambiguous["candidates"] == ["Atlas", "Atlas"] and not ambiguous["confirmed"], ambiguous
        client.query("popover")
        if key == "E":
            capture(client, capture_to, "same-name")
        client.query("choose-linked")
    selected = client.wait(lambda r: r["session"] == fixture.ids[key] and r["confirmed"] == ["Atlas"]
                           and fixture.clones[key].parent.name in r["visibleLabel"])
    assert not selected["branches"] and selected["dirty"] == [int(key == "E")], selected


def background_rounds(client, fixture, rounds):
    """Keep inspecting A in the overview. Commit to whichever checkout the menu has left."""
    sides = [("A", "Aurora", "main", fixture.a), ("B", "Atlas-work", "feature/layout", fixture.b)]
    assert client.query("overview")["overview"]
    assert client.query("manual-inspection")["manual"]
    shown = client.query("show-popover")
    assert shown["shown"] and shown["transparent"]
    client.wait(lambda r: r["overview"] and not r["loading"])
    start = client.query("metrics")
    rss = [round(client.usage()[1], 2)]
    latencies = []
    checks = 0
    panels = 0
    for n in range(rounds):
        key, name, branch, _ = sides[n % 2]
        other, target, following_branch, repo = sides[(n + 1) % 2]
        for i in range(12):
            (repo / "background.txt").write_text("%d-%d" % (n, i))
        git(repo, "add", "--", "background.txt")
        git(repo, "commit", "--only", "-qm", "test: background %d" % n, "--", "background.txt")
        # Let FSEvents deliver the commit to the open inspector or the active group's shared refs.
        for _ in range(6):
            time.sleep(.075)
            sample = client.query()
            assert sample["overview"] and sample["session"] == fixture.ids[key], sample
            assert sample["manual"] and sample["browsing"] == "Aurora", sample
            assert sample["confirmed"] == [name] and sample["branches"] == [branch], sample
            assert name in sample["visibleLabel"], sample
            checks += 1
            panels += int("panelHeight" in sample)
        fixture.select(other)
        before = time.monotonic()
        client.target(target, following_branch)
        latencies.append(1000 * (time.monotonic() - before))
        summary = client.wait(lambda r: r["summaries"])
        assert "新增 1 条提交" in summary["summaries"][0], summary
        if (n + 1) % 10 == 0 or n + 1 == rounds:
            rss.append(round(client.usage()[1], 2))
    metrics = client.query("metrics")
    assert client.query("hide-popover")["closed"]
    client.query("close")
    return dict(commits=rounds, focusChecks=checks, panelChecks=panels, settledMs=percentile(latencies),
                rssMiB=rss, git=metrics["commands"] - start["commands"],
                timer={k: metrics[k] for k in ("samples","maxInterval","p95Interval","over50","over100")})


def capture(client, destination, name):
    if not destination:
        return
    info = client.query("capture")
    for item in ("overview", "settings", "popover"):
        if item != "popover" and not info[item]:
            continue
        source = client.root / (item + ".png")
        shutil.copyfile(source, destination / (name + "-" + item + ".png"))


def check_entries(client, live=False):
    """The explicit live option briefly registers this isolated process in the menu and Dock."""
    combos = []
    try:
        opened = client.query("settings")
        assert opened["invisible"] and opened["orderedSettings"]
        time.sleep(.25)
        if live:
            client.query("check-entries-on")
        for command, menu, dock in [("inspect", True, True), ("press-menu", False, True),
                                    ("press-dock", False, False), ("press-menu", True, False),
                                    ("press-dock", True, True)]:
            press = client.query(command)
            if command != "inspect":
                assert press["pressed"], press
            time.sleep(.42 if live else .12)
            info = client.query()
            assert (info["showMenu"], info["showDock"]) == (menu, dock), info
            assert (info["statusVisible"], info["dockActive"]) == (menu and live, dock and live), info
            if live and menu:
                assert info["statusWidth"] > 0, info
            combos.append([menu, dock])
        client.query("toggle-dock")
        client.query("toggle-menu")
    finally:
        if live:
            client.query("check-entries-off")
        client.query("close")
    return {"combinations": combos, "nativeRegistration": live, "nativeControls": True}


def stress_windows(executable, fixture, rounds):
    """Measure allocation and run loop stalls without retaining screenshots or forcing garbage collection."""
    client = Client(executable, fixture)
    try:
        client.target("Aurora", "main")
        baseline = memory(client)
        result = {"revision": client.ready["revision"], "rounds": rounds, "baseline": baseline,
                  "samples": [], "cold": {}, "warmMs": {}}
        timings = {}
        client.query("metrics")
        for cycle in range(rounds):
            for command in ("show-popover", "hide-popover", "overview", "history", "open-head", "settings", "close"):
                started = time.monotonic()
                reply = client.query(command)
                assert reply["invisible"]
                if command == "show-popover":
                    assert reply["shown"] and reply["transparent"]
                elif command == "hide-popover":
                    assert reply["closed"]
                elif command == "overview":
                    assert reply["orderedOverview"]
                    client.wait(lambda r: r.get("numbered") and r.get("rows") == 3)
                elif command == "history":
                    client.wait(lambda r: r.get("commits") == 4)
                elif command == "open-head":
                    client.wait(lambda r: r.get("historyFiles") == 1)
                elif command == "settings":
                    assert reply["orderedSettings"]
                elif command == "close":
                    assert not reply["orderedOverview"] and not reply["orderedSettings"], reply
                    assert not reply["overview"] and not reply["settings"], (cycle, reply)
                ms = 1000 * (time.monotonic() - started)
                if cycle == 0:
                    result["cold"][command] = round(ms, 2)
                else:
                    timings.setdefault(command, []).append(ms)
                time.sleep(.115)
            if cycle == 0:
                client.query("metrics")
            if (cycle + 1) % 5 == 0 or cycle in (0, rounds - 1):
                state = memory(client)
                assert state["historyRows"] == 0
                result["samples"].append(dict(round=cycle + 1, **state))
        result["warmMs"] = {name: percentile(values) for name, values in timings.items()}
        result["timer"] = {k: v for k, v in client.query("metrics").items()
                           if k in ("samples", "maxInterval", "p95Interval", "over50", "over100")}
        result["after"] = measure_idle(client, 10)
        result["resting"] = memory(client)
        assert all(not result["resting"][key] for key in ("windowRetained", "settingsRetained", "menuRetained"))
        return result
    finally:
        client.finish()


def recreate_windows(executable, fixture, rounds):
    """Measure the full path through the first patch after the window has been released."""
    client = Client(executable, fixture)
    result = {"revision": client.ready["revision"], "samples": []}
    try:
        client.target("Aurora", "main")
        for index in range(rounds):
            small = index % 2 == 0
            count = 3 if small else 5001
            fixture.select("A" if small else "L")
            if index:
                time.sleep(2.34)
            state = client.target("Aurora" if small else "Wide", "main")
            assert state["dirty"] == [count], state
            assert not memory(client)["windowRetained"]
            client.query("metrics")
            start = time.perf_counter()
            launch = client.query("overview")
            assert launch["orderedOverview"] and launch["invisible"]
            client.wait(lambda r: r.get("rows") == count)
            rows = 1000 * (time.perf_counter() - start)
            client.wait(lambda r: r.get("patch"))
            ready = 1000 * (time.perf_counter() - start)
            time.sleep(.2)
            timer = client.query("metrics")
            result["samples"].append(dict(files=count, initial=round(launch["elapsed"], 2),
                                          rows=round(rows, 2), ready=round(ready, 2),
                                          gap=round(timer["maxInterval"], 2),
                                          over50=timer["over50"], over100=timer["over100"]))
            client.query("close")
        time.sleep(2.4)
        result["after"] = memory(client)
        assert not result["after"]["windowRetained"]
        return result
    finally:
        client.finish()


def concurrent_sessions(client, fixture, destination):
    """A shared visit, two live turns, then completion without a route or file change."""
    db = fixture.thread_db
    db.executescript("""
        ALTER TABLE threads ADD COLUMN source TEXT DEFAULT 'vscode';
        ALTER TABLE threads ADD COLUMN creator_account_id TEXT DEFAULT 'account';
        ALTER TABLE threads ADD COLUMN creator_user_id TEXT DEFAULT 'user';
        ALTER TABLE threads ADD COLUMN attached_thread_parent_id TEXT;
        ALTER TABLE threads ADD COLUMN updated_at INTEGER DEFAULT 1;
        CREATE TABLE thread_spawn_edges(child_thread_id TEXT);
    """)
    other = str(uuid.uuid4())
    fixture.ids["other"] = other
    db.execute("INSERT INTO threads(id,cwd,name,archived) VALUES(?,?,?,0)",
               (other, str(fixture.a), "另一个会话"))
    db.commit()
    fixture.select("other")
    client.wait(lambda r: r["session"] == other and r["confirmed"] == ["Aurora"])
    fixture.select("A")
    client.wait(lambda r: r["session"] == fixture.ids["A"] and r["confirmed"] == ["Aurora"])
    history = sqlite3.connect(str(fixture.meta / "thread_history_1.sqlite"))
    try:
        history.executescript("""
            CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,rollout_ordinal INTEGER,status TEXT,
                started_at INTEGER,completed_at INTEGER,rollout_end_ordinal INTEGER,PRIMARY KEY(thread_id,turn_id));
            CREATE TABLE thread_items(thread_id TEXT,turn_id TEXT,updated_at_ordinal INTEGER,
                created_at_ms INTEGER,started_at_ms INTEGER,completed_at_ms INTEGER);
        """)
        now = int(time.time())
        history.executemany("INSERT INTO thread_turns VALUES(?,?,1,?,?,?,?)",
                            [(fixture.ids["A"], "a", "inProgress", now, None, None),
                             (other, "b", "completed", now - 5, now, 2)])
        history.commit()
        shown = client.query("show-popover")
        assert shown["shown"] and shown["transparent"]
        results = []

        def check(expected, name=None):
            row = client.wait(lambda r: r["concurrentSessions"] == expected and "panelHeight" in r)
            assert row["confirmed"] == ["Aurora"] and row["session"] == fixture.ids["A"]
            results.append(expected)
            if name:
                time.sleep(.12)
                capture(client, destination, name)

        def update(sql, values=()):
            before = time.monotonic()
            history.execute(sql, values)
            history.commit()
            return before

        time.sleep(.65)
        check(0, "single")
        start = update("INSERT INTO thread_turns VALUES(?, 'b2', 3, 'inProgress', ?, NULL, NULL)", (other, now))
        check(2)
        appeared = round((time.monotonic() - start) * 1000, 2)
        time.sleep(.18)
        capture(client, destination, "concurrent")
        start = update("UPDATE thread_turns SET status='completed',completed_at=? WHERE turn_id='a'", (now,))
        check(0)
        cleared = round((time.monotonic() - start) * 1000, 2)
        update("INSERT INTO thread_turns VALUES(?, 'a2', 4, 'inProgress', ?, NULL, NULL)",
               (fixture.ids["A"], now - 3600))
        time.sleep(.65)
        check(0)
        update("INSERT INTO thread_items VALUES(?, 'a2', 6, ?, NULL, NULL)",
               (fixture.ids["A"], now * 1000))
        check(2)
        assert client.query("hide-popover")["closed"]
        client.wait(lambda r: r["concurrentSessions"] == 0)
        assert client.query("show-popover")["shown"]
        check(2)
        update("UPDATE thread_turns SET status='interrupted' WHERE turn_id='b2'")
        check(0, "after-interruption")
        assert client.query("hide-popover")["closed"]
        activity = current_editors(client, fixture, history, other, destination)
        return dict(warnings=results, appearedMs=appeared, clearedMs=cleared, activity=activity)
    finally:
        history.close()


def usage_log(meta, thread, root, samples, archived=False, worktree=None):
    folder = meta / ("archived_sessions" if archived else "sessions/2026/12/25")
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / ("rollout-check-%s.jsonl" % thread)
    lines = [dict(type="session_meta", payload=dict(cwd=str(root), id=thread))]
    if worktree:
        item = dict(type="CommandExecution", status="completed", cwd=worktree.as_uri())
        lines.append(dict(type="event_msg", payload=dict(type="item_completed", thread_id=thread, item=item)))
    for age, inputs, cached, outputs in samples:
        usage = dict(input_tokens=inputs, cached_input_tokens=cached, output_tokens=outputs,
                     reasoning_output_tokens=outputs // 4, total_tokens=inputs + outputs)
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - age))
        lines.append(dict(type="event_msg", timestamp=stamp,
                          payload=dict(type="token_count", info=dict(total_token_usage=usage))))
    path.write_text("".join(json.dumps(item) + "\n" for item in lines))
    return path


def current_editors(client, fixture, history, other, destination):
    """Verify concurrent edits in the drawer, time filters and independent log lifetimes."""
    db = fixture.thread_db
    main_name, linked_name = "改进时间轴的本地刷新", "日历交互"
    db.execute("UPDATE threads SET name=?,cwd=? WHERE id=?", (linked_name, str(fixture.a), fixture.ids["H"]))
    db.execute("UPDATE threads SET name='检查编译环境' WHERE id=?", (other,))
    db.execute("UPDATE threads SET updated_at=?", (int(time.time()),))
    db.commit()
    history.executescript("""
        ALTER TABLE thread_items ADD COLUMN item_type TEXT;
        ALTER TABLE thread_items ADD COLUMN item_json TEXT;
    """)
    now = int(time.time())
    history.executemany("INSERT INTO thread_turns VALUES(?,?,5,'inProgress',?,NULL,NULL)",
                        [(fixture.ids["H"], "h", now - 5), (other, "b3", now - 5)])

    def record(key, turn, order, path, kind="fileChange"):
        data = {"type": kind, "status": "completed"}
        if kind == "fileChange":
            data["changes"] = [{"path": str(path)}]
        else:
            data["cwd"] = str(path)
        history.execute("INSERT INTO thread_items VALUES(?,?,?,?,NULL,NULL,?,?)",
                        (fixture.ids[key], turn, order, int(time.time()*1000), kind, json.dumps(data)))
        history.commit()

    record("A", "a2", 10, fixture.a / "Timeline.swift")
    record("H", "h", 11, fixture.calendar / "Calendar.swift")
    record("other", "b2", 12, fixture.a / "Timeline.swift")
    record("other", "b3", 13, fixture.a, "commandExecution")

    def check(main, linked, branch="topic/日历"):
        return client.wait(lambda r: r.get("sidebar") and not r.get("activityBusy")
                           and not r.get("activityError") and r.get("worktreeBranches") == ["main", branch]
                           and [sorted(names) for names in r.get("worktreeEditors", [])]
                           == [sorted(main), sorted(linked)], timeout=15)

    old = str(uuid.uuid4())
    db.execute("INSERT INTO threads(id,cwd,name,archived) VALUES(?,?,?,1)", (old, str(fixture.a), "旧版布局"))
    db.commit()
    paths = [
        usage_log(fixture.meta, fixture.ids["A"], fixture.a, [(7200, 400, 100, 50), (10, 900, 400, 100)]),
        usage_log(fixture.meta, fixture.ids["A"], fixture.a, [(7200, 400, 100, 50)], archived=True),
        usage_log(fixture.meta, old, fixture.a, [(8000, 200, 10, 10)], archived=True),
        usage_log(fixture.meta, fixture.ids["H"], fixture.a, [(30, 300, 250, 50)], worktree=fixture.calendar),
        usage_log(fixture.meta, fixture.ids["B"], fixture.b, [(10, 10000, 500, 100)])]
    before = [path.read_bytes() for path in paths]
    client.query("wide")
    page = client.query()["page"]
    client.query("worktrees")
    check([main_name], [linked_name])
    ready = client.wait(lambda r: r["sidebar"] and r["page"] == page and len(r["worktreeFileCounts"]) == 2
                        and min(r["worktreeFileCounts"]) >= 0)
    assert "usageTotal" not in ready and client.query("memory")["usageRetained"] == 0
    linked_files = ready["worktreeFileCounts"][1]
    capture(client, destination, "worktrees")
    client.query("filter-editing")
    client.wait(lambda r: set(r.get("drawerTrees", [])) == {fixture.a.name, fixture.calendar.name})
    capture(client, destination, "worktrees-editing")
    client.query("find-editor")
    client.wait(lambda r: r.get("drawerTrees") == [fixture.a.name])
    client.query("filter-all")
    client.query("usage-editor")
    client.wait(lambda r: r["page"] == "Token 用量" and r.get("usageSelected") and r.get("usagePeriod") == "近 30 天"
                and r["usageTotal"] == r["heatmapTotal"] == 1560 and r["usageSessions"] == 4 and r["usageCovered"] == 3)
    client.query("usage-project")
    client.query("usage-heat")
    client.wait(lambda r: r.get("usageFiltered") and 0 < r["dayTotal"] == r["hourlyTotal"]
                == r["usageVisible"] == r["rankingTotal"] <= 1560)
    capture(client, destination, "usage-calendar-day")
    client.query("usage-bar")
    client.wait(lambda r: r.get("usageFiltered") and 0 < r["usageVisible"] == r["rankingTotal"] <= r["dayTotal"])
    client.query("usage-back")
    client.wait(lambda r: r.get("usageFiltered") and r.get("dayTotal") == r.get("usageVisible"))
    client.query("usage-back")
    client.wait(lambda r: "usageFiltered" in r and not r["usageFiltered"])
    client.query("usage-hour")
    client.wait(lambda r: r.get("usagePeriod") == "近 1 小时" and not r["usageScoped"]
                and not r["usageSelected"] and not r["usageByTree"] and r["heatmapTotal"] == 1560)
    capture(client, destination, "usage-project")
    client.query("usage-trees")
    client.wait(lambda r: r.get("usageByTree") and not r["usageSelected"])
    capture(client, destination, "usage-by-tree")
    client.query("usage-session")
    client.wait(lambda r: r.get("usageSelected") and not r["usageByTree"] and r["invisible"] and not r["activated"])
    client.query("split")
    client.query("larger")
    capture(client, destination, "usage-session")
    client.query("reset-size")
    client.query("wide")
    client.query("usage-first")
    client.wait(lambda r: r.get("usagePeriod") == "近 1 小时" and not r["usageSelected"] and r["usageScoped"]
                and r["usageRows"] == [550, 350] and r["usageDelta"] == r["timelineTotal"] == 900 and r["usageCached"] == 550)
    capture(client, destination, "worktree-usage")
    usage_log(fixture.meta, fixture.ids["H"], fixture.a, [(30, 300, 250, 50), (8, 320, 250, 50)],
              worktree=fixture.calendar)
    client.query("usage-refresh")
    client.wait(lambda r: r.get("usageTotal") == 1580 and r["usageDelta"] == r["timelineTotal"] == 920
                and r["usageScoped"])
    paths[3].write_bytes(before[3])
    client.query("usage-all")
    client.wait(lambda r: r.get("usagePeriod") == "全部记录" and r["usageRows"] == [1210, 350]
                and r["usageDelta"] == r["usageTotal"] == r["timelineTotal"] == 1560 and r["usageCached"] == 660)
    assert before == [path.read_bytes() for path in paths]
    client.query("usage-back")
    client.wait(lambda r: r.get("usageScoped") is False and not r["usageSelected"])
    client.query("hide-library")
    client.query("minimum")
    capture(client, destination, "usage-minimum")
    client.query("library")
    client.wait(lambda r: r["sidebar"] and "usageTotal" not in r and r.get("worktreeEditors"))
    assert client.query("memory")["usageRetained"] == 0
    client.query("hide-library")
    client.wait(lambda r: not r["sidebar"] and r.get("usageDelta") == 1560)
    # Changes outside the current checkout must remain filterable with no sidebar.
    probe = fixture.calendar / "sidebar-hidden.txt"
    probe.write_text("sibling change\n")
    client.query("usage-refresh")
    client.wait(lambda r: not r["sidebar"] and r.get("worktreeFileCounts", [])[1:] == [linked_files + 1])
    probe.unlink()
    client.query("usage-refresh")
    client.wait(lambda r: not r["sidebar"] and r.get("worktreeFileCounts", [])[1:] == [linked_files])
    client.query("wide")
    client.query("library")
    record("A", "a2", 14, fixture.calendar / "Calendar.swift")
    check([main_name], [main_name, linked_name])
    capture(client, destination, "shared-worktree")
    history.execute("UPDATE thread_turns SET status='completed',completed_at=? WHERE turn_id='h'", (now,))
    history.commit()
    check([main_name], [main_name])
    git(fixture.calendar, "switch", "-qc", "feature/follow-up")
    check([main_name], [], "feature/follow-up")

    client.query("overview")
    client.wait(lambda r: r.get("page") == "改动" and r.get("patch") and r["sidebar"])
    check([main_name], [], "feature/follow-up")
    assert client.query("memory")["usageRetained"] == 0
    client.query("hide-library")
    client.wait(lambda r: not r.get("worktreeEditors"))
    assert client.query("memory")["activityRetained"] == 0
    client.query("worktrees")
    check([main_name], [], "feature/follow-up")
    client.query("manual-inspection")
    fixture.select("/settings")
    client.wait(lambda r: r["phase"] == "inactive" and r["manual"] and not r["targets"])
    check([main_name], [], "feature/follow-up")
    fixture.route_db.execute("UPDATE settings SET key='unrelated' WHERE scope=?", (OWNER,))
    fixture.route_db.commit()
    client.wait(lambda r: r["phase"] == "unavailable" and r["manual"] and not r["targets"])
    history.execute("UPDATE thread_turns SET status='interrupted' WHERE turn_id='a2'")
    history.commit()
    check([], [], "feature/follow-up")
    record("other", "b3", 15, fixture.calendar / "Calendar.swift")
    check([], ["检查编译环境"], "feature/follow-up")
    client.query("close")
    assert client.query("memory")["activityRetained"] == client.query("memory")["usageRetained"] == 0
    assert client.query("reopen")["page"] == "提交图"
    client.wait(lambda r: r.get("commits", 0) > 0 and "usageTotal" not in r)
    client.query("close")
    return dict(worktrees=2, usageVerified=True, calendarVerified=True, drawerSearch=True,
                simultaneousEdits=True, clearedOnFinish=True, clearedOnSwitch=True,
                verifiedWithoutFocus=True, releasedOnTabChange=True, releasedOnClose=True, graphFirst=True)


def exercise(executable, fixture, options):
    result = {}
    roots = (fixture.a, fixture.main, fixture.b, fixture.parent, fixture.large, fixture.calendar, *fixture.clones.values())
    start_hash = digest(*roots)
    client = Client(executable, fixture)
    try:
        first = client.target("Aurora", "main")
        result.update(revision=client.ready["revision"], startMs=round((time.monotonic() - client.start_time) * 1000, 2))
        if "supportFolder" in client.ready:
            expected = "GitScope Review" if client.ready["bundle"] == "local.gitscope.review" else "GitScope"
            assert client.ready["supportFolder"] == expected, client.ready
            result["supportFolder"] = expected
        assert first["dirty"] == [3] and first["density"] == "紧凑", first
        assert first["page"] == "提交图", first
        assert client.query("check")["health"]
        result["memory"] = {"background": memory(client)}
        if options.quiet_idle > 0:
            result["quietIdle"] = quiet_idle(client, options.quiet_idle)
            assert result["quietIdle"]["git"] == 0
        result["idle"] = measure_idle(client, options.idle)
        result["memory"]["backgroundEnd"] = memory(client)
        assert result["idle"]["git"] == 0, result
        print(json.dumps(result, ensure_ascii=False), flush=True)
        result["firstViewMs"] = {}
        shown = client.query("show-popover")
        assert shown["shown"] and shown["transparent"] and shown["height"] > 250, shown
        result["firstViewMs"]["presentPopover"] = round(shown["elapsed"], 2)
        result["memory"]["popup"] = memory(client)
        time.sleep(.20)
        client.query("menu-source")
        origin = client.wait(lambda r: 150 < r.get("panelHeight", 0) < shown["height"] - 20 and
                             r["panelHeight"] == r["panelFitting"])
        capture(client, options.capture, "origin")
        client.query("menu-source")
        client.wait(lambda r: r.get("panelHeight") == shown["height"])
        result["originHeight"] = origin["panelHeight"]
        assert client.query()["menuCommits"] == 3
        client.query("menu-history")
        client.wait(lambda r: r["menuCommits"] == 4 and r["panelHeight"] > shown["height"])
        client.query("menu-history")
        client.wait(lambda r: r["menuCommits"] == 3 and r["panelHeight"] == shown["height"])
        fixture.select("/settings")
        inactive = client.wait(lambda r: r["phase"] == "inactive" and r.get("panelHeight", 9999) < shown["height"])
        fixture.select("C")
        choice = client.wait(lambda r: r["phase"] == "choice" and r.get("panelHeight", 0) > shown["height"]
                             and r["panelHeight"] == r["panelFitting"])
        fixture.select("A")
        client.target("Aurora", "main")
        restored = client.wait(lambda r: r.get("panelHeight", 0) == r.get("panelFitting", -1))
        result["popupHeights"] = [shown["height"], inactive["panelHeight"], choice["panelHeight"], restored["panelHeight"]]
        assert client.query("hide-popover")["closed"]
        time.sleep(2.3)
        result["memory"]["popupClosed"] = memory(client)
        assert not result["memory"]["popupClosed"]["menuRetained"]
        for command in ["popover", "overview", "history", "worktrees", "usage", "settings"]:
            state = client.query(command)
            result["firstViewMs"][command] = round(state["elapsed"], 2)
            if command == "popover":
                assert 300 < state["popoverWidth"] < 460 and 100 < state["popoverHeight"] < 750, state
            if command in ("overview", "settings"):
                assert state[command], state
            time.sleep(.30)
            capture(client, options.capture, command)
            if command == "overview":
                initial = client.wait(lambda r: r.get("rows") == 3 and r.get("patch"))
                assert not initial["sidebar"], initial
                assert client.query("library")["sidebar"]
                client.wait(lambda r: r.get("rows") == 0 and r.get("patch") and r["sidebar"])
                capture(client, options.capture, "sidebar")
                client.query("show-files")
                client.wait(lambda r: r.get("rows") == 3 and r["sidebar"] and r.get("patch"))
                client.query("auto-files")
                assert not client.query("hide-library")["sidebar"]
                client.wait(lambda r: r.get("rows") == 3)
                next_row = client.query("next")
                assert next_row["selected"] and next_row["row"] == 1, next_row
                time.sleep(.15)
                client.wait(lambda r: r.get("numbered") and r.get("inWorktree") and r.get("splitPatch")
                            and r.get("alignedPatch") and r.get("wordMarks", 0) > 0)
                capture(client, options.capture, "partial")
                checked = client.query("patch-probe")
                assert checked["wrapped"] and checked["copyCode"] and checked["synchronized"], checked
                result["patchScrollAndCopy"] = True
                client.query("unified-diff")
                client.wait(lambda r: r.get("alignedPatch") and not r["splitPatch"] and r["inWorktree"])
                client.query("auto-diff")
                client.query("minimum")
                client.wait(lambda r: r.get("alignedPatch") and not r["splitPatch"] and r["inWorktree"])
                client.query("split-diff")
                client.wait(lambda r: r.get("alignedPatch") and r["splitPatch"] and r["inWorktree"])
                client.query("auto-diff")
                client.query("initial-size")
                client.wait(lambda r: r.get("alignedPatch") and r["splitPatch"] and r["rows"] == 3)
                result["diffLayouts"] = True
                client.query("raw-view")
                client.wait(lambda r: r.get("raw") and r["inWorktree"])
                client.query("staged")
                client.wait(lambda r: r.get("raw") and r["inIndex"] and not r["inWorktree"])
                capture(client, options.capture, "index")
                client.query("number-view")
                client.wait(lambda r: r.get("numbered") and r["inIndex"] and not r["inWorktree"])
                capture(client, options.capture, "staged-numbered")
                client.query("unstaged")
                client.wait(lambda r: r.get("numbered") and r["inWorktree"] and not r["inIndex"])
                client.query("search-file")
                client.wait(lambda r: r.get("rows") == 1 and r.get("inWorktree"))
                client.query("no-file")
                client.wait(lambda r: r.get("rows") == 0 and not r.get("patch"))
                # The menu must open the chosen path even when the window has no results.
                shown = client.query("show-popover")
                assert shown["shown"] and shown["transparent"]
                time.sleep(.23)
                client.query("menu-file")
                client.wait(lambda r: r.get("rows") == 3 and r.get("inWorktree") and "panelHeight" not in r)
                client.query("hide-popover")
                result["menuFile"] = True
                result["patchControls"] = True
                assert client.query("next")["selected"]
                client.wait(lambda r: r.get("patch") is False)
                capture(client, options.capture, "untracked")
                assert client.query("next")["selected"]
            if command == "history":
                client.wait(lambda r: r.get("commits") == 4 and not r["historyError"])
                result["memory"]["graph"] = memory(client)
                client.query("open-head")
                head = client.wait(lambda r: r.get("historyFiles") == 1 and not r["historyError"])
                capture(client, options.capture, "detail")
                client.query("open-commit-file")
                client.wait(lambda r: r.get("historicalPatch") and r["numbered"] and r["alignedPatch"])
                capture(client, options.capture, "commit-patch")
                client.query("close-commit-file")
                client.wait(lambda r: r.get("historySelected") == head["historySelected"] and not r["patch"]
                            and r["historyFiles"] == 1)
                result["historicalDiff"] = True
                client.query("toggle-head")
                collapsed = client.query()
                assert collapsed["historySelected"] == "" and collapsed["historyFiles"] == -1
                client.query("toggle-head")
                client.wait(lambda r: r.get("historyFiles") == 1 and r["historySelected"] == head["historySelected"])
                client.query("ultrawide")
                capture(client, options.capture, "side-inspector")
                client.query("initial-size")
                assert client.query()["historySelected"] == head["historySelected"]
                client.query("search-history")
                assert client.query()["historyMatches"] == 2
                client.query("next-result")
                assert client.query()["result"] == 1
                client.query("larger")
                assert client.query()["readingSize"] == 20
                client.query("small")
                client.query("open-next")
                client.wait(lambda r: r.get("historyFiles") == 1 and r["historySelected"] != head["historySelected"])
                capture(client, options.capture, "enlarged")
                client.query("wide")
                client.query("clear-search")
                client.query("reset-size")
                client.query("open-end")
                client.wait(lambda r: r.get("historyFiles") == 2)
                client.query("dark")
                time.sleep(.16)
                capture(client, options.capture, "dark-graph")
                client.query("light")
                client.query("close-detail")
                assert client.query()["historyFiles"] == -1
                result["graphControls"] = True
                client.query("all-branches")
                client.wait(lambda r: r.get("allBranches") and r["commits"] == 60 and not r["pagePending"])
                capture(client, options.capture, "branches")
                for count in (120, 130):
                    client.query("more-history")
                    client.wait(lambda r: r.get("commits") == count and not r["pagePending"])
                result["localHistory"] = dict(pages=3, commits=130)
                client.query("search-author")
                assert client.query()["historyMatches"] == 130
                client.query("clear-search")
                client.query("open-end")
                client.wait(lambda r: r.get("historyFiles") == 2)
                client.query("head-only")
                client.wait(lambda r: not r.get("allBranches") and r.get("commits") == 4 and not r["historySelected"])
                client.query("search-history")
                chosen_commits = []
                for press in ("menu-commit", "menu-third"):
                    shown = client.query("show-popover")
                    assert shown["shown"] and shown["transparent"]
                    time.sleep(.22)
                    expected = client.query(press)["expected"]
                    chosen_commits.append(expected)
                    client.wait(lambda r: r.get("historySelected") == expected and r.get("historyFiles") == 1
                                and r.get("commits") == 4 and r.get("historyMatches") == 0 and "panelHeight" not in r)
                    client.query("hide-popover")
                assert len(set(chosen_commits)) == 2
                result["menuCommits"] = len(chosen_commits)
                capture(client, options.capture, "menu-commit")
                fixture.select("H")
                client.target("Calendar", "topic/日历")
                shown = client.query("show-popover")
                assert shown["menuCommits"] == 3 and shown["transparent"]
                client.query("menu-history")
                expanded = client.wait(lambda r: r["menuCommits"] == 63 and r["panelHeight"] > shown["height"]
                                       and r["panelHeight"] == r["panelFitting"])
                capture(client, options.capture, "menu-expanded")
                for count in (123, 128):
                    client.wait(lambda r: r.get("canScrollMenu"))
                    assert client.query("menu-scroll")["scrolled"]
                    client.wait(lambda r: r["menuCommits"] == count and r["panelHeight"] == expanded["panelHeight"])
                client.wait(lambda r: r.get("canScrollMenu"))
                assert client.query("menu-scroll")["scrolled"]
                expected = client.query("menu-last")["expected"]
                client.wait(lambda r: r.get("historySelected") == expected and r.get("historyFiles") == 2
                            and r.get("commits") == 128 and "panelHeight" not in r)
                client.query("hide-popover")
                assert client.query("show-popover")["menuCommits"] == 3
                client.query("hide-popover")
                result["menuHistory"] = 128
                fixture.select("A")
                client.target("Aurora", "main")
        for command in ["scan-settings", "binding-settings", "diagnostics", "dark", "light", "settings"]:
            client.query(command)
            time.sleep(.18)
            capture(client, options.capture, command)
        client.query("overview")
        client.query("small")
        time.sleep(.15)
        capture(client, options.capture, "small")
        assert client.query("library")["sidebar"]
        client.wait(lambda r: r["sidebar"] and not r.get("rows"))
        capture(client, options.capture, "narrow-list")
        assert not client.query("overview")["sidebar"]
        client.wait(lambda r: r.get("rows") == 0 and r.get("alignedPatch") and not r["splitPatch"])
        client.query("show-files")
        client.wait(lambda r: r.get("rows") == 3 and r["patch"])
        assert client.query("next")["selected"]
        client.wait(lambda r: r.get("rows") == 0 and r["inWorktree"] and r["alignedPatch"])
        result["sidebarControls"] = True
        client.query("wide")
        client.wait(lambda r: r.get("rows") == 3 and r["inWorktree"] and r["alignedPatch"])
        # Switching the session may move an automatic inspector. A deliberate
        # sidebar selection remains independent until explicitly resumed.
        fixture.select("B")
        client.target("Atlas-work", "feature/layout")
        client.wait(lambda r: r["browsing"] == "Atlas-work" and not r["manual"])
        fixture.select("C")
        client.wait(lambda r: r["phase"] == "choice" and not r["browsing"] and not r["confirmed"])
        capture(client, options.capture, "ambiguous-overview")
        fixture.select("A")
        client.target("Aurora", "main")
        client.wait(lambda r: r["browsing"] == "Aurora" and r.get("rows") == 3)
        client.query("manual-inspection")
        fixture.select("B")
        manual = client.target("Atlas-work", "feature/layout")
        assert manual["browsing"] == "Aurora" and manual["manual"], manual
        fixture.select("A")
        client.target("Aurora", "main")
        client.query("overview")
        client.wait(lambda r: not r["manual"] and r.get("rows") == 3)
        result["inspectorFollowAndHold"] = True
        client.query("metrics")
        ui = []
        for _ in range(8):
            for command in ("popover", "next", "next", "next", "history", "overview", "settings"):
                reply = client.query(command)
                if command == "next":
                    assert reply["selected"], reply
                ui.append(reply["elapsed"])
                time.sleep(.055)
        result["interactionMs"] = percentile(ui)
        result["interactionTimer"] = {k: v for k, v in client.query("metrics").items()
                                      if k in ("samples","maxInterval","p95Interval","over50","over100")}
        client.query("close")
        client.wait(lambda r: not r["loading"])
        time.sleep(2.3)
        result["memory"]["afterInteractions"] = memory(client)
        assert not result["memory"]["afterInteractions"]["windowRetained"]
        assert not result["memory"]["afterInteractions"]["historyRows"]
        assert start_hash == digest(*roots)
        result["readOnly"] = True
        latencies = []
        checked_samples = [0]
        metrics = client.query("metrics")
        switch_rss = [round(client.usage()[1], 2)]
        def verify_mapping(info):
            for key, tree, ref in [("A", "Aurora", "main"), ("B", "Atlas-work", "feature/layout")]:
                if info["session"] == fixture.ids[key] and info["confirmed"]:
                    assert info["confirmed"] == [tree] and info["branches"] == [ref], info
                    checked_samples[0] += 1
        for i in range(options.switches):
            key = "B" if i % 2 == 0 else "A"
            name, branch = (("Atlas-work", "feature/layout") if key == "B" else ("Aurora", "main"))
            # Vary the phase relative to the fixed poll interval to cover both short and long waits.
            time.sleep((i * 73 % 382) / 1000)
            fixture.select(key)
            before = time.monotonic()
            client.target(name, branch, audit=verify_mapping)
            latencies.append((time.monotonic() - before) * 1000)
            if i + 1 == options.switches or (i + 1) % 20 == 0:
                switch_rss.append(round(client.usage()[1], 2))
        after = client.query("metrics")
        result["switchTimer"] = {k: after[k] for k in ("samples","maxInterval","p95Interval","over50","over100")}
        result["switchRSSMiB"] = switch_rss
        result["switchGit"] = after["commands"] - metrics["commands"]
        result["mockDatabaseToLabelMs"] = percentile(latencies)
        result["latenciesMs"] = [round(n, 2) for n in latencies]
        result["mappingChecks"] = checked_samples[0]
        assert result["mockDatabaseToLabelMs"]["p95"] < 2000
        result["faultChecks"] = fault_checks(client, fixture)
        result["sidebarRoutes"] = sidebar_routes(client, fixture)
        for key in ("E", "F"):
            detached_twins(client, fixture, key, choose=True, capture_to=options.capture)
        for key in ("E", "F", "E"):
            detached_twins(client, fixture, key)
        assert start_hash == digest(*roots)
        fixture.select("A")
        client.target("Aurora")
        client.query("pin")
        fixture.select("B")
        time.sleep(.58)
        assert client.target("Aurora")["pinned"]
        client.query("follow")
        client.target("Atlas-work", "feature/layout")
        (fixture.a / "notes.md").write_text("background change")
        git(fixture.a, "add", "notes.md")
        git(fixture.a, "commit", "-qm", "docs: add release notes")
        time.sleep(.6)
        client.target("Atlas-work", "feature/layout")
        fixture.select("A")
        client.target("Aurora", "main")
        summary = client.wait(lambda r: r["summaries"])
        assert "新增 1 条提交" in summary["summaries"][0], summary
        result["backgroundAndReturn"] = True
        if options.background_rounds:
            result["backgroundRounds"] = background_rounds(client, fixture, options.background_rounds)
        old = client.query()
        before = time.monotonic()
        for i in range(30):
            (fixture.a / "burst.txt").write_text(str(i))
        changed = client.wait(lambda r: r["dirty"] == [4] and not r["loading"])
        result["burstMs"] = round(1000 * (time.monotonic() - before), 2)
        result["burstGit"] = changed["commands"] - old["commands"]
        fixture.select("/settings")
        client.wait(lambda r: r["phase"] == "inactive" and not r["targets"])
        fixture.select("C")
        candidate = client.wait(lambda r: len(r["candidates"]) == 7 and not r["loading"])
        assert not candidate["confirmed"] and not candidate["targets"], candidate
        assert client.query("show-popover")["transparent"]
        time.sleep(.25)
        capture(client, options.capture, "choose")
        assert client.query("menu-candidate")["selectedCount"] == 1
        assert client.query("menu-filter")["filteredCount"] == 1
        assert client.query("menu-choose-all")["selectedCount"] == 2
        assert client.query("menu-choose-all")["selectedCount"] == 1
        assert client.query("menu-clear")["filteredCount"] == 7
        time.sleep(.14)
        capture(client, options.capture, "picked")
        client.query("menu-confirm")
        selected = candidate["candidates"][0]
        client.target(selected)
        fixture.select("D")
        # Both sessions have the same seven repositories. The picker must regain
        # its original, fully fitted size after displaying a single repository.
        client.wait(lambda r: len(r["candidates"]) == 7 and r.get("panelHeight") == choice["panelHeight"]
                    and r["panelHeight"] == r["panelFitting"])
        time.sleep(.2)
        assert client.query("menu-choose-all")["selectedCount"] == 7
        time.sleep(.14)
        client.query("menu-confirm")
        client.wait(lambda r: len(r["confirmed"]) == 7)
        time.sleep(.15)
        capture(client, options.capture, "group")
        client.query("hide-popover")
        result["menuPicker"] = True
        fixture.select("C")
        client.target(selected)
        fixture.select("L")
        large = client.target("Wide")
        assert large["dirty"] == [5001], large
        client.query("metrics")
        launch = client.query("overview")
        time.sleep(.95)
        result["largeOverviewMs"] = round(launch["elapsed"], 2)
        client.wait(lambda r: r.get("rows") == 5001 and r.get("patch"))
        result["largeRSSMiB"] = round(client.usage()[1], 2)
        result["memory"]["large"] = memory(client)
        result["largeTimer"] = {k: v for k, v in client.query("metrics").items()
                                 if k in ("samples","maxInterval","p95Interval","over50","over100")}
        # Jump far enough to force table-cell reuse, then verify the large patch reloads.
        # Timers exclude PNG rendering and the earlier cold window presentation.
        client.query("metrics")
        rows, timings = set(), []
        rss0 = client.usage()[1]
        for i in range(100):
            entry = client.query("jump")
            assert entry["selected"] and entry["row"] == ((i + 1) * 997) % 5001, entry
            rows.add(entry["row"])
            timings.append(entry["elapsed"])
            if i == 0:
                client.wait(lambda r: r.get("patch") is False)
            time.sleep(.025)
        assert len(rows) == 100
        result["largeSelectionMs"] = percentile(timings)
        result["largeSelectionTimer"] = {k: v for k, v in client.query("metrics").items()
                                         if k in ("samples","maxInterval","p95Interval","over50","over100")}
        result["largeSelectionRSSMiB"] = [round(rss0, 2), round(client.usage()[1], 2)]
        before = time.monotonic()
        assert client.query("first-row")["selected"]
        client.wait(lambda r: r.get("rows") == 5001 and r.get("patch"))
        result["largePatchReloadMs"] = round(1000 * (time.monotonic() - before), 2)
        capture(client, options.capture, "large")
        client.query("close")
        fixture.select("A")
        client.target("Aurora", "main")
        result["memory"]["leftLarge"] = memory(client)
        assert result["memory"]["leftLarge"]["cachedFiles"] < 5001
        client.query("pin")
        client.target("Aurora")
        fixture.select("C")
        assert client.query("full-density")["density"] == "完整"
        client.wait(lambda r: "main" in r["visibleLabel"])
        result["entries"] = check_entries(client, options.check_entries)
        assert client.query("dark")["theme"] == "深色"
    finally:
        client.finish()
    client = Client(executable, fixture)
    try:
        restored = client.target("Aurora")
        assert restored["pinned"] and restored["density"] == "完整" and "main" in restored["visibleLabel"], restored
        assert not restored["showMenu"] and not restored["showDock"] and restored["theme"] == "深色", restored
        reopened = client.query("reopen")
        assert reopened["overview"] and reopened["page"] == "提交图"
        client.wait(lambda r: r.get("commits", 0) > 0 and "usageTotal" not in r)
        assert client.query("settings")["settings"]
        both = client.query("restore-entries")
        assert both["showMenu"] and both["showDock"]
        client.query("system")
        assert client.query("clear-entries")["cleared"]
        client.query("close")
        result["hiddenRestartAndRecovery"] = True
        assert client.query("clear-density")["cleared"]
        result["densityRestored"] = True
        client.query("follow")
        client.target(selected)
        result["restartWithPinAndBinding"] = True
        fixture.select("D")
        client.wait(lambda r: len(r["confirmed"]) == 7)
        result["groupRestored"] = True
        for key in ("E", "F"):
            detached_twins(client, fixture, key)
        fixture.simulate_attachment("F", fixture.clones["E"])
        client.wait(lambda r: r["phase"] == "choice" and not r["targets"] and not r["confirmed"])
        fixture.simulate_attachment("F", fixture.clones["F"])
        detached_twins(client, fixture, "F")
        result["sameNameDetachedRestored"] = True
        result["concurrency"] = concurrent_sessions(client, fixture, options.capture)
    finally:
        client.finish()
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--idle", type=float, default=20)
    parser.add_argument("--quiet-idle", type=float, default=0, help="also sample idle with the test heartbeat disabled")
    parser.add_argument("--switches", type=int, default=20)
    parser.add_argument("--background-rounds", type=int, default=0,
                        help="even count of additional switches with commits to the inactive checkout")
    parser.add_argument("--capture", type=Path)
    profile = parser.add_mutually_exclusive_group()
    profile.add_argument("--profile-windows", type=int, default=0,
                         help="separate nonactivating window lifecycle profile, at least 2 rounds")
    profile.add_argument("--recreate-windows", type=int, default=0,
                         help="alternate small and large worktrees after window release, at least 2 rounds")
    parser.add_argument("--check-entries", action="store_true",
                        help="temporarily display the test process's menu and Dock entries; windows remain hidden")
    args = parser.parse_args()
    if args.switches < 2 or args.idle < 1 or args.quiet_idle < 0:
        parser.error("at least two switches and one second of idle sampling required")
    if args.background_rounds < 0 or args.background_rounds % 2:
        parser.error("--background-rounds must be zero or a positive even number")
    if any(n and n < 2 for n in (args.profile_windows, args.recreate_windows)):
        parser.error("at least two window repetitions required")
    if args.capture:
        args.capture.mkdir(parents=True, exist_ok=True)
    executable = args.bundle.resolve() / "Contents/MacOS/GitScope"
    if not executable.is_file():
        parser.error("provide the path of a built GitScope.app")
    with tempfile.TemporaryDirectory(prefix="GitScope-check-", dir="/private/tmp") as directory:
        root = Path(directory)
        fixture = Fixture(root)
        try:
            if args.profile_windows:
                result = stress_windows(executable, fixture, args.profile_windows)
            elif args.recreate_windows:
                result = recreate_windows(executable, fixture, args.recreate_windows)
            else:
                result = exercise(executable, fixture, args)
            print(json.dumps(result, ensure_ascii=False, indent=2), flush=True)
        finally:
            fixture.close()
            log = root / "stderr.log"
            if log.is_file() and log.stat().st_size:
                if args.capture:
                    shutil.copyfile(log, args.capture / "stderr.log")
                print(log.read_text(errors="replace")[-3000:])


if __name__ == "__main__":
    main()
