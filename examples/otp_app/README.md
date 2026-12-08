# Example OTP app

Minimal Erlang/OTP application using `{erlang_notifier, "0.2.1"}` from Hex.

## Configure

```bash
cp config/sys.config.example config/sys.config
```

Then edit `config/sys.config` with your `http_port`, `api_key`, and FCM/APNs credentials.
It is git-ignored, so real values stay on your machine. Any OS environment variable
that is set overrides the corresponding `sys.config` value.

## Run

```bash
cd examples/otp_app
rebar3 shell
```

Then send a notification from the Erlang shell:

```erlang
otp_app_example:send_notification(<<"fcm-device-token">>, <<"Hello">>, <<"From OTP app">>).
```

If credentials are not configured, `erlang_notifier` still boots and returns `not_configured` instead of crashing.
