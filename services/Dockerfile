FROM python:3.12-slim

# Pinned client libraries. paho-mqtt for every service; cryptography for direction A signatures.
RUN pip install --no-cache-dir paho-mqtt==2.1.0 cryptography==43.0.3

WORKDIR /app
COPY . /app
