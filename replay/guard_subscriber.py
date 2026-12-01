import json
import sys
import time
from getpass import getpass

import paho.mqtt.client as mqtt
from replay_guard import checkmessage

TOPIC = "factory/machine1/temperature"
seen = set()


def on_connect(client, userdata, flags, reason_code, properties):
    if reason_code.is_failure:
        print(f"連線失敗：{reason_code}", file=sys.stderr)
        client.disconnect()
        return

    client.subscribe(TOPIC)


def on_subscribe(client, userdata, mid, reason_codes, properties):
    if any(code.is_failure for code in reason_codes):
        print("訂閱被拒絕", file=sys.stderr)
        client.disconnect()
        return

    print(f"已訂閱 {TOPIC}", file=sys.stderr)


def on_message(client, userdata, msg):
    try:
        data = json.loads(msg.payload)
        ts, seq, value = data["ts"], data["seq"], data["value"]
        if type(ts) is not int or type(seq) is not int:
            raise ValueError("ts、seq 必須是整數")
        if type(value) not in (int, float):
            raise ValueError("value 必須是數字")
    except (ValueError, TypeError, KeyError) as error:
        print(f"略過格式錯誤的訊息：{error}", file=sys.stderr)
        return

    result = checkmessage(ts, (ts, seq), int(time.time()), seen)
    print(f"判定 seq={seq} {result}", file=sys.stderr)

    if result == "Accepted":
        print(f"{ts},{seq},{value}", flush=True)


client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)
client.username_pw_set("monitor", getpass("monitor 密碼："))
client.on_connect = on_connect
client.on_subscribe = on_subscribe
client.on_message = on_message

client.connect("127.0.0.1", 1883)
client.loop_forever()