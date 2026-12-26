#!/usr/bin/env python3
"""Real non-mocked E2E test for rex-worktree-ops README Amber snippet (#25) and public install.sh (#26)."""

import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time


# GitHub's raw file host answers 503 now and then.
CURL_RETRY = ["--retry", "4", "--retry-delay", "2", "--retry-all-errors"]

EXPECTED_ACTIONS = {
    "worktree_new",
    "worktree_open",
    "worktree_ports",
    "worktree_preview",
    "worktree_teardown",
}


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()


def scratch_directory():
    override = os.environ.get("REX_WORKTREE_OPS_SCRATCH_BASE")
    base = Path(override).expanduser() if override else Path.home() / ".cache" / "rwe"
    base = base.resolve()
    if base.is_relative_to(Path("/tmp").resolve()):
        raise SystemExit(f"Rex fixture cache must be outside /tmp: {base}")
    base.mkdir(mode=0o700, parents=True, exist_ok=True)
    return tempfile.TemporaryDirectory(prefix="w-", dir=base)


def extract_amber_lua_snippet(readme_text: str) -> str:
    idx = readme_text.find("### With Amber")
    if idx == -1:
        raise RuntimeError("Could not find '### With Amber' section in README.md")
    m = re.search(r"```lua\n(.*?)\n```", readme_text[idx:], flags=re.DOTALL)
    if not m:
        raise RuntimeError("Could not find ```lua snippet after '### With Amber' in README.md")
    return m.group(1) + "\n"


def run_cmd(cmd, *, env, cwd=None, timeout=120, check=True):
    res = subprocess.run(
        cmd,
        env=env,
        cwd=cwd,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if check and res.returncode != 0:
        raise RuntimeError(
            f"Command {cmd!r} failed (rc={res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    return res


def test_public_curl_installer(repo_root: Path, root: Path, base_path: str):
    readme_text = (repo_root / "README.md").read_text(encoding="utf-8")
    lower = readme_text.lower()
    for stale in ("private repository", "repository is private", "authenticated clone"):
        if stale in lower:
            raise AssertionError(f"README.md still contains stale private-repo wording: {stale!r}")

    curl_home = root / "curl-home"
    curl_cfg = root / "curl-install-cfg"
    curl_home.mkdir(mode=0o700)
    curl_env = {
        "HOME": str(curl_home),
        "PATH": base_path,
        "SHELL": "/bin/sh",
        "TMPDIR": str(root),
        "LC_ALL": "C",
        "GIT_TERMINAL_PROMPT": "0",
        "REX_CONFIG_DIR": str(curl_cfg),
    }

    installer_path = root / "install-rex-worktree-ops.sh"
    run_cmd(
        [
            "curl",
            "-fsSL",
            *CURL_RETRY,
            "https://raw.githubusercontent.com/andrew-bierman/rex-worktree-ops/main/install.sh",
            "-o",
            str(installer_path),
        ],
        env=curl_env,
        timeout=60,
    )
    run_cmd(["bash", str(installer_path)], env=curl_env, timeout=120)

    plugin_dir = curl_cfg / "plugins" / "rex-worktree-ops"
    if not (plugin_dir / ".git").is_dir():
        raise AssertionError(f"Expected cloned plugin repo at {plugin_dir}")

    tag = run_cmd(
        ["git", "-C", str(plugin_dir), "describe", "--tags", "--exact-match"],
        env=curl_env,
        timeout=15,
    ).stdout.strip()
    if not tag.startswith("v"):
        raise AssertionError(f"Expected checkout at a v* release tag, got {tag!r}")
    print(f"PASS rex-worktree-ops public curl installer E2E (tag {tag})", flush=True)


def test_amber_readme_snippet(repo_root: Path, root: Path, rex_bin: str):
    socket_path = root / "rex.sock"
    socket_limit = 107 if sys.platform.startswith("linux") else 103
    if len(os.fsencode(socket_path)) > socket_limit:
        raise SystemExit(f"Socket path too long ({len(os.fsencode(socket_path))}): {socket_path}")

    endpoint = f"unix://{socket_path}"
    init_lua = root / "init.lua"
    init_lua.write_text(
        extract_amber_lua_snippet((repo_root / "README.md").read_text(encoding="utf-8")),
        encoding="utf-8",
    )

    (root / "bin").mkdir()
    env = {
        "HOME": str(root),
        "PATH": f"{root}/bin:{os.environ.get('PATH', os.defpath)}",
        "SHELL": "/bin/sh",
        "TMPDIR": str(root),
        "LC_ALL": "C",
        "REX_SERVER": endpoint,
        "GIT_TERMINAL_PROMPT": "0",
    }
    for name in ("CONFIG", "CACHE", "DATA", "STATE", "RUNTIME"):
        d = root / name.lower()
        d.mkdir(mode=0o700)
        env[f"XDG_{name}_HOME" if name != "RUNTIME" else "XDG_RUNTIME_DIR"] = str(d)

    for cfg_link in (root / "config/rex/init.lua", root / ".config/rex/init.lua"):
        cfg_link.parent.mkdir(parents=True, exist_ok=True)
        cfg_link.symlink_to(init_lua)

    cli = [rex_bin, "--server", endpoint, "--autostart=false", "--timeout=5s"]
    shim = root / "bin/rex"
    shim.write_text(f'#!/bin/sh\n[ -S {shlex.quote(str(socket_path))} ] || exit 4\nexec {shlex.join(cli)} "$@"\n')
    shim.chmod(0o700)

    amber_installer = root / "install-amber.sh"
    run_cmd(
        ["curl", "-fsSL", *CURL_RETRY, "https://raw.githubusercontent.com/rawnly/amber/main/install.sh", "-o", str(amber_installer)],
        env=env,
        timeout=60,
    )
    run_cmd(["sh", str(amber_installer)], env=env, timeout=120)

    amber_bin = root / ".local/share/rex/amber/bin/amber"
    amber_lua = root / ".local/share/rex/amber/amber.lua"
    if not amber_lua.is_file() or not amber_bin.is_file():
        raise AssertionError("Amber installer did not create amber.lua and bin/amber")
    env["PATH"] = f"{amber_bin.parent}:{env['PATH']}"

    with (root / "rex.log").open("w+") as log:
        server = subprocess.Popen(
            [
                rex_bin,
                "--autostart=false",
                "server",
                "run",
                "--listen",
                endpoint,
                "--config",
                str(init_lua),
                "--state-dir",
                str(root / "server"),
                "--block-dir",
                str(root / "blocks"),
                "--restore=false",
                "--tailscale=false",
                "--no-fs",
                "--log-level=warn",
            ],
            env=env,
            cwd=root,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=log,
            start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 5
            while not (socket_path.exists() and stat.S_ISSOCK(socket_path.stat().st_mode)):
                if server.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Disposable Rex server did not start")
                time.sleep(0.05)

            check_res = run_cmd(["rex", "config", "check"], env=env, check=False)
            combined = check_res.stdout + check_res.stderr
            if check_res.returncode != 0:
                raise AssertionError(f"rex config check failed (rc={check_res.returncode}):\n{combined}")
            for forbidden in ("module amber not found", "attempt to index a non-table object(nil)"):
                if forbidden in combined:
                    raise AssertionError(f"rex config check reported {forbidden!r}:\n{combined}")

            check_json = json.loads(run_cmd(["rex", "config", "check", "--json"], env=env).stdout)
            if check_json.get("exists") is not True or check_json.get("diagnostics"):
                raise AssertionError(f"Unexpected config check JSON: {check_json}")

            run_cmd(["rex", "config", "reload"], env=env)
            run_cmd(["amber", "install", "--plain"], env=env, timeout=300)

            list_out = run_cmd(["amber", "list", "--plain"], env=env).stdout
            if "No plugins declared" in list_out or "andrew-bierman/rex-worktree-ops" not in list_out:
                raise AssertionError(f"Unexpected amber list output:\n{list_out}")

            actions_json = json.loads(run_cmd(["rex", "actions", "--json"], env=env).stdout)
            action_names = {a.get("name") for a in actions_json.get("actions", actions_json) if isinstance(a, dict)}
            missing = EXPECTED_ACTIONS - action_names
            if missing:
                raise AssertionError(f"Missing worktree_* actions in rex actions: {sorted(missing)} (got {sorted(action_names)})")
        except Exception:
            log.seek(0)
            sys.stderr.write(log.read())
            raise
        finally:
            stop(server)

    print("PASS rex-worktree-ops README Amber snippet E2E (verbatim snippet, real Rex + Amber install, 5 actions)", flush=True)


def main():
    repo_root = Path(__file__).resolve().parent.parent
    rex_bin = shutil.which("rex")
    if not rex_bin:
        raise SystemExit("rex binary not found on PATH")
    rex_bin = os.path.abspath(rex_bin)

    with scratch_directory() as tmp:
        root = Path(tmp)
        test_amber_readme_snippet(repo_root, root, rex_bin)
        test_public_curl_installer(repo_root, root, os.environ.get("PATH", os.defpath))


if __name__ == "__main__":
    main()
