# Example OTP App

Minimal Erlang/OTP application embedding `erlang_notifier`.

## 1. Navigate to the Example App

From the `erlang-notifier` repository root:

```bash
cd examples/otp_app
```

## 2. Configure the Local Checkout (`_checkouts`)

`examples/otp_app/rebar.config` declares `{erlang_notifier, "0.3.0"}`. Because `0.3.0` is not yet published to Hex, running `rebar3 compile` without a local checkout will fail with:

```text
Package not found in any repo: erlang_notifier 0.3.0
```

Create a Rebar3 `_checkouts` symlink to the parent repository and verify it resolves to the actual repository root:

```bash
mkdir -p _checkouts
ln -sfn ../../.. _checkouts/erlang_notifier

# Verify the symlink points to the real repository
readlink -f _checkouts/erlang_notifier
ls -l _checkouts/erlang_notifier/src/core/notifier_config.erl
```

## 3. Create and Edit the Example Configuration

> **Warning:** If `config/sys.config` already exists in `examples/otp_app`, back it up before overwriting it.

```bash
cp config/sys.config.example config/sys.config
```

Edit `examples/otp_app/config/sys.config` (git-ignored) and set your credentials. Because `rebar3 shell` runs with `examples/otp_app` as its working directory, relative credential paths start from `examples/otp_app/` (for example `"../../secrets/service-account.json"` if your JSON is in the repository root's `secrets/` folder, or use an absolute path):

- `{fcm_service_account_json, "../../secrets/service-account.json"}`
- `{http_port, 8081}` (or another free port)
- `{api_key, <<"replace-with-strong-random-key">>}` (or `<<>>` to disable auth)

## 4. Compile and Start

From `examples/otp_app`:

```bash
rebar3 compile
rebar3 shell
```

`rebar3.config` automatically loads `config/sys.config` and starts `otp_app_example` (along with `erlang_notifier`).

## 5. Test Notification Delivery from the Erlang Shell

Replace `YOUR_FCM_DEVICE_TOKEN` with a real device registration token from your Firebase project:

```erlang
otp_app_example:send_notification(<<"YOUR_FCM_DEVICE_TOKEN">>, <<"Hello">>, <<"From OTP app">>).
```

Expected return value on success (`notifier_dispatch:submit_sync/1` returns `{Target, Outcome}` tuples in `results`):

```erlang
{ok, #{id := <<"...">>,
       results := [{#{provider := fcm, platform := android, token := <<"YOUR_FCM_DEVICE_TOKEN">>}, ok}]}}
```

If `fcm_service_account_json` is unset or empty, `erlang_notifier` boots degraded and `send_notification/3` returns `{ok, #{id := <<"...">>, results := [{Target, {failed, not_configured, fcm_credentials_missing}}]}}` (or `no_project_id`). If `fcm_service_account_json` points to a missing or unreadable file (such as `config/sys.config.example` copied unmodified), `send_notification/3` does not crash the node and instead returns `{ok, #{id := <<"...">>, results := [{Target, {failed, internal_error, {noproc, {gen_server, call, [notifier_fcm_oauth, get_token, 15000]}}}}]}}`.
