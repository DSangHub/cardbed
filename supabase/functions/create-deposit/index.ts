// Starts a Stripe Checkout payment. Nothing is credited until stripe-webhook confirms it.
import { admin, env, json, PublicError, readBody, requireUser, serve } from "../_shared/http.ts";

serve(async (req) => {
  const user = await requireUser(req);
  const { utid, amountUsd } = await readBody(req);
  const cents = Math.round(Number(amountUsd) * 100);
  if (!(cents >= 500 && cents <= 500_000)) throw new PublicError("Deposit must be between $5 and $5,000");

  const { data: brand } = await admin().from("brands").select("name").eq("utid", String(utid)).eq("active", true)
    .maybeSingle();
  if (!brand) throw new PublicError("Brand is not available");

  const site = env("SITE_URL").replace(/\/$/, "");
  const res = await fetch(`${Deno.env.get("STRIPE_API_BASE") ?? "https://api.stripe.com"}/v1/checkout/sessions`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${env("STRIPE_SECRET_KEY")}`,
      "Content-Type": "application/x-www-form-urlencoded",
    },
    body: new URLSearchParams({
      mode: "payment",
      success_url: `${site}/?deposit=success`,
      cancel_url: `${site}/?deposit=cancelled`,
      client_reference_id: user.id,
      ...(user.email ? { customer_email: user.email } : {}),
      "metadata[user_id]": user.id,
      "metadata[utid]": String(utid),
      "line_items[0][quantity]": "1",
      "line_items[0][price_data][currency]": "usd",
      "line_items[0][price_data][unit_amount]": String(cents),
      "line_items[0][price_data][product_data][name]": `Cardbed balance: ${brand.name}`,
    }),
  });
  const session = await res.json();
  if (!res.ok) throw new Error(`Stripe: ${session.error?.message}`);
  return json({ url: session.url });
});
