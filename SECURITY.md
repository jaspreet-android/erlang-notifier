# Security policy

## Reporting a vulnerability

Please **do not** open a public issue for security problems. Use GitHub's
[private vulnerability reporting](../../security/advisories/new) for this
repository. We aim to acknowledge reports within 3 working days.

## Deployment notes

- Set `API_KEY` whenever the HTTP port is reachable by anything other than
  your own backend. `/v1/tokens` trusts the `user_id` it is given: put it
  behind your authenticated API rather than exposing it to devices directly,
  unless your gateway authenticates and rewrites `user_id`.
- Device tokens are credentials for reaching a user's device. Logs redact
  them to an 8-character prefix; keep database access restricted.
- Mount the FCM service account and the APNs `.p8` key as read-only secrets;
  never bake them into images.
