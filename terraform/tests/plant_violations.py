#!/usr/bin/env python3
"""Every promise in tests/posture.tftest.hcl, broken on a copy, has to be noticed.

    TERRAFORM_IMAGE=<pinned image> terraform/tests/plant_violations.py   (CI)
    TERRAFORM_BIN=terraform terraform/tests/plant_violations.py          (a local binary)

A test that cannot fail is not a test. Each line of tests/plants.tsv names a
file, a piece of it and its replacement, and each one breaks one property the
posture test asserts: an API endpoint open to the internet, IMDSv1 on nodes,
a controller's Pod Identity bound to the wrong namespace, a backup bucket
allowed to go public. The untouched copy has to pass; each planted copy has
to fail. A plant whose text is no longer in the file fails the run too, so
the test cannot fall behind the configuration unnoticed.

A configuration with tests/inventory.json (region-two) is also held to the
exact set of resources it plans (inventory.py): a planted copy is caught when
either the test or that comparison fails.

The configuration's .terraform directory (from `terraform init`) is mounted
into each copy rather than copied, so the providers are not duplicated. The
whole of terraform/ is copied, because a configuration in a subdirectory may
read files beside it.
"""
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


def terraform_test(base):
    """(ok, report): the tests of the configuration in base, and its inventory."""
    providers = os.path.join(ROOT, ".terraform") if IMAGE else None
    r = inventory.terraform(base, REL, ["test", "-no-color"], providers)
    if r.returncode != 0:
        return False, r.stdout[-3000:] + r.stderr[-3000:]
    if os.path.exists(os.path.join(base, REL, "tests", "inventory.json")):
        return inventory.check(base, REL, providers)
    return True, ""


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

    work = copy()
    ok, report = terraform_test(work)
    shutil.rmtree(work, ignore_errors=True)
    if not ok:
        print(report)
        sys.exit("the untouched configuration does not pass its own posture test")
    print("  ok      the untouched configuration passes")

    missed = stale = 0
    for fname, old, new, what in plants:
        work = copy()
        try:
            path = os.path.join(work, REL, fname)
            text = open(path, encoding="utf-8").read()
            if old not in text:
                print("  STALE   %s: the text this plant breaks is no longer in %s" % (what, fname))
                stale += 1
                continue
            open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
            ok, _ = terraform_test(work)
            if ok:
                print("  MISSED  %s" % what)
                missed += 1
            else:
                print("  caught  %s" % what)
        finally:
            shutil.rmtree(work, ignore_errors=True)
    print("%d plants: %d caught, %d missed, %d stale" % (len(plants), len(plants) - missed - stale, missed, stale))
    sys.exit(1 if (missed or stale) else 0)


if __name__ == "__main__":
    main()
