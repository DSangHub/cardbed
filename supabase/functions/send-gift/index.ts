// Sets gift money aside and delivers a claim link by email or SMS, or returns it to share.
import { env, json, PublicError, readBody, requireUser, rpc, serve } from "../_shared/http.ts";

const EMAIL = /^[^\s@<>,;]+@[^\s@<>,;]+\.[^\s@<>,;]+$/;
const PHONE = /^\+[1-9]\d{7,14}$/;
const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

async function deliver(channel: string, to: string, link: string, amount: string, note: string): Promise<boolean> {
  let res: Response;
  if (channel === "email" && Deno.env.get("RESEND_API_KEY")) {
    res = await fetch(`${Deno.env.get("RESEND_API_BASE") ?? "https://api.resend.com"}/emails`, {
      method: "POST",
      headers: { Authorization: `Bearer ${env("RESEND_API_KEY")}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        from: env("GIFT_FROM_EMAIL"),
        to: [to],
        subject: `You have a $${amount} gift waiting`,
        html: `<p>Someone sent you a $${amount} gift card on Cardbed.</p>` +
          (note ? `<blockquote>${escapeHtml(note)}</blockquote>` : "") +
          `<p><a href="${link}">Unwrap your gift</a></p>`,
      }),
    });
  } else if (channel === "sms" && Deno.env.get("TWILIO_ACCOUNT_SID")) {
    const sid = env("TWILIO_ACCOUNT_SID");
    const base = Deno.env.get("TWILIO_API_BASE") ?? "https://api.twilio.com";
    res = await fetch(`${base}/2010-04-01/Accounts/${sid}/Messages.json`, {
      method: "POST",
      headers: { Authorization: `Basic ${btoa(`${sid}:${env("TWILIO_AUTH_TOKEN")}`)}` },
      body: new URLSearchParams({
        From: env("TWILIO_FROM"),
        To: to,
        Body: `Someone sent you a $${amount} gift card on Cardbed. Unwrap it: ${link}`,
      }),
    });
  } else {
    return false;
  }
  if (!res.ok) console.error(`Gift ${channel} failed`, res.status, await res.text());
  return res.ok;
}

serve(async (req) => {
  const user = await requireUser(req);
  const body = await readBody(req);
  const channel = String(body.channel);
  const recipient = String(body.recipient ?? "").trim().slice(0, 200);
  const note = String(body.message ?? "").trim().slice(0, 300);
  if (!["email", "sms", "link"].includes(channel)) throw new PublicError("Unknown delivery channel");
  if (!recipient) throw new PublicError("Enter who the gift is for");
  if (channel === "email" && !EMAIL.test(recipient)) throw new PublicError("Enter a valid email address");
  if (channel === "sms" && !PHONE.test(recipient)) {
    throw new PublicError("Enter the phone number with country code, such as +14155550123");
  }

  const t = await rpc("reserve_transfer", {
    p_user_id: user.id,
    p_kind: "gift",
    p_amount_usd: Number(body.amountUsd),
    p_utid: String(body.utid),
    p_recipient: recipient,
    p_idempotency_key: String(body.idempotencyKey ?? ""),
    p_channel: channel,
    p_theme: ["gold", "emerald", "rose", "indigo"].includes(String(body.theme)) ? body.theme : "gold",
    p_message: note || null,
  });
  // In the #fragment so the token stays out of server logs and referrers.
  const link = `${env("SITE_URL").replace(/\/$/, "")}/claim.html#${t.claim_token}`;

  // The gift is already safe in escrow, so a delivery problem falls back to sharing the link.
  let delivered = false;
  if (!t.already_existed) {
    delivered = await deliver(channel, recipient, link, Number(t.amount_usd).toFixed(2), note).catch((err) => {
      console.error("Gift delivery failed", err);
      return false;
    });
  }
  return json({ transferId: t.id, link, delivered });
});
