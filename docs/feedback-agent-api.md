# Agent feedback API

Feedback is persisted in Vercel KV / Upstash Redis for 90 days, then delivered
to Brevo as the existing human notification email. Redis is the source of truth;
Brevo remains a notification channel.

## Deployment configuration

Configure these Vercel environment variables before deploying:

```text
KV_REST_API_URL=https://…upstash.io
KV_REST_API_TOKEN=…
FEEDBACK_AGENT_TOKEN=<long, separate random secret>
```

`BREVO_API_KEY`, `BREVO_SENDER_EMAIL`, `BREVO_SENDER_NAME` and `NOTIFY_EMAIL`
remain as they are. The feedback endpoint fails closed
if KV is unavailable: it does not send an email that the agent cannot retrieve.
Once feedback is accepted, a transient Brevo failure is recorded as
`notificationStatus: "failed"` rather than asking the app to retry and duplicate
the feedback record.

`FEEDBACK_SHARED_TOKEN` is required and must be the value the app ships, see
`docs/security-cleanup-2026-12-08.md`.

## Limits

| Who | Limit |
|---|---|
| One installation | 5 per 15 minutes |
| One address (IPv6: one /64) | 10 per 15 minutes and 40 per day |
| Everyone together | 200 per day |

They are checked in this order and stop at the first refusal, so a refused
sender does not use up the shared limit. A refusal is 429 with `Retry-After`.
When the shared limit refuses, the Vercel log says `Shared limit reached`. The
counters hold a short hash of the address, for a day at most.

## Token

Keep `FEEDBACK_AGENT_TOKEN` only in the CLI agent's environment; it is not the
app's public feedback token.

## Agent access

Set the token locally, without committing it:

```sh
export FEEDBACK_AGENT_TOKEN='…'
```

List recent submissions (diagnostics are deliberately omitted):

```sh
curl -sS -H "Authorization: Bearer $FEEDBACK_AGENT_TOKEN" \
  'https://prunr-web.vercel.app/api/agent/feedback?status=new&limit=25'
```

Read one submission including its diagnostics:

```sh
curl -sS -H "Authorization: Bearer $FEEDBACK_AGENT_TOKEN" \
  'https://prunr-web.vercel.app/api/agent/feedback/<id>'
```

Triage it:

```sh
curl -sS -X PATCH \
  -H "Authorization: Bearer $FEEDBACK_AGENT_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"status":"in_progress","labels":["scan","performance"],"agentSummary":"Reproduce after wake."}' \
  'https://prunr-web.vercel.app/api/agent/feedback/<id>'
```

Statuses are `new`, `in_progress`, `resolved`, and `ignored`. Labels, an agent
summary, and status are the only mutable fields.
