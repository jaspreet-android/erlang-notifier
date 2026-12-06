-- SPDX-License-Identifier: Apache-2.0
--
-- One row per (user, device token). A user may own many devices; a
-- device that registers both an FCM token and a PushKit token gets two
-- rows, told apart by `provider'.
CREATE TABLE IF NOT EXISTS device_tokens (
    user_id      TEXT        NOT NULL,
    token        TEXT        NOT NULL,
    provider     TEXT        NOT NULL CHECK (provider IN ('fcm', 'apns_voip')),
    platform     TEXT        NOT NULL DEFAULT 'unknown',
    device_id    TEXT,
    app_version  TEXT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_success TIMESTAMPTZ,
    PRIMARY KEY (user_id, token)
);

CREATE INDEX IF NOT EXISTS device_tokens_token_idx ON device_tokens (token);
CREATE INDEX IF NOT EXISTS device_tokens_user_provider_idx ON device_tokens (user_id, provider);
