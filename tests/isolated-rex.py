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
from urllib.parse import unquote


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def run(root, binary, fixture):
    endpoint = f"unix://{root}/rex.sock"
    (root / "bin").mkdir()
    path_parts = [
        p for p in os.environ.get("PATH", os.defpath).split(os.pathsep)
        if p and not p.rstrip("/").endswith("/mise/shims")
    ]
    env = {
        "HOME": str(root),
        "REX_TEST_SOCKET": str(root / "rex.sock"),
        "PATH": f"{root}/bin:{os.pathsep.join(path_parts)}",
        "SHELL": "/bin/sh",
        "TMPDIR": str(root),
        "LC_ALL": "C",
    }
    for name in ("CONFIG", "CACHE", "DATA", "STATE", "RUNTIME"):
        directory = root / (".config" if name == "CONFIG" else name.lower())
        directory.mkdir(mode=0o700)
        env[f"XDG_{name}_HOME" if name != "RUNTIME" else "XDG_RUNTIME_DIR"] = str(directory)

    config = root / ".config/rex/init.lua"
    config.parent.mkdir()
    config.write_text("-- Empty smoke configuration.\n")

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

    require_unreachable()
    with (root / "rex.log").open("w+") as log:
        server = subprocess.Popen(
            [binary, "--autostart=false", "server", "run", "--listen", endpoint,
             "--config", str(config), "--state-dir", str(root / "server"),
             "--block-dir", str(root / "blocks"), "--restore=false", "--tailscale=false",
             "--no-fs", "--log-level=warn"],
            env=server_env, cwd=root, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 5
            while not (root / "rex.sock").is_socket():
                if server.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Disposable Rex server did not start")
                time.sleep(0.05)
            identity = json.loads(request("whoami", "--json").stdout)
            scheme, _, socket_path = (identity.get("endpoint") or "").partition("://")
            if (scheme, unquote(socket_path), identity.get("pid"), identity.get("session_count"),
                    identity.get("tailscale", {}).get("state")) != (
                        "unix", str(root / "rex.sock"), server.pid, 0, "disabled"):
                raise RuntimeError(f"Unexpected Rex fixture identity: {identity}")
            print(f"Isolated Rex {identity['rex_version']} (API {identity['api_revision']})", flush=True)
            process = subprocess.Popen(
                fixture, env=env, stdin=subprocess.DEVNULL, start_new_session=True,
            )
            try:
                status = process.wait(timeout=180)
            finally:
                stop(process)
            if json.loads(request("session", "ls", "--json").stdout)["sessions"]:
                raise RuntimeError("The smoke fixture left sessions behind")
        except (RuntimeError, subprocess.SubprocessError):
            log.seek(0)
            print(log.read(), file=sys.stderr, end="")
            raise
        finally:
            stop(server)
    require_unreachable()
    shim_result = subprocess.run([str(shim), "whoami"], env=env, capture_output=True)
    if shim_result.returncode != 4:
        raise RuntimeError("The fixture Rex shim did not refuse the stopped server")
    print("Verified empty fixture session list and stopped socket", flush=True)
    return status


def fixture_directory():
    override = os.environ.get("TMPDIR")
    try:
        if override == "":
            raise ValueError("TMPDIR is empty")
        parent = (Path(override) if override is not None else Path.home() / ".cache/rex-test")
        parent = parent.expanduser().resolve()
        if any(parent == tmp or tmp in parent.parents for tmp in (Path("/tmp"), Path("/tmp").resolve())):
            raise ValueError(f"{parent} resolves under /tmp")
        if override is None:
            parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        return tempfile.TemporaryDirectory(prefix="rex-test-", dir=parent)
    except (OSError, RuntimeError, ValueError) as error:
        raise SystemExit(f"Cannot create isolated Rex scratch: {error}. Set TMPDIR to a short, writable SSD directory.")


if __name__ == "__main__":
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, interrupted)
    with fixture_directory() as scratch:
        root = Path(scratch)
        socket_bytes = len(os.fsencode(root / "rex.sock"))
        # sun_path also needs a NUL terminator (108 bytes on Linux, 104 on macOS).
        limit = 107 if sys.platform.startswith("linux") else 103
        if socket_bytes > limit:
            raise SystemExit(
                f"Rex socket path is too long ({socket_bytes} bytes; limit {limit}). Set a shorter TMPDIR."
            )
        rex = shutil.which("rex")
        if rex is None:
            raise SystemExit(
                "Rex with 'rex server run --no-fs' is required on PATH "
                "(verified with 1.0.2-preview.1 / API 37)"
            )
        raise SystemExit(run(root, os.path.abspath(rex), sys.argv[1:]))
