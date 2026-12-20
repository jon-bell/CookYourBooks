-- Micro-compute Postgres optimizations (Phase A).
--
-- Diagnostics on production (Micro compute: 1 GB RAM, 500 IOPS) revealed five
-- structural hot spots causing IO exhaustion and 57014 statement timeouts:
--   1. `prune_cron_job_run_details()` accounted for 89.5% of all DB disk reads
--      via full sequential scans on `cron.job_run_details` (no index on
--      `end_time`, and `postgres` is not the table owner so it cannot add one).
--   2. `worker-tick` (every 30s) scanned 1,488 pages (12 MB) per idle tick
--      across 9 full `(status, claim_expires_at)` indexes populated mostly with
--      DONE rows, while generating 2,880 cron log rows/day.
--   3. `supabase_realtime` included 11 tables that no client subscribes to
--      (audit_log, cover/embedding/bakeoff job queues, nutrition cache, etc.),
--      causing ~1B buffer hits of WAL logical decoding overhead.
--   4. Two unused GIN/HNSW indexes (`recipe_embeddings_hnsw` 34 MB,
--      `nutrition_foods_master_desc_trgm_idx` 40 MB; both idx_scan = 0) consumed
--      74 MB of RAM/disk cache on a 1 GB instance.
--   5. 30 RLS policies had unwrapped `auth.jwt()` / `auth.uid()` calls
--      (preventing Postgres InitPlan caching) and 6 tables had overlapping
--      permissive policies; iOS delete reconciliation ran 7-13 `HEAD count=exact`
--      queries (`recipes` alone took 1,449 ms idle).

-- ============================================================
-- 1. Drop unused heavy indexes (74 MB freed)
-- ============================================================

-- Semantic recipe search runs 100% locally on-device; zero server queries use
-- pgvector similarity (`<=>`) on `recipe_embeddings`.
drop index if exists public.recipe_embeddings_hnsw;

-- `search_nutrition_foods` v2 (20260608000400) uses `search_tsv` GIN +
-- `desc_lexemes` and `search_nutrition_foods_semantic` uses
-- `nutrition_food_embeddings_hnsw`; nothing queries trigram `%`/ILIKE on
-- `nutrition_foods_master.description`.
drop index if exists public.nutrition_foods_master_desc_trgm_idx;

-- ============================================================
-- 2. Convert 9 worker claim indexes to partial indexes
--    WHERE status IN ('PENDING', 'CLAIMED')
-- ============================================================
-- All 9 queues accumulate tens of thousands of DONE/FAILED rows, while
-- `worker_has_pending_work()` and every `claim_*` RPC only look for PENDING
-- rows or expired CLAIMED leases. Partial indexes shrink idle `worker-tick`
-- scans from 1,488 pages (~12 MB) to ~18 pages (<150 KB).

drop index if exists public.import_items_claim_scan_idx;
create index import_items_claim_scan_idx
  on public.import_items (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.import_item_variant_results_claim_idx;
create index import_item_variant_results_claim_idx
  on public.import_item_variant_results (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.bakeoff_variants_claim_scan_idx;
create index bakeoff_variants_claim_scan_idx
  on public.bakeoff_variants (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.rewrite_jobs_claim_scan_idx;
create index rewrite_jobs_claim_scan_idx
  on public.rewrite_jobs (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.recipe_cover_jobs_claim_scan_idx;
create index recipe_cover_jobs_claim_scan_idx
  on public.recipe_cover_jobs (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.collection_cover_jobs_claim_scan_idx;
create index collection_cover_jobs_claim_scan_idx
  on public.collection_cover_jobs (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.recipe_embedding_jobs_claim_scan_idx;
create index recipe_embedding_jobs_claim_scan_idx
  on public.recipe_embedding_jobs (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.remix_jobs_claim_scan_idx;
create index remix_jobs_claim_scan_idx
  on public.remix_jobs (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

drop index if exists public.multicook_plan_jobs_claim_idx;
create index multicook_plan_jobs_claim_idx
  on public.multicook_plan_jobs (status, claim_expires_at)
  where status in ('PENDING', 'CLAIMED');

-- ============================================================
-- 3. Bounded `prune_cron_job_run_details` & calmer cron
-- ============================================================
-- `cron.job_run_details` is owned by `supabase_admin` on hosted Supabase, so
-- migrations cannot add an index on `end_time`. Instead:
--   1. Dial `worker-tick` from 30s to 2m (4x fewer log rows) and run pruning
--      daily with 3-day retention (~2,160 rows / ~250 KB steady state).
--   2. Prune both completed runs (`end_time < v_cutoff`) and restart-interrupted
--      runs whose `end_time` pg_cron left NULL (`start_time < v_cutoff` and
--      `status is distinct from 'running'`), filtering eligible rows BEFORE
--      applying `LIMIT p_limit` so a NULL-`end_time` head row can never stall
--      pruning and out-of-order completions are still collected cleanly.

create or replace function public.prune_cron_job_run_details(
  p_retain interval default interval '3 days',
  p_limit int default 20000
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_cutoff timestamptz := now() - p_retain;
  removed integer;
begin
  with to_delete as (
    select runid
      from cron.job_run_details
      where (end_time is not null and end_time < v_cutoff)
         or (
           end_time is null
           and start_time is not null
           and start_time < v_cutoff
           and status is distinct from 'running'
         )
      order by runid asc
      limit p_limit
  )
  delete from cron.job_run_details d
    using to_delete t
    where d.runid = t.runid;

  get diagnostics removed = row_count;
  return removed;
end;
$$;

revoke all on function public.prune_cron_job_run_details(interval, int)
  from public, anon, authenticated;

-- Dial `worker-tick` from 30s to 2m (4x less pg_cron write churn; interactive
-- work still wakes immediately via *_kick() RPCs and worker self-chaining),
-- and run `prune-cron-job-run-details` daily instead of hourly.
do $$ begin
  perform cron.schedule(
    'worker-tick',
    '*/2 * * * *',
    $cron$
      do $cronbody$
      begin
        perform public.worker_kick();
      exception when others then
        null;
      end
      $cronbody$;
    $cron$
  );
exception when others then null;
end $$;

do $$ begin
  perform cron.schedule(
    'prune-cron-job-run-details',
    '43 3 * * *',
    $cron$ select public.prune_cron_job_run_details(); $cron$
  );
exception when others then null;
end $$;

-- ============================================================
-- 4. Trim unsubscribed tables from `supabase_realtime`
-- ============================================================
-- Keep only tables actively subscribed by Web or Swift `postgres_changes`
-- listeners. Dropping these 11 unsubscribed tables eliminates WAL logical
-- decoding CPU on audit logs, cover/embedding/bakeoff job churn, and
-- nutrition cache writes.

do $$
declare
  t text;
begin
  foreach t in array array[
    'audit_log',
    'bakeoff_runs',
    'bakeoff_variants',
    'collection_cover_jobs',
    'households',
    'import_batch_variants',
    'import_item_variant_results',
    'ingredient_nutrition_mappings',
    'nutrition_facts_cache',
    'recipe_cover_jobs',
    'recipe_embedding_jobs'
  ] loop
    if exists (
      select 1
      from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = t
    ) then
      execute format('alter publication supabase_realtime drop table public.%I', t);
    end if;
  end loop;
exception when others then
  null;
end $$;

-- ============================================================
-- 5. Fix all `auth_rls_initplan` and `multiple_permissive_policies`
-- ============================================================
-- Wrap every `auth.jwt()` and `auth.uid()` in `(select ...)` so Postgres
-- evaluates them once per query as an InitPlan instead of per row, and
-- consolidate overlapping permissive policies to avoid redundant checks.

-- 5a. Household / JWT-claim read policies (initplan wrapping)

drop policy if exists bakeoff_variants_read on public.bakeoff_variants;
create policy bakeoff_variants_read on public.bakeoff_variants
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists collection_notes_read on public.collection_notes;
create policy collection_notes_read on public.collection_notes
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists cooking_events_read on public.cooking_events;
create policy cooking_events_read on public.cooking_events
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists feedback_reports_read on public.feedback_reports;
create policy feedback_reports_read on public.feedback_reports
  for select using (
    owner_id = (select auth.uid())
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists feedback_reports_admin_update on public.feedback_reports;
create policy feedback_reports_admin_update on public.feedback_reports
  for update
  using (coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false))
  with check (coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false));

drop policy if exists cooldowns_self_read on public.household_join_cooldowns;
create policy cooldowns_self_read on public.household_join_cooldowns
  for select using (
    user_id = (select auth.uid())
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists household_members_read_same_household on public.household_members;
create policy household_members_read_same_household on public.household_members
  for select using (
    user_id = (select auth.uid())
    or household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists household_ocr_config_read_member on public.household_ocr_config;
create policy household_ocr_config_read_member on public.household_ocr_config
  for select using (
    household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists household_ocr_config_owner_update on public.household_ocr_config;
create policy household_ocr_config_owner_update on public.household_ocr_config
  for update using (
    household_id in (
      select households.id
      from public.households
      where households.owner_id = (select auth.uid())
    )
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists households_read_member on public.households;
create policy households_read_member on public.households
  for select using (
    id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists households_owner_update on public.households;
create policy households_owner_update on public.households
  for update using (
    owner_id = (select auth.uid())
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists import_item_attempts_read on public.import_item_attempts;
create policy import_item_attempts_read on public.import_item_attempts
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists misc_llm_usage_read on public.misc_llm_usage;
create policy misc_llm_usage_read on public.misc_llm_usage
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists multicook_plan_jobs_read on public.multicook_plan_jobs;
create policy multicook_plan_jobs_read on public.multicook_plan_jobs
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists multicook_sessions_read on public.multicook_sessions;
create policy multicook_sessions_read on public.multicook_sessions
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists recipe_cover_jobs_read on public.recipe_cover_jobs;
create policy recipe_cover_jobs_read on public.recipe_cover_jobs
  for select using (
    requested_by = (select auth.uid())
    or owner_id = (select auth.uid())
    or (
      requested_by <> (select auth.uid())
      and owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists recipe_embedding_jobs_read on public.recipe_embedding_jobs;
create policy recipe_embedding_jobs_read on public.recipe_embedding_jobs
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists recipe_embeddings_read on public.recipe_embeddings;
create policy recipe_embeddings_read on public.recipe_embeddings
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
    or exists (
      select 1
      from public.recipes r
      join public.recipe_collections c on c.id = r.collection_id
      where r.id = recipe_embeddings.recipe_id
        and c.is_public
    )
  );

drop policy if exists recipe_tags_read on public.recipe_tags;
create policy recipe_tags_read on public.recipe_tags
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists recipes_read on public.recipes;
create policy recipes_read on public.recipes
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
    or exists (
      select 1
      from public.recipe_collections c
      where c.id = recipes.collection_id
        and c.is_public
    )
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists remix_jobs_read on public.remix_jobs;
create policy remix_jobs_read on public.remix_jobs
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists rewrite_jobs_read on public.rewrite_jobs;
create policy rewrite_jobs_read on public.rewrite_jobs
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

drop policy if exists sync_transfer_events_read on public.sync_transfer_events;
create policy sync_transfer_events_read on public.sync_transfer_events
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
  );

-- 5b. Unwrapped `auth.uid()` policies

drop policy if exists user_ocr_models_own_all on public.user_ocr_models;
create policy user_ocr_models_own_all on public.user_ocr_models
  for all
  using (owner_id = (select auth.uid()))
  with check (owner_id = (select auth.uid()));

drop policy if exists user_remix_prefs_read_own on public.user_remix_prefs;
create policy user_remix_prefs_read_own on public.user_remix_prefs
  for select using ((select auth.uid()) = owner_id);

drop policy if exists user_remix_prefs_upsert_own on public.user_remix_prefs;
create policy user_remix_prefs_upsert_own on public.user_remix_prefs
  for insert with check ((select auth.uid()) = owner_id);

drop policy if exists user_remix_prefs_update_own on public.user_remix_prefs;
create policy user_remix_prefs_update_own on public.user_remix_prefs
  for update using ((select auth.uid()) = owner_id);

-- 5c. Consolidate overlapping permissive policies

-- `recipe_collections`: fold admin bypass into the 4 command-specific policies
drop policy if exists collections_admin_all on public.recipe_collections;

drop policy if exists recipe_collections_read on public.recipe_collections;
create policy recipe_collections_read on public.recipe_collections
  for select using (
    owner_id = (select auth.uid())
    or is_public
    or (
      owner_id <> (select auth.uid())
      and household_id = nullif((select auth.jwt()) ->> 'household_id', '')::uuid
    )
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists collections_insert_own on public.recipe_collections;
create policy collections_insert_own on public.recipe_collections
  for insert with check (
    owner_id = (select auth.uid())
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists collections_update_own on public.recipe_collections;
create policy collections_update_own on public.recipe_collections
  for update
  using (
    owner_id = (select auth.uid())
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  )
  with check (
    owner_id = (select auth.uid())
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

drop policy if exists collections_delete_own on public.recipe_collections;
create policy collections_delete_own on public.recipe_collections
  for delete using (
    owner_id = (select auth.uid())
    or coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
  );

-- `ingredient_nutrition_mappings`: fold admin platform-row writes into write policies
drop policy if exists nutrition_mappings_admin_platform_write on public.ingredient_nutrition_mappings;

drop policy if exists nutrition_mappings_self_write on public.ingredient_nutrition_mappings;
create policy nutrition_mappings_self_write on public.ingredient_nutrition_mappings
  for insert with check (
    owner_id = (select auth.uid())
    or (
      owner_id is null
      and coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
    )
  );

drop policy if exists nutrition_mappings_self_update on public.ingredient_nutrition_mappings;
create policy nutrition_mappings_self_update on public.ingredient_nutrition_mappings
  for update
  using (
    owner_id = (select auth.uid())
    or (
      owner_id is null
      and coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
    )
  )
  with check (
    owner_id = (select auth.uid())
    or (
      owner_id is null
      and coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
    )
  );

drop policy if exists nutrition_mappings_self_delete on public.ingredient_nutrition_mappings;
create policy nutrition_mappings_self_delete on public.ingredient_nutrition_mappings
  for delete using (
    owner_id = (select auth.uid())
    or (
      owner_id is null
      and coalesce((((select auth.jwt()) ->> 'is_admin')::boolean), false)
    )
  );

-- `global_cookbooks`: split admin write out of SELECT
drop policy if exists global_cookbooks_admin_write on public.global_cookbooks;
drop policy if exists global_cookbooks_admin_insert on public.global_cookbooks;
create policy global_cookbooks_admin_insert on public.global_cookbooks
  for insert with check (
    exists (select 1 from public.admins a where a.user_id = (select auth.uid()))
  );
drop policy if exists global_cookbooks_admin_update on public.global_cookbooks;
create policy global_cookbooks_admin_update on public.global_cookbooks
  for update
  using (exists (select 1 from public.admins a where a.user_id = (select auth.uid())))
  with check (exists (select 1 from public.admins a where a.user_id = (select auth.uid())));
drop policy if exists global_cookbooks_admin_delete on public.global_cookbooks;
create policy global_cookbooks_admin_delete on public.global_cookbooks
  for delete using (
    exists (select 1 from public.admins a where a.user_id = (select auth.uid()))
  );

-- `global_toc_entries`: split admin write out of SELECT
drop policy if exists global_toc_entries_admin_write on public.global_toc_entries;
drop policy if exists global_toc_entries_admin_insert on public.global_toc_entries;
create policy global_toc_entries_admin_insert on public.global_toc_entries
  for insert with check (
    exists (select 1 from public.admins a where a.user_id = (select auth.uid()))
  );
drop policy if exists global_toc_entries_admin_update on public.global_toc_entries;
create policy global_toc_entries_admin_update on public.global_toc_entries
  for update
  using (exists (select 1 from public.admins a where a.user_id = (select auth.uid())))
  with check (exists (select 1 from public.admins a where a.user_id = (select auth.uid())));
drop policy if exists global_toc_entries_admin_delete on public.global_toc_entries;
create policy global_toc_entries_admin_delete on public.global_toc_entries
  for delete using (
    exists (select 1 from public.admins a where a.user_id = (select auth.uid()))
  );

-- `profiles`: drop redundant `profiles_self_read` (subsumed by `profiles_public_read`)
-- and combine `profiles_self_update` + `profiles_admin_update` into one policy
drop policy if exists profiles_self_read on public.profiles;
drop policy if exists profiles_self_update on public.profiles;
drop policy if exists profiles_admin_update on public.profiles;
drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles
  for update using (
    (select auth.uid()) = id
    or exists (select 1 from public.admins a where a.user_id = (select auth.uid()))
  );

-- `shopping_list_items`: `shopping_list_items_write_own` (FOR ALL) already covers SELECT
drop policy if exists shopping_list_items_read_own on public.shopping_list_items;

-- ============================================================
-- 6. Fast `sync_entity_counts` RPC for delete reconciliation
-- ============================================================
-- Replaces 7-13 PostgREST `HEAD ... Prefer: count=exact` queries (each paying
-- RLS overhead, e.g. `recipes` took 1,449 ms idle) with a single indexed RPC
-- scoped strictly to `auth.uid()` and verified sharing household co-members.

create or replace function public.sync_entity_counts(
  p_household_id uuid default null,
  p_co_member_ids uuid[] default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_jwt_hh uuid := nullif(auth.jwt() ->> 'household_id', '')::uuid;
  v_own jsonb;
  v_household jsonb := null;
  v_allowed_co_members uuid[];
begin
  if v_uid is null then
    raise exception 'UNAUTHENTICATED' using errcode = '42501';
  end if;

  v_own := jsonb_build_object(
    'recipe_collections', (select count(*)::int from public.recipe_collections where owner_id = v_uid),
    'recipes',            (select count(*)::int from public.recipes            where owner_id = v_uid),
    'recipe_tags',        (select count(*)::int from public.recipe_tags        where owner_id = v_uid),
    'cooking_events',     (select count(*)::int from public.cooking_events     where owner_id = v_uid),
    'multicook_sessions', (select count(*)::int from public.multicook_sessions where owner_id = v_uid),
    'collection_notes',   (select count(*)::int from public.collection_notes   where owner_id = v_uid),
    'conversion_rules',   (select count(*)::int from public.conversion_rules   where owner_id = v_uid)
  );

  if p_household_id is not null
     and p_co_member_ids is not null
     and coalesce(array_length(p_co_member_ids, 1), 0) > 0
     and v_jwt_hh is not null
     and v_jwt_hh = p_household_id
     and exists (
       select 1
       from public.household_members m
       where m.household_id = p_household_id
         and m.user_id = v_uid
         and m.left_at is null
     )
  then
    select coalesce(array_agg(m.user_id), array[]::uuid[])
      into v_allowed_co_members
      from public.household_members m
      where m.household_id = p_household_id
        and m.left_at is null
        and m.library_shared = true
        and m.user_id <> v_uid
        and m.user_id = any(p_co_member_ids);

    if coalesce(array_length(v_allowed_co_members, 1), 0) > 0 then
      v_household := jsonb_build_object(
        'recipe_collections', (select count(*)::int from public.recipe_collections where household_id = p_household_id and owner_id = any(v_allowed_co_members)),
        'recipes',            (select count(*)::int from public.recipes            where household_id = p_household_id and owner_id = any(v_allowed_co_members)),
        'recipe_tags',        (select count(*)::int from public.recipe_tags        where household_id = p_household_id and owner_id = any(v_allowed_co_members)),
        'cooking_events',     (select count(*)::int from public.cooking_events     where household_id = p_household_id and owner_id = any(v_allowed_co_members)),
        'multicook_sessions', (select count(*)::int from public.multicook_sessions where household_id = p_household_id and owner_id = any(v_allowed_co_members)),
        'collection_notes',   (select count(*)::int from public.collection_notes   where household_id = p_household_id and owner_id = any(v_allowed_co_members))
      );
    else
      v_household := jsonb_build_object(
        'recipe_collections', 0,
        'recipes',            0,
        'recipe_tags',        0,
        'cooking_events',     0,
        'multicook_sessions', 0,
        'collection_notes',   0
      );
    end if;
  end if;

  return jsonb_build_object(
    'own', v_own,
    'household', v_household
  );
end;
$$;

revoke all on function public.sync_entity_counts(uuid, uuid[]) from public, anon;
grant execute on function public.sync_entity_counts(uuid, uuid[]) to authenticated;
