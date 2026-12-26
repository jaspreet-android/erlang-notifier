#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# REST examples. Usage: API_KEY=... ./examples/curl.sh
set -euo pipefail
BASE=${BASE:-http://localhost:8080}
AUTH=(-H "authorization: Bearer ${API_KEY:-}" -H 'content-type: application/json')

# Register an Android device and an iOS device with a PushKit token (TOKEN_STORE=postgres)
curl -fsS "${AUTH[@]}" "$BASE/v1/tokens" \
  -d '{"user_id":"alice","token":"<fcm-token>","platform":"android","device_id":"pixel-1"}'
curl -fsS "${AUTH[@]}" "$BASE/v1/tokens" \
  -d '{"user_id":"alice","token":"<fcm-token-ios>","voip_token":"<pushkit-token>","platform":"ios","device_id":"iphone-1"}'

# Visible notification, wait for per-device results
curl -fsS "${AUTH[@]}" "$BASE/v3/notification?sync=true" -d '{
  "service": "fcm",
  "user_id": "alice",
  "alert": {"title": "New message", "body": "Bob: lunch?", "badge": 1},
  "data": {"conversation_id": "42"}
}'

# Incoming call: PushKit to iOS, high-priority data message to Android
curl -fsS "${AUTH[@]}" "$BASE/v3/notification" -d '{
  "type": "voip",
  "user_id": "alice",
  "collapse_key": "call-123",
  "alert": {"title": "Bob"},
  "data": {"call_id": "call-123", "caller": "Bob", "video": false}
}'

# Without a token store: address devices directly
curl -fsS "${AUTH[@]}" "$BASE/v3/notification?sync=true" -d '{
  "service": "fcm",
  "priority": "normal",
  "tokens": [{"token": "<fcm-token>", "provider": "fcm"}],
  "data": {"sync": "inbox"}
}'
