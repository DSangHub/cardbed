import { createClient } from "npm:@supabase/supabase-js@2.49.1";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

/** An error whose message is safe to show to the caller. */
export class PublicError extends Error {
  constructor(message: string, public status = 400) {
    super(message);
  }
}

export function env(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Missing secret ${name}`);
  return value;
}

export function json(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

export function serve(handler: (req: Request) => Promise<Response>) {
  Deno.serve(async (req) => {
    if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
    if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
    try {
      return await handler(req);
    } catch (err) {
      if (err instanceof PublicError) return json({ error: err.message }, err.status);
      console.error(err);
      return json({ error: "Something went wrong. Please try again." }, 500);
    }
  });
}

export async function readBody(req: Request): Promise<Record<string, unknown>> {
  const body = await req.json().catch(() => null);
  if (!body || typeof body !== "object") throw new PublicError("Invalid JSON body");
  return body;
}

const options = { auth: { persistSession: false, autoRefreshToken: false } };

export const admin = () => createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), options);

export async function requireUser(req: Request) {
  const token = req.headers.get("Authorization")?.replace(/^Bearer /i, "");
  if (!token) throw new PublicError("Please sign in", 401);
  const { data, error } = await admin().auth.getUser(token);
  if (error || !data.user) throw new PublicError("Please sign in", 401);
  return data.user;
}

/** Calls a database function. Messages it raises on purpose (P0001) are shown to the user. */
export async function rpc(name: string, args: Record<string, unknown> = {}) {
  const { data, error } = await admin().rpc(name, args);
  if (error?.code === "P0001") throw new PublicError(error.message);
  if (error) throw new Error(`${name}: ${error.message}`);
  return data;
}
