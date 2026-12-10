// Vercel serverless function — adds an email to a Brevo contact list and sends
// a welcome email with the alpha download link (transactional template).
//
// Brevo note: disable "Authorized IPs" for serverless egress.
// Setup: docs/brevo-welcome-email.md

import { createHash } from "node:crypto";

import { redisCommand } from "./feedback-store.js";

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

function requestIp(req) {
  const forwarded = req.headers?.["x-forwarded-for"];
  if (typeof forwarded !== "string") return "unknown";
  const ip = forwarded.split(",", 1)[0].trim();
  if (!/^[0-9a-f:.]{1,64}$/i.test(ip)) return "unknown";
  // IPv6: one client usually holds a whole /64, so limit by that prefix.
  if (ip.includes(":")) {
    const [head, tail = ""] = ip.toLowerCase().split("::");
    const left = head ? head.split(":") : [];
    const right = tail ? tail.split(":") : [];
    const groups = ip.includes("::") ? [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right] : left;
    return groups.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, "")).join(":") + "::/64";
  }
  return ip;
}

function digest(value) {
  return createHash("sha256").update(value).digest("hex").slice(0, 32);
}

async function hit(key, windowSeconds, max) {
  // SET NX EX seeds the window with its TTL first; INCR keeps that TTL, so no key outlives its window.
  await redisCommand("SET", key, 0, "EX", windowSeconds, "NX");
  const count = Number(await redisCommand("INCR", key));
  if (count <= max) return 0;
  const ttl = Number(await redisCommand("TTL", key));
  // The key can expire between SET and INCR, leaving INCR's fresh key without a TTL: repair it.
  if (ttl < 0) await redisCommand("EXPIRE", key, windowSeconds);
  return ttl > 0 ? ttl : windowSeconds;
}

// Returns 0 when allowed, otherwise the Retry-After seconds.
// Checked in order, stopping at the first block: a blocked IP or email never
// counts toward the global budget, so one client cannot exhaust it for everyone.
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
    const limits = [
      [`subscribe:rate:ip:${digest(ip)}`, RATE_WINDOW_SECONDS, RATE_MAX_PER_IP],
      [`subscribe:rate:email:${digest(email)}`, RATE_WINDOW_SECONDS, RATE_MAX_PER_EMAIL],
      ["subscribe:rate:global", RATE_GLOBAL_WINDOW_SECONDS, RATE_MAX_GLOBAL],
    ];
    for (const [key, windowSeconds, max] of limits) {
      const wait = await hit(key, windowSeconds, max);
      if (wait > 0) return wait;
    }
    return 0;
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

async function addContact(apiKey, listId, email) {
  const r = await fetch("https://api.brevo.com/v3/contacts", {
    method: "POST",
    headers: brevoHeaders(apiKey),
    body: JSON.stringify({ email, listIds: [listId], updateEnabled: true }),
  });

  if (r.ok) return { ok: true, duplicate: false };

  let data = {};
  try { data = await r.json(); } catch (_) {}

  if (r.status === 400 && data.code === "duplicate_parameter") {
    return { ok: true, duplicate: true };
  }

  if (r.status === 401 && data.code === "unauthorized") {
    console.error("Brevo rejected request — disable Authorized IPs:", data.message);
  } else {
    console.error("Brevo contact error", r.status, data);
  }

  return { ok: false, status: r.status, data };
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
  });
  if (r.ok) return;
  let data = {};
  try { data = await r.json(); } catch (_) {}
  console.error("Brevo email error", r.status, data);
  throw new Error("email send failed");
}

async function sendWelcomeEmail(apiKey, email) {
  const templateId = Number(process.env.BREVO_WELCOME_TEMPLATE_ID || 0);
  if (!templateId) {
    console.info("Welcome email skipped — BREVO_WELCOME_TEMPLATE_ID not set");
    return;
  }

  const sender = senderConfig();
  if (!sender) {
    console.error("BREVO_SENDER_EMAIL is not set — cannot send welcome email");
    return;
  }

  const downloadUrl = process.env.DOWNLOAD_PAGE_URL || DEFAULT_DOWNLOAD_URL;
  await sendBrevoEmail(apiKey, {
    sender,
    to: [{ email }],
    templateId,
    params: { DOWNLOAD_URL: downloadUrl },
  });
}

async function sendOwnerNotification(apiKey, signupEmail) {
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
    textContent: `New alpha signup\n\nEmail: ${signupEmail}\nTime: ${when}\n`,
    htmlContent: `<p>New alpha signup</p><p><strong>Email:</strong> ${escapeHtml(signupEmail)}<br><strong>Time:</strong> ${when}</p>`,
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

  const retryAfter = await checkSignupRateLimit(requestIp(req), email);
  if (retryAfter > 0) {
    res.setHeader("Retry-After", String(retryAfter));
    return res.status(429).json({ error: "Too many signup attempts. Please try again later." });
  }

  try {
    const contact = await addContact(apiKey, listId, email);
    if (!contact.ok) {
      return res.status(502).json({ error: "Couldn’t reach the signup service. Please try again." });
    }

    try {
      await sendWelcomeEmail(apiKey, email);
    } catch (err) {
      console.error("Welcome email failed after contact add", err);
    }

    if (!contact.duplicate) {
      try {
        await sendOwnerNotification(apiKey, email);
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
