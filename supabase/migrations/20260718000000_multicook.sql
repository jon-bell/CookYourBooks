-- Multicook: concurrent multi-recipe cooking sessions + optional AI unified cook plan jobs.
--
-- 1. public.multicook_sessions:
--    Synced local-first session entity (supersedes read-only day CookSession views).
--    Embeds recipes, progress_state, and optional ai_plan as JSONB (mirroring
--    20260709000000_recipe_children_to_jsonb.sql) so cross-device LWW sync stays
--    single-row and atomic.
-- 2. public.multicook_plan_jobs:
--    Async LLM job queue drained by `import-worker` (modeled on remix_jobs) to
--    synthesize vessel/bowl reuse plans, shared prep callouts, oven strategy,
--    and an interleaved step timeline using the caller's BYOK/household key.
-- 3. Household sharing, consolidated worker_has_pending_work(), LLM Cost Center
--    (`llm_usage_report`), and Activity feed (`batch_jobs_report`) wiring.

-- ============================================================
-- 1. public.multicook_sessions
-- ============================================================

create table if not exists public.multicook_sessions (
  id                  uuid primary key default gen_random_uuid(),
  owner_id            uuid not null references public.profiles(id) on delete cascade,
  household_id        uuid,
  title               text not null default '',
  status              text not null default 'ACTIVE'
                        check (status in ('PLANNED', 'ACTIVE', 'COMPLETED')),
  planned_date        date,
  meal_slot           text check (meal_slot is null or meal_slot in ('BREAKFAST', 'LUNCH', 'DINNER', 'SNACK')),
  target_serve_time   text,
  notes               text,
  recipes             jsonb not null default '[]'::jsonb,
  progress_state      jsonb not null default '{}'::jsonb,
  ai_plan             jsonb,
  ai_plan_fingerprint text,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

create index if not exists multicook_sessions_owner_idx
  on public.multicook_sessions(owner_id);
create index if not exists multicook_sessions_owner_updated_id_idx
  on public.multicook_sessions(owner_id, updated_at, id);
create index if not exists multicook_sessions_owner_planned_idx
  on public.multicook_sessions(owner_id, planned_date)
  where planned_date is not null;
create index if not exists multicook_sessions_household_idx
  on public.multicook_sessions(household_id)
  where household_id is not null;
create index if not exists multicook_sessions_household_updated_id_idx
  on public.multicook_sessions(household_id, updated_at, id)
  where household_id is not null;

drop trigger if exists multicook_sessions_updated on public.multicook_sessions;
create trigger multicook_sessions_updated
  before update on public.multicook_sessions
  for each row execute function public.touch_updated_at();

drop trigger if exists multicook_sessions_set_household on public.multicook_sessions;
create trigger multicook_sessions_set_household
  before insert or update of owner_id on public.multicook_sessions
  for each row execute function public.set_owned_row_household();

alter table public.multicook_sessions enable row level security;

-- Claim-based RLS: own branch OR'd first to preserve Supabase Realtime delivery.
drop policy if exists "multicook_sessions_read" on public.multicook_sessions;
create policy "multicook_sessions_read" on public.multicook_sessions
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = (auth.jwt() ->> 'household_id')::uuid
    )
  );

drop policy if exists "multicook_sessions_insert_own" on public.multicook_sessions;
create policy "multicook_sessions_insert_own" on public.multicook_sessions
  for insert with check (owner_id = (select auth.uid()));

drop policy if exists "multicook_sessions_update_own" on public.multicook_sessions;
create policy "multicook_sessions_update_own" on public.multicook_sessions
  for update using (owner_id = (select auth.uid()))
  with check (owner_id = (select auth.uid()));

drop policy if exists "multicook_sessions_delete_own" on public.multicook_sessions;
create policy "multicook_sessions_delete_own" on public.multicook_sessions
  for delete using (owner_id = (select auth.uid()));

alter publication supabase_realtime add table public.multicook_sessions;

-- ============================================================
-- 2. public.multicook_plan_jobs
-- ============================================================

create table if not exists public.multicook_plan_jobs (
  id                  uuid primary key default gen_random_uuid(),
  owner_id            uuid not null references public.profiles(id) on delete cascade,
  household_id        uuid,
  session_id          uuid not null references public.multicook_sessions(id) on delete cascade,
  status              text not null default 'PENDING'
                        check (status in ('PENDING', 'CLAIMED', 'DONE', 'FAILED')),
  provider            text not null default 'gemini'
                        check (provider in ('gemini', 'openai-compatible')),
  model               text not null default '',
  prompt              text not null default '',
  user_note           text not null default '',
  fingerprint         text not null default '',
  input_payload_json  jsonb,
  result_json         jsonb,
  claim_token         text,
  claim_expires_at    timestamptz not null default 'epoch'::timestamptz,
  attempts            int not null default 0,
  last_error          text,
  prompt_tokens       int not null default 0,
  completion_tokens   int not null default 0,
  cost_usd_micros     bigint not null default 0,
  latency_ms          int not null default 0,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

create index if not exists multicook_plan_jobs_owner_status_idx
  on public.multicook_plan_jobs(owner_id, status);
create index if not exists multicook_plan_jobs_claim_idx
  on public.multicook_plan_jobs(status, claim_expires_at);
create index if not exists multicook_plan_jobs_session_created_idx
  on public.multicook_plan_jobs(session_id, created_at desc);
create index if not exists multicook_plan_jobs_owner_updated_id_idx
  on public.multicook_plan_jobs(owner_id, updated_at, id);
create index if not exists multicook_plan_jobs_household_idx
  on public.multicook_plan_jobs(household_id)
  where household_id is not null;

drop trigger if exists multicook_plan_jobs_updated on public.multicook_plan_jobs;
create trigger multicook_plan_jobs_updated
  before update on public.multicook_plan_jobs
  for each row execute function public.touch_updated_at();

drop trigger if exists multicook_plan_jobs_set_household on public.multicook_plan_jobs;
create trigger multicook_plan_jobs_set_household
  before insert or update of owner_id on public.multicook_plan_jobs
  for each row execute function public.set_owned_row_household();

alter table public.multicook_plan_jobs enable row level security;

drop policy if exists "multicook_plan_jobs_read" on public.multicook_plan_jobs;
create policy "multicook_plan_jobs_read" on public.multicook_plan_jobs
  for select using (
    owner_id = (select auth.uid())
    or (
      owner_id <> (select auth.uid())
      and household_id = (auth.jwt() ->> 'household_id')::uuid
    )
  );

drop policy if exists "multicook_plan_jobs_insert_own" on public.multicook_plan_jobs;
create policy "multicook_plan_jobs_insert_own" on public.multicook_plan_jobs
  for insert with check (owner_id = (select auth.uid()));

drop policy if exists "multicook_plan_jobs_update_own" on public.multicook_plan_jobs;
create policy "multicook_plan_jobs_update_own" on public.multicook_plan_jobs
  for update using (owner_id = (select auth.uid()))
  with check (owner_id = (select auth.uid()));

drop policy if exists "multicook_plan_jobs_delete_own" on public.multicook_plan_jobs;
create policy "multicook_plan_jobs_delete_own" on public.multicook_plan_jobs
  for delete using (owner_id = (select auth.uid()));

alter publication supabase_realtime add table public.multicook_plan_jobs;

-- Mock fixtures table for OCR_MOCK_MODE=1 Playwright tests.
create table if not exists public.multicook_plan_test_fixtures (
  id            uuid primary key default gen_random_uuid(),
  session_id    text not null,
  provider      text not null default 'gemini',
  model         text not null default '',
  response_json jsonb,
  error_kind    text,
  latency_ms    int,
  created_at    timestamptz not null default now()
);
alter table public.multicook_plan_test_fixtures enable row level security;

-- ============================================================
-- 3. Multicook AI Plan RPCs
-- ============================================================

create or replace function public.multicook_plan_start(
  p_session_id uuid,
  p_provider text,
  p_model text,
  p_prompt text default '',
  p_user_note text default '',
  p_fingerprint text default '',
  p_input_payload_json jsonb default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  v_owner uuid;
  v_job_id uuid;
begin
  if caller is null then
    raise exception 'Not authenticated';
  end if;
  if p_provider not in ('gemini', 'openai-compatible') then
    raise exception 'Unsupported provider: %', p_provider;
  end if;
  if coalesce(trim(p_model), '') = '' then
    raise exception 'Model is required';
  end if;

  select owner_id into v_owner
    from public.multicook_sessions
    where id = p_session_id;
  if v_owner is null or v_owner <> caller then
    raise exception 'Multicook session not found or not owned by caller';
  end if;

  delete from public.multicook_plan_jobs
    where session_id = p_session_id
      and owner_id = caller
      and status in ('PENDING', 'CLAIMED');

  insert into public.multicook_plan_jobs (
    owner_id, session_id, status, provider, model, prompt,
    user_note, fingerprint, input_payload_json
  ) values (
    caller, p_session_id, 'PENDING', p_provider, trim(p_model),
    coalesce(p_prompt, ''), coalesce(p_user_note, ''),
    coalesce(p_fingerprint, ''), p_input_payload_json
  )
  returning id into v_job_id;

  return v_job_id;
end;
$$;

revoke all on function public.multicook_plan_start(uuid, text, text, text, text, text, jsonb) from public, anon;
grant execute on function public.multicook_plan_start(uuid, text, text, text, text, text, jsonb) to authenticated;

create or replace function public.multicook_plan_cancel(p_job_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  v_updated int;
begin
  if caller is null then
    raise exception 'Not authenticated';
  end if;
  update public.multicook_plan_jobs
    set status = 'FAILED',
        last_error = 'CANCELLED',
        claim_token = null
    where id = p_job_id
      and owner_id = caller
      and status in ('PENDING', 'CLAIMED');
  get diagnostics v_updated = row_count;
  return v_updated > 0;
end;
$$;

revoke all on function public.multicook_plan_cancel(uuid) from public, anon;
grant execute on function public.multicook_plan_cancel(uuid) to authenticated;

create or replace function public.multicook_plan_kick(p_session_id uuid default null)
returns void
language plpgsql
security definer
set search_path = public, vault
as $$
declare
  cfg jsonb;
  url text;
  key text;
  caller uuid := auth.uid();
begin
  if p_session_id is not null and caller is not null then
    if not exists (
      select 1 from public.multicook_plan_jobs
        where session_id = p_session_id and owner_id = caller
    ) then
      return;
    end if;
  end if;

  if p_session_id is null and not public.worker_has_pending_work() then
    return;
  end if;

  select decrypted_secret::jsonb into cfg
    from vault.decrypted_secrets
    where name = 'import_worker_config'
    limit 1;
  if cfg is null then
    raise exception 'OCR_WORKER_NOT_CONFIGURED: vault secret `import_worker_config` is not set. See CLAUDE.md "Setting up the OCR worker".';
  end if;

  url := cfg->>'function_url';
  key := cfg->>'service_role_key';
  if url is null or key is null then
    raise exception 'OCR_WORKER_NOT_CONFIGURED: vault secret `import_worker_config` is missing function_url or service_role_key.';
  end if;

  perform net.http_post(
    url := url,
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || key,
      'Content-Type', 'application/json'
    ),
    body := jsonb_build_object('multicook', true)
  );
end;
$$;

revoke all on function public.multicook_plan_kick(uuid) from public, anon;
grant execute on function public.multicook_plan_kick(uuid) to authenticated;

create or replace function public.multicook_plan_retry(p_job_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  caller uuid := auth.uid();
  v_session_id uuid;
  v_updated int;
begin
  if caller is null then
    raise exception 'Not authenticated';
  end if;

  update public.multicook_plan_jobs
    set status = 'PENDING',
        claim_token = null,
        claim_expires_at = 'epoch'::timestamptz,
        last_error = null
    where id = p_job_id
      and owner_id = caller
      and status = 'FAILED'
    returning session_id into v_session_id;
  get diagnostics v_updated = row_count;

  if v_updated > 0 then
    begin
      perform public.multicook_plan_kick(v_session_id);
    exception when others then
      null;
    end;
  end if;

  return v_updated > 0;
end;
$$;

revoke all on function public.multicook_plan_retry(uuid) from public, anon;
grant execute on function public.multicook_plan_retry(uuid) to authenticated;

-- Worker RPCs (service_role only)

create or replace function public.multicook_plan_claim_next(
  p_worker_id text,
  p_lease_seconds int default 300,
  p_limit int default 4,
  p_only_owner uuid default null
)
returns setof public.multicook_plan_jobs
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.multicook_plan_jobs
    set status = 'PENDING',
        claim_token = null,
        claim_expires_at = 'epoch'::timestamptz
    where status = 'CLAIMED'
      and claim_expires_at < now()
      and (p_only_owner is null or owner_id = p_only_owner);

  return query
  with picked as (
    select id
      from public.multicook_plan_jobs
      where status = 'PENDING'
        and (p_only_owner is null or owner_id = p_only_owner)
      order by created_at asc
      limit greatest(1, least(coalesce(p_limit, 4), 20))
      for update skip locked
  )
  update public.multicook_plan_jobs j
    set status = 'CLAIMED',
        claim_token = p_worker_id,
        claim_expires_at = now() + make_interval(secs => greatest(30, coalesce(p_lease_seconds, 300))),
        attempts = j.attempts + 1
    from picked
    where j.id = picked.id
    returning j.*;
end;
$$;

revoke all on function public.multicook_plan_claim_next(text, int, int, uuid) from public, anon, authenticated;
grant execute on function public.multicook_plan_claim_next(text, int, int, uuid) to service_role;

create or replace function public.multicook_plan_complete(
  p_job_id uuid,
  p_claim_token text,
  p_attempt jsonb,
  p_result jsonb
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_session_id uuid;
  v_owner_id uuid;
  v_fingerprint text;
  v_updated int;
begin
  update public.multicook_plan_jobs
    set status = 'DONE',
        result_json = p_result,
        prompt_tokens = prompt_tokens + coalesce((p_attempt->>'prompt_tokens')::int, 0),
        completion_tokens = completion_tokens + coalesce((p_attempt->>'completion_tokens')::int, 0),
        cost_usd_micros = cost_usd_micros + coalesce((p_attempt->>'cost_usd_micros')::bigint, 0),
        latency_ms = coalesce((p_attempt->>'latency_ms')::int, 0),
        last_error = null,
        claim_token = null
    where id = p_job_id
      and claim_token = p_claim_token
    returning session_id, owner_id, fingerprint
    into v_session_id, v_owner_id, v_fingerprint;
  get diagnostics v_updated = row_count;

  if v_updated > 0 and v_session_id is not null then
    update public.multicook_sessions
      set ai_plan = p_result,
          ai_plan_fingerprint = nullif(v_fingerprint, '')
      where id = v_session_id
        and owner_id = v_owner_id;
  end if;

  return v_updated > 0;
end;
$$;

revoke all on function public.multicook_plan_complete(uuid, text, jsonb, jsonb) from public, anon, authenticated;
grant execute on function public.multicook_plan_complete(uuid, text, jsonb, jsonb) to service_role;

create or replace function public.multicook_plan_fail(
  p_job_id uuid,
  p_claim_token text,
  p_attempt jsonb,
  p_next_state text
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_updated int;
begin
  if p_next_state not in ('PENDING', 'FAILED') then
    raise exception 'Invalid next state: %', p_next_state;
  end if;

  update public.multicook_plan_jobs
    set status = p_next_state,
        prompt_tokens = prompt_tokens + coalesce((p_attempt->>'prompt_tokens')::int, 0),
        completion_tokens = completion_tokens + coalesce((p_attempt->>'completion_tokens')::int, 0),
        cost_usd_micros = cost_usd_micros + coalesce((p_attempt->>'cost_usd_micros')::bigint, 0),
        latency_ms = coalesce((p_attempt->>'latency_ms')::int, 0),
        last_error = p_attempt->>'error_message',
        claim_token = null,
        claim_expires_at = 'epoch'::timestamptz
    where id = p_job_id
      and claim_token = p_claim_token;
  get diagnostics v_updated = row_count;
  return v_updated > 0;
end;
$$;

revoke all on function public.multicook_plan_fail(uuid, text, jsonb, text) from public, anon, authenticated;
grant execute on function public.multicook_plan_fail(uuid, text, jsonb, text) to service_role;

-- ============================================================
-- 4. Update refresh_household_denorm (all 14 existing + 2 new)
-- ============================================================

create or replace function public.refresh_household_denorm(p_owner uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_hh uuid;
begin
  set local statement_timeout = '120s';
  perform set_config('app.denorm_in_progress', 'on', true);
  v_hh := public.owner_shared_household(p_owner);
  update public.recipe_collections    set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.recipes               set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.cooking_events        set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.recipe_tags           set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.collection_notes      set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  -- LLM Cost Center cost tables:
  update public.import_item_attempts  set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.bakeoff_variants      set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.rewrite_jobs          set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.misc_llm_usage        set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.remix_jobs            set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  -- Activity feed queues:
  update public.recipe_embedding_jobs set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.recipe_cover_jobs     set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  -- Data Usage transfer events:
  update public.sync_transfer_events  set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  -- Feedback reports:
  update public.feedback_reports      set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  -- Multicook:
  update public.multicook_sessions    set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  update public.multicook_plan_jobs   set household_id = v_hh where owner_id = p_owner and household_id is distinct from v_hh;
  perform set_config('app.denorm_in_progress', '', true);
end;
$$;
revoke all on function public.refresh_household_denorm(uuid) from public, anon, authenticated;

-- ============================================================
-- 5. Update worker_has_pending_work (consolidated worker-tick)
-- ============================================================

create or replace function public.worker_has_pending_work()
returns boolean
language sql
security definer
set search_path to 'public'
stable
as $$
  select
       exists (select 1 from public.import_items
                 where status = 'PENDING')
    or exists (select 1 from public.import_items
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.import_item_variant_results
                 where status = 'PENDING')
    or exists (select 1 from public.import_item_variant_results
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.bakeoff_variants
                 where status = 'PENDING')
    or exists (select 1 from public.bakeoff_variants
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.rewrite_jobs
                 where status = 'PENDING')
    or exists (select 1 from public.rewrite_jobs
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.recipe_cover_jobs
                 where status = 'PENDING')
    or exists (select 1 from public.recipe_cover_jobs
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.collection_cover_jobs
                 where status = 'PENDING')
    or exists (select 1 from public.collection_cover_jobs
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.recipe_embedding_jobs
                 where status = 'PENDING')
    or exists (select 1 from public.recipe_embedding_jobs
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.remix_jobs
                 where status = 'PENDING')
    or exists (select 1 from public.remix_jobs
                 where status = 'CLAIMED' and claim_expires_at < now())
    or exists (select 1 from public.multicook_plan_jobs
                 where status = 'PENDING')
    or exists (select 1 from public.multicook_plan_jobs
                 where status = 'CLAIMED' and claim_expires_at < now());
$$;

revoke all on function public.worker_has_pending_work() from public;

-- ============================================================
-- 6. Update llm_usage_report (Cost Center metering)
-- ============================================================

drop view if exists public.llm_usage_report;
create view public.llm_usage_report with (security_invoker = true) as
  select
    a.id,
    'ocr'::text                              as feature,
    a.owner_id,
    a.household_id,
    a.provider,
    a.model,
    coalesce(a.prompt_tokens, 0)             as prompt_tokens,
    coalesce(a.completion_tokens, 0)         as completion_tokens,
    coalesce(a.cost_usd_micros, 0)::bigint   as cost_usd_micros,
    coalesce(a.latency_ms, 0)                as latency_ms,
    a.error_kind,
    (a.error_kind = 'OK')                    as succeeded,
    coalesce(a.key_owner_id, a.owner_id)     as key_owner_id,
    k.key_fingerprint,
    a.item_id::text                          as produced_ref,
    'IMPORT_ITEM'::text                      as produced_kind,
    coalesce(a.started_at, a.finished_at)    as created_at
  from public.import_item_attempts a
  left join public.user_ocr_keys k
    on k.owner_id = coalesce(a.key_owner_id, a.owner_id) and k.provider = a.provider

  union all
  select
    v.id,
    'bakeoff'::text,
    v.owner_id,
    v.household_id,
    v.provider,
    v.model,
    coalesce(v.prompt_tokens, 0),
    coalesce(v.completion_tokens, 0),
    coalesce(v.cost_usd_micros, 0)::bigint,
    coalesce(v.latency_ms, 0),
    v.error_kind,
    (coalesce(v.error_kind, '') = 'OK'),
    v.owner_id,
    k.key_fingerprint,
    v.run_id::text,
    'BAKEOFF_RUN'::text,
    v.created_at
  from public.bakeoff_variants v
  left join public.user_ocr_keys k
    on k.owner_id = v.owner_id and k.provider = v.provider
  where v.status in ('DONE', 'FAILED')

  union all
  select
    j.id,
    'rewrite'::text,
    j.owner_id,
    j.household_id,
    j.provider,
    j.model,
    coalesce(j.prompt_tokens, 0),
    coalesce(j.completion_tokens, 0),
    coalesce(j.cost_usd_micros, 0)::bigint,
    coalesce(j.latency_ms, 0),
    case when j.status = 'DONE' then 'OK' else 'OTHER' end,
    (j.status = 'DONE'),
    j.owner_id,
    k.key_fingerprint,
    j.recipe_id::text,
    'RECIPE'::text,
    j.created_at
  from public.rewrite_jobs j
  left join public.user_ocr_keys k
    on k.owner_id = j.owner_id and k.provider = j.provider
  where j.status in ('DONE', 'FAILED')

  union all
  select
    m.id,
    m.feature,
    m.owner_id,
    m.household_id,
    m.provider,
    m.model,
    coalesce(m.prompt_tokens, 0),
    coalesce(m.completion_tokens, 0),
    coalesce(m.cost_usd_micros, 0)::bigint,
    coalesce(m.latency_ms, 0),
    m.error_kind,
    (coalesce(m.error_kind, 'OK') = 'OK'),
    coalesce(m.key_owner_id, m.owner_id),
    k.key_fingerprint,
    m.produced_ref,
    m.produced_kind,
    m.created_at
  from public.misc_llm_usage m
  left join public.user_ocr_keys k
    on k.owner_id = coalesce(m.key_owner_id, m.owner_id) and k.provider = m.provider

  union all
  select
    r.id,
    'remix'::text,
    r.owner_id,
    r.household_id,
    r.provider,
    r.model,
    coalesce(r.prompt_tokens, 0),
    coalesce(r.completion_tokens, 0),
    coalesce(r.cost_usd_micros, 0)::bigint,
    coalesce(r.latency_ms, 0),
    case when r.status = 'DONE' then 'OK' else 'OTHER' end,
    (r.status = 'DONE'),
    r.owner_id,
    k.key_fingerprint,
    r.recipe_id::text,
    'RECIPE'::text,
    r.created_at
  from public.remix_jobs r
  left join public.user_ocr_keys k
    on k.owner_id = r.owner_id and k.provider = r.provider
  where r.status in ('DONE', 'FAILED')

  union all
  select
    mc.id,
    'multicook'::text,
    mc.owner_id,
    mc.household_id,
    mc.provider,
    mc.model,
    coalesce(mc.prompt_tokens, 0),
    coalesce(mc.completion_tokens, 0),
    coalesce(mc.cost_usd_micros, 0)::bigint,
    coalesce(mc.latency_ms, 0),
    case when mc.status = 'DONE' then 'OK' else 'OTHER' end,
    (mc.status = 'DONE'),
    mc.owner_id,
    k.key_fingerprint,
    mc.session_id::text,
    'MULTICOOK_SESSION'::text,
    mc.created_at
  from public.multicook_plan_jobs mc
  left join public.user_ocr_keys k
    on k.owner_id = mc.owner_id and k.provider = mc.provider
  where mc.status in ('DONE', 'FAILED');

grant select on public.llm_usage_report to authenticated;

-- ============================================================
-- 7. Update batch_jobs_report (Activity feed)
-- ============================================================

drop view if exists public.batch_jobs_report;
create view public.batch_jobs_report with (security_invoker = true) as
  select
    'ocr'::text                                                                 as kind,
    b.id                                                                        as id,
    b.owner_id                                                                  as owner_id,
    null::uuid                                                                  as household_id,
    b.owner_id                                                                  as requested_by,
    case
      when count(*) filter (where i.status in ('PENDING', 'CLAIMED', 'NEEDS_FALLBACK')) > 0 then 'running'
      when count(*) filter (where i.status = 'OCR_FAILED') > 0 then 'failed'
      else 'done'
    end                                                                         as status,
    b.created_at                                                                as created_at,
    greatest(b.updated_at, max(i.updated_at))                                   as updated_at,
    null::int                                                                   as attempts,
    null::text                                                                  as last_error,
    'batch'::text                                                               as target_kind,
    b.id::text                                                                  as target_id,
    count(*) filter (where i.status in ('PENDING', 'CLAIMED', 'NEEDS_FALLBACK'))::int as pending_count,
    count(*) filter (where i.status in ('OCR_DONE', 'REVIEWED'))::int           as done_count,
    count(*) filter (where i.status = 'OCR_FAILED')::int                        as failed_count
  from public.import_batches b
  join public.import_items i on i.batch_id = b.id and i.status <> 'DISCARDED'
  group by b.id

  union all
  select
    'bakeoff', v.id, v.owner_id, v.household_id, v.owner_id,
    case v.status when 'PENDING' then 'pending' when 'CLAIMED' then 'running'
                  when 'DONE' then 'done' else 'failed' end,
    v.created_at, v.updated_at, v.attempts, coalesce(v.error_message, v.error_kind),
    null::text, v.run_id::text,
    null::int, null::int, null::int
  from public.bakeoff_variants v

  union all
  select
    'rewrite', j.id, j.owner_id, j.household_id, j.owner_id,
    case j.status when 'PENDING' then 'pending' when 'CLAIMED' then 'running'
                  when 'DONE' then 'done' else 'failed' end,
    j.created_at, j.updated_at, j.attempts, j.last_error,
    'recipe'::text, j.recipe_id::text,
    null::int, null::int, null::int
  from public.rewrite_jobs j

  union all
  select
    'remix', r.id, r.owner_id, r.household_id, r.owner_id,
    case r.status when 'PENDING' then 'pending' when 'CLAIMED' then 'running'
                  when 'DONE' then 'done' else 'failed' end,
    r.created_at, r.updated_at, r.attempts, r.last_error,
    'recipe'::text, r.recipe_id::text,
    null::int, null::int, null::int
  from public.remix_jobs r

  union all
  select
    'embedding', e.id, e.owner_id, e.household_id, e.owner_id,
    case e.status when 'PENDING' then 'pending' when 'CLAIMED' then 'running'
                  when 'DONE' then 'done' else 'failed' end,
    e.created_at, e.updated_at, e.attempts, e.last_error,
    'recipe'::text, e.recipe_id::text,
    null::int, null::int, null::int
  from public.recipe_embedding_jobs e

  union all
  select
    'cover', c.id, c.owner_id, c.household_id, c.requested_by,
    case c.status when 'PENDING' then 'pending' when 'CLAIMED' then 'running'
                  when 'DONE' then 'done' else 'failed' end,
    c.created_at, c.updated_at, c.attempts, c.last_error,
    'recipe'::text, c.recipe_id::text,
    null::int, null::int, null::int
  from public.recipe_cover_jobs c

  union all
  select
    'multicook', mc.id, mc.owner_id, mc.household_id, mc.owner_id,
    case mc.status when 'PENDING' then 'pending' when 'CLAIMED' then 'running'
                   when 'DONE' then 'done' else 'failed' end,
    mc.created_at, mc.updated_at, mc.attempts, mc.last_error,
    'multicook'::text, mc.session_id::text,
    null::int, null::int, null::int
  from public.multicook_plan_jobs mc;

grant select on public.batch_jobs_report to authenticated;

analyze public.multicook_sessions;
analyze public.multicook_plan_jobs;
