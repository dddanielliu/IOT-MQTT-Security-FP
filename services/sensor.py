"""Direction A: legitimate temperature sensor (Python version of scripts/sensor-sim.sh).

Same payload as the shell sensor, {"value","seq","ts"}, plus a unique "id" so evaluate_a.py
can match each reading to the controller's decision. If SIGN_KEY points to a key file, every
reading also carries an Ed25519 "sig" (setting A2). Verifiers that do not check it ignore it.

Ground truth: /out/sensor_truth.jsonl (benign). The controller never reads this file.
/out/sensor_state.json holds the device's own counter ({"seq": n}). It stands for the device's
internal memory: only the device_takeover attacker, who owns the device, reads it.
"""
import json
import os
import random
import time
import uuid

from common import TOPIC_TEMP, connect

OUT = "/out/sensor_truth.jsonl"
STATE = "/out/sensor_state.json"
INTERVAL_S = 1.0
SIGN_KEY = os.environ.get("SIGN_KEY")


def main():
    private_key = None
    if SIGN_KEY:
        from signing import load_private
        private_key = load_private(SIGN_KEY)

    client = connect("sensor", "sensor", os.environ["SENSOR_PW"])
    client.loop_start()
    print(f"sensor up, signing={'on' if private_key else 'off'}", flush=True)

    seq, value = 0, 25.0
    while True:
        seq += 1
        # Same random walk as sensor-sim.sh: small noise around 25 C, clamped to 20-30 C.
        value = round(min(30.0, max(20.0, value + random.uniform(-0.2, 0.2))), 2)
        msg = {"id": f"benign-{uuid.uuid4().hex[:12]}", "value": value, "seq": seq,
               "ts": int(time.time())}
        if private_key:
            from signing import sign
            msg = sign(msg, private_key)
        payload = json.dumps(msg)
        client.publish(TOPIC_TEMP, payload, qos=1)
        with open(OUT, "a") as f:
            f.write(json.dumps({"id": msg["id"], "label": "benign", "scenario": "normal",
                                "raw": payload}) + "\n")
        with open(STATE, "w") as f:
            json.dump({"seq": seq}, f)
        time.sleep(INTERVAL_S)


if __name__ == "__main__":
    main()
