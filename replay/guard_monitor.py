import json
from replay_guard import checkmessage

payload = '{"value":25.00,"seq":1,"ts":990}'
seen = set()

for now in (1000, 1001):
    message = json.loads(payload)
    timestamp = message["ts"]
    message_id = (timestamp, message["seq"])

    result = checkmessage(timestamp, message_id, now, seen)
    print("接收時間", now, "訊息識別值", message_id, "判定", result)