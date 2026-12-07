#!/usr/bin/env bash
# Direction A: per-device identity material.
#   keys/clients/<user>.{crt,key}  client certificate per account, CN = MQTT username,
#                                  signed by the lab CA from gen-certs.sh (used for mTLS).
#   keys/signing/sensor.{key,pub}  Ed25519 key pair. The sensor signs each reading with
#                                  sensor.key; the controller only gets sensor.pub.
# Everything under keys/ is secret and git-ignored. Kept outside mosquitto/config so the
# broker container never sees device private keys.
# Needs gen-certs.sh first. Only bash and Docker (Git Bash or WSL on Windows).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CA_DIR="$ROOT/mosquitto/config/certs"
KEY_DIR="$ROOT/keys"
IMAGE=alpine:3.20

if [[ ! -f "$CA_DIR/ca.crt" || ! -f "$CA_DIR/ca.key" ]]; then
  echo "Missing lab CA. Run ./scripts/gen-certs.sh first."
  exit 1
fi
if [[ -e "$KEY_DIR" ]]; then
  echo "$KEY_DIR already exists. Delete it first if you want to regenerate."
  exit 1
fi
mkdir -p "$KEY_DIR/clients" "$KEY_DIR/signing"

docker run --rm -v "$CA_DIR:/ca:ro" -v "$KEY_DIR:/keys" -w /keys \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" "$IMAGE" sh -c '
  set -eu
  apk add --no-cache -q openssl >/dev/null
  printf "%s\n" "extendedKeyUsage = clientAuth" > /tmp/client.ext

  for user in sensor monitor controller device; do
    openssl req -newkey rsa:2048 -nodes -keyout clients/$user.key \
      -out /tmp/$user.csr -subj "/CN=$user" >/dev/null 2>&1
    openssl x509 -req -in /tmp/$user.csr -CA /ca/ca.crt -CAkey /ca/ca.key \
      -CAcreateserial -CAserial /tmp/ca.srl -days 825 -extfile /tmp/client.ext \
      -out clients/$user.crt >/dev/null 2>&1
  done

  openssl genpkey -algorithm ed25519 -out signing/sensor.key
  openssl pkey -in signing/sensor.key -pubout -out signing/sensor.pub

  # Containers run as root or other uids; the lab trades strict modes for readability here.
  chmod 644 clients/* signing/*
  chown -R "$HOST_UID:$HOST_GID" /keys
'

echo "Written under $KEY_DIR:"
echo "  clients/{sensor,monitor,controller,device}.{crt,key}  (mTLS, CN = username)"
echo "  signing/sensor.key (secret), signing/sensor.pub"
