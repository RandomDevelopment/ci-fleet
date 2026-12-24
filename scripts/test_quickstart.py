#!/usr/bin/env python3
import re
import subprocess
from pathlib import Path
from urllib.parse import unquote, urlsplit

from check_doc_links import LINK, destination

root = Path(__file__).resolve().parents[1]
raw_quickstart = (root / "docs/QUICKSTART.md").read_text()
quickstart = " ".join(raw_quickstart.split())

required = (
    "host architecture must be `amd64` or `arm64`",
    "Cancel every queued job",
    "across every repository already authorized for the runner group",
    "the only workflow that can target the shared label",
)
for text in required:
    assert text in quickstart, f"quickstart safety contract missing: {text}"

assert quickstart.index("Cancel every queued job") < quickstart.index("3. Authorize the repository")
assert "PROJECT_PREFIX=" not in raw_quickstart
assert "managed controller managed controller" not in quickstart

raw_app_setup = (root / "docs/GITHUB-APP-SETUP.md").read_text()
app_setup = " ".join(raw_app_setup.split())
app_safety_contract = (
    "sudo ./scripts/github-app-token.sh",
    "sudo /opt/ci-fleet/manager/current/scripts/github-app-token.sh",
    "Every verification invocation must redirect stdout to `/dev/null`",
    "/etc/ci-fleet/secrets/github-app.next.pem",
    "controlled management workstation",
    "Before any key bytes arrive",
    "Delete the workstation copy immediately after",
    "before token, reconciliation, health, or convergence checks",
    "new-key activation, reconciliation, health, or convergence",
    "Revoke every key for this controller in GitHub",
    "disable or remove the controller declaration",
    "Remove the controller's PEM and its local GitHub App identity state",
    "operators must not improvise removal from Markdown examples",
    "issue #27",
)
for text in app_safety_contract:
    assert text in app_setup, f"GitHub App safety contract missing: {text}"
assert raw_app_setup.count("--env-file /etc/ci-fleet/host.env >/dev/null") == 2
assert "LOCAL_PEMS=" not in raw_app_setup
assert "declare -a" not in raw_app_setup

index = root / "docs/README.md"
tracked = subprocess.check_output(["git", "ls-files", "-z", "--", ":(glob)docs/*.md"], cwd=root)
guides = {root / path.decode() for path in tracked.split(b"\0") if path} - {index}
# Consume fences, comments and code spans in source order so their delimiters cannot overlap.
prose = re.sub(
    r"""
    ^[ ]{0,3}(?P<fence>(?P<marker>`|~)(?P=marker){2,})[^\n]*\n
        .*?(?:^[ ]{0,3}(?P=fence)(?P=marker)*[ \t]*$|\Z)
    | ^(?:[ ]{4}|[ ]{0,3}\t)[^\n]*
    | <!--.*?(?:-->|\Z)
    | (?<!`)(?P<ticks>`+)(?!`)
        (?:(?!\n(?:[ \t]*\n|[ ]{0,3}(?:[-+*]|\d+[.)])[ \t])).)*?
        (?<!`)(?P=ticks)(?!`)
    """,
    " ",
    index.read_text(encoding="utf-8"),
    flags=re.DOTALL | re.MULTILINE | re.VERBOSE,
)
linked = set()
for line in prose.splitlines():
    for match in LINK.finditer(line):
        brackets = (match.start(), match.start(1) - 2)
        if any(re.search(r"(?<!\\)\\(?:\\\\)*$", line[:bracket]) for bracket in brackets):
            continue
        target = urlsplit(destination(match.group(1)))
        if not target.scheme and not target.netloc:
            linked.add((index.parent / unquote(target.path)).resolve())

missing = sorted(path.name for path in guides - linked)
assert not missing, f"docs/README.md is missing links to: {', '.join(missing)}"
print("quickstart_contract=PASS")
