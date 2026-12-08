#!/usr/bin/env bash
# Direction A experiment: forged readings on the sensor's own, ACL-allowed topic.
# Runs four settings with the same attack script:
#   A0  password + ACL                           (mosquitto.conf, controller VERIFY=off)
#   A1  + mutual TLS, identity from client cert  (mosquitto-a1.conf, VERIFY=off)
#   A2  + Ed25519 signature + replay check       (mosquitto-a1.conf, VERIFY=sig)
#   A3  + abnormal client behaviour checks       (mosquitto-a1.conf, VERIFY=sig, BEHAVIOR=on)
# Each setting has two attack phases:
#   1. main: eight scenarios plus full_compromise_mimic, with the real sensor running
#   2. takeover: the real sensor is paused (silenced) and the attacker continues its counter
# Evidence: docs/experiments/direction-a-<timestamp>/{A0..A3}/ and summary-*.txt
# Needs: setup-users.sh, gen-certs.sh, gen-client-certs.sh (see README). Only bash and Docker.
# About 9 minutes. Ends by restoring the default stack (base compose file only).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ ! -f .env || ! -f mosquitto/config/certs/ca.crt || ! -f keys/signing/sensor.pub ]]; then
  echo "Run ./scripts/setup-users.sh, ./scripts/gen-certs.sh and ./scripts/gen-client-certs.sh first."
  exit 1
fi

COMPOSE=(docker compose -f docker-compose.yml -f docker-compose.direction-a.yml)
STACK=(mosquitto sensor monitor controller device)
FILES=(sensor_truth.jsonl a_attack_truth.jsonl controller_temp_decisions.jsonl)
EVIDENCE="docs/experiments/direction-a-$(date +%Y%m%d-%H%M%S)"
mkdir -p experiments "$EVIDENCE"

run_mode() {  # run_mode <name> <broker conf> <controller VERIFY> <controller BEHAVIOR>
  local mode=$1
  export MODE=$1 MQTT_CONF=$2 VERIFY=$3 BEHAVIOR=$4
  echo "##### $mode  (broker: $MQTT_CONF, controller VERIFY=$VERIFY BEHAVIOR=$BEHAVIOR)"
  for f in "${FILES[@]}" sensor_state.json; do rm -f "experiments/$f"; done

  "${COMPOSE[@]}" up -d --build --force-recreate "${STACK[@]}" >/dev/null 2>&1
  sleep 30  # attack-free warm-up: measures the false-positive rate with normal traffic only

  ATTACK_SET=main "${COMPOSE[@]}" --profile attack-a run --rm attacker-a
  sleep 20  # longer than the A3 quarantine, so the takeover phase starts from a clean state

  "${COMPOSE[@]}" pause sensor >/dev/null 2>&1
  ATTACK_SET=takeover "${COMPOSE[@]}" --profile attack-a run --rm attacker-a
  "${COMPOSE[@]}" unpause sensor >/dev/null 2>&1
  sleep 3   # let the last readings arrive

  "${COMPOSE[@]}" stop sensor controller >/dev/null 2>&1
  "${COMPOSE[@]}" --profile attack-a run --rm --no-deps --entrypoint python attacker-a evaluate_a.py \
    | tee "$EVIDENCE/summary-$mode.txt"

  mkdir -p "$EVIDENCE/$mode"
  for f in "${FILES[@]}"; do [[ -f "experiments/$f" ]] && cp "experiments/$f" "$EVIDENCE/$mode/"; done
  "${COMPOSE[@]}" logs --no-color mosquitto > "$EVIDENCE/$mode/broker.log" 2>&1 || true
  echo
}

run_mode A0 mosquitto.conf off off
run_mode A1 mosquitto-a1.conf off off
run_mode A2 mosquitto-a1.conf sig off
run_mode A3 mosquitto-a1.conf sig on

echo "Restoring the default stack (base compose file)..."
unset MODE MQTT_CONF VERIFY BEHAVIOR
docker compose up -d --force-recreate "${STACK[@]}" >/dev/null 2>&1
echo "Done. Evidence: $EVIDENCE"
