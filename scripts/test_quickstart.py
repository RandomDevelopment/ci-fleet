#!/usr/bin/env python3
import ast
import json
import re
import subprocess
from pathlib import Path
from urllib.parse import unquote, urlsplit

import yaml

from check_doc_links import FENCE, LINK, anchors, destination, prose_lines, tracked_markdown
from endpoint_diagnostics import CATALOG, DOCS
from status_receiver import unique_object

root = Path(__file__).resolve().parents[1]


def examples(source):
    lines = iter(enumerate(source.splitlines(keepends=True), 1))
    for number, line in lines:
        start = FENCE.match(line)
        if start:
            marker = start[1]
            language = line[start.end():].strip().lower()
            body = []
            for _, content in lines:
                if content.strip().startswith(marker) and not content.strip().strip(marker[0]):
                    yield number, language, "".join(body)
                    break
                body.append(content)
            else:
                raise AssertionError(f"unclosed fence on line {number}")


def check_examples(path):
    for number, language, body in examples(path.read_text(encoding="utf-8")):
        where = f"{path.relative_to(root)}:{number}"
        try:
            if language in {"bash", "sh", "shell"}:
                result = subprocess.run(["bash", "--noprofile", "--norc", "-n"], input=body, text=True,
                                        env={}, capture_output=True)
                assert result.returncode == 0, result.stderr
                commands = body.replace("\\\n", "")
                assert not re.search(r"\bdocker\s+(?:system|container|network|volume|image|builder)\s+prune\b", commands)
                for call in re.finditer(r"(?m)^.*github-app-token\.sh.*$", commands):
                    suffix = commands[call.start():]
                    assert re.match(
                        r'(?:sudo (?:\.|/opt/ci-fleet/manager/current)/scripts/github-app-token\.sh\s+'
                        r'--env-file /etc/ci-fleet/host\.env\s+>/dev/null[ \t]*(?:\n|$)|'
                        r'"\$trusted_engine/scripts/github-app-token\.sh"\s+--env-file /etc/ci-fleet/host\.env\s+'
                        r'\|\s+python3 "\$trusted_engine/scripts/verify_config_approval\.py"\s)', suffix
                    ), "token helper must discard output or pipe directly to the verifier"
            elif language == "json":
                json.loads(body, object_pairs_hook=unique_object)
            elif language in {"yaml", "yml"}:
                yaml.safe_load(body)
            elif language == "python":
                ast.parse(body)
        except (ValueError, SyntaxError, AssertionError, yaml.YAMLError) as error:
            raise AssertionError(f"{where}: invalid {language} example: {error}") from error


for path in tracked_markdown():
    check_examples(path)

for _, _, link in CATALOG.values():
    if link.startswith(DOCS):
        target = urlsplit(link.removeprefix(DOCS))
        guide = root / "docs" / target.path
        assert guide.is_file(), f"missing diagnostic runbook: {link}"
        assert not target.fragment or target.fragment in anchors(guide), f"missing diagnostic heading: {link}"

plan = json.loads((root / "examples/project/scripts/ci/plan.json").read_text())
shards = {f"{task['id']} --shard {i}/{task['shards']}"
          for task in plan["tasks"] for i in range(1, task["shards"] + 1)}
standard = (root / "docs/PROJECT-STANDARD.md").read_text()
commands = {line.removeprefix("./scripts/ci/run.sh ") for _, language, body in examples(standard)
            if language in {"bash", "sh", "shell"} for line in body.splitlines()
            if line.startswith("./scripts/ci/run.sh ")}
assert {"fast", "full"} <= commands and commands & shards, "show both aggregates and a planned shard"
assert commands <= shards | {"fast", "full"}, "documented commands disagree with the example plan"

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

raw_app_setup = (root / "docs/GITHUB-APP-SETUP.md").read_text()
app_setup = " ".join(raw_app_setup.split())
app_safety_contract = (
    "sudo ./scripts/github-app-token.sh",
    "sudo /opt/ci-fleet/manager/current/scripts/github-app-token.sh",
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
assert "LOCAL_PEMS=" not in raw_app_setup
assert "declare -a" not in raw_app_setup


def check_guide_links(index, guides):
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
    assert not missing, f"{index.relative_to(root)} is missing links to: {', '.join(missing)}"


index = root / "docs/README.md"
tracked = subprocess.check_output(["git", "ls-files", "-z", "--", ":(glob)docs/*.md"], cwd=root)
guides = {root / path.decode() for path in tracked.split(b"\0") if path} - {index}
check_guide_links(index, guides)

readme = root / "README.md"
assert list(prose_lines("<!--\n## Hidden\n-->\n## Visible")) == [(4, "## Visible")]
assert "project-status" in anchors(readme), "preserve the public #project-status link"
check_guide_links(readme, {
    root / "docs/ROADMAP.md",
    root / "docs/MIGRATING-EXISTING-CI.md",
    root / "docs/COMPLIANCE-CHECKLIST.md",
})
print("quickstart_contract=PASS")
