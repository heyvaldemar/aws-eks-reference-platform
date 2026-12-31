#!/usr/bin/env python3
"""The exact set of resources a plan would create, against tests/inventory.json.

    TERRAFORM_IMAGE=<pinned image> terraform/tests/inventory.py region-two   (CI)
    TERRAFORM_BIN=terraform terraform/tests/inventory.py region-two          (a local binary)

A `terraform test` assertion can say what a resource looks like, not that no
other resource is planned. This reads the plans of tests/inventory.tftest.hcl
in the given directory and compares the managed addresses of each run with
its list, exactly: one too many or one too few fails. A run listed and not
planned fails too, and so does a planned run that is not listed.

In tests/inventory.json a run is a list of addresses, or
{"as": <another run>, "plus": [addresses]}.

plant_violations.py runs the same comparison on each planted copy, so the
list is shown to fail for every violation it exists for.
"""
import json
import os
import subprocess
import sys

IMAGE = os.environ.get("TERRAFORM_IMAGE")
BIN = os.environ.get("TERRAFORM_BIN")

# terraform/: mounted whole, because a configuration in a subdirectory reads
# files beside it (region-two reads ../policies and ../addons.tf).
BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def terraform(base, rel, args, providers=None):
    """Run terraform in base/rel. providers, when given, is the .terraform
    directory to mount there (a copy does not carry its own)."""
    if IMAGE:
        inside = os.path.normpath(os.path.join("/mnt", rel))
        cmd = ["docker", "run", "--rm", "-v", "%s:/mnt" % base]
        if providers:
            cmd += ["-v", "%s:%s/.terraform" % (providers, inside)]
        cmd += ["-w", inside, IMAGE] + args
        return subprocess.run(cmd, capture_output=True, text=True)
    return subprocess.run([BIN] + args, capture_output=True, text=True,
                          cwd=os.path.normpath(os.path.join(base, rel)),
                          env=dict(os.environ, CHECKPOINT_DISABLE="1"))


def expected(root):
    with open(os.path.join(root, "tests", "inventory.json"), encoding="utf-8") as f:
        runs = json.load(f)

    def resolve(name):
        entry = runs[name]
        if isinstance(entry, dict):
            return resolve(entry["as"]) | set(entry["plus"])
        return set(entry)

    return {name: resolve(name) for name in runs}


def planned(stdout):
    """{run name: managed addresses} from `terraform test -json -verbose`."""
    runs = {}
    for line in stdout.splitlines():
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if message.get("type") != "test_plan":
            continue
        runs[message["@testrun"]] = {
            c["address"]
            for c in message["test_plan"].get("resource_changes") or []
            if c.get("mode") == "managed" and c["change"]["actions"] != ["no-op"]
        }
    return runs


def diagnostics(stdout):
    """The error messages of a -json run, without the plans around them."""
    out = []
    for line in stdout.splitlines():
        try:
            message = json.loads(line)
        except ValueError:
            out.append(line)
            continue
        if message.get("type") == "diagnostic":
            d = message["diagnostic"]
            out.append("%s: %s. %s" % (d.get("severity"), d.get("summary"), d.get("detail", "")))
    return "\n".join(out[-20:])


def differences(want, got):
    """One line per difference between the lists and the plans; empty when equal."""
    lines = []
    for run in sorted(set(want) | set(got)):
        if run not in got:
            lines.append("%s: listed, but no plan of that name was printed" % run)
        elif run not in want:
            lines.append("%s: planned, but not listed" % run)
        else:
            lines += ["%s: missing %s" % (run, a) for a in sorted(want[run] - got[run])]
            lines += ["%s: not in the list %s" % (run, a) for a in sorted(got[run] - want[run])]
    return lines


def check(base, rel, providers=None):
    """(ok, report) for the configuration in base/rel. ok is None when terraform
    did not finish, so nothing was compared."""
    r = terraform(base, rel, ["test", "-json", "-verbose", "-filter=tests/inventory.tftest.hcl"], providers)
    if r.returncode != 0:
        return None, diagnostics(r.stdout) + r.stderr[-3000:]
    lines = differences(expected(os.path.join(base, rel)), planned(r.stdout))
    return not lines, "\n".join(lines)


def main():
    if not (IMAGE or BIN):
        sys.exit("set TERRAFORM_IMAGE (a pinned image) or TERRAFORM_BIN (a terraform binary)")
    if len(sys.argv) != 2:
        sys.exit("usage: inventory.py <directory under terraform/>")
    rel = os.path.relpath(os.path.abspath(sys.argv[1]), BASE)
    ok, report = check(BASE, rel)
    if not ok:
        print(report)
        sys.exit("%s does not plan exactly what tests/inventory.json lists" % rel)
    want = expected(os.path.join(BASE, rel))
    for run in sorted(want):
        print("  ok      %s plans exactly the %d resources listed" % (run, len(want[run])))


if __name__ == "__main__":
    main()
