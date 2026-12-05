# MQTT ACL and Replay Protection

## 1. Objective

- Enforce least-privilege access using MQTT ACL.
- Prevent duplicate and expired sensor messages.
- Evaluate the defense through reproducible experiments.

## 2. Environment Setup

Complete the credential setup described in the project README.

```bash
docker compose up -d
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install -r requirements.txt
```

## 3. ACL Evaluation

```bash
bash scripts/acl-test.sh
```

Test coverage:
- Publish permissions: 8 cases
- Subscribe permissions: 8 cases
- Multi-level wildcard: 8 cases
- Single-level wildcard: 8 cases
- Anonymous authentication: 1 case

Verified result: 33 PASS, 0 FAIL, 0 ERROR.

## 4. Replay Protection Evaluation

```bash
bash scripts/replay-demo.sh
```

The replay guard uses a timestamp window of +/-30 seconds
and a message identifier composed of timestamp and sequence number.

| Test case | Baseline | Replay Guard |
|---|---|---|
| Normal A | Received | Accepted |
| Replay A | Received | Duplicate |
| Normal B | Received | Accepted |
| Expired C | Received | Out of Window |

Verified result: 4 PASS, 0 FAIL, 0 ERROR.
Only two valid messages were forwarded as CSV output.

## 5. Experiment Evidence

- docs/experiments/acl-20261202-110226-d519/
- docs/experiments/replay-20261201/
- docs/experiments/replay-demo-20261202-111515-f29a/

### 5.1 Reproduction Results — December 5, 2026

Both automated evaluations were repeated in the local plaintext MQTT laboratory at `127.0.0.1:1883`.

#### ACL Reproduction

Run ID: `949f6502e85a`

| Test category | Cases | PASS | FAIL | ERROR |
|---|---:|---:|---:|---:|
| Publish permissions | 8 | 8 | 0 | 0 |
| Direct read permissions | 8 | 8 | 0 | 0 |
| Multi-level wildcard | 8 | 8 | 0 | 0 |
| Single-level wildcard | 8 | 8 | 0 | 0 |
| Anonymous authentication | 1 | 1 | 0 | 0 |
| Total | 33 | 33 | 0 | 0 |

Evidence: `docs/experiments/acl-20261205-150411-949f/`

#### Replay Protection Reproduction

Run ID: `c1669c49d29f`

| Metric | Result |
|---|---|
| Test cases passed | 4/4 |
| Baseline messages received | 4/4 |
| Expected guard decisions | 4/4 |
| Expected CSV outputs | 2/2 |
| Publisher PUBACKs | 0, 0, 0, 0 |
| Failed cases | 0 |
| Execution errors | 0 |

Evidence: `docs/experiments/replay-demo-20261205-150427-c166/`

Both evaluations reproduced the results obtained on December 2, 2026. These results apply to the tested local plaintext environment and are separate from the team's integrated TLS evaluation.

## 6. Limitations

- Replay protection operates at the subscriber application layer.
- Replay identifiers are stored in memory without eviction.
- Restarting the guard clears its replay history.
- Message integrity verification is not implemented.
- Experiments use the local plaintext MQTT listener on port 1883.
- Negative delivery results are bounded by the observation window.
- Integration with the team's TLS implementation remains unverified.
