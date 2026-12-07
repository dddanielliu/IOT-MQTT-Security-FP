"""Shared MQTT helpers: every client connects over TLS (8883) with its own account."""
import os

import paho.mqtt.client as mqtt

BROKER = os.environ.get("BROKER", "mosquitto")
PORT = int(os.environ.get("BROKER_PORT", "8883"))
CA_FILE = os.environ.get("CA_FILE", "/certs/ca.crt")
# Direction A: optional client certificate for mutual TLS. Unset -> same behaviour as before.
CLIENT_CERT = os.environ.get("CLIENT_CERT") or None
CLIENT_KEY = os.environ.get("CLIENT_KEY") or None

TOPIC_TEMP = "factory/machine1/temperature"
TOPIC_CTRL = "factory/machine1/control"


def connect(client_id, user, password):
    """Connect over TLS, trusting only the lab CA. Returns a connected client (not looping yet).

    If CLIENT_CERT and CLIENT_KEY are set, the client also presents that certificate.
    A broker that does not ask for one (direction A setting A0) ignores it.
    """
    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=client_id)
    client.username_pw_set(user, password)
    client.tls_set(ca_certs=CA_FILE, certfile=CLIENT_CERT, keyfile=CLIENT_KEY)
    client.connect(BROKER, PORT, keepalive=30)
    return client
