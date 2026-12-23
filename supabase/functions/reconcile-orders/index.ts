// Run every few minutes. Retries orders whose outcome was never confirmed.
import { env, json, rpc, serve } from "../_shared/http.ts";
import { placeOrder, type Transfer } from "../_shared/tango.ts";

serve(async (req) => {
  if (req.headers.get("Authorization") !== `Bearer ${env("CRON_SECRET")}`) return json({ error: "Unauthorized" }, 401);
  const stuck: Transfer[] = await rpc("stuck_orders");
  const results = await Promise.allSettled(stuck.map(placeOrder));
  const count = (s: string) => results.filter((r) => r.status === "fulfilled" && r.value.status === s).length;
  return json({
    checked: stuck.length,
    issued: count("minted_tango"),
    refunded: count("rejected"),
    pending: count("processing") + results.filter((r) => r.status === "rejected").length,
  });
});
