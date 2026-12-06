#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Publish one notification event to the notifier's RabbitMQ exchange.

    pip install pika
    python3 examples/publish_event.py alice "Hello" "Sent through RabbitMQ"
"""
import json
import sys

import pika

user, title, body = sys.argv[1:4]
event = {
    "type": "notification",
    "user_id": user,
    "notification": {"title": title, "body": body},
    "data": {"source": "example"},
}

conn = pika.BlockingConnection(pika.ConnectionParameters("localhost"))
channel = conn.channel()
channel.basic_publish(
    exchange="notifier",
    routing_key=f"user.{user}",
    body=json.dumps(event),
    properties=pika.BasicProperties(content_type="application/json", delivery_mode=2),
)
conn.close()
print("published", event)
