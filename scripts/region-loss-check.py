#!/usr/bin/env python3
"""region-loss-check.py result DIR | complete MANIFEST LISTING | copies SECRET HEAD | selftest

Reads what the witness of a region-loss run recorded (ADR 14) and says how
long the platform was gone, what data was lost, and whether the recording can
be believed. It never asks AWS or a cluster: anyone with the run's raw data
gets the same two numbers.

DIR holds:

  ledger.jsonl     one line per marker sent to region one: n, sent, body,
                   acked (null when no answer came), hash (podinfo's answer)
  manifests/*.json one per backup: backup, started, completed, objects
                   (key, size, version_id) of the whole Velero bucket
  listing.json     region two's bucket just after the cut: taken, objects
  recovered.jsonl  one line per marker read back through region two's load
                   balancer: hash, status, body, read, region
  probes.jsonl     one line per request to the public hostname after the cut:
                   at, status, region, cert_serial, body
  run.json         t0, copies_refused, restored_backup, dns_moved,
                   region_one_cert_serial, banner_want, banner_got,
                   clock (pairs of the witness's time and AWS's Date header)

`result` exits 0 when the run is valid and both targets are met, 2 when it is
valid and a target is missed, 1 when it proves nothing. A missed target is a
result to publish; an invalid run is not. `complete` exits 0 when every object
of a backup's manifest is in region two's listing, else 1.

`copies` is asked right after replication is turned on, before the run spends
anything on the rest, since an apply ends green whether or not the copies work.
SECRET is what `aws secretsmanager describe-secret` printed for demo/message,
HEAD what `aws s3api head-object` printed for one object written to region
one's bucket after replication was on. It exits 0 when the secret's replica is
InSync and the object COMPLETED, else 1. Both take a while, so the run asks
again until its deadline.

The certificate is told apart by its serial number, not by its start date: a
CA may set that earlier than the moment it issued the certificate.
"""
import copy
import hashlib
import json
import pathlib
import sys
import tempfile
from datetime import datetime, timedelta, timezone

RTO_TARGET = timedelta(minutes=60)
RPO_TARGET = timedelta(minutes=30)
MARKER_GAP = timedelta(seconds=15)    # three missed turns of a marker every 5 s
CUT_WINDOW = timedelta(seconds=60)    # from T0 to the listing that counts
CLOCK_ERROR = timedelta(seconds=2)    # the Date header has whole seconds
SILENT = 3                            # markers without an answer that prove the cut
IN_A_ROW = 3                          # good answers that end the outage
REGION_TWO = "two"
SECOND_REGION = "us-west-2"


def when(text):
    t = datetime.fromisoformat(text.replace("Z", "+00:00"))
    if t.tzinfo is None:
        raise ValueError(f"a time without a zone: {text}")
    return t


def missing(manifest, listing):
    """The manifest's objects that the listing does not hold, byte count and version included."""
    have = {(o["key"], o["size"], o["version_id"]) for o in listing["objects"]}
    return [o["key"] for o in manifest["objects"] if (o["key"], o["size"], o["version_id"]) not in have]


def copies(secret, head):
    """Why the copies of a second region cannot be relied on yet; empty when they can."""
    bad = []
    states = [r.get("Status") for r in secret.get("ReplicationStatus", []) if r.get("Region") == SECOND_REGION]
    if states != ["InSync"]:
        bad.append(f"secret: its replica in {SECOND_REGION} is {states[0] if states else 'not there'}, not InSync")
    state = head.get("ReplicationStatus")
    if state != "COMPLETED":
        bad.append(f"object: its replication is {state or 'not configured for it'}, not COMPLETED")
    return bad


def judge(run):
    """Returns (problems, result). An empty list of problems makes the result one to publish."""
    bad, meta = [], run["run"]
    ledger = sorted(run["ledger"], key=lambda m: m["n"])
    t0 = when(meta["t0"])
    result = {"t0": meta["t0"]}

    # The witness: its clock, and that it never slept while it mattered.
    if not meta["clock"]:
        bad.append("clock: never compared with AWS's")
    for mine, theirs in meta["clock"]:
        if abs(when(mine) - when(theirs)) > CLOCK_ERROR:
            bad.append(f"clock: {mine} here was {theirs} at AWS")
    if not ledger or [m["n"] for m in ledger] != list(range(1, len(ledger) + 1)):
        return bad + ["ledger: markers are missing or numbered twice"], result
    for a, b in zip(ledger, ledger[1:]):
        gap = when(b["sent"]) - when(a["sent"])
        if gap <= timedelta(0):
            bad.append(f"ledger: marker {b['n']} is not later than marker {a['n']}")
        elif gap > MARKER_GAP and when(a["sent"]) <= t0:
            bad.append(f"ledger: no marker for {gap.total_seconds():.0f} s after marker {a['n']}, so a loss there would not show")
    by_hash = {}
    for m in ledger:
        digest = hashlib.sha1(m["body"].encode(), usedforsecurity=False).hexdigest()
        if m["acked"] and m["hash"] != digest:
            bad.append(f"ledger: marker {m['n']} was acknowledged with another content's hash")
        by_hash[digest] = m
    if len(by_hash) != len(ledger):
        bad.append("ledger: two markers have the same content")

    # The cut: region one answered before it and stopped after it.
    acked = [m for m in ledger if m["acked"]]
    if not acked:
        return bad + ["ledger: region one never acknowledged a marker"], result
    last = acked[-1]
    silent = [m for m in ledger if m["n"] > last["n"] and when(m["sent"]) > t0]
    if len(silent) < SILENT:
        bad.append(f"cut: only {len(silent)} marker(s) without an answer after it, so region one may still be up")
    result["answered_after_cut_s"] = max(0.0, (when(last["acked"]) - t0).total_seconds())

    # The copies: only what region two held just after the cut.
    listing, refused = run["listing"], when(meta["copies_refused"])
    if not t0 <= refused <= when(listing["taken"]) <= t0 + CUT_WINDOW:
        bad.append("copies: the listing was not taken within a minute of the cut, after late copies were refused")
    backups = sorted(run["manifests"], key=lambda b: when(b["started"]))
    complete = [b for b in backups if b["objects"] and when(b["completed"]) <= t0 and not missing(b, listing)]
    restored = next((b for b in backups if b["backup"] == meta["restored_backup"]), None)
    result["backups"], result["backups_complete"] = len(backups), len(complete)
    if restored is None:
        return bad + [f"backup: {meta['restored_backup']} has no manifest"], result
    if restored not in complete:
        bad.append(f"backup: {restored['backup']} was not whole in region two ({len(missing(restored, listing))} object(s) missing)")
    elif restored is not complete[-1]:
        bad.append(f"backup: {restored['backup']} is older than {complete[-1]['backup']}, which was whole too")

    # The data: what came back, and whether anything is missing inside it.
    back = []
    for r in run["recovered"]:
        if r["region"] != REGION_TWO:
            bad.append(f"data: {r['hash']} was read from region {r['region']}")
        elif r["status"] == 200:
            m = by_hash.get(r["hash"])
            if m is None:
                bad.append(f"data: {r['hash']} came back and was never sent")
            elif r["body"] != m["body"]:
                bad.append(f"data: marker {m['n']} came back changed")
            else:
                back.append(m["n"])
    if not back:
        return bad + ["data: no marker came back"], result
    newest = max(back)
    holes = [m["n"] for m in acked if m["n"] < newest and m["n"] not in set(back)]
    if holes:
        bad.append(f"data: {len(holes)} acknowledged marker(s) missing from the middle, first {holes[0]}")
    if complete:
        # Whatever was acknowledged before a backup began is on the volume it copied.
        due = [m["n"] for m in acked if when(m["acked"]) < when(complete[-1]["started"])]
        if due and newest < due[-1]:
            bad.append(f"data: the newest marker is {newest}, and {complete[-1]['backup']} must hold {due[-1]}")
    lost = [m for m in acked if m["n"] > newest]
    rpo = max(timedelta(0), when(last["sent"]) - when(ledger[newest - 1]["sent"])) if lost else timedelta(0)
    result.update(newest_recovered=newest, last_acknowledged=last["n"], acknowledged_lost=len(lost), rpo_s=rpo.total_seconds())

    # The secret, and the order: users are sent over only after the data was read.
    if not meta["banner_want"] or meta["banner_got"] != meta["banner_want"]:
        bad.append("secret: region two does not show the value changed before the cut")
    moved = when(meta["dns_moved"])
    if any(when(r["read"]) > moved for r in run["recovered"]):
        bad.append("order: DNS moved before the markers had been read in region two")

    # The end of the outage, seen from outside.
    streak, end = [], None
    for p in sorted(run["probes"], key=lambda p: when(p["at"])):
        good = (p["status"] == 200 and p["region"] == REGION_TWO and p["cert_serial"]
                and p["cert_serial"] != meta["region_one_cert_serial"] and p["body"] == ledger[newest - 1]["body"])
        streak = streak + [p] if good else []
        if len(streak) == IN_A_ROW:
            end = when(streak[0]["at"])
            break
    if end is None:
        return bad + [f"recovery: never {IN_A_ROW} good answers in a row from the public hostname"], result
    if end < moved:
        bad.append("recovery: region two answered on the public hostname before DNS moved")
    rto = end - t0
    result.update(rto_s=rto.total_seconds(), rto_met=rto <= RTO_TARGET, rpo_met=rpo <= RPO_TARGET)
    return bad, result


def load(directory):
    d = pathlib.Path(directory)

    def lines(name):
        return [json.loads(x) for x in (d / name).read_text(encoding="utf-8").splitlines() if x.strip()]

    return {"run": json.loads((d / "run.json").read_text(encoding="utf-8")),
            "listing": json.loads((d / "listing.json").read_text(encoding="utf-8")),
            "manifests": [json.loads(p.read_text(encoding="utf-8")) for p in sorted((d / "manifests").glob("*.json"))],
            "ledger": lines("ledger.jsonl"), "recovered": lines("recovered.jsonl"), "probes": lines("probes.jsonl")}


def exit_code(bad, result):
    return 1 if bad else 0 if result["rto_met"] and result["rpo_met"] else 2


def report(bad, result):
    print(json.dumps({"valid": not bad, "problems": bad, **result}, indent=2))
    for line in bad:
        print(f"INVALID {line}", file=sys.stderr)
    return exit_code(bad, result)


# --- selftest -----------------------------------------------------------------

START = datetime(2027, 1, 21, 12, 0, 0, tzinfo=timezone.utc)


def at(seconds):
    return (START + timedelta(seconds=seconds)).isoformat().replace("+00:00", "Z")


def planted_run():
    """A run worked out by hand: a marker every 5 s, a backup every 300 s, the cut at 1000 s.

    Markers 1 to 201 are sent at 0, 5 .. 1000 s and answered; 202 to 210 are
    not. The backup of 900 s is not whole in region two; the one of 600 s is.
    A marker is answered 1 s after it is sent, so that backup must hold marker
    120 (sent at 595 s), and it holds 121 (600 s) as well. Lost: 122 to 201,
    80 markers; 1000 - 600 = 400 s. Good answers from 2800 s: 1800 s after the cut.
    """
    ledger = []
    for n in range(1, 211):
        body = f"region-loss selftest {n}"
        answered = n <= 201
        ledger.append({"n": n, "sent": at((n - 1) * 5), "body": body, "acked": at((n - 1) * 5 + 1) if answered else None,
                       "hash": hashlib.sha1(body.encode(), usedforsecurity=False).hexdigest() if answered else None})
    manifests, objects = [], []
    for i, s in enumerate((300, 600, 900)):
        objects = objects + [{"key": f"kopia/demo/p{i}", "size": 100 + i, "version_id": f"v{i}"}]
        manifests.append({"backup": f"b{s}", "started": at(s), "completed": at(s + 20), "objects": objects})
    # Through JSON, so that no object is shared between the manifests and the listing.
    return json.loads(json.dumps({
        "ledger": ledger, "manifests": manifests,
        "listing": {"taken": at(1010), "objects": objects[:2]},
        "recovered": [{"hash": m["hash"], "status": 200, "body": m["body"], "read": at(2700), "region": "two"} for m in ledger[:121]]
        + [{"hash": m["hash"], "status": 404, "body": "", "read": at(2700), "region": "two"} for m in ledger[121:201]],
        "probes": [{"at": at(s), "status": 200 if s >= 2800 else 0, "region": "two" if s >= 2800 else None,
                    "cert_serial": "02" if s >= 2800 else None, "body": ledger[120]["body"] if s >= 2800 else ""} for s in range(1005, 2830, 5)],
        "run": {"t0": at(1000), "copies_refused": at(1005), "restored_backup": "b600", "dns_moved": at(2750),
                "region_one_cert_serial": "01", "banner_want": "changed", "banner_got": "changed", "clock": [[at(0), at(0)], [at(1000), at(999)]]},
    }))


def selftest():
    good = planted_run()
    bad, result = judge(copy.deepcopy(good))
    assert not bad, bad
    want = {"rto_s": 1800.0, "rpo_s": 400.0, "newest_recovered": 121, "last_acknowledged": 201, "acknowledged_lost": 80,
            "backups": 3, "backups_complete": 2, "answered_after_cut_s": 1.0, "rto_met": True, "rpo_met": True}
    assert {k: result[k] for k in want} == want, result
    assert exit_code(bad, result) == 0

    def recovered(run, count):
        for i, r in enumerate(run["recovered"]):
            m = run["ledger"][i]
            r.update(status=200 if i < count else 404, body=m["body"] if i < count else "")
        for p in run["probes"]:
            p["body"] = run["ledger"][count - 1]["body"] if p["status"] == 200 else ""

    def replication_off(run):       # the backup of 900 s, restored although a part of it never crossed
        run["run"]["restored_backup"] = "b900"
        recovered(run, 181)

    def marker_lost(run):           # one file gone from the middle; the newest marker, and so the RPO, is unchanged
        run["recovered"][49].update(status=404, body="")

    def old_copy(run):              # the volume of 300 s comes back under the newer backup's name
        recovered(run, 61)

    def older_backup(run):
        run["run"]["restored_backup"] = "b300"
        recovered(run, 61)

    def probes_flap(run):           # every third answer fails, so never three in a row
        for i, p in enumerate(run["probes"]):
            if i % 3 == 0:
                p["status"] = 503

    cases = [
        ("replication switched off", replication_off, "backup: b900 was not whole"),
        ("a marker lost from the middle", marker_lost, "data: 1 acknowledged marker(s) missing from the middle, first 50"),
        ("an old copy restored", old_copy, "data: the newest marker is 61, and b600 must hold 120"),
        ("an older whole backup restored", older_backup, "backup: b300 is older than b600"),
        ("an object of another size", lambda r: r["listing"]["objects"][0].update(size=1), "backup: b600 was not whole"),
        ("an object of another version", lambda r: r["listing"]["objects"][0].update(version_id="x"), "backup: b600 was not whole"),
        ("a backup with an empty manifest", lambda r: r["manifests"][1].update(objects=[]), "backup: b600 was not whole"),
        ("a backup that ended after the cut", lambda r: r["manifests"][1].update(completed=at(1001)), "backup: b600 was not whole"),
        ("a backup without a manifest", lambda r: r["run"].update(restored_backup="other"), "backup: other has no manifest"),
        ("a marker changed", lambda r: r["recovered"][9].update(body="other"), "data: marker 10 came back changed"),
        ("a marker nobody sent", lambda r: r["recovered"].append(dict(r["recovered"][0], hash="ff")), "data: ff came back and was never sent"),
        ("a marker read in region one", lambda r: r["recovered"][9].update(region="one"), "data: " + good["recovered"][9]["hash"] + " was read from region one"),
        ("nothing came back", lambda r: r.update(recovered=[]), "data: no marker came back"),
        ("the witness slept before the cut", lambda r: r["ledger"].__setitem__(slice(150, None), [dict(m, sent=at(i * 5 + 780), acked=m["acked"] and at(i * 5 + 781)) for i, m in enumerate(r["ledger"][150:])]), "ledger: no marker for 35 s after marker 150"),
        ("a marker left out", lambda r: r["ledger"].pop(100), "ledger: markers are missing"),
        ("two markers at one moment", lambda r: r["ledger"][5].update(sent=at(20)), "ledger: marker 6 is not later"),
        ("a marker acknowledged as another", lambda r: r["ledger"][5].update(hash="00"), "ledger: marker 6 was acknowledged with another"),
        ("two markers with one content", lambda r: r["ledger"][209].update(body=r["ledger"][208]["body"]), "ledger: two markers have the same content"),
        ("region one never answered", lambda r: [m.update(acked=None) for m in r["ledger"]], "ledger: region one never acknowledged"),
        ("region one still answers", lambda r: r.update(ledger=r["ledger"][:203]), "cut: only 2 marker(s) without an answer"),
        ("the listing taken too late", lambda r: r["listing"].update(taken=at(1061)), "copies: the listing"),
        ("the listing taken before copies were refused", lambda r: r["listing"].update(taken=at(1004)), "copies: the listing"),
        ("a clock that is wrong", lambda r: r["run"]["clock"].append([at(500), at(503)]), "clock: "),
        ("a clock nobody checked", lambda r: r["run"].update(clock=[]), "clock: never compared"),
        ("the old secret", lambda r: r["run"].update(banner_got="old"), "secret: "),
        ("a secret nobody read", lambda r: r["run"].update(banner_want="", banner_got=""), "secret: "),
        ("DNS moved before the data was read", lambda r: r["run"].update(dns_moved=at(2699)), "order: DNS moved before"),
        ("an answer before DNS moved", lambda r: r["run"].update(dns_moved=at(2801)), "recovery: region two answered on the public hostname before"),
        ("answers that come and go", probes_flap, "recovery: never 3 good answers"),
        ("answers from region one", lambda r: [p.update(region="one") for p in r["probes"]], "recovery: never 3 good answers"),
        ("region one's certificate", lambda r: r["run"].update(region_one_cert_serial="02"), "recovery: never 3 good answers"),
        ("answers without the newest marker", lambda r: [p.update(body="") for p in r["probes"]], "recovery: never 3 good answers"),
    ]
    for name, plant, reason in cases:
        run = copy.deepcopy(good)
        plant(run)
        bad, result = judge(run)
        assert any(b.startswith(reason) for b in bad), (name, bad)
        assert exit_code(bad, result) == 1, name
        # A lost marker must be caught by the hole check itself: the RPO does not move.
        assert name != "a marker lost from the middle" or (len(bad) == 1 and result["rpo_s"] == 400.0), (name, bad, result)
        print(f"  refused: {name}")

    # Not a fault: an answer that was lost on the way. The marker is on the
    # volume, nobody was told so; it is neither a hole nor a loss.
    run = copy.deepcopy(good)
    run["ledger"][120].update(acked=None, hash=None)
    run["ledger"][60].update(acked=None, hash=None)
    run["recovered"][60].update(status=404, body="")
    bad, result = judge(run)
    assert not bad and result["acknowledged_lost"] == 80, (bad, result)

    # Valid, and a target missed: a result to publish, not an error.
    run = copy.deepcopy(good)
    for p in run["probes"]:
        p["at"] = (when(p["at"]) + timedelta(hours=1)).isoformat()
    bad, result = judge(run)
    assert not bad and result["rto_s"] == 5400.0 and exit_code(bad, result) == 2, (bad, result)

    # The files read back as they were written, and the manifest check alone.
    with tempfile.TemporaryDirectory() as tmp:
        d = pathlib.Path(tmp)
        (d / "manifests").mkdir()
        for m in good["manifests"]:
            (d / "manifests" / f"{m['backup']}.json").write_text(json.dumps(m), encoding="utf-8")
        for name in ("run", "listing"):
            (d / f"{name}.json").write_text(json.dumps(good[name]), encoding="utf-8")
        for name in ("ledger", "recovered", "probes"):
            (d / f"{name}.jsonl").write_text("".join(json.dumps(x) + "\n" for x in good[name]), encoding="utf-8")
        assert judge(load(tmp)) == judge(good)
        assert complete_cmd(d / "manifests" / "b600.json", d / "listing.json") == 0
        assert complete_cmd(d / "manifests" / "b900.json", d / "listing.json") == 1
    def secret(status, region=SECOND_REGION):
        return {"Name": "demo/message", "ReplicationStatus": [{"Region": region, "Status": status}]}

    copied = {"ReplicationStatus": "COMPLETED"}
    assert not copies(secret("InSync"), copied), copies(secret("InSync"), copied)
    broken = [
        ("a secret replica that failed", secret("Failed"), copied, "secret: "),
        ("a secret replica still on its way", secret("InProgress"), copied, "secret: "),
        ("a secret with no replica", {"Name": "demo/message"}, copied, "secret: "),
        ("a secret replicated to another region", secret("InSync", "eu-west-1"), copied, "secret: "),
        ("an object still waiting", secret("InSync"), {"ReplicationStatus": "PENDING"}, "object: "),
        ("an object S3 could not copy", secret("InSync"), {"ReplicationStatus": "FAILED"}, "object: "),
        ("an object no rule covers", secret("InSync"), {}, "object: "),
    ]
    for name, described, head, reason in broken:
        got = copies(described, head)
        assert len(got) == 1 and got[0].startswith(reason), (name, got)
        print(f"  refused: {name}")
    print(f"region-loss-check.py: {len(cases)} planted runs and {len(broken)} states of the copies refused, the good run read as 1800 s and 400 s")
    return 0


def complete_cmd(manifest, listing):
    m, have = (json.loads(pathlib.Path(p).read_text(encoding="utf-8")) for p in (manifest, listing))
    gone = missing(m, have)
    if not m["objects"] or gone:
        print(f"{m['backup']}: not whole, {len(gone)} of {len(m['objects'])} object(s) missing{': ' + gone[0] if gone else ''}")
        return 1
    print(f"{m['backup']}: whole, {len(m['objects'])} object(s)")
    return 0


def copies_cmd(secret, head):
    described, stated = (json.loads(pathlib.Path(p).read_text(encoding="utf-8")) for p in (secret, head))
    bad = copies(described, stated)
    for line in bad:
        print(f"NOT READY {line}")
    if not bad:
        print("copies: the secret's replica is InSync and the new object was copied")
    return 1 if bad else 0


def main(argv):
    if argv == ["selftest"]:
        return selftest()
    if len(argv) == 2 and argv[0] == "result":
        return report(*judge(load(argv[1])))
    if len(argv) == 3 and argv[0] == "complete":
        return complete_cmd(argv[1], argv[2])
    if len(argv) == 3 and argv[0] == "copies":
        return copies_cmd(argv[1], argv[2])
    print(__doc__, file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
