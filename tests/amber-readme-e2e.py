#!/usr/bin/env python3
"""Real non-mocked E2E test for rex-ledger README Amber snippet (#22)."""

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


EXPECTED_ACTIONS = {
    "ledger_forget",
    "ledger_jump",
    "ledger_list",
    "ledger_output",
    "ledger_prune",
    "ledger_rerun",
    "ledger_search",
}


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


def scratch_directory():
    override = os.environ.get("REX_LEDGER_SCRATCH_BASE")
    base = Path(override).expanduser() if override else Path.home() / ".cache" / "rle"
    base = base.resolve()
    if base.is_relative_to(Path("/tmp").resolve()):
        raise SystemExit(f"Rex fixture cache must be outside /tmp: {base}")
    base.mkdir(mode=0o700, parents=True, exist_ok=True)
    return tempfile.TemporaryDirectory(prefix="l-", dir=base)


def extract_amber_section(readme_text: str) -> str:
    idx = readme_text.find("### With Amber")
    if idx == -1:
        raise RuntimeError("Could not find '### With Amber' section in README.md")
    rest = readme_text[idx:]
    m = re.search(r"\n(?:## |<details>)", rest)
    return rest[: m.start()] if m else rest


def extract_amber_lua_snippet(amber_section: str) -> str:
    m = re.search(r"```lua\n(.*?)\n```", amber_section, flags=re.DOTALL)
    if not m:
        raise RuntimeError("Could not find ```lua snippet after '### With Amber' in README.md")
    return m.group(1) + "\n"


def assert_amber_install_order(amber_section: str) -> None:
    steps = (
        ("amber.setup(", "init.lua amber.setup(...) snippet"),
        ("rex config reload", "rex config reload"),
        ("amber install andrew-bierman/rex-ledger", "amber install andrew-bierman/rex-ledger"),
        ("rex config check", "rex config check"),
    )
    positions = []
    for needle, label in steps:
        pos = amber_section.find(needle)
        if pos == -1:
            raise AssertionError(f"Missing {label!r} in '### With Amber' section of README.md")
        positions.append((pos, label))
    if [p for p, _ in positions] != sorted(p for p, _ in positions):
        raise AssertionError(
            "README.md '### With Amber' steps are out of order "
            f"(expected init.lua -> reload -> amber install -> check): {positions}"
        )


def extract_documented_amber_paths(amber_section: str) -> tuple[str, str]:
    hook_m = re.search(r'source\s+("?)([^\s"`]+/hooks/ledger\.sh)\1', amber_section)
    if not hook_m:
        raise AssertionError("Could not find documented hooks/ledger.sh source command in README.md")
    rec_m = re.search(r'rex do\s+("?)([^\s"`]+/recorder\.lua)\1', amber_section)
    if not rec_m:
        raise AssertionError("Could not find documented recorder.lua command in README.md")
    return hook_m.group(2), rec_m.group(2)


def expand_shell_path(expr: str, env: dict[str, str]) -> Path:
    if any(ch in expr for ch in ('"', "`", "$(", ";", "&", "|", "\n")):
        raise AssertionError(f"Unexpected shell syntax in documented path: {expr!r}")
    normalized = "$HOME" + expr[1:] if expr.startswith("~/") else expr
    res = run_cmd(["/bin/sh", "-c", f'printf "%s" "{normalized}"'], env=env, timeout=15)
    return Path(res.stdout)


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


def main():
    repo_root = Path(__file__).resolve().parent.parent
    rex_bin = shutil.which("rex")
    if not rex_bin:
        raise SystemExit("rex binary not found on PATH")
    rex_bin = os.path.abspath(rex_bin)

    with scratch_directory() as tmp:
        root = Path(tmp)
        socket_path = root / "rex.sock"
        socket_limit = 107 if sys.platform.startswith("linux") else 103
        if len(os.fsencode(socket_path)) > socket_limit:
            raise SystemExit(f"Socket path too long ({len(os.fsencode(socket_path))}): {socket_path}")

        endpoint = f"unix://{socket_path}"
        readme_text = (repo_root / "README.md").read_text(encoding="utf-8")
        amber_section = extract_amber_section(readme_text)
        assert_amber_install_order(amber_section)
        hook_path_expr, recorder_path_expr = extract_documented_amber_paths(amber_section)
        init_lua = root / "init.lua"
        init_lua.write_text(
            extract_amber_lua_snippet(amber_section),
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
            [
                "curl",
                "-fsSL",
                "--retry",
                "4",
                "--retry-delay",
                "2",
                "--retry-all-errors",
                "https://raw.githubusercontent.com/rawnly/amber/main/install.sh",
                "-o",
                str(amber_installer),
            ],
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
                run_cmd(["amber", "install", "andrew-bierman/rex-ledger", "--plain"], env=env, timeout=300)

                post_check = json.loads(run_cmd(["rex", "config", "check", "--json"], env=env).stdout)
                if post_check.get("exists") is not True or post_check.get("diagnostics"):
                    raise AssertionError(f"Unexpected post-install config check JSON: {post_check}")

                list_out = run_cmd(["amber", "list", "--plain"], env=env).stdout
                if "No plugins declared" in list_out or "andrew-bierman/rex-ledger" not in list_out:
                    raise AssertionError(f"Unexpected amber list output:\n{list_out}")

                hook_path = expand_shell_path(hook_path_expr, env)
                recorder_path = expand_shell_path(recorder_path_expr, env)
                if not hook_path.is_file():
                    raise AssertionError(
                        f"Documented Amber hook path does not exist after amber install: {hook_path_expr!r} -> {hook_path}"
                    )
                if not recorder_path.is_file():
                    raise AssertionError(
                        f"Documented Amber recorder path does not exist after amber install: {recorder_path_expr!r} -> {recorder_path}"
                    )

                default_xdg_env = {k: v for k, v in env.items() if k != "XDG_DATA_HOME"}
                expected_default_root = root / ".local/share/rex/plugins/andrew-bierman/rex-ledger"
                default_hook = expand_shell_path(hook_path_expr, default_xdg_env)
                default_recorder = expand_shell_path(recorder_path_expr, default_xdg_env)
                if default_hook != expected_default_root / "hooks/ledger.sh":
                    raise AssertionError(
                        f"Default XDG fallback for hook path mismatch: got {default_hook}, expected {expected_default_root / 'hooks/ledger.sh'}"
                    )
                if default_recorder != expected_default_root / "recorder.lua":
                    raise AssertionError(
                        f"Default XDG fallback for recorder path mismatch: got {default_recorder}, expected {expected_default_root / 'recorder.lua'}"
                    )

                actions_json = json.loads(run_cmd(["rex", "actions", "--json"], env=env).stdout)
                action_names = {a.get("name") for a in actions_json.get("actions", actions_json) if isinstance(a, dict)}
                missing = EXPECTED_ACTIONS - action_names
                if missing:
                    raise AssertionError(f"Missing ledger_* actions in rex actions: {sorted(missing)} (got {sorted(action_names)})")
            except Exception:
                log.seek(0)
                sys.stderr.write(log.read())
                raise
            finally:
                stop(server)

    print(
        "PASS rex-ledger README Amber snippet E2E "
        "(verbatim snippet, install order, real Rex + Amber install, documented hook/recorder paths, 7 actions)",
        flush=True,
    )


if __name__ == "__main__":
    # A terminated run must still stop its Rex server and remove its scratch directory.
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, interrupted)
    main()
