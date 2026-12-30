#!/usr/bin/env python3
"""Keep the AWS account number out of what a run publishes.

    scripts/check-account-id.py                the workflows mask it, and scrub and check what they upload
    scripts/check-account-id.py scrub PATH...  replace it with <account-id> in these files and folders
    scripts/check-account-id.py verify PATH... fail if it is still in any of them (content or name)
    scripts/check-account-id.py selftest       show scrub and verify a planted number

The number is read from the environment variable AWS_ACCOUNT_ID, never from an
argument, and is never printed: a failure names the file and the count only.

Why: the GitHub log of an EKS run masks a secret's value wherever it appears,
but the artifact eks-validation-<run> (outputs.json, run.tfvars.json, the
diagnostics) is a set of files, public and kept 90 days, and a log mask does
not reach files. The workflows therefore (1) mask the number in the first step
of every job that assumes a role, from the secret AWS_ACCOUNT_ID, before any
step prints an env or a with, and (2) scrub and verify the evidence before it
is uploaded. Other twelve-digit numbers are left alone on purpose: AWS's own
registry account in an EKS add-on's image name is public and not ours.

With no arguments this checks the two workflows (the static check named
account-id in scripts/validate.sh).
"""
import os
import subprocess
import sys
import tempfile

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPLACEMENT = b"<account-id>"
MASK_STEP = "Mask the account number"
ASSUME = "aws-actions/configure-aws-credentials"
UPLOAD = "actions/upload-artifact"
WORKFLOWS = ("eks-validation.yml", "eks-sweeper.yml")
STRICT = {("eks-validation.yml", "up")}


def account():
    value = os.environ.get("AWS_ACCOUNT_ID", "")
    if not value.isdigit() or len(value) != 12:
        print("AWS_ACCOUNT_ID is not set to a twelve-digit number; refusing to run", file=sys.stderr)
        sys.exit(2)
    return value.encode()


def files(paths):
    for p in paths:
        if os.path.isdir(p):
            for d, _, names in os.walk(p):
                for n in names:
                    yield os.path.join(d, n)
        elif os.path.exists(p):
            yield p


def scrub(paths):
    value = account()
    changed = 0
    for f in files(paths):
        data = open(f, "rb").read()
        if value in data:
            open(f, "wb").write(data.replace(value, REPLACEMENT))
            changed += 1
    print("scrubbed %d file(s)" % changed)
    return 0


def verify(paths):
    value = account()
    bad = 0
    for f in files(paths):
        n = open(f, "rb").read().count(value) + (1 if value in os.path.basename(f).encode() else 0)
        if n:
            print("  the account number is in %s (%d time(s))" % (f, n))
            bad += 1
    if bad:
        print("%d file(s) carry the account number" % bad)
        return 1
    print("no file carries the account number")
    return 0


def selftest():
    fake = "123456789012"
    aws_owned = "602401143452"  # an EKS add-on registry: public, not ours, must survive a scrub
    env = dict(os.environ, AWS_ACCOUNT_ID=fake)
    with tempfile.TemporaryDirectory() as d:
        os.makedirs(os.path.join(d, "evidence"))
        text = 'arn:aws:iam::%s:role/x\nimage %s.dkr.ecr.us-west-2.amazonaws.com/a\n' % (fake, aws_owned)
        for name in ("outputs.json", "run.tfvars.json"):
            open(os.path.join(d, "evidence", name), "w").write(text)
        me = [sys.executable, os.path.abspath(__file__)]
        run = lambda *a: subprocess.run(me + list(a), env=env, capture_output=True, text=True)
        if run("verify", d).returncode != 1:
            print("selftest: verify did not fail on a planted account number")
            return 1
        if run("scrub", d).returncode != 0 or run("verify", d).returncode != 0:
            print("selftest: scrub did not remove the planted account number")
            return 1
        left = open(os.path.join(d, "evidence", "outputs.json")).read()
        if aws_owned not in left or fake in left:
            print("selftest: scrub touched a number that is not ours, or missed ours")
            return 1
        if subprocess.run(me + ["verify", d], env=dict(os.environ, AWS_ACCOUNT_ID=""), capture_output=True).returncode != 2:
            print("selftest: verify did not refuse an empty AWS_ACCOUNT_ID")
            return 1
    print("selftest: a planted number fails verify, scrub removes it and only it, an empty value is refused")
    return 0


def steps_of(job):
    return job.get("steps") or []


def uses_of(step):
    return (step.get("uses") or "").split("@")[0]


def static():
    bad = []
    for name in WORKFLOWS:
        path = os.path.join(ROOT, ".github", "workflows", name)
        doc = yaml.safe_load(open(path, encoding="utf-8"))
        for job_id, job in doc["jobs"].items():
            steps = steps_of(job)
            if not any(uses_of(s) == ASSUME for s in steps):
                continue
            where = "%s job %s" % (name, job_id)
            first = steps[0]
            env = first.get("env") or {}
            run = first.get("run") or ""
            if first.get("name") != MASK_STEP:
                bad.append("%s: the first step is not '%s'" % (where, MASK_STEP))
            elif env.get("AWS_ACCOUNT_ID") != "${{ secrets.AWS_ACCOUNT_ID }}" or "::add-mask::" not in run:
                bad.append("%s: the first step does not mask AWS_ACCOUNT_ID from the secret" % where)
            elif (name, job_id) in STRICT:
                # Nothing exists yet: refusing before the apply costs nothing.
                if "exit 1" not in run:
                    bad.append("%s: a missing secret must stop this job before anything is applied" % where)
            else:
                # The teardown and the sweeper are the net under the runs: a
                # missing secret must not stop them, or what a run made in AWS
                # lives on at the maintainer's cost. They go on and are red at
                # the end, with the reason.
                last = steps[-1]
                if "exit 1" in run or first.get("id") != "mask":
                    bad.append("%s: a missing secret must not stop this job's first step (it cleans up); it sets an output and the last step fails the job" % where)
                if "always()" not in str(last.get("if")) or "steps.mask.outputs.bad" not in str(last.get("if")) or "exit 1" not in (last.get("run") or ""):
                    bad.append("%s: the last step must run always(), on steps.mask.outputs.bad, and fail the job" % where)
            for i, s in enumerate(steps):
                if uses_of(s) != UPLOAD:
                    continue
                at = {}
                target = (s.get("with") or {}).get("path") or ""
                for j, b in enumerate(steps[:i]):
                    for verb in ("scrub", "verify"):
                        run = b.get("run") or ""
                        # The step has to name what this upload sends.
                        if "check-account-id.py %s" % verb in run and target and target in run:
                            at[verb] = j
                for verb in ("scrub", "verify"):
                    if verb not in at:
                        bad.append("%s: the upload '%s' is not preceded by check-account-id.py %s" % (where, s.get("name"), verb))
                if len(at) == 2 and at["scrub"] >= at["verify"]:
                    bad.append("%s: before the upload '%s', verify must come after scrub" % (where, s.get("name")))
    for b in bad:
        print("  " + b)
    if bad:
        return 1
    print("every job that assumes a role masks the account number first, and every upload is scrubbed and verified")
    return 0


def main(argv):
    if not argv:
        return selftest() or static()
    if argv[0] == "selftest":
        return selftest()
    if argv[0] == "scrub" and len(argv) > 1:
        return scrub(argv[1:])
    if argv[0] == "verify" and len(argv) > 1:
        return verify(argv[1:])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
