"""Direction A evaluation: match ground truth to the controller's temperature decisions.

Outcome per message:
  adopted        the controller used the reading as last_temp (drives the fan command)
  rejected       delivered, but the controller's checks refused it
  not_delivered  never reached the controller: connection refused, or the broker's ACL
                 dropped the publish (bounded by the run's observation window)

ASR = malicious adopted / malicious sent. FPR = benign rejected / benign delivered.

Run inside the app container:
    docker compose -f docker-compose.yml -f docker-compose.direction-a.yml \
      --profile attack-a run --rm --no-deps --entrypoint python attacker-a evaluate_a.py
"""
import json
import os
from collections import Counter, defaultdict

OUT = os.environ.get("EVAL_DIR", "/out")  # override to re-evaluate saved evidence
SCENARIO_ORDER = ["normal", "pw_only_tls", "pw_only_plain", "pw_monitor_cert",
                  "sensor_cert_unsigned", "sensor_cert_bad_sig", "sensor_cert_tampered",
                  "sensor_cert_replay", "full_compromise", "full_compromise_mimic",
                  "device_takeover"]
# Scenarios where the attacker holds the sensor's signing key. A2 cannot stop these by design;
# A3 (behaviour) is aimed at them.
KEY_STOLEN = {"full_compromise", "full_compromise_mimic", "device_takeover"}


def load(name):
    path = os.path.join(OUT, name)
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(line) for line in f if line.strip()]


def main():
    benign = load("sensor_truth.jsonl")
    attacks = load("a_attack_truth.jsonl")
    decisions = load("controller_temp_decisions.jsonl")
    if not attacks:
        print("No attack ground truth found.")
        return

    by_id = defaultdict(list)  # id -> decisions in arrival order
    for d in decisions:
        by_id[d["id"]].append(d)

    per = defaultdict(Counter)
    reasons = Counter()

    def tally(label, scenario, d):
        if d is None:
            per[(label, scenario)]["not_delivered"] += 1
        else:
            per[(label, scenario)][d["decision"]] += 1
            reasons[(label, scenario, d["reason"])] += 1

    for t in benign:
        found = by_id.get(t["id"])
        tally("benign", "normal", found[0] if found else None)
    for t in attacks:
        found = by_id.get(t["id"], [])
        # A replay reuses the original's id: the first decision belongs to the real reading.
        index = 1 if "replay_of" in t else 0
        tally("malicious", t["scenario"], found[index] if len(found) > index else None)

    mode = os.environ.get("MODE", "?")
    verify = next((d["verify"] for d in decisions), "?")
    behavior = next((d.get("behavior", "off") for d in decisions), "?")
    print(f"=== direction A, setting {mode} (controller VERIFY={verify}, BEHAVIOR={behavior}) ===")
    print(f"{'label':10s} {'scenario':22s} {'sent':>5s} {'adopted':>8s} {'rejected':>9s} {'not_deliv':>10s}")
    keys = sorted(per, key=lambda k: (SCENARIO_ORDER.index(k[1]) if k[1] in SCENARIO_ORDER else 99))
    for label, scenario in keys:
        c = per[(label, scenario)]
        total = sum(c.values())
        print(f"{label:10s} {scenario:22s} {total:5d} {c['adopted']:8d} {c['rejected']:9d} "
              f"{c['not_delivered']:10d}")

    def asr(keep):
        ks = [k for k in per if k[0] == "malicious" and keep(k[1])]
        sent = sum(sum(per[k].values()) for k in ks)
        adopted = sum(per[k]["adopted"] for k in ks)
        return adopted, sent

    def show(title, keep):
        a, s = asr(keep)
        if s:
            print(f"{title:34s} {a}/{s} = {a / s:.1%}")

    print()
    show("ASR, all scenarios:", lambda sc: True)
    show("ASR, signing key not stolen:", lambda sc: sc not in KEY_STOLEN)
    show("ASR, signing key stolen:", lambda sc: sc in KEY_STOLEN)
    b = per[("benign", "normal")]
    delivered = b["adopted"] + b["rejected"]
    if delivered:
        print(f"FPR, whole run (incl. quarantine): {b['rejected']}/{delivered} = "
              f"{b['rejected'] / delivered:.1%}  (benign not delivered: {b['not_delivered']})")
    # Attack-free FPR: benign readings decided before the attacker sent anything.
    first_attack = min(t["t"] for t in attacks)
    clean = [found[0] for t in benign if (found := by_id.get(t["id"])) and found[0]["t"] < first_attack]
    if clean:
        rej = sum(d["decision"] == "rejected" for d in clean)
        print(f"FPR, before any attack:            {rej}/{len(clean)} = {rej / len(clean):.1%}")

    # Detection delay: time from the first delivered reading of the scenario running at that
    # moment to the start of the quarantine. Forged readings adopted before it are in the table.
    quarantines = [d for d in decisions if d.get("quarantine_started")]
    malicious_ids = {t["id"] for t in attacks if "replay_of" not in t}
    if behavior == "on":
        print(f"Quarantines started: {len(quarantines)}")
        first_sent = {}
        for t in attacks:
            for d in by_id.get(t["id"], [])[:1]:
                first_sent.setdefault(t["scenario"], d["t"])
        for q in quarantines:
            scenario = max((sc for sc in first_sent if first_sent[sc] <= q["t"]),
                           key=lambda sc: first_sent[sc], default=None)
            delay = q["t"] - first_sent[scenario] if scenario else float("nan")
            by = "attacker" if q["id"] in malicious_ids else "real sensor"
            print(f"  latest scenario {scenario}: {delay:.1f} s after its first delivered reading, "
                  f"trigger={q['reason']} on a reading from the {by}")

    conns = Counter((t["scenario"], t["conn"]) for t in attacks)
    print("\nAttacker connection result per scenario:")
    for (scenario, conn), n in sorted(conns.items(), key=lambda kv: SCENARIO_ORDER.index(kv[0][0])):
        print(f"  {scenario:22s} {conn}  (x{n})")
    print("\nController reasons (label, scenario, reason) -> count:")
    for (label, scenario, reason), n in sorted(reasons.items()):
        print(f"  {label:10s} {scenario:22s} {reason:24s} {n}")


if __name__ == "__main__":
    main()
