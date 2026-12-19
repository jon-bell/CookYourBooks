// embed-query Edge Function.
//
// Embeds one search query with gte-small (384d) so clients that can't run
// the model on-device (the native Swift app) can still do hybrid semantic
// search over their locally-mirrored recipe vectors. The browser keeps
// embedding in its own Web Worker; this function is for native clients.
//
//   POST { query: string }  →  { embedding: number[], model: 'gte-small' }
//
// The vector is cosine-comparable with the stored `recipe_embeddings`
// vectors: same model the import-worker and nutrition functions run through
// the Edge Runtime's native `Supabase.ai.Session('gte-small')`, with
// `mean_pool` + `normalize`. Keep the model id in lockstep with
// packages/domain/src/services/embeddingModel.ts (EMBEDDING_STORED_MODEL).
//
// SECURITY: read-only and owns no secrets. It reads no tables at all; the
// JWT check (same `requireAuth` pattern as library-snapshot) only stops
// anonymous callers from using it as free inference.

import { createClient } from '@supabase/supabase-js';
import * as Sentry from 'https://esm.sh/@sentry/deno@9.46.0';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
const SUPABASE_ANON_KEY = Deno.env.get('SUPABASE_ANON_KEY')!;
const SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;

const SENTRY_DSN = Deno.env.get('SENTRY_DSN');
if (SENTRY_DSN) {
  Sentry.init({
    dsn: SENTRY_DSN,
    release: Deno.env.get('SENTRY_RELEASE') ?? undefined,
    environment: Deno.env.get('SENTRY_ENVIRONMENT') ?? 'production',
    defaultIntegrations: false,
    tracesSampleRate: 1.0,
    initialScope: { tags: { component: 'embed-query' } },
  });
}

const GTE_SESSION_MODEL = 'gte-small';
const EMBEDDING_DIM = 384;
// Queries are short; anything longer is a mistake or abuse. gte-small
// truncates at 512 tokens anyway.
const MAX_QUERY_CHARS = 2000;

type AiSession = {
  run(
    input: string,
    opts?: { mean_pool?: boolean; normalize?: boolean },
  ): Promise<number[] | Float32Array>;
};
declare const Supabase: { ai: { Session: new (model: string) => AiSession } };

let sessionSingleton: AiSession | undefined;
function getSession(): AiSession {
  if (!sessionSingleton) {
    sessionSingleton = new Supabase.ai.Session(GTE_SESSION_MODEL);
  }
  return sessionSingleton;
}

// ---------- HTTP ----------

const CORS_HEADERS: Record<string, string> = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Max-Age': '86400',
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...CORS_HEADERS },
  });
}

/** Validate the bearer JWT; return { userId } or null. */
async function requireAuth(req: Request): Promise<{ userId: string } | null> {
  const auth = req.headers.get('Authorization') ?? '';
  const token = auth.replace(/^Bearer\s+/i, '');
  if (!token || token === SERVICE_ROLE_KEY) return null;
  const userClient = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    global: { headers: { Authorization: `Bearer ${token}` } },
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const { data, error } = await userClient.auth.getUser(token);
  if (error || !data.user) return null;
  return { userId: data.user.id };
}

Deno.serve((req) =>
  Sentry.withScope(async () => {
    try {
      return await handle(req);
    } catch (err) {
      if (SENTRY_DSN) Sentry.captureException(err);
      console.error('unhandled invocation error', err);
      return json({ error: 'internal' }, 500);
    } finally {
      if (SENTRY_DSN) await Sentry.flush(2000);
    }
  }),
);

async function handle(req: Request): Promise<Response> {
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS_HEADERS });
  if (req.method !== 'POST') return json({ error: 'method not allowed' }, 405);

  const auth = await requireAuth(req);
  if (!auth) return json({ error: 'unauthorized' }, 401);

  const body = (await req.json().catch(() => ({}))) as Record<string, unknown>;
  const query = typeof body.query === 'string' ? body.query.trim() : '';
  if (!query) return json({ error: 'query required' }, 400);
  if (query.length > MAX_QUERY_CHARS) return json({ error: 'query too long' }, 413);

  const res = await getSession().run(query, { mean_pool: true, normalize: true });
  const embedding = res instanceof Float32Array ? Array.from(res) : (res as number[]);
  if (embedding.length !== EMBEDDING_DIM) {
    throw new Error(`embed-query: expected ${EMBEDDING_DIM}-dim vector, got ${embedding.length}`);
  }
  return json({ embedding, model: GTE_SESSION_MODEL });
}
