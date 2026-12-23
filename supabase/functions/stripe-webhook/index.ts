// Credits the ledger once Stripe confirms a payment. Stripe retries on any non-2xx reply.
import { env, json, rpc, serve } from "../_shared/http.ts";

async function validSignature(payload: string, header: string, secret: string): Promise<boolean> {
  const parts = header.split(",").map((p) => p.trim().split("="));
  const timestamp = parts.find(([k]) => k === "t")?.[1] ?? "";
  if (!(Math.abs(Date.now() / 1000 - Number(timestamp)) <= 300)) return false;
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, [
    "verify",
  ]);
  for (const [k, v] of parts) {
    if (k !== "v1" || !/^[0-9a-f]{64}$/.test(v)) continue;
    const sig = Uint8Array.from(v.match(/../g)!, (h) => parseInt(h, 16));
    if (await crypto.subtle.verify("HMAC", key, sig, enc.encode(`${timestamp}.${payload}`))) return true;
  }
  return false;
}

serve(async (req) => {
  const payload = await req.text();
  if (!(await validSignature(payload, req.headers.get("stripe-signature") ?? "", env("STRIPE_WEBHOOK_SECRET")))) {
    return json({ error: "Invalid signature" }, 400);
  }

  const event = JSON.parse(payload);
  const isCheckout = ["checkout.session.completed", "checkout.session.async_payment_succeeded"].includes(event.type);
  const session = event.data?.object;
  if (!isCheckout || session.payment_status !== "paid" || !session.metadata?.utid) return json({ received: true });
  if (session.currency !== "usd") throw new Error(`Unexpected currency on ${session.id}`);

  const credited = await rpc("credit_deposit", {
    p_user_id: session.metadata.user_id,
    p_amount_usd: session.amount_total / 100,
    p_utid: session.metadata.utid,
    p_payment_ref: session.id, // same for both event types, so a payment is credited once
  });
  return json({ received: true, credited });
});
