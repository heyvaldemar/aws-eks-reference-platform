#!/usr/bin/env python3
"""Hold the Dependabot groups and the auto-merge to the workflows they update.

    scripts/check-dependabot.py
    scripts/check-dependabot.py selftest

Dependabot's pull requests for GitHub Actions are merged by
.github/workflows/dependabot-automerge.yml once the two gates (kind-e2e.yml and
verification.yml) are green. That is a sound test for an action the gates run
(actions/checkout, upload-artifact, cache) and none for one they do not:
aws-actions/configure-aws-credentials runs only in the EKS run, with the AWS
role's credentials. So:

1. dependabot.yml puts every action neither gate runs in the group
   human-review, listed before the catch-all github-actions group, and waits a
   week (cooldown) before it proposes any release.
2. This check reads the workflows: an action that neither gate runs and that no
   human-review pattern names fails, so a new action cannot slip into the
   merged group.
3. The auto-merge does not merge a pull request from any group but
   github-actions, nor one whose group it cannot tell, and says why in its log.
   The selftest runs the auto-merge's own script against a stand-in for gh:
   a human-review pull request with both gates green is not merged, an
   undeterminable one is not merged, a routine one is (so the test cannot pass
   by refusing everything), and another ecosystem's is left to its gates.
"""
import fnmatch
import glob
import os
import re
import subprocess
import sys
import tempfile

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GATES = ("kind-e2e.yml", "verification.yml")
HELD, ROUTINE = "human-review", "github-actions"


def workflow(name):
    return os.path.join(ROOT, ".github", "workflows", name)


def actions_in(path):
    """The actions a workflow file uses, as owner/repo[/path], without the ref."""
    found = set()
    for m in re.finditer(r"^\s*(?:-\s+)?uses:\s*([^\s#]+)", open(path, encoding="utf-8").read(), re.M):
        ref = m.group(1)
        if ref.startswith(("./", "docker://")):
            continue
        found.add(ref.split("@")[0])
    return found


def static():
    bad = []
    cfg = yaml.safe_load(open(os.path.join(ROOT, ".github", "dependabot.yml"), encoding="utf-8"))
    entry = next(u for u in cfg["updates"] if u["package-ecosystem"] == "github-actions")
    for u in cfg["updates"]:
        if (u.get("cooldown") or {}).get("default-days", 0) < 7:
            bad.append("dependabot.yml: the %s entry has no cooldown of at least 7 days" % u["package-ecosystem"])
    groups = list(entry.get("groups") or {})
    if groups[:2] != [HELD, ROUTINE]:
        bad.append("dependabot.yml: the groups of github-actions must be %s then %s, in that order (the first takes what both could), found %s" % (HELD, ROUTINE, groups))
    patterns = (entry.get("groups") or {}).get(HELD, {}).get("patterns") or []
    gate = set()
    for g in GATES:
        gate |= actions_in(workflow(g))
    used = set()
    for f in glob.glob(workflow("*.yml")):
        used |= actions_in(f)
    for a in sorted(used - gate):
        repo = "/".join(a.split("/")[:2])
        if not any(fnmatch.fnmatchcase(a, p) or fnmatch.fnmatchcase(repo, p) for p in patterns):
            bad.append("%s is run by no gate and is in no %s pattern: its update would be merged unread" % (a, HELD))
    for b in bad:
        print("  " + b)
    if bad:
        return 1
    print("%d actions in the workflows, %d run by a gate, the rest held by %d %s patterns; cooldown set" % (len(used), len(used & gate), len(patterns), HELD))
    return 0


FAKE_GH = """#!/usr/bin/env bash
# A stand-in for gh: answers what the auto-merge asks, and writes down what it does.
case "$1" in
  api)
    case "$2" in
      */commits/*/pulls) echo 7 ;;
      */pulls/7) echo "$FAKE_REF" ;;
      */actions/workflows/*) echo "$FAKE_GATE" ;;
    esac ;;
  pr) echo "merge" >> "$FAKE_LOG" ;;
  workflow) echo "dispatch" >> "$FAKE_LOG" ;;
esac
"""


def merges(script, ref, gate="completed/success"):
    with tempfile.TemporaryDirectory() as d:
        gh = os.path.join(d, "gh")
        open(gh, "w").write(FAKE_GH)
        os.chmod(gh, 0o700)
        log = os.path.join(d, "log")
        open(log, "w").close()
        env = dict(os.environ, PATH=d + os.pathsep + os.environ["PATH"], REPO="o/r", SHA="abc",
                   FAKE_REF=ref, FAKE_GATE=gate, FAKE_LOG=log, GH_TOKEN="x")
        r = subprocess.run(["bash", "-euo", "pipefail", "-c", script], env=env, capture_output=True, text=True)
        if r.returncode:
            raise SystemExit("selftest: the auto-merge script failed on %r: %s" % (ref, r.stderr.strip()))
        return "merge" in open(log).read(), r.stdout


def selftest():
    doc = yaml.safe_load(open(workflow("dependabot-automerge.yml"), encoding="utf-8"))
    script = doc["jobs"]["merge"]["steps"][0]["run"]
    cases = [
        ("dependabot/github_actions/github-actions-1a2b3c", "completed/success", True, "a routine group pull request with both gates green is merged"),
        ("dependabot/github_actions/human-review-1a2b3c", "completed/success", False, "a human-review pull request with both gates green is not merged"),
        ("dependabot/github_actions/aws-actions/configure-aws-credentials-6.4.0", "completed/success", False, "an ungrouped Actions pull request is not merged"),
        ("", "completed/success", False, "a pull request whose group cannot be told is not merged"),
        ("feature/x", "completed/success", False, "a Dependabot pull request that is not on a Dependabot branch is not merged"),
        ("dependabot/terraform/terraform-1a2b3c", "completed/success", True, "another ecosystem's pull request is left to the gates"),
        ("dependabot/github_actions/github-actions-1a2b3c", "completed/failure", False, "a routine pull request with a red gate is not merged"),
    ]
    status = 0
    for ref, gate, want, what in cases:
        got, out = merges(script, ref, gate)
        if got != want:
            print("  WRONG: %s (merged: %s)" % (what, got))
            status = 1
        elif not want and "not merging" not in out and gate == "completed/success":
            print("  SILENT: %s, but the log gives no reason" % what)
            status = 1
    if status == 0:
        print("selftest: %d cases, a held, ungrouped or unknown pull request is not merged and says why, a routine one is" % len(cases))
    return status


def main(argv):
    if argv == ["selftest"]:
        return selftest()
    if argv:
        print(__doc__)
        return 2
    return selftest() or static()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
