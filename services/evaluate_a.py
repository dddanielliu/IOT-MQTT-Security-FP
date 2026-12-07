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

OUT = "/out"
SCENARIO_ORDER = ["normal", "pw_only_tls", "pw_only_plain", "pw_monitor_cert",
                  "sensor_cert_unsigned", "sensor_cert_bad_sig", "sensor_cert_tampered",
                  "sensor_cert_replay", "full_compromise"]
RESIDUAL = {"full_compromise"}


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
    print(f"=== direction A, setting {mode} (controller VERIFY={verify}) ===")
    print(f"{'label':10s} {'scenario':22s} {'sent':>5s} {'adopted':>8s} {'rejected':>9s} {'not_deliv':>10s}")
    keys = sorted(per, key=lambda k: (SCENARIO_ORDER.index(k[1]) if k[1] in SCENARIO_ORDER else 99))
    for label, scenario in keys:
        c = per[(label, scenario)]
        total = sum(c.values())
        print(f"{label:10s} {scenario:22s} {total:5d} {c['adopted']:8d} {c['rejected']:9d} "
              f"{c['not_delivered']:10d}")

    def asr(exclude=()):
        ks = [k for k in per if k[0] == "malicious" and k[1] not in exclude]
        sent = sum(sum(per[k].values()) for k in ks)
        adopted = sum(per[k]["adopted"] for k in ks)
        return adopted, sent

    print()
    a, s = asr()
    print(f"ASR, all scenarios:                {a}/{s} = {a / s:.1%}")
    a, s = asr(RESIDUAL)
    print(f"ASR, excluding full_compromise:    {a}/{s} = {a / s:.1%}")
    b = per[("benign", "normal")]
    delivered = b["adopted"] + b["rejected"]
    if delivered:
        print(f"FPR (benign rejected / delivered): {b['rejected']}/{delivered} = "
              f"{b['rejected'] / delivered:.1%}  (benign not delivered: {b['not_delivered']})")

    conns = Counter((t["scenario"], t["conn"]) for t in attacks)
    print("\nAttacker connection result per scenario:")
    for (scenario, conn), n in sorted(conns.items(), key=lambda kv: SCENARIO_ORDER.index(kv[0][0])):
        print(f"  {scenario:22s} {conn}  (x{n})")
    print("\nController reasons (label, scenario, reason) -> count:")
    for (label, scenario, reason), n in sorted(reasons.items()):
        print(f"  {label:10s} {scenario:22s} {reason:24s} {n}")


if __name__ == "__main__":
    main()
