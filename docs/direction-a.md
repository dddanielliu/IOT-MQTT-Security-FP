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

| Setting | Broker | Controller | What it adds |
|---|---|---|---|
| A0 | `mosquitto.conf`: password + ACL, 1883 plaintext and 8883 TLS | adopts any numeric `value` | baseline |
| A1 | `mosquitto-a1.conf`: 8883 only, `require_certificate true`, `use_identity_as_username true` | same as A0 | **device identity binding**: the MQTT identity is the CN of a CA-signed client certificate, not the username in CONNECT |
| A2 | same as A1 | `VERIFY=sig`: Ed25519 signature check, then the direction C replay check | **message source verification**: only the holder of the sensor's signing key can produce an accepted reading |

Design notes:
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

## 4. Attack Scenarios

The attacker (`services/attacker_a.py`) sends 10 forged readings per scenario on the
temperature topic. Forged values range from 45.0 to 49.5 °C, and every reading has a fresh
`ts` and a new `seq`. The attacker's loot grows from one scenario to the next:

| Scenario | Attacker has | Method |
|---|---|---|
| `pw_only_tls` | sensor password | TLS 8883, no client certificate |
| `pw_only_plain` | sensor password | plaintext 1883 |
| `pw_monitor_cert` | + monitor's cert/key and password (compromised operator workstation) | `username=sensor`, monitor certificate |
| `sensor_cert_unsigned` | + sensor's client cert/key (e.g. copied from a gateway), **not** the signing key | no signature |
| `sensor_cert_bad_sig` | same | random 64-byte signature |
| `sensor_cert_tampered` | same, plus eavesdropping with monitor credentials | real signed reading with `value` and `id` changed and the signature kept |
| `sensor_cert_replay` | same | real signed reading re-sent byte for byte |
| `full_compromise` | + sensor's signing key (the device itself is compromised) | correctly signed forgery: **residual risk** |

Ground truth is written to `a_attack_truth.jsonl` (attacker) and `sensor_truth.jsonl`
(benign). Only `evaluate_a.py` reads these files. The controller logs its own decisions to
`controller_temp_decisions.jsonl`.

## 5. Reproduction

```bash
./scripts/setup-users.sh        # if not done yet
./scripts/gen-certs.sh          # if not done yet
./scripts/gen-client-certs.sh   # client certs + sensor signing key under keys/ (git-ignored)
./scripts/run-direction-a.sh    # about 3 minutes: A0, A1, A2, then restores the default stack
```

Evidence is written to `docs/experiments/direction-a-<timestamp>/`: one summary per setting,
plus the raw JSONL files and the broker log for each setting.

## 6. Results (2026-12-06)

Evidence: `docs/experiments/direction-a-20261206-224533/`

Forged readings **adopted by the controller**, out of 10 per scenario:

| Scenario | A0 | A1 | A2 | Stopped by |
|---|---:|---:|---:|---|
| `pw_only_tls` | 10 | 0 | 0 | A1: TLS handshake fails, certificate required |
| `pw_only_plain` | 10 | 0 | 0 | A1: no 1883 listener (connection refused) |
| `pw_monitor_cert` | 10 | 0 | 0 | A1: identity becomes `monitor`, ACL drops the publish |
| `sensor_cert_unsigned` | 10 | 10 | 0 | A2: `unsigned` |
| `sensor_cert_bad_sig` | 10 | 10 | 0 | A2: `bad_signature` |
| `sensor_cert_tampered` | 10 | 10 | 0 | A2: `bad_signature` |
| `sensor_cert_replay` | 10 | 10 | 0 | A2: `replay_duplicate` (direction C check) |
| `full_compromise` | 10 | 10 | **10** | not stopped: residual risk |

| Metric | A0 | A1 | A2 |
|---|---:|---:|---:|
| ASR, all scenarios | 80/80 = 100 % | 50/80 = 62.5 % | 10/80 = 12.5 % |
| ASR, excluding `full_compromise` | 70/70 = 100 % | 40/70 = 57.1 % | **0/70 = 0 %** |
| FPR (benign rejected / delivered) | 0/46 = 0 % | 0/47 = 0 % | 0/47 = 0 % |

In each setting, one benign reading was not delivered. It was in flight when the script
stopped the sensor and the controller together, so it is not a rejection.

Regression on the same branch after these changes: `run-direction-b.sh` reproduced its
results (GUARD off ASR 40/42, GUARD on ASR 5/42, FPR 0/14), and `smoke-test.sh` passed 5/5.

## 7. Limitations and Residual Risk

- **Full device compromise is not covered.** An attacker holding the sensor's signing key
  produces readings that every check accepts. Mitigations that would help: a hardware key
  store (TPM or secure element) so the key cannot be copied; plausibility checks on
  readings, like direction B does for commands; and behaviour checks such as rate or two
  interleaved `seq` streams. The behaviour checks (A3) are not implemented.
- **A1 relies on the client certificate alone.** With `use_identity_as_username`, the broker
  does not check the password on 8883. The password is still sent but no longer matters.
- **No certificate revocation.** No CRL is configured, so a stolen client certificate stays
  valid until it expires (825 days) unless the CA is replaced.
- **Keys are plain files** under `keys/`, readable inside the containers that mount them.
- **Only the temperature path is signed.** Control commands (controller → device) are not
  signed. Direction B checks their content but not their origin.
- **The replay nonces are kept in memory**, which is the same limitation as in direction C.
  After a controller restart, a signed reading less than 30 s old could be accepted again.
- **Negative results are bounded observations.** `not_delivered` means the controller did
  not see the message before the run ended.
- **Signature cost was not measured.** No latency figures for A2 are reported.
- `scripts/acl-test.sh` and `scripts/replay-demo.sh` expect only mosquitto, sensor and
  monitor running and use 1883. They do not run against the direction B/A stack or against A1.
