import assert from "node:assert/strict";
import test from "node:test";

import subscribeHandler from "./subscribe.js";

const brevoCalls = [];

global.fetch = async (url, options = {}) => {
  brevoCalls.push({ url, body: JSON.parse(options.body) });
  return { ok: true, status: 201, json: async () => ({}) };
};

process.env.BREVO_API_KEY = "brevo-key";
process.env.BREVO_SENDER_EMAIL = "sender@example.test";

function response() {
  return {
    headers: {},
    statusCode: null,
    body: null,
    setHeader(name, value) { this.headers[name] = value; },
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; },
    end() { return this; },
  };
}

async function subscribe(body) {
  brevoCalls.length = 0;
  const res = response();
  await subscribeHandler({ method: "POST", headers: {}, body }, res);
  return res;
}

test("subscribe rejects oversized emails quickly instead of backtracking", async () => {
  const started = Date.now();
  const res = await subscribe({ email: "a@" + ".".repeat(60_000) + " " });
  assert.equal(res.statusCode, 400);
  assert.ok(Date.now() - started < 1_000);
  assert.equal(brevoCalls.length, 0);
});

test("subscribe escapes the email in the owner notification html", async () => {
  const res = await subscribe({ email: "<img/src=x/onerror=alert(1)>@example.test" });
  assert.equal(res.statusCode, 200);
  const notification = brevoCalls.find((call) => call.body.subject?.startsWith("Prunr alpha signup"));
  assert.ok(notification);
  assert.equal(notification.body.htmlContent.includes("<img"), false);
  assert.ok(notification.body.htmlContent.includes("&lt;img"));
});

test("subscribe tolerates non-object bodies", async () => {
  for (const body of [null, undefined, 5, [], "not json", "null", true]) {
    const res = await subscribe(body);
    assert.equal(res.statusCode, 400);
  }
});
