"""Assert exact raw Ledger rows across a recorder process restart."""

import json
from pathlib import Path
import sys

root, session, block = sys.argv[1:]


def read(stage, kind):
    path = Path(root, f"{stage}.{kind}")
    return [json.loads(line) for line in path.read_bytes().splitlines()]


before_commands = read("stopped", "commands")
before_snippets = read("stopped", "snippets")
commands = read("restarted", "commands")
snippets = read("restarted", "snippets")
assert commands == before_commands + commands[-2:]
assert snippets == before_snippets + snippets[-1:], (len(before_snippets), len(snippets))
assert [row["cmd"] for row in commands[-3:]] == [
    "echo rex-restart-before",
    "echo rex-restart-offline",
    "echo rex-restart-after",
]
assert len({row["id"] for row in commands}) == len(commands)
assert [row["cmd_id"] for row in snippets] == [
    row["id"] for row in commands if row["cmd"] != "echo rex-restart-offline"
]
for command, snippet in [(commands[-3], snippets[-2]), (commands[-1], snippets[-1])]:
    assert (snippet["session"], snippet["block"]) == (session, block)
    assert command["cmd"].removeprefix("echo ") in snippet["text"].splitlines()
print("Existing rows preserved, offline row was not replayed, fresh output attached once")
