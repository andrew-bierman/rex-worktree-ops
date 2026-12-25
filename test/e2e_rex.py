"""Real-Rex workflow E2E for rex-worktree-ops (Python 3.9+).

Runs against a disposable server that test/isolated-rex.py boots on a private
socket, and covers what the lifecycle fixture (test/isolated.sh) does not:
action metadata, pane/session/cwd targeting, awkward Git refs, dead windows and
sessions, live ports and preview. Every scenario runs even if one fails.

  python3 -I test/e2e_rex.py            # all scenarios
  python3 -I test/e2e_rex.py preview    # scenarios whose name contains "preview"
"""

import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time
import traceback

ROOT = Path(__file__).resolve().parent.parent

EXPECTED_ARGS = {
    "worktree_new": {"repo": "string", "branch": "string", "pr": "integer", "base": "string", "focus": "boolean"},
    "worktree_open": {"slug": "string"},
    "worktree_ports": {"slug": "string", "interactive": "boolean"},
    "worktree_preview": {"slug": "string", "open": "boolean"},
    "worktree_teardown": {"slug": "string", "yes": "boolean", "discard_ignored": "boolean"},
}

SCENARIOS = []


def scenario(fn):
    SCENARIOS.append(fn)
    return fn


def wait_for(probe, what, timeout=10.0):
    deadline = time.monotonic() + timeout
    while True:
        value = probe()
        if value:
            return value
        if time.monotonic() >= deadline:
            raise AssertionError(f"timed out waiting for {what}")
        time.sleep(0.1)


def free_port_base(count):
    """Start of a run of ports that can all be bound now, below the ephemeral range."""
    start = 21000 + (os.getpid() % 400) * count  # concurrent runs must not all try 21000 first
    for base in range(start, 32000 - count, count):
        held = []
        try:
            for port in range(base, base + count):
                sock = socket.socket()
                held.append(sock)
                sock.bind(("127.0.0.1", port))
            return base
        except OSError:
            continue
        finally:
            for sock in held:
                sock.close()
    raise AssertionError("no free run of ports for the fixture")


class Fixture:
    """One scenario's repository, registry, config and sessions."""

    def __init__(self, name):
        self.base = Path(os.environ["HOME"]).resolve() / name
        self.base.mkdir()
        self.name = name
        self.repo = self.make_repo("repo")
        self.registry = self.base / "registry/registry.json"
        self.sessions = []
        self.init = self.base / "init.lua"
        self.configure()

    def configure(self, extra=""):
        """Write a config; panes run plain shells unless `extra` says otherwise."""
        self.init.write_text(
            f'dofile("{ROOT}/init.lua").setup{{\n'
            f'  data_dir = "{self.base}/registry",\n'
            f'  worktree_root = "{self.base}/managed",\n'
            '  opener = { "/usr/bin/true" },\n'
            f"  {extra}\n}}\n"
        )

    def git(self, *args, cwd=None):
        return subprocess.run(
            ["git", "-C", str(cwd or self.repo), *args],
            check=True, text=True, capture_output=True, timeout=60,
        ).stdout.strip()

    def commit(self, cwd, message="change"):
        self.git("commit", "-q", "--allow-empty", "-m", message, cwd=cwd)

    def make_repo(self, name):
        path = self.base / name
        path.mkdir()
        self.git("init", "-q", "-b", "main", cwd=path)
        (path / "file.txt").write_text(f"{name}\n")
        self.git("add", "file.txt", cwd=path)
        self.commit(path, "one")
        self.commit(path, "two")
        return path

    def session(self, cwd=None, label=None):
        """`rex new`: returns (session ID, block ID) of a shell started in cwd."""
        made = rex_json("new", label or f"{self.name}-{len(self.sessions)}", "-c", str(cwd or self.repo), "--json")
        self.sessions.append(made["session_id"])
        return made["session_id"], made["initial_windows"][0]["block_ids"][0]

    def act(self, action, sid, block=None, check=True, **args):
        cmd = ["do", str(self.init), "--action", action, "-s", sid, "--json"]
        if block:
            cmd += ["-b", block]
        cmd += [f"{k}={json.dumps(v) if isinstance(v, bool) else v}" for k, v in args.items()]
        result = rex(*cmd, check=check)
        return json.loads(result.stdout) if check else result

    def refuses(self, expected, action, sid, block=None, **args):
        result = self.act(action, sid, block, check=False, **args)
        output = result.stdout + result.stderr
        assert result.returncode != 0, f"{action} {args} should have failed, returned {output}"
        assert expected in output, f"{action} {args}: expected {expected!r} in {output!r}"
        return output

    def entries(self):
        if not self.registry.exists():
            return {}
        return json.loads(self.registry.read_text())["entries"] or {}

    def close(self):
        for sid in self.sessions:
            rex("session", "kill", sid, check=False)


def rex(*args, check=True):
    result = subprocess.run(
        ["rex", *args], text=True, capture_output=True, stdin=subprocess.DEVNULL, timeout=60,
        cwd=os.environ["HOME"],
    )
    if check and result.returncode != 0:
        raise AssertionError(f"rex {shlex.join(args)} exited {result.returncode}: {result.stdout}{result.stderr}")
    return result


def rex_json(*args):
    return json.loads(rex(*args).stdout)


def windows(sid):
    return {w["window_id"] for w in rex_json("window", "ls", "-s", sid, "--json").get("windows") or []}


def blocks(sid):
    return {b["block_id"] for b in rex_json("block", "ls", "-s", sid, "--json").get("blocks") or []}


def shell(sid, block, command, expected):
    """Type a command in a pane with `rex send`, then read it with `rex capture`."""
    rex("send", "-s", sid, "-b", block, command)
    rex("send-key", "-s", sid, "-b", block, "enter")

    def seen():
        screen = rex("capture", "-s", sid, "-b", block, "--unwrap", "--trim").stdout
        return expected in screen.splitlines() and screen

    return wait_for(seen, f"{expected!r} in the pane after {command!r}")


@scenario
def metadata(fx):
    """Schemas are typed and complete, and loading twice changes nothing."""
    twice = fx.base / "twice.lua"
    twice.write_text(
        f'local wt = dofile("{ROOT}/init.lua")\n'
        f'local ctx = {{ dir = "{ROOT}", module_dir = "{ROOT}" }}\n'
        'wt.setup({ port_base = 20000 }, ctx)\nwt.setup({ port_base = 20000 }, ctx)\n'
    )
    reports = [rex_json("config", "check", str(path), "--json") for path in (fx.init, twice, twice)]
    assert not reports[0].get("diagnostics"), reports[0]["diagnostics"]
    for report in reports:
        # Rex itself warns when a second setup{} replaces the first; nothing else may be reported.
        problems = [d for d in report.get("diagnostics") or [] if "so this definition replaces it" not in d["message"]]
        assert report["exists"] is True and not problems, problems
        assert report["actions"] == reports[0]["actions"], "actions differ between loads"
    assert not (fx.base / "registry").exists(), "config check must not touch the registry"

    # The same metadata has to survive a real load of the user's config.
    installed = Path(os.environ["XDG_CONFIG_HOME"]) / "rex/init.lua"
    before = installed.read_text()
    installed.write_text(twice.read_text())
    try:
        rex("config", "reload")
        live = [a for a in rex_json("actions", "--json")["actions"] if a["name"].startswith("worktree_")]
    finally:
        installed.write_text(before)
        rex("config", "reload")
    for source in (reports[0]["actions"], live):
        assert sorted(a["name"] for a in source) == sorted(EXPECTED_ARGS), source
        for action in source:
            assert action["title"].strip() and action["description"].strip(), action
            schema = action["args"]
            assert schema["type"] == "object", action
            assert {k: v["type"] for k, v in schema["properties"].items()} == EXPECTED_ARGS[action["name"]], action
            assert (schema.get("required") or []) == (["slug"] if action["name"] == "worktree_open" else []), action


@scenario
def pane_workflow(fx):
    """new -> send/capture in the panes -> split/run beside them -> teardown."""
    sid, block = fx.session()
    before = windows(sid)
    made = fx.act("worktree_new", sid, block, branch="feat/Pane-Work", focus=False)
    assert made["slug"] == "feat-pane-work" and made["path"] == str(fx.base / "managed/feat-pane-work"), made
    assert windows(sid) - before == {made["window_id"]}, "expected exactly one new window"
    for role in ("agent", "dev", "tests"):
        shell(sid, made["blocks"][role], 'echo "$PORT/$DB_NAME/$WORKTREE_SLUG/$PWD"',
              f"{made['port_base']}/wt_feat_pane_work/feat-pane-work/{made['path']}")

    # The documented limit: panes the user adds do not inherit the allocation.
    extra = rex_json("split", "-s", sid, "-b", made["blocks"]["agent"], "-c", made["path"], "--json")["block_ids"][0]
    shell(sid, extra, 'echo "port=${PORT:-none}"', "port=none")
    # But an action run from that pane still finds the main repository.
    nested = fx.act("worktree_new", sid, extra, branch="nested", focus=False)
    assert nested["path"] == str(fx.base / "managed/nested"), nested
    assert fx.entries()["nested"]["repo"] == str(fx.repo), "a linked worktree must resolve to its main repo"
    ran = rex("run", "-s", sid, "-c", made["path"], "--focus=false", "--shell=none", "--wait", "--",
              "git", "symbolic-ref", "HEAD", check=False)
    assert ran.returncode == 0, ran

    fx.act("worktree_teardown", sid, block, slug="feat-pane-work", yes=True)
    assert not Path(made["path"]).exists()
    assert made["window_id"] not in windows(sid) and nested["window_id"] in windows(sid)
    assert list(fx.entries()) == ["nested"]


@scenario
def repo_targeting(fx):
    """The invoking pane's directory picks the repo, not a neighbour or the server."""
    other = fx.make_repo("other")
    sub = other / "sub dir"
    sub.mkdir()
    sid, block = fx.session()
    side = rex_json("split", "-s", sid, "-b", block, "-c", str(sub), "--json")["block_ids"][0]
    fx.act("worktree_new", sid, block, branch="from-main-pane", focus=False)
    fx.act("worktree_new", sid, side, branch="from-side-pane", focus=False)
    entries = fx.entries()
    assert entries["from-main-pane"]["repo"] == str(fx.repo), entries
    assert entries["from-side-pane"]["repo"] == str(other), entries


@scenario
def relative_repo(fx):
    """repo=. means the pane's directory; Rex's own cwd is a different repo here."""
    home = Path(os.environ["HOME"])
    subprocess.run(["git", "init", "-q", "-b", "main", str(home)], check=True)
    try:
        fx.git("commit", "-q", "--allow-empty", "-m", "server cwd", cwd=home)
        sid, block = fx.session()
        fx.act("worktree_new", sid, block, repo=".", branch="dot", focus=False)
        assert fx.entries()["dot"]["repo"] == str(fx.repo), fx.entries()["dot"]
        fx.act("worktree_new", sid, block, repo=f"~/{fx.name}/repo", branch="tilde", focus=False)
        assert fx.entries()["tilde"]["repo"] == str(fx.repo), fx.entries()["tilde"]
    finally:
        shutil.rmtree(home / ".git")


@scenario
def tilde_config(fx):
    """~ in configured paths is the home directory, not a directory named ~."""
    fx.init.write_text(
        f'dofile("{ROOT}/init.lua").setup{{ data_dir = "~/{fx.name}/registry", '
        f'worktree_root = "~/{fx.name}/managed", repos = {{ "~/{fx.name}/repo" }} }}\n'
    )
    sid, block = fx.session(cwd=os.environ["HOME"])
    made = fx.act("worktree_new", sid, block, branch="home", focus=False)
    assert made["path"] == str(fx.base / "managed/home"), made
    assert "home" in fx.entries()


@scenario
def awkward_refs(fx):
    """Only real branches count as existing; anything else must not detach HEAD."""
    sid, block = fx.session()
    fx.git("update-ref", "refs/remotes/origin/main", "main")
    fx.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
    fx.git("checkout", "-q", "--detach")
    for bad in ("main~1", "HEAD"):
        fx.refuses("is not a valid branch name", "worktree_new", sid, block, branch=bad, base="main", focus=False)
    assert fx.entries() == {}, fx.entries()
    assert len(fx.git("worktree", "list").splitlines()) == 1, "a refused branch left a worktree"
    # origin/HEAD naming a branch the remote has since renamed falls back to local main.
    fx.git("update-ref", "-d", "refs/remotes/origin/main")
    made = fx.act("worktree_new", sid, block, branch="fallback", focus=False)
    assert fx.git("rev-parse", "HEAD", cwd=made["path"]) == fx.git("rev-parse", "main")


@scenario
def remote_only_branch(fx):
    """origin/<branch> is checked out and tracked even when another remote has it."""
    for remote in ("origin", "upstream"):
        bare = fx.base / f"{remote}.git"
        fx.git("clone", "-q", "--bare", str(fx.repo), str(bare))
        fx.git("branch", "shared", "main~1" if remote == "origin" else "main", cwd=bare)
        fx.git("remote", "add", remote, str(bare))
        fx.git("fetch", "-q", remote)
    fx.git("tag", "shared", "main")  # must not win over the branch
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="shared", focus=False)
    assert fx.git("symbolic-ref", "HEAD", cwd=made["path"]) == "refs/heads/shared"
    assert fx.git("rev-parse", "HEAD", cwd=made["path"]) == fx.git("rev-parse", "refs/remotes/origin/shared")
    assert fx.git("rev-parse", "--abbrev-ref", "@{u}", cwd=made["path"]) == "origin/shared"
    fx.act("worktree_teardown", sid, block, slug="shared", yes=True)


@scenario
def cross_session(fx):
    """Actions run elsewhere act on the worktree's own session and nothing else."""
    home, home_block = fx.session()
    away, away_block = fx.session()
    made = fx.act("worktree_new", home, home_block, branch="mine", focus=False)
    away_before = (windows(away), blocks(away))
    ports = fx.act("worktree_ports", away, away_block, slug="mine", interactive=False)
    live = ports["worktrees"][0]["live"]
    assert all(live[role]["status"] != "unavailable" for role in ("agent", "dev", "tests")), live
    opened = fx.act("worktree_open", away, away_block, slug="mine")
    assert (opened["status"], opened["window_id"]) == ("already_open", made["window_id"]), opened
    gone = fx.act("worktree_teardown", away, away_block, slug="mine", yes=True)
    assert gone["closed"] is True, gone
    assert made["window_id"] not in windows(home) and home_block in blocks(home)
    assert (windows(away), blocks(away)) == away_before, "the invoking session changed"


@scenario
def dead_window_and_session(fx):
    """Hand-closed windows and killed sessions never strand a worktree."""
    sid, block = fx.session()
    keeper, keeper_block = fx.session()
    closed = fx.act("worktree_new", sid, block, branch="closed", focus=False)
    fx.act("worktree_new", sid, block, branch="killed", focus=False)
    rex("window", "close", "-s", sid, closed["window_id"])
    gone = fx.act("worktree_teardown", sid, block, slug="closed", yes=True)
    assert gone["closed"] is False and not Path(closed["path"]).exists(), gone
    assert "closed" not in fx.entries()

    rex("session", "kill", sid)
    row = fx.act("worktree_ports", keeper, keeper_block, slug="killed", interactive=False)["worktrees"][0]
    assert all(row["live"][role]["status"] == "unavailable" for role in ("agent", "dev", "tests")), row
    fx.refuses("worktree_open", "worktree_preview", keeper, keeper_block, slug="killed", open=False)
    opened = fx.act("worktree_open", keeper, keeper_block, slug="killed")
    assert (opened["status"], opened["session_id"]) == ("opened", keeper), opened
    assert opened["window_id"] in windows(keeper)
    fx.act("worktree_teardown", keeper, keeper_block, slug="killed", yes=True)
    assert fx.entries() == {} and keeper_block in blocks(keeper)


@scenario
def teardown_from_own_pane(fx):
    """Teardown typed into the worktree's own pane finishes before the pane dies."""
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="self", focus=False)
    agent = made["blocks"]["agent"]
    # The shim by full path: a login shell may reset PATH and find another rex.
    command = shlex.join([f"{os.environ['HOME']}/bin/rex", "do", str(fx.init), "--action",
                          "worktree_teardown", "-s", sid, "slug=self", "yes=true"])
    rex("send", "-s", sid, "-b", agent, command)
    rex("send-key", "-s", sid, "-b", agent, "enter")
    wait_for(lambda: made["window_id"] not in windows(sid), "the window to close")
    assert fx.entries() == {} and not Path(made["path"]).exists() and block in blocks(sid)
    assert not Path(f"{fx.registry}.lock").exists(), "the registry lock was left behind"
    fx.act("worktree_new", sid, block, branch="after", focus=False)


@scenario
def moved_window(fx):
    """`rex window move` to another session does not lose the worktree."""
    home, home_block = fx.session()
    away, away_block = fx.session()
    made = fx.act("worktree_new", home, home_block, branch="moved", focus=False)
    rex("window", "move", "-s", home, made["window_id"], "--to", away)
    assert made["window_id"] in windows(away), "the fixture did not move the window"
    live = fx.act("worktree_ports", home, home_block, slug="moved", interactive=False)["worktrees"][0]["live"]
    assert live["dev"]["status"] != "unavailable", live
    opened = fx.act("worktree_open", home, home_block, slug="moved")
    assert (opened["status"], opened["session_id"]) == ("already_open", away), opened
    assert fx.entries()["moved"]["session_id"] == away
    rex("window", "move", "-s", away, made["window_id"], "--to", home)
    gone = fx.act("worktree_teardown", away, away_block, slug="moved", yes=True)
    assert gone["closed"] is True and made["window_id"] not in windows(home) | windows(away), gone


@scenario
def hidden_edits(fx):
    """Edits hidden by skip-worktree or assume-unchanged block teardown."""
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="hidden", focus=False)
    tracked = Path(made["path"]) / "file.txt"
    for flag in ("skip-worktree", "assume-unchanged"):
        tracked.write_text("precious\n")
        fx.git("update-index", f"--{flag}", "file.txt", cwd=made["path"])
        fx.refuses("hides from git status: file.txt", "worktree_teardown", sid, block, slug="hidden", yes=True)
        assert tracked.read_text() == "precious\n"
        # The flag alone, on an unedited file, is no reason to refuse.
        tracked.write_text("repo\n")
        if flag == "skip-worktree":
            fx.git("update-index", "--no-skip-worktree", "file.txt", cwd=made["path"])
    fx.act("worktree_teardown", sid, block, slug="hidden", yes=True)


@scenario
def pushed_without_upstream(fx):
    """A commit on any remote branch counts as pushed; a later one does not."""
    bare = fx.base / "origin.git"
    fx.git("clone", "-q", "--bare", str(fx.repo), str(bare))
    fx.git("remote", "add", "origin", str(bare))
    fx.git("fetch", "-q", "origin")
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="pushed", base="origin/main", focus=False)
    fx.commit(made["path"])
    fx.refuses("unpushed work", "worktree_teardown", sid, block, slug="pushed", yes=True)
    fx.git("push", "-q", "origin", "HEAD:refs/heads/pushed", cwd=made["path"])
    fx.commit(made["path"])
    fx.refuses("unpushed work", "worktree_teardown", sid, block, slug="pushed", yes=True)
    fx.git("push", "-q", "origin", "HEAD:refs/heads/pushed", cwd=made["path"])
    fx.act("worktree_teardown", sid, block, slug="pushed", yes=True)


@scenario
def git_leftovers(fx):
    """Refused, half-done and hand-made Git states never strand an allocation."""
    sid, block = fx.session()
    # Directory deleted by hand, torn down, then created again.
    made = fx.act("worktree_new", sid, block, branch="gone", focus=False)
    shutil.rmtree(made["path"])
    fx.act("worktree_teardown", sid, block, slug="gone", yes=True)
    fx.act("worktree_new", sid, block, branch="gone", focus=False)
    fx.act("worktree_teardown", sid, block, slug="gone", yes=True)

    # The user's own worktree already sits at the path.
    fx.git("worktree", "add", "-q", "-b", "theirs", str(fx.base / "managed/theirs"))
    fx.refuses("still records a worktree", "worktree_new", sid, block, branch="theirs", focus=False)
    assert fx.entries() == {} and (fx.base / "managed/theirs/file.txt").exists()

    # A failing post-checkout hook, through a symlinked worktree root.
    (fx.base / "real").mkdir()
    (fx.base / "link").symlink_to(fx.base / "real")
    fx.configure(f'worktree_root = "{fx.base}/link",')
    hook = fx.repo / ".git/hooks/post-checkout"
    hook.parent.mkdir(exist_ok=True)
    hook.write_text("#!/bin/sh\nexit 2\n")
    hook.chmod(0o755)
    fx.refuses("removed again", "worktree_new", sid, block, branch="hooked", focus=False)
    assert fx.entries() == {} and not (fx.base / "real/hooked").exists()
    assert "hooked" not in fx.git("worktree", "list")
    hook.unlink()

    # Git unregisters the worktree but cannot delete an ignored directory.
    (fx.repo / ".git/info").mkdir(exist_ok=True)
    (fx.repo / ".git/info/exclude").write_text("cache/\n")
    made = fx.act("worktree_new", sid, block, branch="stuck", focus=False)
    assert made["path"] == str(fx.base / "real/stuck"), made
    cache = Path(made["path"]) / "cache"
    cache.mkdir()
    (cache / "locked").write_text("x")
    cache.chmod(0o555)
    try:
        gone = fx.act("worktree_teardown", sid, block, slug="stuck", yes=True, discard_ignored=True)
    finally:
        cache.chmod(0o755)
    assert gone["leftover_path"] == made["path"] and gone["closed"] is True, gone
    assert fx.entries() == {}


@scenario
def remote_shell(fx):
    """A pane logged in elsewhere does not select the same path on this machine."""
    sid, block = fx.session()
    # What a remote shell's OSC 7 looks like, for a path that is a repo here too.
    shell(sid, block, f"printf '\\033]7;file://some-other-host{fx.repo}\\007'; echo reported", "reported")
    fx.refuses("another machine (some-other-host)", "worktree_new", sid, block, branch="remote", focus=False)
    fx.act("worktree_new", sid, block, repo=str(fx.repo), branch="remote", focus=False)


@scenario
def bad_options(fx):
    """Values that would break an action later are refused when the config loads."""
    for option in ('env = "FOO=bar"', 'env = { "FOO=bar" }', "label_prefix = {}", 'label_prefix = "a:b"',
                   "port_block_size = 0", "port_base = 20000.5", 'port_base = "20000"', 'git_timeout = "8"',
                   'opener = "xdg-open"', 'repos = "/src"', 'repos = { "src" }', 'data_dir = "state"'):
        fx.init.write_text(f'dofile("{ROOT}/init.lua").setup{{ {option} }}\n')
        result = rex("config", "check", str(fx.init), check=False)
        output = result.stdout + result.stderr
        name = option.split(" ")[0]
        assert result.returncode != 0 and f"rex-worktree-ops: {name}" in output, (option, output)


SERVE = "exec {python} -m http.server {port} --bind 127.0.0.1"


@scenario
def ports_and_preview(fx):
    """A listening dev pane shows up in ports, previews once, and is cleaned up."""
    base = free_port_base(20)
    # The real CLI, not the fixture's shim: the plugin has to name the server itself.
    fx.configure(f"port_base = {base}, rex_bin = \"{os.environ['REX_TEST_BINARY']}\",")
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="web", focus=False)
    assert made["port_base"] == base, made
    dev = made["blocks"]["dev"]

    def serve(port):
        rex("send-key", "-s", sid, "-b", dev, "ctrl+c")
        rex("send", "-s", sid, "-b", dev, "(" + SERVE.format(python=shlex.quote(sys.executable), port=port) + ")")
        rex("send-key", "-s", sid, "-b", dev, "enter")

        def listening():
            row = fx.act("worktree_ports", sid, block, slug="web", interactive=False)["worktrees"][0]
            return row["live"]["dev"]["ports"] == [port] and row

        return wait_for(listening, f"the dev server on {port}", 20)

    def forwards():
        return rex_json("forward", "ls", "--json", "-s", sid).get("forwards") or []

    def fetch(url):
        got = subprocess.run(["curl", "-fsS", "--max-time", "10", url + "/file.txt"], text=True, capture_output=True)
        assert got.stdout == "repo\n", got

    fx.refuses("nothing is listening", "worktree_preview", sid, block, slug="web", open=False)
    row = serve(base + 15)  # inside the pool, outside this worktree's block
    assert row["outside_block"] == [base + 15], row
    fx.refuses(f"listens on {base + 15}", "worktree_preview", sid, block, slug="web", open=False)
    assert forwards() == [], "a refused preview left a forward open"

    assert not serve(base)["outside_block"]
    first = fx.act("worktree_preview", sid, block, slug="web", open=False)
    again = fx.act("worktree_preview", sid, block, slug="web", open=True)
    assert again["url"] == first["url"] and len(forwards()) == 1, (first, again)
    fetch(first["url"])

    serve(base + 1)  # the old forward now leads nowhere
    moved = fx.act("worktree_preview", sid, block, slug="web", open=False)
    assert moved["url"] != first["url"], moved
    fetch(moved["url"])

    gone = fx.act("worktree_teardown", sid, block, slug="web", yes=True)
    assert len(gone["forwards_closed"]) == 2 and forwards() == [], gone


def serving(fx, sid, block, slug, dev, port):
    """Starts the fixture web server in a dev pane and waits until Rex reports it."""
    rex("send", "-s", sid, "-b", dev, "(" + SERVE.format(python=shlex.quote(sys.executable), port=port) + ")")
    rex("send-key", "-s", sid, "-b", dev, "enter")
    wait_for(
        lambda: fx.act("worktree_ports", sid, block, slug=slug, interactive=False)["worktrees"][0]["live"]["dev"]["ports"] == [port],
        f"the dev server on {port}",
        20,
    )


@scenario
def forward_left_in_old_session(fx):
    """Teardown closes a preview forward in a session the window has since left."""
    base = free_port_base(20)
    fx.configure(f"port_base = {base}, rex_bin = \"{os.environ['REX_TEST_BINARY']}\",")
    home, home_block = fx.session()
    away, _ = fx.session()
    made = fx.act("worktree_new", home, home_block, branch="roam", focus=False)
    serving(fx, home, home_block, "roam", made["blocks"]["dev"], base)
    fx.act("worktree_preview", home, home_block, slug="roam", open=False)
    rex("window", "move", "-s", home, made["window_id"], "--to", away)
    # Reopening records the new session, so the forward's session is no longer on record.
    assert fx.act("worktree_open", home, home_block, slug="roam")["session_id"] == away
    gone = fx.act("worktree_teardown", home, home_block, slug="roam", yes=True)
    left = rex_json("forward", "ls", "--json", "-A").get("forwards") or []
    assert len(gone["forwards_closed"]) == 1 and left == [], (gone, left)


@scenario
def preview_after_forward_client_dies(fx):
    """A forward whose client process died is replaced, not handed out again."""
    base = free_port_base(20)
    fx.configure(f"port_base = {base}, rex_bin = \"{os.environ['REX_TEST_BINARY']}\",")
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="lost", focus=False)
    serving(fx, sid, block, "lost", made["blocks"]["dev"], base)
    first = fx.act("worktree_preview", sid, block, slug="lost", open=False)

    def forwards():
        return rex_json("forward", "ls", "--json", "-s", sid).get("forwards") or []

    # Only this fixture's server has this session, so the match is its own client.
    clients = subprocess.run(
        ["pgrep", "-f", "forward open --no-open --session " + sid], text=True, capture_output=True
    ).stdout.split()
    assert clients, "no forward client process to stop"
    for pid in clients:
        os.kill(int(pid), signal.SIGKILL)
    wait_for(lambda: all(f.get("state") != "active" for f in forwards()), "the forward to leave the active state", 20)
    again = fx.act("worktree_preview", sid, block, slug="lost", open=False)
    assert again["url"] != first["url"], (first, again)
    got = subprocess.run(["curl", "-fsS", "--max-time", "10", again["url"] + "/file.txt"], text=True, capture_output=True)
    assert got.stdout == "repo\n", got
    gone = fx.act("worktree_teardown", sid, block, slug="lost", yes=True)
    assert forwards() == [], gone


@scenario
def pull_request(fx):
    """pr=N checks out pull/N/head as pr-N; only an untouched checkout tears down."""
    origin = fx.base / "origin.git"
    fx.git("clone", "-q", "--bare", str(fx.repo), str(origin))
    fx.git("remote", "add", "origin", str(origin))
    fx.git("fetch", "-q", "origin")
    # A real PR head is never on main: a fixture that is proves nothing about teardown.
    fx.git("checkout", "-q", "--detach")
    fx.commit(fx.repo, "pr work")
    head = fx.git("rev-parse", "HEAD")
    fx.git("push", "-q", "origin", "HEAD:refs/pull/7/head")
    fx.git("checkout", "-q", "main")
    sid, block = fx.session()

    made = fx.act("worktree_new", sid, block, pr=7, focus=False)
    assert (made["slug"], made["branch"]) == ("pr-7", "pr-7"), made
    assert fx.git("symbolic-ref", "HEAD", cwd=made["path"]) == "refs/heads/pr-7"
    assert fx.git("rev-parse", "HEAD", cwd=made["path"]) == head
    assert fx.entries()["pr-7"]["pr_head_sha"] == head, fx.entries()["pr-7"]
    # pr-7 is checked out now: asking again fails before anything is reserved.
    fx.refuses("checked out in another worktree", "worktree_new", sid, block, pr=7, focus=False)
    assert list(fx.entries()) == ["pr-7"], fx.entries()

    # A commit on top of the fetched head exists nowhere else.
    fx.commit(made["path"], "local work")
    fx.refuses("unpushed work", "worktree_teardown", sid, block, slug="pr-7", yes=True)
    fx.git("reset", "-q", "--hard", head, cwd=made["path"])
    fx.act("worktree_teardown", sid, block, slug="pr-7", yes=True)
    assert fx.git("rev-parse", "refs/heads/pr-7") == head, "teardown must keep the branch"

    # The PR is force-pushed: the kept pr-7 follows it on the next run.
    fx.git("checkout", "-q", "--detach", head)
    fx.git("commit", "-q", "--amend", "--allow-empty", "-m", "pr work, rebased")
    rebased = fx.git("rev-parse", "HEAD")
    fx.git("push", "-q", "-f", "origin", "HEAD:refs/pull/7/head")
    fx.git("checkout", "-q", "main")
    assert rebased != head
    again = fx.act("worktree_new", sid, block, pr=7, focus=False)
    assert fx.git("rev-parse", "HEAD", cwd=again["path"]) == rebased
    assert fx.entries()["pr-7"]["pr_head_sha"] == rebased
    assert again["port_base"] == made["port_base"], "the freed block was not reused"
    fx.act("worktree_teardown", sid, block, slug="pr-7", yes=True)

    # A PR that does not exist, and a number that is not one, reserve nothing.
    fx.refuses("git fetch of PR 99 failed", "worktree_new", sid, block, pr=99, focus=False)
    result = fx.act("worktree_new", sid, block, check=False, pr=0, focus=False)
    assert result.returncode != 0, result.stdout
    assert fx.entries() == {} and len(fx.git("worktree", "list").splitlines()) == 1
    assert fx.git("branch", "--list", "pr-99", "pr-0") == ""


@scenario
def allocation(fx):
    """Blocks go lowest-first, slugs stay unique, and a full pool fails without leaking."""
    base = free_port_base(30)
    # No worktree_root: the documented default is a sibling <repo>-worktrees.
    fx.init.write_text(
        f'dofile("{ROOT}/init.lua").setup{{\n'
        f'  data_dir = "{fx.base}/registry", port_base = {base}, max_worktrees = 3,\n'
        '  label_prefix = "tree",\n'
        '  env = { URL = "db://{db_name}/{redis_db}/{slug}/{port_base}" },\n}\n'
    )
    sid, block = fx.session()
    one = fx.act("worktree_new", sid, block, branch="feat/x", focus=False)
    assert (one["slug"], one["port_base"], one["path"]) == ("feat-x", base, f"{fx.repo}-worktrees/feat-x"), one
    # feat-x and feat/x are different branches with the same slug.
    two = fx.act("worktree_new", sid, block, branch="feat-x", focus=False)
    assert (two["slug"], two["port_base"], two["db_name"]) == ("feat-x-2", base + 10, "wt_feat_x_2"), two
    assert two["port_range_end"] == base + 19, two
    labels = {b["block_id"]: b.get("label") for b in rex_json("block", "ls", "-s", sid, "--json")["blocks"]}
    assert {role: labels[two["blocks"][role]] for role in two["blocks"]} == {
        role: f"tree.feat-x-2.{role}" for role in ("agent", "dev", "tests")}, labels
    shell(sid, two["blocks"]["tests"], 'echo "$URL $REDIS_DB $REDIS_PREFIX $PORT_RANGE_END $WORKTREE_BRANCH"',
          f"db://wt_feat_x_2/1/feat-x-2/{base + 10} 1 feat-x-2: {base + 19} feat-x")
    fx.act("worktree_new", sid, block, branch="three", focus=False)

    fx.refuses("no free port block", "worktree_new", sid, block, branch="four", focus=False)
    assert sorted(fx.entries()) == ["feat-x", "feat-x-2", "three"], fx.entries()
    assert fx.git("branch", "--list", "four") == "" and "four" not in fx.git("worktree", "list")
    assert not Path(f"{fx.repo}-worktrees/four").exists()

    rows = fx.act("worktree_ports", sid, block, interactive=False)["worktrees"]
    assert [(r["slug"], r["port_base"], r["port_range_end"]) for r in rows] == [
        ("feat-x", base, base + 9), ("feat-x-2", base + 10, base + 19), ("three", base + 20, base + 29)], rows
    fx.refuses("no registered worktree 'nope'", "worktree_ports", sid, block, slug="nope", interactive=False)

    # The lowest block comes back first, not the next one up.
    fx.act("worktree_teardown", sid, block, slug="feat-x", yes=True)
    four = fx.act("worktree_new", sid, block, branch="four", focus=False)
    assert (four["port_base"], fx.entries()["four"]["index"]) == (base, 0), four


@scenario
def missing_base(fx):
    """Without origin/HEAD, main or master a new branch needs base=, and never starts at HEAD."""
    trunk = fx.base / "trunk"
    trunk.mkdir()
    fx.git("init", "-q", "-b", "trunk", cwd=trunk)
    fx.commit(trunk, "one")
    sid, block = fx.session(cwd=trunk)
    fx.refuses("no base ref", "worktree_new", sid, block, branch="feat", focus=False)
    for args in ({"branch": "--detach", "base": "trunk"}, {"branch": "feat", "base": "--lock"}):
        fx.refuses("reads as a git option", "worktree_new", sid, block, focus=False, **args)
    assert fx.entries() == {} and fx.git("branch", "--list", "feat", cwd=trunk) == ""
    assert len(fx.git("worktree", "list", cwd=trunk).splitlines()) == 1

    made = fx.act("worktree_new", sid, block, branch="feat", base="trunk", focus=False)
    assert fx.entries()["feat"]["base"] == "trunk"
    fx.commit(made["path"], "local work")
    fx.refuses("not contained in trunk", "worktree_teardown", sid, block, slug="feat", yes=True)
    fx.git("merge", "-q", "--ff-only", "feat", cwd=trunk)
    fx.act("worktree_teardown", sid, block, slug="feat", yes=True)
    # An existing local branch is checked out as it is, with no base at all.
    again = fx.act("worktree_new", sid, block, branch="feat", focus=False)
    assert fx.git("rev-parse", "HEAD", cwd=again["path"]) == fx.git("rev-parse", "trunk", cwd=trunk)


@scenario
def preview_opener(fx):
    """The opener runs with the URL last, only when asked, and a missing one fails clearly."""
    base = free_port_base(10)
    opened = fx.base / "opened"
    opener = fx.base / "opener"
    opener.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" >> {shlex.quote(str(opened))}\n')
    opener.chmod(0o755)
    serve = ('commands = { dev = { "/bin/sh", "-c", \'exec "$0" -m http.server "$PORT" --bind 127.0.0.1\', '
             f'"{sys.executable}" }} }},')
    fx.configure(f'port_base = {base}, opener = {{ "{opener}", "--new-tab" }}, {serve}')
    sid, block = fx.session()
    fx.act("worktree_new", sid, block, branch="web", focus=False)
    wait_for(lambda: fx.act("worktree_ports", sid, block, slug="web", interactive=False)
             ["worktrees"][0]["live"]["dev"]["ports"] == [base], "the dev server", 20)

    def forwards():
        return rex_json("forward", "ls", "--json", "-s", sid).get("forwards") or []

    quiet = fx.act("worktree_preview", sid, block, slug="web", open=False)
    shown = fx.act("worktree_preview", sid, block, slug="web")  # open defaults to true
    assert shown["url"] == quiet["url"], (quiet, shown)
    wait_for(lambda: opened.exists() and len(opened.read_text().splitlines()) >= 2, "the opener to run")
    time.sleep(0.5)  # a second, unwanted run would land here
    assert opened.read_text().splitlines() == ["--new-tab", quiet["url"]], opened.read_text()

    fx.configure(f'port_base = {base}, opener = {{ "{fx.base}/no-such-opener" }}, {serve}')
    fx.refuses("could not run opener", "worktree_preview", sid, block, slug="web")
    # The forward it found is still the one in use, and asking without a browser still works.
    assert fx.act("worktree_preview", sid, block, slug="web", open=False)["url"] == quiet["url"]
    assert len(forwards()) == 1, forwards()
    fx.act("worktree_teardown", sid, block, slug="web", yes=True)
    assert forwards() == []


@scenario
def preview_two_listeners(fx):
    """Two listeners in the dev pane are refused and leave no forward behind."""
    base = free_port_base(20)
    listen = fx.base / "listen.py"
    listen.write_text(
        "import socket, sys, time\n"
        "held = [socket.create_server(('127.0.0.1', int(p))) for p in sys.argv[1:]]\n"
        "time.sleep(600)\n"
    )
    fx.configure(f"port_base = {base},")
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="web", focus=False)
    dev = made["blocks"]["dev"]

    def forwards():
        return rex_json("forward", "ls", "--json", "-s", sid).get("forwards") or []

    # Both in the block, then one in and one out: neither says which port is the dev server.
    shell(sid, dev, "echo ready", "ready")
    for ports in ((base, base + 1), (base, base + 15)):
        rex("send-key", "-s", sid, "-b", dev, "ctrl+c")
        rex("send", "-s", sid, "-b", dev, shlex.join([sys.executable, str(listen), *map(str, ports)]))
        rex("send-key", "-s", sid, "-b", dev, "enter")
        wait_for(lambda: fx.act("worktree_ports", sid, block, slug="web", interactive=False)
                 ["worktrees"][0]["live"]["dev"]["ports"] == list(ports), f"listeners on {ports}", 20)
        fx.refuses("rex forward open exited early", "worktree_preview", sid, block, slug="web", open=False)
        assert forwards() == [], forwards()
    gone = fx.act("worktree_teardown", sid, block, slug="web", yes=True)
    assert not gone["forwards_closed"] and forwards() == [], gone


@scenario
def headless_prompts(fx):
    """With no app attached, a missing argument is an error, not a wait or a default."""
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="kept", focus=False)
    before = fx.registry.read_text()
    # No yes=true: the confirmation cannot be shown, so nothing is removed.
    fx.refuses("cannot show prompt", "worktree_teardown", sid, block, slug="kept")
    # No slug, no branch: the pickers cannot be shown either.
    for action in ("worktree_teardown", "worktree_preview", "worktree_new"):
        fx.refuses("cannot show prompt", action, sid, block)
    assert fx.registry.read_text() == before and Path(made["path"]).is_dir()
    assert made["window_id"] in windows(sid) and not Path(f"{fx.registry}.lock").exists()
    # The ports view is read-only, so it still answers and says why nothing was shown.
    shown = fx.act("worktree_ports", sid, block)
    assert shown["ui_error"] and [row["slug"] for row in shown["worktrees"]] == ["kept"], shown
    fx.act("worktree_teardown", sid, block, slug="kept", yes=True)


@scenario
def git_refusals(fx):
    """When Git itself says no, the panes, the allocation and the checkout all stay."""
    sid, block = fx.session()
    # main is checked out in the repository itself.
    fx.refuses("git worktree add failed", "worktree_new", sid, block, branch="main", focus=False)
    assert fx.entries() == {} and not (fx.base / "managed/main").exists()

    made = fx.act("worktree_new", sid, block, branch="locked", focus=False)
    fx.git("worktree", "lock", made["path"])
    before = fx.entries()
    output = fx.refuses("nothing closed, allocation kept", "worktree_teardown", sid, block, slug="locked", yes=True)
    assert "locked working tree" in output, output
    assert fx.entries() == before, "a refused removal changed the registration"
    assert made["window_id"] in windows(sid) and (Path(made["path"]) / "file.txt").exists()
    assert not Path(f"{fx.registry}.lock").exists()
    opened = fx.act("worktree_open", sid, block, slug="locked")
    assert (opened["status"], opened["window_id"]) == ("already_open", made["window_id"]), opened
    # The block is still taken, and the refusal left no claim that blocks a retry.
    other = fx.act("worktree_new", sid, block, branch="other", focus=False)
    assert other["port_base"] == made["port_base"] + 10, other
    fx.git("worktree", "unlock", made["path"])
    gone = fx.act("worktree_teardown", sid, block, slug="locked", yes=True)
    assert gone["closed"] is True and list(fx.entries()) == ["other"], gone


@scenario
def relative_root(fx):
    """A relative worktree_root is inside the main repository, wherever the pane is."""
    fx.init.write_text(
        f'dofile("{ROOT}/init.lua").setup{{ data_dir = "{fx.base}/registry", worktree_root = ".trees" }}\n'
    )
    sub = fx.repo / "sub"
    sub.mkdir()
    sid, block = fx.session(cwd=sub)
    made = fx.act("worktree_new", sid, block, branch="inside", focus=False)
    assert made["path"] == str(fx.repo / ".trees/inside"), made
    # From a pane of that worktree the root is still the main repository's.
    nested = fx.act("worktree_new", sid, made["blocks"]["agent"], branch="nested", focus=False)
    assert nested["path"] == str(fx.repo / ".trees/nested"), nested
    for slug in ("inside", "nested"):
        fx.act("worktree_teardown", sid, block, slug=slug, yes=True)
    assert fx.entries() == {} and len(fx.git("worktree", "list").splitlines()) == 1


@scenario
def interrupted_client(fx):
    """A `rex do` that is interrupted mid-creation does not wedge the registry lock."""
    hook = fx.repo / ".git/hooks/post-checkout"
    hook.parent.mkdir(exist_ok=True)
    hook.write_text("#!/bin/sh\nsleep 4\n")  # keeps the action inside `git worktree add`, lock held
    hook.chmod(0o755)
    sid, block = fx.session()
    lock = Path(f"{fx.registry}.lock")
    for name in ("SIGINT", "SIGTERM"):
        branch = f"cut-{name.lower()}"
        client = subprocess.Popen(
            ["rex", "do", str(fx.init), "--action", "worktree_new", "-s", sid, "-b", block,
             f"branch={branch}", "focus=false"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=os.environ["HOME"],
        )
        wait_for(lambda: branch in fx.entries() and lock.exists(), "the reservation under the lock", 20)
        client.send_signal(getattr(signal, name))
        client.wait(timeout=10)
        # Rex aborts the action at its yield: no Lua cleanup runs, so the next action must recover the lock.
        made = fx.act("worktree_new", sid, block, branch=f"after-{name.lower()}", focus=False)
        assert made["slug"] == f"after-{name.lower()}" and not lock.exists(), made
        # The interrupted registration keeps its claim for manual recovery; it is not silently dropped.
        assert fx.entries()[branch]["operation_token"], fx.entries()[branch]
    # A lock directory made by anything else (a script, an older version) is still honoured.
    lock.mkdir()
    try:
        fx.refuses("registry is busy", "worktree_new", sid, block, branch="blocked", focus=False)
    finally:
        lock.rmdir()


@scenario
def reopen_refusals(fx):
    """A checkout that no longer matches its registration is not reopened and leaves nothing pending."""
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="edge", focus=False)
    rex("window", "close", "-s", sid, made["window_id"])
    before = windows(sid)
    fx.git("checkout", "-q", "-b", "other", cwd=made["path"])
    fx.refuses("branch no longer match", "worktree_open", sid, block, slug="edge")
    fx.git("checkout", "-q", "--detach", cwd=made["path"])
    fx.refuses("branch no longer match", "worktree_open", sid, block, slug="edge")
    fx.git("checkout", "-q", "edge", cwd=made["path"])
    moved = fx.base / "managed/moved"
    fx.git("worktree", "move", made["path"], str(moved))
    fx.refuses("cannot access the registered checkout", "worktree_open", sid, block, slug="edge")
    fx.git("worktree", "move", str(moved), made["path"])
    assert windows(sid) == before, "a refused reopen opened a window"
    assert not list(fx.registry.parent.glob("*.reopen.*")), "a refused reopen left a pending record"

    opened = fx.act("worktree_open", sid, block, slug="edge")
    assert opened["status"] == "opened" and opened["window_id"] != made["window_id"], opened
    # Closing every pane closes the window, so the next open has to replace it again.
    for role in ("agent", "dev", "tests"):
        rex("block", "close", "-s", sid, opened["blocks"][role])
    wait_for(lambda: opened["window_id"] not in windows(sid), "the emptied window to close")
    again = fx.act("worktree_open", sid, block, slug="edge")
    assert again["status"] == "opened" and again["window_id"] in windows(sid), again
    assert fx.entries()["edge"]["port_base"] == made["port_base"], "reopen changed the allocation"


@scenario
def slow_creation(fx):
    """A creation slower than the documented 30s action limit still completes under `rex do`."""
    fx.configure("git_timeout = 60,")
    hook = fx.repo / ".git/hooks/post-checkout"
    hook.parent.mkdir(exist_ok=True)
    hook.write_text("#!/bin/sh\nsleep 33\n")
    hook.chmod(0o755)
    sid, block = fx.session()
    made = fx.act("worktree_new", sid, block, branch="slow", focus=False)
    entry = fx.entries()["slow"]
    assert (entry["status"], entry.get("operation_token")) == ("ready", None), entry
    assert made["window_id"] in windows(sid) and not Path(f"{fx.registry}.lock").exists()


@scenario
def undecodable_branch(fx):
    """A branch name Rex cannot carry as UTF-8 is refused, not swapped for a different new branch."""
    sid, block = fx.session()
    result = subprocess.run(
        [b"rex", b"do", str(fx.init).encode(), b"--action", b"worktree_new", b"-s", sid.encode(),
         b"-b", block.encode(), b"branch=caf\xe9", b"focus=false"],
        capture_output=True, stdin=subprocess.DEVNULL, timeout=60, cwd=os.environ["HOME"],
    )
    assert result.returncode != 0 and b"replacement character" in result.stdout + result.stderr, result
    assert fx.entries() == {} and fx.git("branch", "--list") == "* main"


def main():
    if len(sys.argv) < 2 or sys.argv[1] != "--fixture":
        runner = [sys.executable, "-I", str(ROOT / "test/isolated-rex.py")]
        os.execv(sys.executable, runner + [sys.executable, "-I", str(Path(__file__).resolve()), "--fixture", *sys.argv[1:]])
    home = os.environ["HOME"]
    if os.environ.get("REX_TEST_SOCKET") != f"{home}/rex.sock" or shutil.which("rex") != f"{home}/bin/rex":
        raise SystemExit("Refusing to run without the disposable Rex fixture")
    os.environ.update({
        "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        # Throwaway repositories: waiting for the disk only makes a busy machine slower.
        "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.fsync", "GIT_CONFIG_VALUE_0": "none",
        "GIT_AUTHOR_NAME": "e2e", "GIT_AUTHOR_EMAIL": "e2e@example.invalid",
        "GIT_COMMITTER_NAME": "e2e", "GIT_COMMITTER_EMAIL": "e2e@example.invalid",
    })
    wanted = sys.argv[2:]
    chosen = [fn for fn in SCENARIOS if not wanted or any(w in fn.__name__ for w in wanted)]
    if not chosen:
        raise SystemExit(f"No scenario matches {wanted}")
    failed = []
    for fn in chosen:
        fx = None
        try:
            fx = Fixture(fn.__name__)
            fn(fx)
            print(f"PASS {fn.__name__}: {fn.__doc__.splitlines()[0]}", flush=True)
        except Exception:
            failed.append(fn.__name__)
            print(f"FAIL {fn.__name__}\n{traceback.format_exc()}", flush=True)
        finally:
            if fx:
                fx.close()
    print(f"{len(chosen) - len(failed)} passed, {len(failed)} failed {failed or ''}", flush=True)
    raise SystemExit(1 if failed else 0)


if __name__ == "__main__":
    main()
