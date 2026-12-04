#!/usr/bin/env bash
# Run only against the local, isolated MQTT lab (plaintext 1883).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PYTHON=.venv/bin/python
if [[ ! -x "$PYTHON" ]]; then
  echo 'Missing .venv: create it and install requirements.txt first.' >&2
  exit 2
fi
exec "$PYTHON" - <<'PY'
import csv
import json
import subprocess
import sys
import threading
import time
import uuid
from datetime import datetime
from pathlib import Path

try:
    import paho.mqtt.client as mqtt
except ImportError:
    sys.exit('Missing paho-mqtt in .venv; install requirements.txt first.')

HOST, PORT = '127.0.0.1', 1883
USERS = ('sensor', 'monitor', 'controller', 'device')
TOPICS = ('temperature', 'control')
PREFIX = 'factory/machine1/'
WRITE = {'sensor': {'temperature'}, 'monitor': set(),
         'controller': {'control'}, 'device': set()}
READ = {'sensor': set(), 'monitor': {'temperature'},
        'controller': {'temperature'}, 'device': {'control'}}
RUN = uuid.uuid4().hex[:12]
WAIT, OBSERVE = 5, 2
EXPECTED_COUNT = 33
out = Path('docs/experiments') / ('acl-' + datetime.now().strftime('%Y%m%d-%H%M%S') + '-' + RUN[:4])
out.mkdir(parents=True, exist_ok=False)
rows, clients = [], []
lock = threading.Lock()
raw = (out / 'events.jsonl').open('w', encoding='utf-8')


def event(kind, **fields):
    with lock:
        raw.write(json.dumps({'time': time.time(), 'event': kind, **fields}, ensure_ascii=False) + '\n')
        raw.flush()


def record(test, user, topic, expected, actual, status, detail='', topic_filter=''):
    row = dict(test=test, user=user, topic=topic, topic_filter=topic_filter,
               expected=expected, actual=actual, status=status, detail=detail)
    rows.append(row)
    print(f'{status:5} {test:9} {user:10} {topic:12} {topic_filter:24} '
          f'expected={expected:5} actual={actual:7} {detail}', flush=True)


def credentials():
    running = subprocess.run(['docker', 'compose', 'ps', '--services', '--status', 'running'],
                             capture_output=True, text=True, check=True).stdout.splitlines()
    # Do not send test messages into the integrated actuator setup.
    if set(running) != {'mosquitto', 'sensor', 'monitor'}:
        raise RuntimeError('Expected only mosquitto, sensor, monitor running; stop here and check the lab.')
    cmd = 'printf "%s\\0" "$SENSOR_PW" "$MONITOR_PW" "$CONTROLLER_PW" "$DEVICE_PW"'
    proc = subprocess.run(['docker', 'compose', 'exec', '-T', 'sensor', 'sh', '-c', cmd],
                          capture_output=True, check=True)
    parts = proc.stdout.split(b'\0')
    if len(parts) != 5 or parts[-1] != b'' or any(not p for p in parts[:-1]):
        raise RuntimeError('Missing account passwords in sensor container environment.')
    return dict(zip(USERS, (p.decode('utf-8') for p in parts[:-1])))


def rc_value(rc):
    return int(rc.value)


class Connection:
    def __init__(self, label, user=None, pw=None):
        self.label = label
        self.conn_rc = None
        self.sub_rc = None
        self.pub_rc = None
        self.connected = threading.Event()
        self.subscribed = threading.Event()
        self.published = threading.Event()
        self.disconnected = threading.Event()
        self.received = set()
        self.received_lock = threading.Lock()
        self.client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2,
                                  client_id='acl-' + uuid.uuid4().hex[:20],
                                  protocol=mqtt.MQTTv5, reconnect_on_failure=False)
        if user is not None:
            self.client.username_pw_set(user, pw)
        self.client.on_connect = self.on_connect
        self.client.on_disconnect = self.on_disconnect
        self.client.on_subscribe = self.on_subscribe
        self.client.on_publish = self.on_publish
        self.client.on_message = self.on_message
        clients.append(self)

    def on_connect(self, client, userdata, flags, reason_code, properties):
        self.conn_rc = rc_value(reason_code)
        event('CONNACK', client=self.label, rc=self.conn_rc)
        self.connected.set()

    def on_disconnect(self, client, userdata, flags, reason_code, properties):
        event('DISCONNECT', client=self.label, rc=rc_value(reason_code))
        self.disconnected.set()

    def on_subscribe(self, client, userdata, mid, reason_codes, properties):
        self.sub_rc = rc_value(reason_codes[0]) if len(reason_codes) == 1 else None
        event('SUBACK', client=self.label, mid=mid, rc=self.sub_rc)
        self.subscribed.set()

    def on_publish(self, client, userdata, mid, reason_code, properties):
        self.pub_rc = rc_value(reason_code)
        event('PUBACK', client=self.label, mid=mid, rc=self.pub_rc)
        self.published.set()

    def on_message(self, client, userdata, msg):
        try:
            obj = json.loads(msg.payload)
            marker = obj.get('test_id') if isinstance(obj, dict) else None
        except (ValueError, UnicodeError):
            return
        if isinstance(marker, str) and marker.startswith(RUN + '-'):
            with self.received_lock:
                self.received.add((msg.topic, marker))
            event('RECEIVED', client=self.label, topic=msg.topic, test_id=marker)

    def start(self):
        try:
            self.client.connect(HOST, PORT, keepalive=15)
            self.client.loop_start()
            self.connected.wait(WAIT)
        except (OSError, ValueError, RuntimeError) as exc:
            event('connect_error', client=self.label, error=type(exc).__name__)
        return self.conn_rc == 0 and not self.disconnected.is_set()

    def subscribe(self, topic_filter):
        if self.conn_rc != 0 or self.disconnected.is_set():
            return
        result, mid = self.client.subscribe(topic_filter, qos=1)
        event('SUBSCRIBE', client=self.label, topic_filter=topic_filter, mid=mid, rc=int(result))
        if result == mqtt.MQTT_ERR_SUCCESS:
            self.subscribed.wait(WAIT)

    def publish(self, topic, marker):
        if self.conn_rc != 0 or self.disconnected.is_set():
            return None
        self.published.clear()
        self.pub_rc = None
        # No cmd field: deliberately not an executable control command.
        payload = json.dumps({'value': 25.0, 'seq': 990100, 'ts': int(time.time()), 'test_id': marker})
        info = self.client.publish(PREFIX + topic, payload, qos=1, retain=False)
        event('PUBLISH', client=self.label, topic=PREFIX + topic, test_id=marker, mid=info.mid, rc=int(info.rc))
        if info.rc != mqtt.MQTT_ERR_SUCCESS or not self.published.wait(WAIT):
            return None
        return self.pub_rc

    def got(self, topic, marker):
        with self.received_lock:
            return (PREFIX + topic, marker) in self.received

    def close(self):
        try:
            self.client.disconnect()
            self.client.loop_stop()
        finally:
            if self in clients:
                clients.remove(self)


def read_group(test, topic_filter, topics, passwords, publishers, serial):
    subs = {}
    try:
        for user in USERS:
            c = Connection(f'{test}-{serial}-{user}', user, passwords[user])
            subs[user] = c
            if c.start():
                c.subscribe(topic_filter)
        markers, acks = {}, {}
        for topic in topics:
            marker = f'{RUN}-read-{serial}-{topic}'
            markers[topic] = marker
            writer = 'sensor' if topic == 'temperature' else 'controller'
            acks[topic] = publishers[writer].publish(topic, marker)
        # Wait for deliveries after all SUBACKs and PUBACKs; absence is bounded evidence.
        time.sleep(OBSERVE)
        for topic in topics:
            marker = markers[topic]
            positive_control = acks[topic] in (0, 16) and any(
                topic in READ[u] and subs[u].sub_rc in (0, 1, 2) and subs[u].got(topic, marker)
                for u in USERS)
            for user, c in subs.items():
                expect = 'ALLOW' if topic in READ[user] else 'DENY'
                got = c.got(topic, marker)
                detail = f'CONNACK={c.conn_rc}; SUBACK={c.sub_rc}; PUBACK={acks[topic]}; received={got}; positive_control={positive_control}'
                if got:
                    actual = 'ALLOW'
                    status = 'PASS' if expect == actual else 'FAIL'
                elif c.conn_rc != 0 or c.disconnected.is_set() or c.sub_rc not in (0, 1, 2, 135):
                    actual, status = 'UNKNOWN', 'ERROR'
                elif not positive_control:
                    actual, status = 'UNKNOWN', 'ERROR'
                else:
                    actual = 'DENY'
                    status = 'PASS' if expect == actual else 'FAIL'
                record(test, user, topic, expect, actual, status, detail, topic_filter)
    finally:
        for c in subs.values():
            c.close()


fatal = None
try:
    print(f'Local lab: {HOST}:{PORT}; run={RUN}; evidence={out}', flush=True)
    passwords = credentials()
    publishers = {}
    anon = Connection('anonymous')
    anon.start()
    if anon.conn_rc in (134, 135):
        record('AUTH', 'anonymous', '-', 'DENY', 'DENY', 'PASS', f'CONNACK={anon.conn_rc}')
    elif anon.conn_rc == 0:
        record('AUTH', 'anonymous', '-', 'DENY', 'ALLOW', 'FAIL', 'CONNACK=0')
    else:
        record('AUTH', 'anonymous', '-', 'DENY', 'UNKNOWN', 'ERROR', f'CONNACK={anon.conn_rc}')
    anon.close()
    for user in USERS:
        c = Connection('pub-' + user, user, passwords[user])
        publishers[user] = c
        c.start()
        for topic in TOPICS:
            expect = 'ALLOW' if topic in WRITE[user] else 'DENY'
            ack = c.publish(topic, f'{RUN}-pub-{user}-{topic}')
            actual = 'ALLOW' if ack in (0, 16) else 'DENY' if ack == 135 else 'UNKNOWN'
            status = 'ERROR' if actual == 'UNKNOWN' else 'PASS' if actual == expect else 'FAIL'
            record('PUBLISH', user, topic, expect, actual, status, f'CONNACK={c.conn_rc}; PUBACK={ack}')
    for i, topic in enumerate(TOPICS):
        read_group('READ', PREFIX + topic, (topic,), passwords, publishers, i)
    read_group('WILDCARD', 'factory/#', TOPICS, passwords, publishers, 2)
    read_group('WILDCARD', 'factory/+/+', TOPICS, passwords, publishers, 3)
except KeyboardInterrupt:
    fatal = 'Interrupted by user'
except Exception as exc:
    fatal = f'Execution stopped: {type(exc).__name__}'
    if isinstance(exc, RuntimeError):
        fatal += ': ' + str(exc)
finally:
    for c in list(clients):
        c.close()
    raw.close()
    fields = ['test', 'user', 'topic', 'topic_filter', 'expected', 'actual', 'status', 'detail']
    with (out / 'results.csv').open('w', encoding='utf-8', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=fields)
        writer.writeheader()
        writer.writerows(rows)
    counts = {s: sum(r['status'] == s for r in rows) for s in ('PASS', 'FAIL', 'ERROR')}
    summary = [f'Run: {RUN}', f'Endpoint: {HOST}:{PORT} (MQTT v5 / QoS 1, plaintext lab)',
               f'Completed: {len(rows)}/{EXPECTED_COUNT}',
               f'PASS={counts["PASS"]} FAIL={counts["FAIL"]} ERROR={counts["ERROR"]}',
               f'Observation window per subscription group: {OBSERVE} seconds after publishing.',
               'Wildcard checks measure delivery of the two lab topics, not whether a filter is accepted.',
               'Negative delivery results are bounded observations, with a positive recipient control.']
    if fatal:
        summary.append(fatal)
    (out / 'summary.txt').write_text('\n'.join(summary) + '\n', encoding='utf-8')
    print('\n' + '\n'.join(summary) + f'\nEvidence: {out}', flush=True)
    sys.exit(0 if not fatal and len(rows) == EXPECTED_COUNT and counts['PASS'] == EXPECTED_COUNT else 1)
PY
