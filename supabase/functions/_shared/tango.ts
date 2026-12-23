import { env, rpc } from "./http.ts";

export interface Transfer {
  id: string;
  kind: "redemption" | "gift";
  status: string;
  amount_usd: number;
  tango_utid: string;
  tango_reference_order_id: string | null;
  tango_credentials: Record<string, unknown>;
  claim_token: string;
}

export type OrderResult =
  | { status: "minted_tango"; orderId: string; credentials: Record<string, unknown> }
  | { status: "processing" }
  | { status: "rejected" };

/**
 * Orders a card for a reserved transfer and records the outcome.
 *
 * externalRefID is the transfer id and Tango returns the existing order when it
 * is reused, so calling this again for the same transfer never buys twice.
 * Money is only returned when Tango clearly refused the order. Anything
 * ambiguous stays "processing" for reconcile-orders to retry.
 */
export async function placeOrder(t: Transfer): Promise<OrderResult> {
  let res: Response;
  let data;
  try {
    const auth = btoa(`${env("TANGO_PLATFORM_NAME")}:${env("TANGO_PLATFORM_KEY")}`);
    res = await fetch(`${env("TANGO_BASE_URL")}/orders`, {
      method: "POST",
      headers: { Accept: "application/json", "Content-Type": "application/json", Authorization: `Basic ${auth}` },
      body: JSON.stringify({
        accountIdentifier: env("TANGO_ACCOUNT_ID"),
        customerIdentifier: env("TANGO_CUSTOMER_ID"),
        amount: Number(t.amount_usd),
        utid: t.tango_utid,
        externalRefID: t.id,
        sendEmail: false, // Cardbed shows the card itself
      }),
      signal: AbortSignal.timeout(25_000),
    });
    data = await res.json();
  } catch (err) {
    console.error(`Order ${t.id} unconfirmed`, err);
    return { status: "processing" };
  }

  if (res.ok && data.referenceOrderID) {
    const credentials = data.reward ?? {};
    await rpc("complete_tango_order", {
      p_transfer_id: t.id,
      p_order_id: data.referenceOrderID,
      p_credentials: credentials,
    });
    return { status: "minted_tango", orderId: data.referenceOrderID, credentials };
  }
  if ([400, 404, 422].includes(res.status)) {
    const reason = JSON.stringify(data?.errors ?? data?.message ?? res.status).slice(0, 500);
    console.error(`Order ${t.id} rejected`, reason);
    await rpc("refund_failed_order", { p_transfer_id: t.id, p_reason: reason });
    return { status: "rejected" };
  }
  console.error(`Order ${t.id} unconfirmed, HTTP ${res.status}`);
  return { status: "processing" };
}
