// "Wake & Spend": turns part of a brand balance into a real gift card.
import { json, PublicError, readBody, requireUser, rpc, serve } from "../_shared/http.ts";
import { placeOrder, type Transfer } from "../_shared/tango.ts";

serve(async (req) => {
  const user = await requireUser(req);
  const { utid, amountUsd, idempotencyKey } = await readBody(req);
  const t: Transfer & { already_existed: boolean } = await rpc("reserve_transfer", {
    p_user_id: user.id,
    p_kind: "redemption",
    p_amount_usd: Number(amountUsd),
    p_utid: String(utid),
    p_recipient: user.email ?? "self",
    p_idempotency_key: String(idempotencyKey ?? ""),
  });

  if (t.already_existed && t.status !== "processing") {
    if (t.status === "failed") throw new PublicError("This card could not be issued. Your balance was returned.", 422);
    return json({ status: t.status, orderId: t.tango_reference_order_id, credentials: t.tango_credentials });
  }
  const result = await placeOrder(t);
  if (result.status === "rejected") {
    throw new PublicError("This card could not be issued. Your balance was returned.", 422);
  }
  return json(result, result.status === "processing" ? 202 : 200);
});
