#!/usr/bin/env python3
"""Every promise in tests/posture.tftest.hcl, broken on a copy, has to be noticed.

    TERRAFORM_IMAGE=<pinned image> terraform/tests/plant_violations.py   (CI)
    TERRAFORM_BIN=terraform terraform/tests/plant_violations.py          (a local binary)

A test that cannot fail is not a test. Each line of tests/plants.tsv names a
file, a piece of it and its replacement, and each one breaks one property the
posture test asserts: an API endpoint open to the internet, IMDSv1 on nodes,
a controller's Pod Identity bound to the wrong namespace, a backup bucket
allowed to go public. A plant whose text is no longer in the file fails the
run, so the test cannot fall behind the configuration unnoticed.

A planted copy has three outcomes, not two:

    caught   a test run reached a verdict against it: an assertion failed, or
             a failure the run expects did not happen
    missed   every run passed
    ERROR    the tests stopped before a verdict: a configuration that cannot
             be read, an assertion that cannot be evaluated, a provider or a
             container that failed. Nothing is shown either way, so it fails
             the run. A non-zero exit on its own is not a catch.

A plant that is meant to stop a run with an error says so in a fifth field,
the text of that error, and is caught only when that text is printed. Before
the plants, the untouched copy has to pass and a copy that cannot be read has
to come out as ERROR.

A configuration with tests/inventory.json (region-two) is also held to the
exact set of resources it plans (inventory.py): a planted copy is caught when
either the test or that comparison fails.

The configuration's .terraform directory (from `terraform init`) is mounted
into each copy rather than copied, so the providers are not duplicated. The
whole of terraform/ is copied, because a configuration in a subdirectory may
read files beside it.
"""
import glob
import json
import os
import shutil
import sys
import tempfile

import inventory

# The module under test: terraform/ by default, or the directory named as the
# first argument (python3 tests/plant_violations.py bootstrap-aws), which
# carries its own tests/ and tests/plants.tsv.
ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REL = os.path.relpath(ROOT, inventory.BASE)
IMAGE = inventory.IMAGE
BIN = inventory.BIN


def verdict(returncode, stdout, stops=None):
    """"held", "failed" or "error", from what `terraform test -json` printed.
    stops is the error text a plant expects the run to end with."""
    statuses, errors, summary = {}, {}, False
    for line in stdout.splitlines():
        try:
            message = json.loads(line)
        except ValueError:
            continue
        kind = message.get("type")
        run = (message.get("@testfile"), message.get("@testrun"))
        if kind == "test_run" and "status" in message["test_run"]:
            statuses[run] = message["test_run"]["status"]
        elif kind == "test_summary":
            summary = True
        elif kind == "diagnostic" and message["diagnostic"].get("severity") == "error":
            errors.setdefault(run, []).append(message["diagnostic"])
    if returncode == 0:
        passed = summary and statuses and all(s == "pass" for s in statuses.values())
        return "held" if passed else "error"
    # A plan that was expected to fail and did not is reported as an error of
    # that run, and is a verdict all the same.
    for run, status in statuses.items():
        unmet = errors.get(run) and all(d["summary"] == "Missing expected failure" for d in errors[run])
        if summary and (status == "fail" or (status == "error" and unmet)):
            return "failed"
    printed = ["%s. %s" % (d["summary"], d.get("detail", "")) for found in errors.values() for d in found]
    if stops and any(stops in text for text in printed):
        return "failed"
    return "error"


def terraform_test(base, stops=None):
    """(outcome, report): the tests of the configuration in base, and its inventory."""
    providers = os.path.join(ROOT, ".terraform") if IMAGE else None
    r = inventory.terraform(base, REL, ["test", "-json"], providers)
    outcome = verdict(r.returncode, r.stdout, stops)
    report = inventory.diagnostics(r.stdout) + r.stderr[-3000:]
    if outcome == "held" and os.path.exists(os.path.join(base, REL, "tests", "inventory.json")):
        same, report = inventory.check(base, REL, providers)
        if same is None:
            return "error", report
        return "held" if same else "failed", report
    return outcome, report


def copy():
    work = tempfile.mkdtemp(prefix="plant-", dir=os.environ.get("RUNNER_TEMP"))
    shutil.copytree(inventory.BASE, work, dirs_exist_ok=True, ignore=shutil.ignore_patterns(".terraform", "*.tfstate", "*.tfstate.*"))
    mounted = os.path.normpath(os.path.join(work, REL, ".terraform"))
    if IMAGE:
        os.makedirs(mounted, exist_ok=True)
    else:
        os.symlink(os.path.join(ROOT, ".terraform"), mounted)
    return work


def main():
    if not (IMAGE or BIN):
        sys.exit("set TERRAFORM_IMAGE (a pinned image) or TERRAFORM_BIN (a terraform binary)")
    plants = []
    with open(os.path.join(ROOT, "tests", "plants.tsv"), encoding="utf-8") as f:
        for line in f:
            if line.startswith("#") or not line.strip():
                continue
            plants.append([json.loads(x) for x in line.rstrip("\n").split("\t")])
    if not plants:
        sys.exit("tests/plants.tsv has no plants: a posture test nothing tries to break proves nothing")
    if any(len(p) not in (4, 5) for p in plants):
        sys.exit("a plant is file, old, new, what, and optionally the error it expects to stop with")

    work = copy()
    outcome, report = terraform_test(work)
    shutil.rmtree(work, ignore_errors=True)
    if outcome != "held":
        print(report)
        sys.exit("the untouched configuration does not pass its own posture test")
    print("  ok      the untouched configuration passes")

    # The control on the verdict itself: a broken run is not a catch.
    work = copy()
    with open(sorted(glob.glob(os.path.join(work, REL, "*.tf")))[0], "a", encoding="utf-8") as f:
        f.write("\n}\n")
    outcome, report = terraform_test(work)
    shutil.rmtree(work, ignore_errors=True)
    if outcome != "error":
        print(report)
        sys.exit("a configuration that cannot be read came out as %s: the verdicts below would mean nothing" % outcome)
    print("  ok      a configuration that cannot be read is not counted as a catch")

    missed = stale = errored = 0
    for fname, old, new, what, *stops in plants:
        work = copy()
        try:
            path = os.path.join(work, REL, fname)
            text = open(path, encoding="utf-8").read()
            if old not in text:
                print("  STALE   %s: the text this plant breaks is no longer in %s" % (what, fname))
                stale += 1
                continue
            open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
            outcome, report = terraform_test(work, stops[0] if stops else None)
            if outcome == "held":
                print("  MISSED  %s" % what, flush=True)
                missed += 1
            elif outcome == "failed":
                print("  caught  %s" % what, flush=True)
            else:
                print("  ERROR   %s: the tests stopped before a verdict" % what)
                print("\n".join("          " + line for line in report.splitlines()), flush=True)
                errored += 1
        finally:
            shutil.rmtree(work, ignore_errors=True)
    caught = len(plants) - missed - stale - errored
    print("%d plants: %d caught, %d missed, %d stale, %d stopped before a verdict" % (len(plants), caught, missed, stale, errored))
    sys.exit(1 if (missed or stale or errored) else 0)

if __name__ == "__main__":
    main()
