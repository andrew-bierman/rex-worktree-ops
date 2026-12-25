"""Run a smoke fixture against a fresh local Rex server (Python 3.9+)."""

import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()


def die_with_runner():
    """Runs in each child before exec: a runner that is SIGKILLed cannot stop them itself."""
    if sys.platform == "linux":
        import ctypes
        ctypes.CDLL(None).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def run(root, binary, fixture, restart):
    endpoint = f"unix://{root}/rex.sock"
    (root / "bin").mkdir()
    env = {
        "HOME": str(root),
        "REX_TEST_SOCKET": str(root / "rex.sock"),
        "REX_TEST_BINARY": binary,  # the CLI without the shim's --server
        "PATH": f"{root}/bin:{os.environ.get('PATH', os.defpath)}",
        "SHELL": "/bin/sh",
        "TMPDIR": str(root),
        "LC_ALL": "C",
        # The plugin's Git runs inside the server: keep it off the machine's own config too.
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
    }
    for name in ("CONFIG", "CACHE", "DATA", "STATE", "RUNTIME"):
        directory = root / name.lower()
        directory.mkdir(mode=0o700)
        env[f"XDG_{name}_HOME" if name != "RUNTIME" else "XDG_RUNTIME_DIR"] = str(directory)

    cli = [binary, "--server", endpoint, "--autostart=false", "--timeout=5s"]
    shim = root / "bin/rex"
    guard = shlex.quote(str(root / "rex.sock"))
    shim.write_text(f'#!/bin/sh\n[ -S {guard} ] || exit 4\nexec {shlex.join(cli)} "$@"\n')
    shim.chmod(0o700)

    def request(*args, check=True):
        return subprocess.run(
            [*cli, *args], env=env, cwd=root, check=check, text=True,
            stdin=subprocess.DEVNULL, capture_output=True, timeout=8,
        )

    def require_unreachable():
        result = request("whoami", "--json", check=False)
        if result.returncode == 0 or endpoint.removeprefix("unix://") not in result.stderr:
            raise RuntimeError("Rex did not refuse the missing fixture endpoint")

    server_env = dict(env)
    if os.environ.get("REX_SERVER_MINIMAL_PATH") == "1":
        server_env["PATH"] = "/usr/bin:/bin"
        local_bin = root / ".local" / "bin"
        local_bin.mkdir(parents=True, exist_ok=True)
        local_shim = local_bin / "rex"
        local_shim.write_text(shim.read_text())
        local_shim.chmod(0o700)

    config = root / "config/rex/init.lua"
    config.parent.mkdir()
    config.write_text("-- Empty smoke configuration.\n")

    def run_phase(phase, prior_pid):
        require_unreachable()
        with (root / f"rex-{phase}.log").open("w+") as log:
            server = subprocess.Popen(
                [binary, "--autostart=false", "server", "run", "--listen", endpoint,
                 "--config", str(config), "--state-dir", str(root / "server"),
                 "--block-dir", str(root / "blocks"), "--restore=false", "--tailscale=false",
                 "--no-fs", "--log-level=warn"],
                env=server_env, cwd=root, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                start_new_session=True, preexec_fn=die_with_runner,
            )
            try:
                deadline = time.monotonic() + 30  # a busy machine can take seconds to exec the server
                while not (root / "rex.sock").is_socket():
                    if server.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("Disposable Rex server did not start")
                    time.sleep(0.05)
                identity = json.loads(request("whoami", "--json").stdout)
                if (identity.get("endpoint"), identity.get("pid"), identity.get("session_count"),
                        identity.get("tailscale", {}).get("state")) != (endpoint, server.pid, 0, "disabled"):
                    raise RuntimeError(f"Unexpected Rex fixture identity: {identity}")
                if server.pid == prior_pid:
                    raise RuntimeError("Rex restart reused the old fixture PID")
                print(f"Isolated Rex {identity['rex_version']} (API {identity['api_revision']})", flush=True)
                if phase == "restart":
                    print(f"Verified fresh fixture PID {server.pid} after stopping {prior_pid}", flush=True)
                process = subprocess.Popen(
                    fixture, env=dict(env, REX_TEST_PHASE=phase), stdin=subprocess.DEVNULL,
                    start_new_session=True, preexec_fn=die_with_runner,
                )
                try:
                    # Below the 12 minutes CI gives the step, so the timeout is reported here.
                    status = process.wait(timeout=600)
                except subprocess.TimeoutExpired:
                    print(f"Fixture timed out after 600s: {shlex.join(fixture)}", file=sys.stderr, flush=True)
                    raise
                finally:
                    stop(process)
                if json.loads(request("session", "ls", "--json").stdout)["sessions"]:
                    raise RuntimeError("The smoke fixture left sessions behind")
                if status:
                    log.seek(0)
                    print(log.read(), file=sys.stderr, end="")
            except (RuntimeError, subprocess.SubprocessError):
                log.seek(0)
                print(log.read(), file=sys.stderr, end="")
                raise
            finally:
                stop(server)
        require_unreachable()
        return status, server.pid

    result = 0
    prior_pid = None
    for phase in ("prepare", "restart") if restart else ("single",):
        result, prior_pid = run_phase(phase, prior_pid)
        if result:
            break
    shim_result = subprocess.run([str(shim), "whoami"], env=env, capture_output=True)
    if shim_result.returncode != 4:
        raise RuntimeError("The fixture Rex shim did not refuse the stopped server")
    print("Verified empty fixture session list and stopped socket", flush=True)
    return result


if __name__ == "__main__":
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, interrupted)
    rex = shutil.which("rex")
    if rex is None:
        raise SystemExit("Rex is required on PATH (verified with Rex 1.0.1 / API 31)")
    # A short path under ~/.cache avoids /tmp (RAM tmpfs) and stays under Unix socket limits.
    parent = os.environ.get("TMPDIR")
    if not parent:
        cache_base = Path.home() / ".cache" / "rex-worktree-ops" / "t"
        cache_base.mkdir(parents=True, exist_ok=True)
        parent = str(cache_base)
    else:
        Path(parent).mkdir(parents=True, exist_ok=True)
    resolved = os.path.realpath(parent)
    if resolved == "/tmp" or resolved.startswith("/tmp/"):
        raise SystemExit(f"Fixture scratch must be outside /tmp ({resolved})")
    fixture = sys.argv[1:]
    restart = fixture[:1] == ["--restart"]
    if restart:
        fixture = fixture[1:]
    with tempfile.TemporaryDirectory(prefix="r-", dir=parent) as tmp:
        raise SystemExit(run(Path(tmp).resolve(), os.path.abspath(rex), fixture, restart))
