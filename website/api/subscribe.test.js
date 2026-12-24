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

// --- rate limit (Redis REST mock) ---
function installRedisMock({ down = false, hang = false } = {}) {
  const counts = new Map();
  const ttls = new Map();
  const commands = [];
  const realFetch = global.fetch;
  global.fetch = async (url, options = {}) => {
    if (url !== "https://kv.example.test") return realFetch(url, options);
    if (down) throw new Error("connect refused");
    if (hang) return new Promise(() => {});
    const [cmd, key, ...args] = JSON.parse(options.body);
    commands.push([cmd, key]);
    let result = null;
    if (cmd === "SET") { if (!counts.has(key)) { counts.set(key, 0); ttls.set(key, args[2]); result = "OK"; } }
    if (cmd === "INCR") { counts.set(key, (counts.get(key) || 0) + 1); result = counts.get(key); }
    if (cmd === "TTL") result = ttls.get(key) ?? -1;
    return { ok: true, status: 200, json: async () => ({ result }) };
  };
  process.env.KV_REST_API_URL = "https://kv.example.test";
  process.env.KV_REST_API_TOKEN = "kv-token";
  return {
    counts, commands,
    restore() {
      global.fetch = realFetch;
      delete process.env.KV_REST_API_URL;
      delete process.env.KV_REST_API_TOKEN;
    },
  };
}

async function subscribeFrom(ip, email) {
  brevoCalls.length = 0;
  const res = response();
  await subscribeHandler({ method: "POST", headers: { "x-forwarded-for": ip }, body: { email } }, res);
  return res;
}

test("subscribe rate limits one email after 3 attempts with Retry-After", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 3; i++) assert.equal((await subscribeFrom("1.2.3.4", "a@example.test")).statusCode, 200);
    const res = await subscribeFrom("1.2.3.4", "a@example.test");
    assert.equal(res.statusCode, 429);
    assert.equal(res.headers["Retry-After"], "3600");
    assert.equal(brevoCalls.length, 0);
    assert.equal((await subscribeFrom("1.2.3.5", "b@example.test")).statusCode, 200);
  } finally { redis.restore(); }
});

test("subscribe rate limits one IP after 10 attempts across emails", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 10; i++) assert.equal((await subscribeFrom("9.9.9.9", `u${i}@example.test`)).statusCode, 200);
    assert.equal((await subscribeFrom("9.9.9.9", "u99@example.test")).statusCode, 429);
    assert.equal((await subscribeFrom("8.8.8.8", "u99@example.test")).statusCode, 200);
  } finally { redis.restore(); }
});

test("subscribe rate limit keys never contain raw IPs or emails", async () => {
  const redis = installRedisMock();
  try {
    await subscribeFrom("7.7.7.7", "secret@example.test");
    assert.ok(redis.commands.length > 0);
    for (const [, key] of redis.commands) {
      assert.equal(key.includes("7.7.7.7"), false);
      assert.equal(key.includes("secret"), false);
    }
  } finally { redis.restore(); }
});

test("subscribe fails open when the rate limit store is down or unconfigured", async () => {
  const redis = installRedisMock({ down: true });
  try {
    assert.equal((await subscribeFrom("1.1.1.1", "down@example.test")).statusCode, 200);
  } finally { redis.restore(); }
  assert.equal((await subscribeFrom("1.1.1.1", "unconfigured@example.test")).statusCode, 200);
});

test("blocked requests do not consume the global signup budget", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 30; i++) await subscribeFrom("6.6.6.6", `spam${i}@example.test`);
    assert.equal(redis.counts.get("subscribe:rate:global"), 10);
  } finally { redis.restore(); }
});

test("IPv6 clients are limited per /64 prefix", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 10; i++) assert.equal((await subscribeFrom(`2001:db8:1:2::${i + 1}`, `v6${i}@example.test`)).statusCode, 200);
    assert.equal((await subscribeFrom("2001:0db8:0001:0002:ffff::9", "v6x@example.test")).statusCode, 429);
    assert.equal((await subscribeFrom("2001:db8:1:3::1", "v6y@example.test")).statusCode, 200);
  } finally { redis.restore(); }
});

test("subscribe fails open when the rate limit store hangs", async () => {
  const redis = installRedisMock({ hang: true });
  try {
    const started = Date.now();
    assert.equal((await subscribeFrom("3.3.3.3", "slow@example.test")).statusCode, 200);
    assert.ok(Date.now() - started < 4000);
  } finally { redis.restore(); }
});

test("invalid emails are rejected before touching the rate limit store", async () => {
  const redis = installRedisMock();
  try {
    assert.equal((await subscribeFrom("2.2.2.2", "nope")).statusCode, 400);
    assert.equal(redis.commands.length, 0);
  } finally { redis.restore(); }
});

// --- sign-up outcomes, against a small Brevo stand-in that remembers contacts ---
const CONTACTS_URL = "https://api.brevo.com/v3/contacts";
const MAIL_URL = "https://api.brevo.com/v3/smtp/email";
const LIST = 6;
const WELCOME_TEMPLATE = 12;

function installBrevo({ contacts = {}, fail = {} } = {}) {
  const lists = new Map(Object.entries(contacts));
  const calls = [];
  const realFetch = global.fetch;
  const saved = process.env.BREVO_WELCOME_TEMPLATE_ID;
  const answer = (status, data = {}) => ({ ok: status < 300, status, json: async () => data });

  global.fetch = async (url, { method = "GET", body, signal } = {}) => {
    const data = body ? JSON.parse(body) : null;
    calls.push({ method, url, body: data, signal });
    const step = url === MAIL_URL ? (data.templateId ? "welcome" : "owner") : method === "GET" ? "lookup" : url === CONTACTS_URL ? "create" : "add";
    if (fail[step] === "network") throw new TypeError("fetch failed");
    if (fail[step]) return answer(fail[step], { code: "stubbed", message: "stubbed failure" });
    if (step === "welcome" || step === "owner") return answer(201);
    if (step === "create") {
      if (lists.has(data.email) && !data.updateEnabled) return answer(400, { code: "duplicate_parameter", message: "Unable to create contact" });
      lists.set(data.email, { listIds: [...new Set([...(lists.get(data.email)?.listIds || []), ...data.listIds])] });
      return answer(201, { id: 1 });
    }
    if (step === "lookup") {
      const contact = lists.get(decodeURIComponent(new URL(url).pathname.split("/").pop()));
      return contact ? answer(200, contact) : answer(404, { code: "document_not_found" });
    }
    assert.equal(url, `${CONTACTS_URL}/lists/${LIST}/contacts/add`);
    for (const email of data.emails) lists.get(email).listIds.push(LIST);
    return answer(201, { contacts: { success: data.emails, failure: [] } });
  };
  process.env.BREVO_WELCOME_TEMPLATE_ID = String(WELCOME_TEMPLATE);

  return {
    calls, lists,
    welcomeMails: () => calls.filter((call) => call.body?.templateId),
    ownerMails: () => calls.filter((call) => call.body?.subject),
    restore() {
      global.fetch = realFetch;
      if (saved === undefined) delete process.env.BREVO_WELCOME_TEMPLATE_ID;
      else process.env.BREVO_WELCOME_TEMPLATE_ID = saved;
    },
  };
}

async function withBrevo(options, run) {
  const brevo = installBrevo(options);
  const originalError = console.error;
  console.error = () => {};
  try { await run(brevo); } finally { console.error = originalError; brevo.restore(); }
}

test("a new sign-up is put on the list, gets the welcome mail, and the owner hears about it", async () => {
  await withBrevo({}, async (brevo) => {
    const res = await subscribe({ email: "  New@Example.test " });
    assert.equal(res.statusCode, 200);
    assert.deepEqual(res.body, { ok: true, duplicate: false });

    assert.equal(brevo.calls[0].url, CONTACTS_URL);
    assert.equal(brevo.calls[0].method, "POST");
    assert.equal(brevo.calls[0].body.email, "new@example.test");
    assert.deepEqual(brevo.calls[0].body.listIds, [LIST]);

    assert.equal(brevo.welcomeMails().length, 1);
    const welcome = brevo.welcomeMails()[0].body;
    assert.deepEqual(welcome.to, [{ email: "new@example.test" }]);
    assert.equal(welcome.templateId, WELCOME_TEMPLATE);
    assert.deepEqual(welcome.params, { DOWNLOAD_URL: "https://merlinkraemer.github.io/prunr/download.html" });

    assert.equal(brevo.ownerMails().length, 1);
    assert.match(brevo.ownerMails()[0].body.textContent, /Welcome mail: sent/);
  });
});

test("signing up twice answers 409 and neither mails nor counts again", async () => {
  await withBrevo({}, async (brevo) => {
    assert.equal((await subscribe({ email: "twice@example.test" })).statusCode, 200);
    const again = await subscribe({ email: "twice@example.test" });
    assert.equal(again.statusCode, 409);
    assert.deepEqual(again.body, { ok: true, duplicate: true });
    assert.equal(brevo.welcomeMails().length, 1);
    assert.equal(brevo.ownerMails().length, 1);
  });
});

test("a contact known from another list still gets on the Prunr list", async () => {
  await withBrevo({ contacts: { "a+b@example.test": { listIds: [2] } } }, async (brevo) => {
    const res = await subscribe({ email: "a+b@example.test" });
    assert.equal(res.statusCode, 200);
    assert.deepEqual(res.body, { ok: true, duplicate: false });
    assert.deepEqual(brevo.lists.get("a+b@example.test").listIds, [2, LIST]);
    assert.equal(brevo.welcomeMails().length, 1);
    assert.equal(brevo.ownerMails().length, 1);
  });
});

test("someone who unsubscribed from the list is not put back by a sign-up anyone could send", async () => {
  await withBrevo({ contacts: { "left@example.test": { listIds: [], listUnsubscribed: [LIST] } } }, async (brevo) => {
    assert.equal((await subscribe({ email: "left@example.test" })).statusCode, 409);
    assert.deepEqual(brevo.lists.get("left@example.test").listIds, []);
    assert.equal(brevo.welcomeMails().length + brevo.ownerMails().length, 0);
  });
});

test("a Brevo failure is never reported as a sign-up", async () => {
  const known = { "known@example.test": { listIds: [2] } };
  for (const fail of [{ create: 400 }, { create: 401 }, { create: 500 }, { create: "network" }, { lookup: 500 }, { add: 400 }, { add: "network" }]) {
    await withBrevo({ contacts: known, fail }, async (brevo) => {
      const res = await subscribe({ email: "known@example.test" });
      assert.equal(res.statusCode, 502, JSON.stringify(fail));
      assert.ok(res.body.error);
      assert.equal(res.body.ok, undefined);
      assert.equal(brevo.welcomeMails().length + brevo.ownerMails().length, 0, JSON.stringify(fail));
    });
  }
});

test("a lost welcome mail keeps the sign-up and is named in the owner mail", async () => {
  await withBrevo({ fail: { welcome: 500 } }, async (brevo) => {
    assert.equal((await subscribe({ email: "nomail@example.test" })).statusCode, 200);
    assert.match(brevo.ownerMails()[0].body.textContent, /Welcome mail: FAILED/);
  });
  await withBrevo({}, async (brevo) => {
    delete process.env.BREVO_WELCOME_TEMPLATE_ID;
    assert.equal((await subscribe({ email: "off@example.test" })).statusCode, 200);
    assert.equal(brevo.welcomeMails().length, 0);
    assert.match(brevo.ownerMails()[0].body.textContent, /Welcome mail: off/);
  });
});

test("a failed owner mail does not turn a sign-up into an error", async () => {
  await withBrevo({ fail: { owner: 500 } }, async (brevo) => {
    assert.equal((await subscribe({ email: "owner@example.test" })).statusCode, 200);
    assert.equal(brevo.welcomeMails().length, 1);
  });
});

test("every Brevo call gives up before the page does", async () => {
  await withBrevo({ contacts: { "slow@example.test": { listIds: [2] } } }, async (brevo) => {
    await subscribe({ email: "slow@example.test" });
    assert.equal(brevo.calls.length, 5);
    for (const { url, signal } of brevo.calls) assert.ok(signal instanceof AbortSignal, `${url} has no time limit`);
  });
});
