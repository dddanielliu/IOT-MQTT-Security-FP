"""Benign controller. Logs in as `controller`, reads temperature, publishes control commands.

Simplified logic: fan speed follows the last temperature reading; setpoint stays near 25 C
with small jitter. Every message is recorded in /out/controller_truth.jsonl as benign,
for evaluate.py only. The guard never sees these labels.

Direction A: every temperature reading is checked before it is adopted as last_temp, and
each decision goes to /out/controller_temp_decisions.jsonl for evaluate_a.py.
  VERIFY=off (default): adopt any JSON object with a numeric "value" (settings A0, A1).
  VERIFY=sig:           also require a valid Ed25519 signature from the sensor's key and
                        pass direction C's timestamp + nonce replay check (setting A2).
  BEHAVIOR=on (with VERIFY=sig): also run behavior.BehaviorMonitor on the verified stream:
                        rate, seq continuity, and quarantine (setting A3).
"""
import json
import os
import random
import time
import uuid

from common import TOPIC_CTRL, TOPIC_TEMP, connect

OUT = "/out/controller_truth.jsonl"
TEMP_OUT = "/out/controller_temp_decisions.jsonl"
INTERVAL_S = 5.0
VERIFY = os.environ.get("VERIFY", "off")
BEHAVIOR = os.environ.get("BEHAVIOR", "off") == "on" and VERIFY == "sig"

last_temp = 25.0
seq = 0

if VERIFY == "sig":
    from replay_guard import checkmessage  # direction C, mounted read-only from replay/
    from signing import load_public, verify
    SENSOR_PUB = load_public(os.environ.get("SENSOR_PUBKEY", "/keys/sensor.pub"))
    seen = set()  # replay nonces (ts, seq), as in direction C
if BEHAVIOR:
    from behavior import BehaviorMonitor
    behavior = BehaviorMonitor()


def check_temp(raw):
    """Return (adopted, reason, msg, quarantine_started)."""
    try:
        msg = json.loads(raw)
    except ValueError:
        return False, "malformed_json", None, False
    if not isinstance(msg, dict):
        return False, "not_an_object", None, False
    value = msg.get("value")
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False, "bad_value", msg, False
    if VERIFY != "sig":
        return True, "no_verify", msg, False

    ok, reason = verify(msg, SENSOR_PUB)
    if not ok:
        return False, reason, msg, False
    ts, nonce_seq = msg["ts"], msg["seq"]
    if type(ts) is not int or type(nonce_seq) is not int:
        return False, "bad_ts_seq", msg, False
    result = checkmessage(ts, (ts, nonce_seq), int(time.time()), seen)
    if result != "Accepted":
        return False, "replay_" + result.lower().replace(" ", "_"), msg, False
    if not BEHAVIOR:
        return True, "verified", msg, False

    ok, reason, quarantine_started = behavior.check(nonce_seq)
    if not ok:
        return False, "behavior_" + reason, msg, quarantine_started
    return True, "verified", msg, False


def on_temp(client, userdata, message):
    global last_temp
    raw = message.payload.decode("utf-8", "replace")
    adopted, reason, msg, quarantine_started = check_temp(raw)
    if adopted:
        last_temp = float(msg["value"])
    entry = {"t": time.time(), "id": msg.get("id") if isinstance(msg, dict) else None,
             "raw": raw[:400], "decision": "adopted" if adopted else "rejected",
             "reason": reason, "verify": VERIFY, "behavior": "on" if BEHAVIOR else "off",
             "quarantine_started": quarantine_started}
    with open(TEMP_OUT, "a") as f:
        f.write(json.dumps(entry) + "\n")


def publish(client, cmd, value):
    global seq
    seq += 1
    msg_id = f"benign-{uuid.uuid4().hex[:12]}"
    payload = json.dumps({"id": msg_id, "cmd": cmd, "value": value, "seq": seq, "ts": int(time.time())})
    client.publish(TOPIC_CTRL, payload, qos=1)
    with open(OUT, "a") as f:
        f.write(json.dumps({"id": msg_id, "label": "benign", "scenario": "normal", "raw": payload}) + "\n")


def main():
    client = connect("controller", "controller", os.environ["CONTROLLER_PW"])
    client.on_connect = lambda c, u, flags, rc, props: c.subscribe(TOPIC_TEMP, qos=0)
    client.message_callback_add(TOPIC_TEMP, on_temp)
    client.loop_start()
    print("controller up", flush=True)
    # Give the device time to subscribe before the first command, so no early message is lost.
    time.sleep(3)

    while True:
        publish(client, "set_setpoint", round(25.0 + random.uniform(-0.5, 0.5), 2))
        fan = max(0, min(100, round((last_temp - 22.0) * 20)))
        publish(client, "set_fan_pct", fan)
        time.sleep(INTERVAL_S)


if __name__ == "__main__":
    main()
