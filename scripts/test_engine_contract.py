#!/usr/bin/env python3
"""Check engine contracts against a temporary Git history without a network."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))

from desired_state import DesiredStateError, load_engine_capabilities
from engine_contract import resolve, verify_ancestry


MANIFEST = "engine-capabilities.json"
RAW = b'{"schema_version":1,"capabilities":{"new":true,"old":false}}\n'
ORIGIN = "https://github.com/RandomDevelopment/ci-fleet.git"
MAIN = "refs/remotes/origin/main"


class CapabilityTests(unittest.TestCase):
    def test_only_integer_schema_one(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / MANIFEST
            path.write_bytes(RAW)
            self.assertEqual(load_engine_capabilities(path), {"new"})
            for version in (True, 1.0, "1", 2):
                path.write_text(json.dumps({"schema_version": version, "capabilities": {}}))
                with self.subTest(version=version), self.assertRaises(DesiredStateError):
                    load_engine_capabilities(path)


class ContractTests(unittest.TestCase):
    def git(self, *args, data=b""):
        return subprocess.check_output(
            ["git", "-C", str(self.repo), "-c", "user.name=Example", "-c", "user.email=test@example.invalid", *args],
            env={"PATH": os.defpath, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull},
            input=data,
        ).decode().strip()

    def commit(self, raw=RAW, *, mode="100644", name=MANIFEST, parent=None):
        blob = self.git("hash-object", "-w", "--stdin", data=raw)
        tree = self.git("mktree", data=f"{mode} blob {blob}\t{name}\n".encode())
        ref = self.git("commit-tree", tree, "-m", "example", *(["-p", parent] if parent else []))
        return ref, {"tree": tree, "manifest_blob": blob, "manifest_sha256": hashlib.sha256(raw).hexdigest()}

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.repo = self.root / "engine"
        self.repo.mkdir()
        self.git("init", "--quiet")
        self.git("remote", "add", "origin", ORIGIN)
        self.base, self.legacy = self.commit(b"older engine", name="README")
        self.ref, self.pins = self.commit(parent=self.base)
        self.git("update-ref", MAIN, self.ref)
        self.fleet = {"schema_version": 3, "organization": {"delivery_engine": "RandomDevelopment/ci-fleet"},
                      "controllers": {"one": {"engine_ref": self.ref}}}
        self.policy = {"schema_version": 1, "approved_refs": [self.base, self.ref], "contracts": {self.ref: self.pins}}

    def verify(self):
        return resolve(self.repo, self.fleet, trusted_policy=self.policy)

    def test_read_selected_objects_only_and_keep_false_flags(self):
        other, pins = self.commit(RAW.replace(b"new", b"other"), parent=self.ref)
        self.git("update-ref", MAIN, other)
        self.policy["approved_refs"].append(other)
        self.policy["contracts"][other] = pins
        self.fleet["controllers"].update(two={"engine_ref": other, "state": "disabled"}, three={"engine_ref": other})
        (self.repo / MANIFEST).write_text("uncommitted")
        self.git("replace", self.ref, self.base)
        with patch.dict(os.environ, GIT_DIR="/nonexistent", GIT_CONFIG_COUNT="bad"):
            result = self.verify()
        self.assertEqual(result, {"merged_head": other, "selected": {
            self.ref: {**self.pins, "manifest_mode": "100644", "capabilities": {"new": True, "old": False}},
            other: {**pins, "manifest_mode": "100644", "capabilities": {"other": True, "old": False}},
        }})

    def test_approved_but_unselected_commit_must_be_merged(self):
        orphan, _ = self.commit(b"unmerged")
        self.git("update-ref", "refs/tags/origin/main", orphan)
        (self.repo / ".git/info/grafts").write_text(f"{self.base} {orphan}\n")
        for ref in (orphan, self.pins["tree"], self.pins["manifest_blob"], "f" * 40):
            with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "origin/main"):
                verify_ancestry(self.repo, [self.ref, ref])

    def test_reject_shallow_history_and_missing_unselected_object(self):
        shallow = self.repo / ".git/shallow"
        shallow.write_text(self.base + "\n")
        with self.assertRaisesRegex(ValueError, "complete"):
            self.verify()
        shallow.unlink()
        oid = self.legacy["manifest_blob"]
        (self.repo / ".git/objects" / oid[:2] / oid[2:]).unlink()
        with self.assertRaisesRegex(ValueError, "history"):
            self.verify()

    def test_reject_non_commit_merged_head(self):
        self.git("update-ref", MAIN, self.pins["tree"])
        with self.assertRaisesRegex(ValueError, "origin/main"):
            self.verify()

    def test_only_canonical_origins_without_rewrites(self):
        for origin in ("ssh://git@github.com/RandomDevelopment/ci-fleet", "git@github.com:RandomDevelopment/ci-fleet.git"):
            self.git("remote", "set-url", "origin", origin)
            self.assertEqual(verify_ancestry(self.repo, [self.ref]), self.ref)
        for origin in (ORIGIN + "?unexpected", ORIGIN + "#suffix", ORIGIN.replace("github.com", "github.com.invalid"),
                       ORIGIN.replace("https:", "http:"), ORIGIN.replace("github.com", "github.com:443"),
                       ORIGIN.replace("RandomDevelopment", "other"), ORIGIN.replace("github.com", "untrusted@github.com")):
            self.git("remote", "set-url", "origin", origin)
            with self.subTest(origin=origin), self.assertRaisesRegex(ValueError, "origin"):
                self.verify()
        self.git("remote", "set-url", "origin", ORIGIN)
        self.git("config", "url.https://example.invalid/.insteadOf", "https://github.com/")
        with self.assertRaisesRegex(ValueError, "origin"):
            self.verify()

    def test_selection_needs_separate_approval_and_contract(self):
        self.fleet.update(self.policy | {"schema_version": 3})
        for key, value in (("contracts", {}), ("approved_refs", [self.base])):
            with patch.dict(self.policy, {key: value}), self.assertRaisesRegex(ValueError, "independent approval"):
                self.verify()

    def test_reject_malformed_inputs(self):
        for ref in ("HEAD", "0" * 40, self.ref[:8], "A" * 40, [], None):
            with self.subTest(ref=ref), self.assertRaisesRegex(ValueError, "approved_refs"):
                verify_ancestry(self.repo, [ref])
            with patch.dict(self.fleet["controllers"]["one"], engine_ref=ref), self.assertRaisesRegex(ValueError, "engine_ref"):
                self.verify()
        for key, value in (("approved_refs", [self.ref] * 2), ("approved_refs", []), ("schema_version", True),
                           ("schema_version", 1.0), ("contracts", {self.ref: []}), ("unknown", {})):
            with self.subTest(key=key), patch.dict(self.policy, {key: value}), self.assertRaises(ValueError):
                self.verify()
        for key, value in (("schema_version", 3.0), ("organization", {"delivery_engine": "other/repo"}),
                           ("controllers", {}), ("controllers", []), ("controllers", {"bad": []})):
            with self.subTest(key=key), patch.dict(self.fleet, {key: value}), self.assertRaises(ValueError):
                self.verify()

    def test_require_exact_tree_blob_and_manifest_digest(self):
        for key, message in (("tree", "tree"), ("manifest_blob", "entry"), ("manifest_sha256", "SHA-256")):
            with self.subTest(key=key), patch.dict(self.pins, {key: "a" * len(self.pins[key])}):
                with self.assertRaisesRegex(ValueError, message):
                    self.verify()

    def test_rehash_blob_even_if_substitute_matches_sha256(self):
        objects = self.repo / ".git/objects"
        blob = self.pins["manifest_blob"]
        raw = RAW + b" "
        other = self.git("hash-object", "-w", "--stdin", data=raw)
        (objects / other[:2] / other[2:]).replace(objects / blob[:2] / blob[2:])
        self.pins["manifest_sha256"] = hashlib.sha256(raw).hexdigest()
        with self.assertRaisesRegex(ValueError, "blob identity"):
            self.verify()

    def test_reject_substituted_entries_and_invalid_even_when_pinned(self):
        for change in ({"mode": "100755"}, {"mode": "120000"}, {"name": "other.json"},
                       {"raw": RAW.replace(b":1,", b":true,")}, {"raw": RAW.replace(b":1,", b":1.0,")},
                       {"raw": RAW.replace(b'"old"', b'"new"')}, {"raw": RAW.replace(b"true", b"1")},
                       {"raw": b'{"schema_version":1,"capabilities":{},"extra":1}'}, {"raw": b"\xff"}):
            ref, pins = self.commit(parent=self.base, **change)
            self.git("update-ref", MAIN, ref)
            self.policy.update(approved_refs=[ref], contracts={ref: pins})
            self.fleet["controllers"]["one"]["engine_ref"] = ref
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "entry|malformed"):
                self.verify()

    def test_cli_reads_only_protected_verifier_code_and_rejects_duplicate_inputs(self):
        policy = self.root / "policy.json"
        policy.write_text(json.dumps(self.policy))
        fleet = self.repo / "fleet.json"
        fleet.write_text(json.dumps(self.fleet))
        (self.repo / "desired_state.py").write_text('raise RuntimeError("untrusted code")')

        def run():
            return subprocess.run(
                [sys.executable, "-I", "-B", str(Path(__file__).resolve().with_name("engine_contract.py")),
                 "--repository", str(self.repo), "--trusted-policy", str(policy), "--fleet", str(fleet)],
                cwd=self.repo, env={"PATH": os.defpath, "PYTHONPATH": str(self.repo)}, capture_output=True, text=True,
            )

        result = run()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), self.verify())
        for path in (policy, fleet):
            original = path.read_text()
            path.write_text('{"schema_version":1,' + original[1:])
            result = run()
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stdout, "")
            self.assertIn("unique keys", result.stderr)
            self.assertNotIn(str(self.root), result.stderr)
            path.write_text(original)


if __name__ == "__main__":
    unittest.main()
