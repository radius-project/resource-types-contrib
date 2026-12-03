# Copyright 2026 The Radius Authors. Licensed under the Apache License, Version 2.0.
"""Exercise the actual Actions shell steps with a local, fail-closed gh double."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


def workflow(name):
    path = Path(__file__).resolve().parents[2] / "workflows" / (name + ".yaml")
    return json.loads(subprocess.check_output(["yq", "-o=json", ".", path]))


repo = "radius-project/resource-types-contrib"
head, queue, tree = (c * 40 for c in "abc")
pr = {"head": {"sha": head}, "state": "open", "base": {"ref": "main", "repo": {"full_name": repo}}}
status = {"context": "Azure OpenAI live deployment", "state": "success", "creator": {"id": 99}}
ci = workflow("validate-azure-openai-recipes")
live = workflow("live-azure-openai")
writer = workflow("report-azure-openai")
worker = workflow("test-azure-openai")
mock = r'''
gh() {
  case "$*" in
    "api repos/$GITHUB_REPOSITORY/collaborators/maintainer/permission") echo "$ROLE_JSON";;
    "api repos/$GITHUB_REPOSITORY/pulls/42") echo "$PR_JSON";;
    "api repos/$GITHUB_REPOSITORY/compare/$BASE...$EXPECTED_SHA?per_page=1") echo "$COMPARE_JSON";;
    "api --paginate repos/$GITHUB_REPOSITORY/commits/$EXPECTED_SHA/statuses?per_page=100") echo "$STATUS_JSON";;
    "api repos/$GITHUB_REPOSITORY/git/commits/$EXPECTED_SHA --jq .tree.sha") echo "$TEST_TREE";;
    "api repos/$GITHUB_REPOSITORY/git/commits/$GITHUB_SHA --jq .tree.sha") echo "$QUEUE_TREE";;
    *) echo "Unexpected API request: $*" >&2; return 13;;
  esac
}
'''


class Authorization(unittest.TestCase):
    def step(self, workflow_step, ok, **changes):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            env = dict(GITHUB_REPOSITORY=repo, GITHUB_ACTOR="maintainer", GITHUB_TRIGGERING_ACTOR="maintainer",
                       GITHUB_OUTPUT=str(output), GITHUB_SHA=queue, PR="42", SHA=head, HEAD=head,
                       EXPECTED_SHA=head, BASE="d" * 40, GITHUB_EVENT_NAME="pull_request",
                       ROLE_JSON='{"user":{"permissions":{"maintain":true}}}', PR_JSON=json.dumps(pr),
                       PATH_RESULT="success", CHANGED="true", OFFLINE="success", REPORTER_ID="99",
                       TEST_TREE=tree, QUEUE_TREE=tree, QUEUE_REF=f"refs/heads/gh-readonly-queue/main/pr-42-{queue}",
                       STATUS_JSON=json.dumps([status]))
            proc = subprocess.run(["bash", "-ec", mock + workflow_step["run"]], capture_output=True,
                                  text=True, env={**os.environ, **env, **changes})
            self.assertEqual(proc.returncode == 0, ok, (changes, proc.stdout, proc.stderr))
            return output.read_text().strip() if output.exists() else ""

    def test_authorize(self):
        step = live["jobs"]["authorize"]["steps"][0]
        self.assertEqual(self.step(step, True), f"sha={head}")
        for changes in ({"SHA": "refs/heads/main"}, {"SHA": queue}, {"PR": "42/files"},
                        {"PR_JSON": json.dumps({**pr, "state": "closed"})},
                        {"PR_JSON": json.dumps({**pr, "base": {"ref": "other", "repo": {"full_name": repo}}})},
                        {"GITHUB_TRIGGERING_ACTOR": "other"}, {"ROLE_JSON": '{"user":{"permissions":{"push":true}}}'}):
            self.assertEqual(self.step(step, False, **changes), "")

    def test_changed_paths(self):
        step = ci["jobs"]["paths"]["steps"][0]
        for files, expected in (([{"filename": "README.md"}], "false"),
                                ([{"filename": "docs/x", "previous_filename": "AI/models/x"}], "true"),
                                ([{"filename": ".github/workflows/live-azure-openai.yaml"}], "true"),
                                ([{"filename": "docs/x"}] * 300, "true")):
            self.assertEqual(self.step(step, True, COMPARE_JSON=json.dumps({"files": files})), "changed=" + expected)
        self.step(step, False, COMPARE_JSON="{}")

    def test_gate(self):
        step = ci["jobs"]["gate"]["steps"][0]
        self.step(step, True)
        self.step(step, True, CHANGED="false", OFFLINE="skipped", STATUS_JSON="[]")
        for changes in ({"STATUS_JSON": "[]"}, {"HEAD": queue}, {"OFFLINE": "failure"}, {"PATH_RESULT": "failure"},
                        {"STATUS_JSON": json.dumps([{**status, "creator": {"id": 42}}])},
                        {"STATUS_JSON": json.dumps([{**status, "state": "pending"}, status])},
                        {"STATUS_JSON": json.dumps([{**status, "state": "failure"}, status])}):
            self.step(step, False, **changes)
        self.step(step, True, HEAD="", GITHUB_EVENT_NAME="merge_group")
        self.step(step, False, HEAD="", GITHUB_EVENT_NAME="merge_group", QUEUE_TREE="e" * 40)
        self.step(step, False, HEAD="", GITHUB_EVENT_NAME="merge_group", QUEUE_REF="refs/heads/main")

    def test_worker_revision(self):
        step = worker["jobs"]["test-openai"]["steps"][0]
        caller = repo + "/.github/workflows/live-azure-openai.yaml@refs/heads/main"
        for reviewed, dispatched, ok in ((head, head, True), (head, queue, False), ("", head, False),
                                         ("refs/heads/topic", "refs/heads/topic", False)):
            self.step(step, ok, GITHUB_EVENT_NAME="workflow_dispatch", CALLER_REF=caller,
                      REVIEWED_SHA=reviewed, DISPATCH_SHA=dispatched)
        self.step(step, False, GITHUB_EVENT_NAME="schedule", CALLER_REF="nightly", REVIEWED_SHA=head)

    def test_job_boundaries(self):
        self.assertEqual(set(ci["on"]), {"pull_request", "merge_group"})
        self.assertEqual(ci["permissions"], {})
        for job in ci["jobs"].values():
            self.assertEqual(set(job["permissions"].values()), {"read"})
            self.assertNotIn("secrets", job)
            self.assertNotIn("secrets.", json.dumps(job))
            self.assertNotIn("environment", job)
        jobs = live["jobs"]
        self.assertEqual(jobs["pending"]["needs"], "authorize")
        self.assertEqual(jobs["deploy"]["needs"], ["authorize", "pending"])
        self.assertIn("needs.pending.result == 'success'", jobs["deploy"]["if"])
        self.assertEqual(jobs["deploy"]["with"]["reviewed_sha"], "${{ needs.authorize.outputs.sha }}")
        self.assertEqual(jobs["authorize"]["environment"], "openai-review")
        self.assertIn("github.ref == 'refs/heads/main' && github.ref_protected", jobs["authorize"]["if"])
        self.assertEqual(jobs["report"]["with"], {
            "sha": "${{ needs.authorize.outputs.sha }}",
            "state": "${{ needs.deploy.result == 'success' && needs.deploy.outputs.verified == 'true' && 'success' || 'failure' }}"})
        publish = writer["jobs"]["publish"]
        self.assertEqual(publish["environment"], "openai-status")
        self.assertEqual(len(publish["steps"]), 2)
        self.assertTrue(publish["steps"][0]["uses"].startswith("actions/create-github-app-token@"))
        self.assertIn('statuses/$SHA', publish["steps"][1]["run"])
        for job in worker["jobs"].values():
            self.assertIn("github.ref == 'refs/heads/main'", job["if"])
            self.assertIn("github.ref_protected", job["if"])
        self.assertIn("needs.test-openai.result == 'success' && steps.confirm.outcome == 'success'",
                      worker["jobs"]["cleanup-openai-resources"]["outputs"]["verified"])

    def test_manual_version(self):
        install = next(s for s in worker["jobs"]["test-openai"]["steps"] if s.get("name") == "Install Radius CLI")
        step = {"run": 'make() { [[ "$*" == "install-radius-cli RAD_VERSION=$RAD_VERSION" ]]; }\n' + install["run"]}
        for version in ("edge", "0.62.0-rc.1", "v0.62.0"):
            self.step(step, True, RAD_VERSION=version)
        self.step(step, False, RAD_VERSION="refs/heads/topic")
        self.step(step, False, RAD_VERSION="edge --other-option")


if __name__ == "__main__":
    unittest.main()
