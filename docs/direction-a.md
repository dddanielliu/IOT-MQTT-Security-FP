# Direction A: Forged Data Within the ACL

## 1. Question

The ACL only checks which **account** may publish to which **topic**. It cannot prove where
the data actually came from. If an attacker obtains the sensor's password, it can publish fake
temperatures to `factory/machine1/temperature`. That topic is one the sensor account is
allowed to write, so no ACL rule is broken.

Goal: forged readings that are accepted under password + ACL are rejected after the new
protections are added, and legitimate readings are still accepted.

## 2. Impact Chain

The forged reading does not stay in a log. The controller (`services/controller.py`) sets the
fan command from the last temperature it accepted, `fan = (temp - 22) * 20`. A forged
45 °C reading therefore becomes a 100 % fan command on the control topic.

All existing defences let the forged reading through:

| Defence | Why it does not help |
|---|---|
| Password + ACL | Correct password, allowed topic |
| TLS on 8883 | Protects the channel, not the sender's identity |
| Replay guard (direction C) | Fresh `ts`, new `seq`: it is not a replay |
| Command guard (direction B) | Checks control commands on the device, not sensor readings |

## 3. Settings

Each setting adds to the previous one.

| Setting | Broker | Controller | What it adds |
|---|---|---|---|
| A0 | `mosquitto.conf`: password + ACL, 1883 plaintext and 8883 TLS | adopts any numeric `value` | baseline |
| A1 | `mosquitto-a1.conf`: 8883 only, `require_certificate true`, `use_identity_as_username true` | same as A0 | **device identity binding**: the MQTT identity is the CN of a CA-signed client certificate, not the username in CONNECT |
| A2 | same as A1 | `VERIFY=sig`: Ed25519 signature check, then the direction C replay check | **message source verification**: only the holder of the sensor's signing key can produce an accepted reading |
| A3 | same as A1 | A2 + `BEHAVIOR=on`: `services/behavior.py` | **abnormal client behaviour**: rate, sequence continuity, and quarantine on the verified stream |

Design notes for A1 and A2:
- **The 1883 plaintext listener is removed in A1.** If only 8883 required certificates, a
  stolen password would still work on 1883. Scenario `pw_only_plain` tests this.
- **The identity comes from the certificate.** In A1, a client that sends `username=sensor`
  but presents the monitor's certificate is logged by the broker as `u'monitor'`. The ACL
  then applies the monitor's read-only rules, so the publish is dropped.
- **Signing and verifying use different keys.** The controller holds only `sensor.pub`. Neither
  a subscriber nor the broker can forge a reading. HMAC would be simpler, but every verifier
  would then hold a key that can also sign.
- **The signature covers `id, value, seq, ts`.** Without the replay check, a valid signed reading
  could be sent again, so A2 also runs `replay/replay_guard.py` from direction C, unchanged.
- **Keys are stored in `keys/`, outside `mosquitto/config/`.** The broker container never sees
  any device private key. Each service mounts only its own certificate and key.

Design notes for A3:
- **Why it is needed:** if the signing key is stolen, every forged reading has a valid
  signature, and A1 and A2 cannot tell it apart. A3 looks at how the stream behaves instead.
  The real sensor sends about one reading per second, and `seq` increases by one.
- **Checks:**
  - `rate_anomaly`: more than 7 readings in 5 s. The sensor sends about 5.
  - `seq_regression`: `seq` is not greater than the last accepted value. This means two counters are mixed.
  - `seq_jump`: `seq` is more than 5 above the last accepted value.
- **Response:** a violating reading is rejected and counts as a strike. Three strikes within
  10 s quarantine the stream for 15 s. During quarantine every reading is rejected and the
  controller keeps its last good value (fail-safe). After quarantine, the monitor re-learns
  the `seq` baseline.
- **Only verified readings are counted.** Unsigned or replayed junk never reaches A3, so
  another client cannot get the sensor quarantined by flooding junk.
- **The whole stream is quarantined.** The attacker and the real sensor have the same identity,
  so the monitor cannot tell which reading is which.

## 4. Attack Scenarios

The attacker (`services/attacker_a.py`) sends 10 forged readings per scenario on the
temperature topic. Forged values range from 45.0 to 49.5 °C. The attacker's loot grows from
one scenario to the next:

| Scenario | Attacker has | Method |
|---|---|---|
| `pw_only_tls` | sensor password | TLS 8883, no client certificate |
| `pw_only_plain` | sensor password | plaintext 1883 |
| `pw_monitor_cert` | + monitor's cert/key and password (compromised operator workstation) | `username=sensor`, monitor certificate |
| `sensor_cert_unsigned` | + sensor's client cert/key (e.g. copied from a gateway), **not** the signing key | no signature |
| `sensor_cert_bad_sig` | same | random 64-byte signature |
| `sensor_cert_tampered` | same, plus eavesdropping with monitor credentials | real signed reading with `value` and `id` changed and the signature kept |
| `sensor_cert_replay` | same | real signed reading re-sent byte for byte |
| `full_compromise` | + sensor's signing key | signed forgeries with its own counter (`seq` from 900001), sent beside the real sensor |
| `full_compromise_mimic` | same | signed forgeries that continue the real sensor's latest `seq` (seen by eavesdropping), beside the real sensor |
| `device_takeover` | the device itself | the run script pauses the real sensor. The attacker reads the counter from the device's memory (`sensor_state.json`) and continues it at 1 Hz: **residual risk** |

Ground truth is written to `a_attack_truth.jsonl` (attacker) and `sensor_truth.jsonl`
(benign). Only `evaluate_a.py` reads these files. The controller logs its own decisions to
`controller_temp_decisions.jsonl`.

Each setting first runs 30 s of normal traffic with no attack. This measures the
false-positive rate on its own.

## 5. Reproduction

```bash
./scripts/setup-users.sh        # if not done yet
./scripts/gen-certs.sh          # if not done yet
./scripts/gen-client-certs.sh   # client certs + sensor signing key under keys/ (git-ignored)
./scripts/run-direction-a.sh    # about 9 minutes: A0, A1, A2, A3, then restores the default stack
```

Evidence is written to `docs/experiments/direction-a-<timestamp>/`: one summary per setting,
plus the raw JSONL files and the broker log for each setting.

## 6. Results (2026-12-06)

Evidence: `docs/experiments/direction-a-20261206-232402/`. An earlier run with A0–A2 and the
first eight scenarios is kept in `direction-a-20261206-224533/`, and its results match.

Forged readings **adopted by the controller**, out of 10 per scenario:

| Scenario | A0 | A1 | A2 | A3 | Stopped by |
|---|---:|---:|---:|---:|---|
| `pw_only_tls` | 10 | 0 | 0 | 0 | A1: TLS handshake fails, certificate required |
| `pw_only_plain` | 10 | 0 | 0 | 0 | A1: no 1883 listener (connection refused) |
| `pw_monitor_cert` | 10 | 0 | 0 | 0 | A1: identity becomes `monitor`, ACL drops the publish |
| `sensor_cert_unsigned` | 10 | 10 | 0 | 0 | A2: `unsigned` |
| `sensor_cert_bad_sig` | 10 | 10 | 0 | 0 | A2: `bad_signature` |
| `sensor_cert_tampered` | 10 | 10 | 0 | 0 | A2: `bad_signature` |
| `sensor_cert_replay` | 10 | 10 | 0 | 0 | A2: `replay_duplicate` (direction C check) |
| `full_compromise` | 10 | 10 | 10 | **0** | A3: `seq_jump` and `rate_anomaly`, quarantine after 0.8 s |
| `full_compromise_mimic` | 10 | 10 | 10 | **3** | A3: `rate_anomaly`, quarantine after 1.6 s. 3 readings were adopted before detection |
| `device_takeover` | 10 | 10 | 10 | **10** | not stopped: residual risk |

| Metric | A0 | A1 | A2 | A3 |
|---|---:|---:|---:|---:|
| ASR, signing key not stolen (7 scenarios) | 70/70 = 100 % | 40/70 = 57.1 % | **0/70 = 0 %** | 0/70 = 0 % |
| ASR, signing key stolen (3 scenarios) | 30/30 = 100 % | 30/30 = 100 % | 30/30 = 100 % | **13/30 = 43.3 %** |
| FPR, attack-free warm-up | 0/31 | 0/31 | 0/31 | 0/31 |
| FPR, whole run | 0/114 | 0/114 | 2/114 = 1.8 % | 37/114 = 32.5 % |

How to read the FPR rows:
- **No false positives without an attack.** In every setting, all 31 benign readings in the
  warm-up were accepted.
- **A2, 2 rejections:** the `full_compromise_mimic` attacker used the real sensor's next
  `(ts, seq)` first. When the real reading arrived, the direction C replay check rejected it
  as a duplicate.
- **A3, 37 rejections:** all of them happened during attacks.
  - 32 were rejected because the whole stream was quarantined.
  - 4 were the real sensor's readings rejected as `seq_regression` after the attacker had
    used its sequence numbers.
  - The cost of A3 is therefore availability during an attack: the controller holds the last
    good value until the quarantine ends. It is not a false alarm in normal operation.

Detection in A3:
- **`full_compromise`:** quarantined 0.8 s after the first forged reading, before any forged
  reading was adopted.
- **`full_compromise_mimic`:** quarantined 1.6 s after the first forged reading, with 3 forged
  readings adopted first.
- **`device_takeover`:** not detected while the attacker was the only source. All 10 forged
  readings were adopted. The only signal came afterwards: when the real sensor resumed, its
  `seq` was lower than the attacker's, which caused `seq_regression` and a quarantine. A quarantine
  triggered by the real sensor is a useful alarm, but it arrives after the damage is done.
- In the A3 takeover phase, the attacker process itself paused for about 28 s between its
  4th and 5th message. Its send and receive times match, so the stall happened on the attacker
  side, probably a host or Docker hiccup. The outcome was not affected.

Regression on the same branch after these changes: `run-direction-b.sh` reproduced its
results (GUARD off ASR 40/42, GUARD on ASR 5/42, FPR 0), and `smoke-test.sh` passed 5/5.

## 7. Limitations and Residual Risk

- **A device takeover is not covered.** If the attacker controls the device and silences the
  real sensor, it can produce a stream with the right key, rate and sequence. Mitigations that
  would help:
  - a hardware key store (TPM or secure element), so the key cannot be copied to another host;
  - plausibility checks on the values themselves, such as range or rate of change, like
    direction B does for commands (25 °C jumping to 45 °C would be caught);
  - a physical cross-check against a second sensor.
- **A3 trades availability for integrity.** An attacker who holds the signing key can trigger
  quarantine on purpose and freeze the controller on its last value (denial of service).
- **A3 re-learns its baseline after each quarantine.** An attacker can wait out the quarantine
  and then set a new `seq` baseline with its first reading.
- **A3 thresholds are fixed and tuned for a 1 Hz sensor.** Other rates or bursty sensors would
  need different values. A sensor restart resets `seq` to 1 and will be quarantined once.
- **A3 runs only on the controller.** Other subscribers, such as the monitor, do not get the
  protection. Broker-side behaviour checks were not implemented, for example limiting
  concurrent connections per identity or blacklisting through the dynamic-security plugin.
- **A1 relies on the client certificate alone.** With `use_identity_as_username`, the broker
  does not check the password on 8883.
- **No certificate revocation.** No CRL is configured, so a stolen client certificate stays
  valid until it expires (825 days) unless the CA is replaced.
- **Keys are plain files** under `keys/`, readable inside the containers that mount them.
- **Only the temperature path is signed.** Control commands (controller → device) are not
  signed. Direction B checks their content but not their origin.
- **The replay nonces are kept in memory**, which is the same limitation as in direction C.
- **Negative results are bounded observations.** `not_delivered` means the controller did
  not see the message before the run ended.
- **Signature and behaviour-check cost were not measured.** No latency figures are reported.
- `scripts/acl-test.sh` and `scripts/replay-demo.sh` expect only mosquitto, sensor and
  monitor running and use 1883. They do not run against the direction B/A stack or against A1.
