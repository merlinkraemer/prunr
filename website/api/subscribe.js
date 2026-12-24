// Vercel serverless function — adds an email to a Brevo contact list and sends
// a welcome email with the alpha download link (transactional template).
//
// Brevo note: disable "Authorized IPs" for serverless egress.
// Setup: docs/brevo-welcome-email.md

import { digest, firstRefusal, senderAddress } from "./feedback-store.js";

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const MAX_EMAIL_LENGTH = 254;

// Rate limit: fixed windows in the same Redis (KV_REST_API_*) the feedback
// endpoint uses. Keys hold a truncated sha256 (pseudonymous, short-lived), not the raw IP or email.
// Fails open: if the store is missing, down or slow, signups still go through.
const RATE_WINDOW_SECONDS = 60 * 60;
const RATE_MAX_PER_IP = 10;
const RATE_MAX_PER_EMAIL = 3;
const RATE_GLOBAL_WINDOW_SECONDS = 24 * 60 * 60;
const RATE_MAX_GLOBAL = 500;
const RATE_STORE_TIMEOUT_MS = 1500;

// Together with the rate limit these stay under the 20 s after which the page gives up.
const CONTACT_TIMEOUT_MS = 8_000;
const EMAIL_TIMEOUT_MS = 5_000;

// Returns 0 when allowed, otherwise the Retry-After seconds.
async function checkSignupRateLimit(ip, email) {
  let timer;
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => {
      console.error("Subscribe rate limit store too slow, allowing request.");
      resolve(0);
    }, RATE_STORE_TIMEOUT_MS);
  });
  try {
    return await Promise.race([runSignupRateLimit(ip, email), timeout]);
  } finally {
    clearTimeout(timer);
  }
}

async function runSignupRateLimit(ip, email) {
  try {
    return await firstRefusal([
      [`subscribe:rate:ip:${digest(ip)}`, RATE_WINDOW_SECONDS, RATE_MAX_PER_IP],
      [`subscribe:rate:email:${digest(email)}`, RATE_WINDOW_SECONDS, RATE_MAX_PER_EMAIL],
      ["subscribe:rate:global", RATE_GLOBAL_WINDOW_SECONDS, RATE_MAX_GLOBAL],
    ]);
  } catch (err) {
    console.error("Subscribe rate limit unavailable, allowing request:", err.message);
    return 0;
  }
}

function escapeHtml(value) {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

const DEFAULT_DOWNLOAD_URL = "https://merlinkraemer.github.io/prunr/download.html";
const DEFAULT_NOTIFY_EMAIL = "merlinkraemer@gmail.com";

const ALLOWED_ORIGINS = new Set([
  "https://merlinkraemer.github.io",
  "http://localhost:5173",
  "http://localhost:5174",
]);

function pickOrigin(req) {
  const origin = req.headers.origin;
  if (origin && ALLOWED_ORIGINS.has(origin)) return origin;
  return "https://merlinkraemer.github.io";
}

function brevoHeaders(apiKey) {
  return {
    "api-key": apiKey,
    "content-type": "application/json",
    accept: "application/json",
  };
}

async function brevoContacts(apiKey, path, signal, body) {
  const r = await fetch(`https://api.brevo.com/v3/contacts${path}`, {
    method: body ? "POST" : "GET",
    headers: brevoHeaders(apiKey),
    body: body && JSON.stringify(body),
    signal,
  });
  let data = {};
  try { data = await r.json(); } catch (_) {}
  return { ok: r.ok, status: r.status, data: data || {} };
}

function contactFailure({ status, data }) {
  if (status === 401 && data.code === "unauthorized") {
    console.error("Brevo rejected request — disable Authorized IPs:", data.message);
  } else {
    console.error("Brevo contact error", status, data);
  }
  return { ok: false };
}

async function addContact(apiKey, listId, email) {
  const signal = AbortSignal.timeout(CONTACT_TIMEOUT_MS);
  // Without updateEnabled Brevo names a known address instead of answering like a new one.
  const created = await brevoContacts(apiKey, "", signal, { email, listIds: [listId], updateEnabled: false });
  if (created.ok) return { ok: true, duplicate: false };
  if (created.status !== 400 || created.data.code !== "duplicate_parameter") return contactFailure(created);

  // Known to Brevo does not mean on this list: the account can hold other lists.
  const known = await brevoContacts(apiKey, `/${encodeURIComponent(email)}?identifierType=email_id`, signal);
  if (!known.ok) return contactFailure(known);
  // Anyone can type in any address, so a sign-up never puts back someone who unsubscribed.
  const { listIds, listUnsubscribed } = known.data;
  if (listIds?.includes(listId) || listUnsubscribed?.includes(listId)) return { ok: true, duplicate: true };

  const added = await brevoContacts(apiKey, `/lists/${listId}/contacts/add`, signal, { emails: [email] });
  return added.ok ? { ok: true, duplicate: false } : contactFailure(added);
}

function senderConfig() {
  const senderEmail = process.env.BREVO_SENDER_EMAIL;
  if (!senderEmail) return null;
  return { name: process.env.BREVO_SENDER_NAME || "Merlin", email: senderEmail };
}

async function sendBrevoEmail(apiKey, payload) {
  const r = await fetch("https://api.brevo.com/v3/smtp/email", {
    method: "POST",
    headers: brevoHeaders(apiKey),
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(EMAIL_TIMEOUT_MS),
  });
  if (r.ok) return;
  let data = {};
  try { data = await r.json(); } catch (_) {}
  console.error("Brevo email error", r.status, data);
  throw new Error("email send failed");
}

// Resolves to what the owner mail says about it.
async function sendWelcomeEmail(apiKey, email) {
  const templateId = Number(process.env.BREVO_WELCOME_TEMPLATE_ID || 0);
  if (!templateId) {
    console.info("Welcome email skipped — BREVO_WELCOME_TEMPLATE_ID not set");
    return "off (no template set)";
  }

  const sender = senderConfig();
  if (!sender) {
    console.error("BREVO_SENDER_EMAIL is not set — cannot send welcome email");
    return "FAILED (no sender set)";
  }

  const downloadUrl = process.env.DOWNLOAD_PAGE_URL || DEFAULT_DOWNLOAD_URL;
  await sendBrevoEmail(apiKey, {
    sender,
    to: [{ email }],
    templateId,
    params: { DOWNLOAD_URL: downloadUrl },
  });
  return "sent";
}

async function sendOwnerNotification(apiKey, signupEmail, welcome) {
  const notifyEmail = process.env.NOTIFY_EMAIL || DEFAULT_NOTIFY_EMAIL;
  const sender = senderConfig();
  if (!sender) {
    console.error("BREVO_SENDER_EMAIL is not set — cannot send owner notification");
    return;
  }

  const when = new Date().toISOString();
  await sendBrevoEmail(apiKey, {
    sender,
    to: [{ email: notifyEmail }],
    subject: `Prunr alpha signup: ${signupEmail}`,
    textContent: `New alpha signup\n\nEmail: ${signupEmail}\nTime: ${when}\nWelcome mail: ${welcome}\n`,
    htmlContent: `<p>New alpha signup</p><p><strong>Email:</strong> ${escapeHtml(signupEmail)}<br><strong>Time:</strong> ${when}<br><strong>Welcome mail:</strong> ${welcome}</p>`,
  });
}

export default async function handler(req, res) {
  res.setHeader("Access-Control-Allow-Origin", pickOrigin(req));
  res.setHeader("Access-Control-Allow-Methods", "POST, OPTIONS");
  res.setHeader("Access-Control-Allow-Headers", "Content-Type");
  res.setHeader("Vary", "Origin");

  if (req.method === "OPTIONS") return res.status(204).end();

  if (req.method !== "POST") {
    res.setHeader("Allow", "POST");
    return res.status(405).json({ error: "Method not allowed" });
  }

  const apiKey = process.env.BREVO_API_KEY;
  const listId = Number(process.env.BREVO_LIST_ID || 6);
  if (!apiKey) {
    console.error("BREVO_API_KEY is not set");
    return res.status(500).json({ error: "Server is not configured." });
  }

  let body = req.body;
  if (typeof body === "string") {
    try { body = JSON.parse(body); } catch (_) { body = {}; }
  }
  const email = (body && typeof body.email === "string" ? body.email : "").trim().toLowerCase();

  if (email.length > MAX_EMAIL_LENGTH || !EMAIL_RE.test(email)) {
    return res.status(400).json({ error: "Please enter a valid email address." });
  }

  const retryAfter = await checkSignupRateLimit(senderAddress(req), email);
  if (retryAfter > 0) {
    res.setHeader("Retry-After", String(retryAfter));
    return res.status(429).json({ error: "Too many signup attempts. Please try again later." });
  }

  try {
    const contact = await addContact(apiKey, listId, email);
    if (!contact.ok) {
      return res.status(502).json({ error: "Couldn’t reach the signup service. Please try again." });
    }

    if (!contact.duplicate) {
      let welcome;
      try {
        welcome = await sendWelcomeEmail(apiKey, email);
      } catch (err) {
        console.error("Welcome email failed after contact add", err);
        welcome = "FAILED (see the Vercel log)";
      }

      try {
        await sendOwnerNotification(apiKey, email, welcome);
      } catch (err) {
        console.error("Owner notification failed after contact add", err);
      }
    }

    return res.status(contact.duplicate ? 409 : 200).json({ ok: true, duplicate: contact.duplicate });
  } catch (err) {
    console.error("Subscribe failed", err);
    return res.status(502).json({ error: "Couldn’t reach the signup service. Please try again." });
  }
}
