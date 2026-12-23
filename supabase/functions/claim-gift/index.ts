// The recipient unwraps a gift. Holding the unguessable token is the authorization.
import { json, PublicError, readBody, rpc, serve } from "../_shared/http.ts";
import { placeOrder } from "../_shared/tango.ts";

serve(async (req) => {
  const { token } = await readBody(req);
  const t = await rpc("begin_gift_claim", { p_token: String(token ?? "") });
  if (!t) throw new PublicError("Gift not found", 404);
  if (t.status === "cancelled") throw new PublicError("The sender cancelled this gift", 410);
  if (t.status === "minted_tango") {
    return json({ status: t.status, orderId: t.tango_reference_order_id, credentials: t.tango_credentials });
  }
  if (!t.started) return json({ status: "processing" }, 202);

  const result = await placeOrder(t);
  if (result.status === "rejected") {
    throw new PublicError("This gift can't be opened right now. It's still yours, so please try again later.", 503);
  }
  return json(result, result.status === "processing" ? 202 : 200);
});
