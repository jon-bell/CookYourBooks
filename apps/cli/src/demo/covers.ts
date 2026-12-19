import type { DemoClient } from './session.js';

// `cyb demo covers`: give every recipe and every cookbook in the account an AI
// cover, through the same queue the app's "Generate AI Cover" / "Generate AI
// Collection Cover" buttons use (cover_jobs_enqueue / collection_cover_enqueue
// + cover_kick). The account's own Gemini key pays, at its user_cover_prefs
// model. Only things without a cover are queued, so a re-run is free once
// everything has one.

export interface CoverOptions {
  /** Give up waiting after this long. */
  timeoutMs: number;
  /** Queue and return without waiting for the worker. */
  wait: boolean;
  log: (line: string) => void;
}

export interface CoverResult {
  recipesQueued: number;
  collectionsQueued: number;
  done: number;
  failed: number;
  pending: number;
}

const IN_FLIGHT = ['PENDING', 'CLAIMED'];
const POLL_MS = 10_000;

export async function generateCovers(
  client: DemoClient,
  userId: string,
  opts: CoverOptions,
): Promise<CoverResult> {
  // A minute of slack for clock skew between here and Postgres.
  const since = new Date(Date.now() - 60_000).toISOString();

  const { data: recipes, error: rErr } = await client
    .from('recipes')
    .select('id, title')
    .eq('owner_id', userId)
    .eq('has_content', true)
    .is('cover_image_path', null);
  if (rErr) throw new Error(`list recipes: ${rErr.message}`);

  const { data: collections, error: cErr } = await client
    .from('recipe_collections')
    .select('id, title')
    .eq('owner_id', userId)
    .is('cover_image_path', null);
  if (cErr) throw new Error(`list collections: ${cErr.message}`);

  let recipesQueued = 0;
  for (const r of recipes) {
    const { data, error } = await client.rpc('cover_jobs_enqueue', {
      p_scope: 'recipe',
      p_target_id: r.id,
    });
    if (error) throw new Error(`queue cover for "${r.title}": ${error.message}`);
    recipesQueued += data;
  }
  let collectionsQueued = 0;
  for (const c of collections) {
    const { data, error } = await client.rpc('collection_cover_enqueue', {
      p_collection_id: c.id,
    });
    if (error) throw new Error(`queue cover for book "${c.title}": ${error.message}`);
    collectionsQueued += data;
  }
  opts.log(
    `  queued ${recipesQueued} recipe cover(s) and ${collectionsQueued} book cover(s)` +
      ` (${recipes.length} recipe(s), ${collections.length} book(s) had none)`,
  );

  const empty = { recipesQueued, collectionsQueued, done: 0, failed: 0, pending: 0 };
  if (recipesQueued + collectionsQueued === 0) return empty;

  const { error: kErr } = await client.rpc('cover_kick');
  if (kErr) throw new Error(`cover_kick: ${kErr.message}`);
  if (!opts.wait) return { ...empty, pending: recipesQueued + collectionsQueued };

  const deadline = Date.now() + opts.timeoutMs;
  let lastLine = '';
  for (;;) {
    const counts = await jobCounts(client, userId, since);
    const line = `  covers: ${counts.done} done, ${counts.failed} failed, ${counts.pending} pending`;
    if (line !== lastLine) opts.log(line);
    lastLine = line;
    if (counts.pending === 0 || Date.now() > deadline) {
      for (const e of counts.errors) opts.log(`  ! ${e}`);
      return { recipesQueued, collectionsQueued, ...counts };
    }
    await new Promise((r) => setTimeout(r, POLL_MS));
  }
}

async function jobCounts(client: DemoClient, userId: string, since: string) {
  const recipeJobs = await client
    .from('recipe_cover_jobs')
    .select('status, last_error')
    .eq('requested_by', userId)
    .gte('created_at', since);
  if (recipeJobs.error) throw new Error(`recipe_cover_jobs: ${recipeJobs.error.message}`);
  const bookJobs = await client
    .from('collection_cover_jobs')
    .select('status, last_error')
    .eq('requested_by', userId)
    .gte('created_at', since);
  if (bookJobs.error) throw new Error(`collection_cover_jobs: ${bookJobs.error.message}`);

  const jobs = [...recipeJobs.data, ...bookJobs.data];
  return {
    done: jobs.filter((j) => j.status === 'DONE').length,
    failed: jobs.filter((j) => j.status === 'FAILED').length,
    pending: jobs.filter((j) => IN_FLIGHT.includes(j.status)).length,
    errors: [
      ...new Set(
        jobs.flatMap((j) => (j.status === 'FAILED' && j.last_error ? [j.last_error] : [])),
      ),
    ],
  };
}
