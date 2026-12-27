# Check documentation and artifact exports

Run these commands from the engine repository root.

## Markdown examples and links

```bash
python3 scripts/check_doc_links.py
python3 scripts/test_quickstart.py
```

The link checker checks local paths and headings outside code fences.
The quickstart tests parse shell, Python, JSON and YAML examples without
running them. They also check the example shard commands against the plan.

## Offline artifact export

Save the [pinned upload action bundle](https://raw.githubusercontent.com/actions/upload-artifact/cf430e030ddbb5b0abf93d22962f4752f3646cd9/dist/upload/index.js)
outside the checkout. With Node.js 24 or newer and the suite's PyYAML installed,
pass the local copy to the standalone test.

```bash
python3 -I scripts/check_artifact_export.py --bundle /path/to/index.js
```

The test verifies the bundle's SHA-256 and the [workflow pin](../.github/workflows/build.yml).
It runs the action with synthetic credentials and a loopback service. It checks
ZIP contents, including hidden files, and the reported size and digest after
successful and failed stages. Missing files, refused requests and direct
uploads of multiple files must fail.

The test needs no GitHub access and runs separately from CI. It does not verify
[hosted artifact delivery](LOCAL-VALIDATION.md#hosted-result-artifacts).
