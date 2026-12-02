#!/usr/bin/env bash
# Local MQTT lab only. Uses the existing guard_subscriber.py unchanged.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ ! -x .venv/bin/python ]]; then
  echo 'Missing .venv; install requirements.txt in the project virtual environment.' >&2
  exit 2
fi
exec .venv/bin/python -u - <<'PY'
import csv
import json
import re
import secrets
import subprocess
import sys
import threading
import time
from collections import Counter
from datetime import datetime
from pathlib import Path

try:
    import paho.mqtt.client as mqtt
except ImportError:
    sys.exit('Missing paho-mqtt: install requirements.txt first.')

HOST, PORT = '127.0.0.1', 1883
TOPIC = 'factory/machine1/temperature'
RUN = secrets.token_hex(6)
BASE = 10**12 + secrets.randbelow(10**11) * 10
SEQS = (BASE + 1, BASE + 2, BASE + 3)
OUT = Path('docs/experiments') / ('replay-demo-' + datetime.now().strftime('%Y%m%d-%H%M%S') + '-' + RUN[:4])
OUT.mkdir(parents=True, exist_ok=False)
WAIT, OBSERVE = 8, 3
clients = []
child = None
fatal = None
rows = []
received = []
lock = threading.Lock()
expected = []
acks = []


def credentials():
    running = subprocess.run(['docker', 'compose', 'ps', '--services', '--status', 'running'],
                             capture_output=True, text=True, check=True, timeout=20).stdout.splitlines()
    if set(running) != {'mosquitto', 'sensor', 'monitor'}:
        raise RuntimeError('Expected only mosquitto, sensor and monitor running in the local baseline lab.')
    result = subprocess.run(['docker', 'compose', 'exec', '-T', 'sensor', 'sh', '-c',
                             'printf "%s\\0" "$SENSOR_PW" "$MONITOR_PW"'],
                            capture_output=True, check=True, timeout=20)
    parts = result.stdout.split(b'\0')
    if len(parts) != 3 or parts[-1] or not all(parts[:2]):
        raise RuntimeError('Missing SENSOR_PW or MONITOR_PW in sensor container.')
    return tuple(p.decode('utf-8') for p in parts[:2])


class Connection:
    def __init__(self, user, pw, baseline=False):
        self.conn = threading.Event()
        self.sub = threading.Event()
        self.pub = threading.Event()
        self.lost = threading.Event()
        self.conn_rc = self.sub_rc = self.pub_rc = None
        self.client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2,
                                  client_id='replay-demo-' + secrets.token_hex(8),
                                  protocol=mqtt.MQTTv5, reconnect_on_failure=False)
        self.client.username_pw_set(user, pw)
        self.client.on_connect = self.on_connect
        self.client.on_disconnect = self.on_disconnect
        self.client.on_subscribe = self.on_subscribe
        self.client.on_publish = self.on_publish
        if baseline:
            self.client.on_message = self.on_message
        clients.append(self)

    def on_connect(self, client, userdata, flags, reason_code, properties):
        self.conn_rc = reason_code.value
        self.conn.set()

    def on_disconnect(self, client, userdata, flags, reason_code, properties):
        self.lost.set()

    def on_subscribe(self, client, userdata, mid, reason_codes, properties):
        self.sub_rc = reason_codes[0].value if len(reason_codes) == 1 else None
        self.sub.set()

    def on_publish(self, client, userdata, mid, reason_code, properties):
        self.pub_rc = reason_code.value
        self.pub.set()

    def on_message(self, client, userdata, msg):
        try:
            data = json.loads(msg.payload)
        except (ValueError, UnicodeError):
            return
        if isinstance(data, dict) and data.get('seq') in SEQS:
            with lock:
                received.append((msg.topic, msg.payload.decode('utf-8')))

    def start(self):
        self.client.connect(HOST, PORT, keepalive=15)
        self.client.loop_start()
        if not self.conn.wait(WAIT) or self.conn_rc != 0 or self.lost.is_set():
            raise RuntimeError('MQTT connection not established.')

    def subscribe(self):
        rc, _ = self.client.subscribe(TOPIC, qos=0)
        if rc != mqtt.MQTT_ERR_SUCCESS or not self.sub.wait(WAIT) or self.sub_rc != 0:
            raise RuntimeError('Baseline subscription not established.')

    def publish(self, payload):
        self.pub.clear()
        self.pub_rc = None
        info = self.client.publish(TOPIC, payload, qos=1, retain=False)
        if info.rc != mqtt.MQTT_ERR_SUCCESS or not self.pub.wait(WAIT):
            raise RuntimeError('Missing publisher acknowledgement.')
        acks.append(self.pub_rc)
        if self.pub_rc != 0:
            raise RuntimeError('Expected successful PUBACK (0) with active subscribers.')

    def close(self):
        self.client.disconnect()
        self.client.loop_stop()


def wait_guard():
    deadline = time.monotonic() + WAIT
    while time.monotonic() < deadline:
        if child.poll() is not None:
            raise RuntimeError('Guard exited; inspect guard-stderr.log.')
        if '已訂閱 ' + TOPIC in (OUT / 'guard-stderr.log').read_text(encoding='utf-8'):
            return
        time.sleep(0.1)
    raise RuntimeError('Guard subscription not ready; inspect guard-stderr.log.')


def payload(ts, seq, value):
    return json.dumps({'value': value, 'seq': seq, 'ts': ts}, separators=(',', ':'))


print(f'Replay demo: {RUN}\nEvidence: {OUT}', flush=True)
try:
    sensor_pw, monitor_pw = credentials()
    if not Path('replay/guard_subscriber.py').is_file():
        raise RuntimeError('Missing replay/guard_subscriber.py.')
    baseline = Connection('monitor', monitor_pw, baseline=True)
    baseline.start()
    baseline.subscribe()
    # Run the actual existing guard entry point; feed its password prompt via a
    # private stdin pipe rather than a terminal, argv, log or source change.
    bootstrap = ('import getpass,runpy,sys; '
                 'getpass.getpass=lambda *a,**k: sys.stdin.readline().rstrip("\\n"); '
                 'sys.path.insert(0,"replay"); '
                 'runpy.run_path("replay/guard_subscriber.py",run_name="__main__")')
    with (OUT / 'guard-stdout.csv').open('w') as stdout, (OUT / 'guard-stderr.log').open('w') as stderr:
        child = subprocess.Popen([sys.executable, '-u', '-c', bootstrap], stdin=subprocess.PIPE,
                                 stdout=stdout, stderr=stderr, text=True)
        child.stdin.write(monitor_pw + '\n')
        child.stdin.close()
    wait_guard()
    publisher = Connection('sensor', sensor_pw)
    publisher.start()
    now = int(time.time())
    a = payload(now, SEQS[0], 25.0)
    b = payload(now, SEQS[1], 26.0)
    c = payload(now - 60, SEQS[2], 27.0)
    expected = [('normal A', a, 'Accepted'), ('replay A', a, 'Duplicate'),
                ('normal B', b, 'Accepted'), ('expired C', c, 'Out of Window')]
    print('Both subscribers ready. Publishing four test messages...', flush=True)
    for _, data, _ in expected:
        publisher.publish(data)
        time.sleep(0.25)
    time.sleep(OBSERVE)
    if child.poll() is not None or baseline.lost.is_set() or publisher.lost.is_set():
        raise RuntimeError('A test participant disconnected unexpectedly.')
except KeyboardInterrupt:
    fatal = 'Interrupted by user.'
except Exception as exc:
    fatal = str(exc) if isinstance(exc, RuntimeError) else type(exc).__name__
finally:
    if child is not None:
        if child.poll() is None:
            child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
    for conn in clients:
        conn.close()

with (OUT / 'baseline.log').open('w', encoding='utf-8') as f:
    for topic, data in received:
        f.write(f'{topic} {data}\n')
pattern = re.compile(r'^判定 seq=(\d+) (.+)$')
decisions = []
log = OUT / 'guard-stderr.log'
if log.exists():
    for line in log.read_text(encoding='utf-8', errors='replace').splitlines():
        match = pattern.fullmatch(line)
        if match and int(match[1]) in SEQS:
            decisions.append((int(match[1]), match[2]))
with (OUT / 'decisions.log').open('w', encoding='utf-8') as f:
    for seq, result in decisions:
        f.write(f'判定 seq={seq} {result}\n')
readings = []
raw_csv = OUT / 'guard-stdout.csv'
if raw_csv.exists():
    with raw_csv.open() as f:
        for row in csv.reader(f):
            if len(row) == 3 and row[1].isdigit() and int(row[1]) in SEQS:
                readings.append(tuple(row))
with (OUT / 'readings.csv').open('w', newline='') as f:
    csv.writer(f).writerows(readings)

if not fatal:
    counts = Counter(received)
    # Compare exact per-sequence results and output multiplicities, not just total counts.
    for seq in SEQS:
        cases = [(name, data, result) for name, data, result in expected if json.loads(data)['seq'] == seq]
        wanted_decisions = [result for _, _, result in cases]
        actual_decisions = [result for n, result in decisions if n == seq]
        data = cases[0][1]
        obj = json.loads(data)
        wanted_csv = [(str(obj['ts']), str(seq), str(obj['value']))] if 'Accepted' in wanted_decisions else []
        actual_csv = [r for r in readings if int(r[1]) == seq]
        baseline_ok = counts[(TOPIC, data)] == len(cases)
        guard_ok = actual_decisions == wanted_decisions and Counter(actual_csv) == Counter(wanted_csv)
        # Replayed A is checked as a pair: two baseline receipts, one CSV output.
        for index, (name, _, result) in enumerate(cases):
            actual = actual_decisions[index] if index < len(actual_decisions) else 'MISSING'
            status = 'PASS' if baseline_ok and guard_ok else 'FAIL'
            rows.append((name, seq, result, actual, counts[(TOPIC, data)], len(actual_csv), status))
    if len(received) != 4 or len(decisions) != 4 or len(readings) != 2:
        fatal = 'Unexpected total count in test evidence.'

with (OUT / 'results.csv').open('w', newline='') as f:
    writer = csv.writer(f)
    writer.writerow(['case', 'seq', 'expected_guard', 'actual_guard', 'baseline_count_for_seq', 'csv_count_for_seq', 'status'])
    writer.writerows(rows)
print('\nCASE          EXPECTED        ACTUAL          STATUS')
for name, seq, expected_result, actual, _, _, status in rows:
    print(f'{name:13} {expected_result:15} {actual:15} {status}')
passed = sum(row[-1] == 'PASS' for row in rows)
failed = sum(row[-1] == 'FAIL' for row in rows)
summary = [f'Run: {RUN}', 'Endpoint: 127.0.0.1:1883 (plaintext local lab)',
           f'Completed: {len(rows)}/4', f'PASS={passed} FAIL={failed} ERROR={int(fatal is not None)}',
           f'Baseline received: {len(received)}/4', f'Guard decisions: {len(decisions)}/4',
           f'Guard CSV outputs: {len(readings)}/2', f'Publisher PUBACKs: {acks}',
           f'Observation window: {OBSERVE} seconds after publishing.',
           'Baseline is a fresh independent monitor subscription, not a historical Docker log.',
           'Replay A rows share per-sequence baseline and CSV counts.']
if fatal:
    summary.append('ERROR: ' + fatal)
(OUT / 'summary.txt').write_text('\n'.join(summary) + '\n', encoding='utf-8')
print('\n' + '\n'.join(summary) + f'\nEvidence: {OUT}')
sys.exit(0 if not fatal and passed == 4 else 1)
PY
