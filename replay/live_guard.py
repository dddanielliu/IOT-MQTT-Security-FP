import json
import sys
import time

from replay_guard import checkmessage

seen = set()

for line in sys.stdin:
    topic, _, payload = line.strip().partition(" ")
    if topic != "factory/machine1/temperature":
        continue

    message = json.loads(payload)
    timestamp = message["ts"]
    message_id = (timestamp, message["seq"])
    now = int(time.time())

    result = checkmessage(timestamp, message_id, now, seen)
    print("實際回傳值 =", repr(result), file=sys.stderr, flush=True)
    print(message_id, result, file=sys.stderr, flush=True)
    if result == "Accepted":
        print(payload, flush=True)
