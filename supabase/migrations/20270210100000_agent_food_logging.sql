-- T-333 (ADR-115): scoped personal access tokens for an external agent (voice food logging).
-- The agent never gets the user's Google/Supabase session: it presents a revocable PAT to the
-- `agent` Edge Function, which derives the user server-side and may only run the food-diary
-- operations below. Token plaintext is returned once by create_agent_token; only its SHA-256
-- hash is stored. The agent_* operation functions take an explicit user id, are security
-- definer (so cooking_impact and the diary writes work without a caller JWT) and are granted
-- to service_role only: every ownership check is inside them.

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------------
-- Diary entries remember who created them, so agent undo can never delete
-- entries the user logged in the app.
-- ---------------------------------------------------------------------------
alter table public.food_log_entries
  add column created_via text not null default 'app'
    check (created_via in ('app', 'agent'));

create index food_log_entries_agent_idx
  on public.food_log_entries (user_id, created_via)
  where created_via = 'agent';

-- ---------------------------------------------------------------------------
-- agent_tokens
-- ---------------------------------------------------------------------------
create table public.agent_tokens (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references auth.users (id) on delete cascade,
  name         text not null check (char_length(btrim(name)) between 1 and 60),
  token_hash   text not null unique check (token_hash ~ '^[0-9a-f]{64}$'),
  scopes       text[] not null default array['food:search', 'food:log', 'food:undo', 'food:summary']
    check (cardinality(scopes) > 0
      and scopes <@ array['food:search', 'food:log', 'food:undo', 'food:summary']),
  created_at   timestamptz not null default now(),
  expires_at   timestamptz,
  revoked_at   timestamptz,
  last_used_at timestamptz,
  check (expires_at is null or expires_at > created_at)
);

create index agent_tokens_user_idx on public.agent_tokens (user_id);

alter table public.agent_tokens enable row level security;
alter table public.agent_tokens force row level security;
-- No policies and no grants for anon/authenticated: token rows (above all the hash) are only
-- reachable through the RPCs below and the Edge Function's secret-key client.
revoke all on table public.agent_tokens from public, anon, authenticated;
grant all on table public.agent_tokens to service_role;

-- ---------------------------------------------------------------------------
-- agent_audit_log: one row per agent operation; doubles as the idempotency
-- store for mutations (unique key per user + operation).
-- ---------------------------------------------------------------------------
create table public.agent_audit_log (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references auth.users (id) on delete cascade,
  token_id        uuid references public.agent_tokens (id) on delete set null,
  operation       text not null check (operation in ('search', 'log_food', 'log_comida', 'undo', 'day_summary')),
  idempotency_key text check (idempotency_key is null or char_length(idempotency_key) between 8 and 128),
  request_hash    text,
  response        jsonb,
  created_at      timestamptz not null default now()
);

create unique index agent_audit_log_idempotency_key
  on public.agent_audit_log (user_id, operation, idempotency_key)
  where idempotency_key is not null;
create index agent_audit_log_token_time_idx
  on public.agent_audit_log (token_id, created_at desc);

alter table public.agent_audit_log enable row level security;
alter table public.agent_audit_log force row level security;
revoke all on table public.agent_audit_log from public, anon, authenticated;
grant all on table public.agent_audit_log to service_role;

-- ---------------------------------------------------------------------------
-- Token management RPCs (the signed-in user manages their own tokens; the
-- Android UI for this is a follow-up, an authenticated session can call
-- these today).
-- ---------------------------------------------------------------------------
create function public.create_agent_token(
  p_name text,
  p_expires_at timestamptz default null,
  p_scopes text[] default null)
returns table (id uuid, token text, name text, scopes text[], expires_at timestamptz)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid    uuid := auth.uid();
  v_name   text := btrim(coalesce(p_name, ''));
  v_scopes text[] := coalesce(p_scopes, array['food:search', 'food:log', 'food:undo', 'food:summary']);
  v_token  text;
  v_id     uuid;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if char_length(v_name) not between 1 and 60 then
    raise exception 'name must have 1 to 60 characters' using errcode = '22023';
  end if;
  if cardinality(v_scopes) = 0
     or not (v_scopes <@ array['food:search', 'food:log', 'food:undo', 'food:summary']) then
    raise exception 'unknown scope' using errcode = '22023';
  end if;
  if p_expires_at is not null and p_expires_at <= now() then
    raise exception 'expires_at must be in the future' using errcode = '22023';
  end if;

  -- Serialize creations per user so the active-token cap cannot be raced.
  perform pg_advisory_xact_lock(hashtext('agent_tokens:' || v_uid::text));
  if (select count(*) from public.agent_tokens t
      where t.user_id = v_uid and t.revoked_at is null
        and (t.expires_at is null or t.expires_at > now())) >= 5 then
    raise exception 'too many active agent tokens' using errcode = '54000';
  end if;

  v_token := 'af_agent_' || encode(extensions.gen_random_bytes(32), 'hex');
  insert into public.agent_tokens (user_id, name, token_hash, scopes, expires_at)
  values (v_uid, v_name,
          encode(extensions.digest(v_token, 'sha256'), 'hex'),
          v_scopes, p_expires_at)
  returning agent_tokens.id into v_id;

  return query select v_id, v_token, v_name, v_scopes, p_expires_at;
end;
$$;

revoke execute on function public.create_agent_token(text, timestamptz, text[]) from public, anon;
grant execute on function public.create_agent_token(text, timestamptz, text[]) to authenticated;

create function public.list_agent_tokens()
returns table (id uuid, name text, scopes text[], created_at timestamptz,
               expires_at timestamptz, revoked_at timestamptz, last_used_at timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select t.id, t.name, t.scopes, t.created_at, t.expires_at, t.revoked_at, t.last_used_at
  from public.agent_tokens t
  where t.user_id = (select auth.uid())
  order by t.created_at desc
$$;

revoke execute on function public.list_agent_tokens() from public, anon;
grant execute on function public.list_agent_tokens() to authenticated;

create function public.revoke_agent_token(p_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_rows integer;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  update public.agent_tokens
  set revoked_at = now()
  where id = p_id and user_id = v_uid and revoked_at is null;
  get diagnostics v_rows = row_count;
  return v_rows > 0;
end;
$$;

revoke execute on function public.revoke_agent_token(uuid) from public, anon;
grant execute on function public.revoke_agent_token(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Internal helpers (service_role only, via the operation functions below)
-- ---------------------------------------------------------------------------
create function public.agent_entry_json(e public.food_log_entries)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'id', e.id,
    'log_date', e.log_date,
    'meal_slot_id', e.meal_slot_id,
    'food_id', e.food_id,
    'food_name', e.food_name,
    'amount', e.amount,
    'portion_label', e.portion_label,
    'kcal', e.kcal,
    'protein_g', e.protein_g,
    'carbs_g', e.carbs_g,
    'fat_g', e.fat_g,
    'cooking_method', e.cooking_method,
    'group_id', e.group_id,
    'group_name', e.group_name,
    'created_via', e.created_via)
$$;

revoke execute on function public.agent_entry_json(public.food_log_entries) from public, anon, authenticated;
grant execute on function public.agent_entry_json(public.food_log_entries) to service_role;

-- Resolves a meal slot of p_user by id, then by code, then by label
-- (case/accent-insensitive). Raises P0002 when nothing matches.
create function public.agent_resolve_meal_slot(
  p_user uuid, p_slot_id uuid, p_code text, p_label text)
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if p_slot_id is not null then
    select s.id into v_id from public.meal_slots s
    where s.id = p_slot_id and s.user_id = p_user;
  elsif p_code is not null then
    if p_code not in ('breakfast', 'lunch', 'snack', 'dinner') then
      raise exception 'unknown meal slot code' using errcode = '22023';
    end if;
    select s.id into v_id from public.meal_slots s
    where s.user_id = p_user and s.code = p_code::public.meal_type
    order by s.position limit 1;
  elsif p_label is not null then
    select s.id into v_id from public.meal_slots s
    where s.user_id = p_user
      and public.immutable_unaccent(lower(btrim(s.label)))
          = public.immutable_unaccent(lower(btrim(p_label)))
    order by s.position limit 1;
  end if;
  if v_id is null then
    raise exception 'meal slot not found' using errcode = 'P0002';
  end if;
  return v_id;
end;
$$;

revoke execute on function public.agent_resolve_meal_slot(uuid, uuid, text, text) from public, anon, authenticated;
grant execute on function public.agent_resolve_meal_slot(uuid, uuid, text, text) to service_role;

create function public.agent_day_totals(p_user uuid, p_date date, p_slot_id uuid default null)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'kcal', coalesce(sum(e.kcal), 0),
    'protein_g', coalesce(sum(e.protein_g), 0),
    'carbs_g', coalesce(sum(e.carbs_g), 0),
    'fat_g', coalesce(sum(e.fat_g), 0),
    'entries', count(e.id))
  from public.food_log_entries e
  where e.user_id = p_user and e.log_date = p_date
    and (p_slot_id is null or e.meal_slot_id = p_slot_id)
$$;

revoke execute on function public.agent_day_totals(uuid, date, uuid) from public, anon, authenticated;
grant execute on function public.agent_day_totals(uuid, date, uuid) to service_role;

-- ---------------------------------------------------------------------------
-- search: saved comidas + already-registered foods matching the query.
-- Foods are the user's personal foods plus OFF foods they have logged
-- before (never the whole catalogue). Ranked exact > prefix > substring,
-- then most used, then most recent.
-- ---------------------------------------------------------------------------
create function public.agent_search_candidates(
  p_user_id uuid, p_query text, p_limit int default 10)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_q text := public.immutable_unaccent(lower(btrim(coalesce(p_query, ''))));
  v_limit int := least(greatest(coalesce(p_limit, 10), 1), 25);
  v_result jsonb;
begin
  if char_length(v_q) < 2 then
    raise exception 'query must have at least 2 characters' using errcode = '22023';
  end if;

  with matched_foods as (
    select f.*,
      case
        when public.immutable_unaccent(lower(f.name)) = v_q then 0
        when public.immutable_unaccent(lower(f.name)) like v_q || '%' then 1
        else 2
      end as rank_group,
      usage.use_count, usage.last_amount, usage.last_portion_label, usage.last_used_at,
      exists (select 1 from public.favorite_foods fav
              where fav.user_id = p_user_id and fav.food_id = f.id) as is_favourite
    from public.foods f
    left join lateral (
      select count(*) as use_count,
             (array_agg(e.amount order by e.created_at desc))[1] as last_amount,
             (array_agg(e.portion_label order by e.created_at desc))[1] as last_portion_label,
             max(e.created_at) as last_used_at
      from public.food_log_entries e
      where e.user_id = p_user_id and e.food_id = f.id
    ) usage on true
    where (f.source = 'user' and f.created_by = p_user_id
           or f.source = 'off' and usage.use_count > 0)
      and public.immutable_unaccent(lower(f.name || ' ' || coalesce(f.brand, '')))
          like '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%' escape '\'
  ),
  foods_json as (
    select coalesce(jsonb_agg(item order by rank_group, use_count desc nulls last,
                              last_used_at desc nulls last, name), '[]'::jsonb) as items
    from (
      select rank_group, use_count, last_used_at, name,
        jsonb_build_object(
          'kind', 'food',
          'id', id,
          'name', name,
          'brand', brand,
          'source', source,
          'base_unit', base_unit,
          'kcal_100', kcal_100,
          'protein_100', protein_100,
          'carbs_100', carbs_100,
          'fat_100', fat_100,
          'serving_label', serving_label,
          'serving_amount', serving_amount,
          'portions', coalesce((
            select jsonb_agg(jsonb_build_object('id', p.id, 'label', p.label, 'amount', p.amount)
                             order by p.position)
            from public.food_portions p where p.food_id = matched_foods.id), '[]'::jsonb),
          'use_count', coalesce(use_count, 0),
          'last_amount', last_amount,
          'last_portion_label', last_portion_label,
          'is_favourite', is_favourite) as item
      from matched_foods
      order by rank_group, use_count desc nulls last, last_used_at desc nulls last, name
      limit v_limit
    ) ranked
  ),
  matched_comidas as (
    select t.*,
      case
        when public.immutable_unaccent(lower(t.name)) = v_q then 0
        when public.immutable_unaccent(lower(t.name)) like v_q || '%' then 1
        else 2
      end as rank_group,
      (select count(*) from public.meal_template_items i where i.template_id = t.id) as item_count,
      (select coalesce(sum(round(f.kcal_100 * i.amount / 100, 1) + c.added_kcal), 0)
       from public.meal_template_items i
       join public.foods f on f.id = i.food_id
       cross join lateral (
         select case when f.base_unit = 'g' then i.cooking_method
                     else 'raw'::public.food_cooking_method end as method
       ) m
       cross join lateral public.cooking_impact(m.method, i.amount, p_user_id) c
       where i.template_id = t.id) as total_kcal,
      usage.use_count, usage.last_used_at
    from public.meal_templates t
    left join lateral (
      select count(distinct e.group_id) as use_count, max(e.created_at) as last_used_at
      from public.food_log_entries e
      where e.user_id = p_user_id and e.group_name = t.name
    ) usage on true
    where t.user_id = p_user_id
      and public.immutable_unaccent(lower(t.name))
          like '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%' escape '\'
  ),
  comidas_json as (
    select coalesce(jsonb_agg(item order by rank_group, use_count desc nulls last,
                              last_used_at desc nulls last, name), '[]'::jsonb) as items
    from (
      select rank_group, use_count, last_used_at, name,
        jsonb_build_object(
          'kind', 'comida',
          'id', id,
          'name', name,
          'meal_slot_id', meal_slot_id,
          'item_count', item_count,
          'total_kcal', total_kcal,
          'use_count', coalesce(use_count, 0)) as item
      from matched_comidas
      order by rank_group, use_count desc nulls last, last_used_at desc nulls last, name
      limit v_limit
    ) ranked
  )
  select jsonb_build_object(
    'comidas', (select items from comidas_json),
    'foods', (select items from foods_json))
  into v_result;

  return v_result;
end;
$$;

revoke execute on function public.agent_search_candidates(uuid, text, int) from public, anon, authenticated;
grant execute on function public.agent_search_candidates(uuid, text, int) to service_role;

-- ---------------------------------------------------------------------------
-- log_food: one diary entry with the same snapshot math as
-- apply_meal_defaults (round to tenths + cooking impact; ml is always raw).
-- ---------------------------------------------------------------------------
create function public.agent_log_food(
  p_user_id uuid,
  p_food_id uuid,
  p_log_date date,
  p_meal_slot_id uuid default null,
  p_meal_slot_code text default null,
  p_meal_slot_label text default null,
  p_amount numeric default null,
  p_portion_label text default null,
  p_cooking_method text default 'raw')
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_food public.foods%rowtype;
  v_slot uuid;
  v_method public.food_cooking_method;
  v_entry public.food_log_entries%rowtype;
begin
  if p_log_date is null then
    raise exception 'log date is required' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount > 5000 then
    raise exception 'amount must be between 0 and 5000' using errcode = '22023';
  end if;

  select * into v_food from public.foods f
  where f.id = p_food_id
    and (f.source = 'off' or f.created_by = p_user_id);
  if not found then
    raise exception 'food not found' using errcode = 'P0002';
  end if;

  v_slot := public.agent_resolve_meal_slot(p_user_id, p_meal_slot_id, p_meal_slot_code, p_meal_slot_label);
  v_method := case when v_food.base_unit = 'g'
                   then coalesce(p_cooking_method, 'raw')::public.food_cooking_method
                   else 'raw'::public.food_cooking_method end;

  insert into public.food_log_entries (
    user_id, log_date, meal_slot_id, food_id, amount, portion_label, food_name,
    kcal, protein_g, carbs_g, fat_g, cooking_method, cooking_oil_retained_g, created_via)
  select p_user_id, p_log_date, v_slot, v_food.id, p_amount,
         nullif(btrim(coalesce(p_portion_label, '')), ''), v_food.name,
         round(v_food.kcal_100 * p_amount / 100, 1) + c.added_kcal,
         round(v_food.protein_100 * p_amount / 100, 1),
         round(v_food.carbs_100 * p_amount / 100, 1),
         round(v_food.fat_100 * p_amount / 100, 1) + c.added_fat_g,
         v_method,
         case when v_method = 'raw' then null else c.added_fat_g end,
         'agent'
  from public.cooking_impact(v_method, p_amount, p_user_id) c
  returning * into v_entry;

  return jsonb_build_object(
    'entry', public.agent_entry_json(v_entry),
    'meal_totals', public.agent_day_totals(p_user_id, p_log_date, v_slot),
    'day_totals', public.agent_day_totals(p_user_id, p_log_date));
end;
$$;

revoke execute on function public.agent_log_food(uuid, uuid, date, uuid, text, text, numeric, text, text)
  from public, anon, authenticated;
grant execute on function public.agent_log_food(uuid, uuid, date, uuid, text, text, numeric, text, text)
  to service_role;

-- ---------------------------------------------------------------------------
-- log_comida: expands a saved comida into grouped entries, mirroring
-- apply_meal_defaults, atomically.
-- ---------------------------------------------------------------------------
create function public.agent_log_comida(
  p_user_id uuid,
  p_template_id uuid,
  p_log_date date,
  p_meal_slot_id uuid default null,
  p_meal_slot_code text default null,
  p_meal_slot_label text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_template public.meal_templates%rowtype;
  v_slot uuid;
  v_group uuid := gen_random_uuid();
  v_entries jsonb := '[]'::jsonb;
  v_item record;
  v_entry public.food_log_entries%rowtype;
begin
  if p_log_date is null then
    raise exception 'log date is required' using errcode = '22023';
  end if;

  select * into v_template from public.meal_templates t
  where t.id = p_template_id and t.user_id = p_user_id;
  if not found then
    raise exception 'comida not found' using errcode = 'P0002';
  end if;

  -- Fail loudly on dirty data instead of silently logging a partial comida:
  -- an item pointing at another user's personal food must never be skipped.
  if exists (
    select 1 from public.meal_template_items i
    join public.foods f on f.id = i.food_id
    where i.template_id = v_template.id
      and not (f.source = 'off' or f.created_by = p_user_id)
  ) then
    raise exception 'comida contains foods that are not available'
      using errcode = '22023';
  end if;

  v_slot := public.agent_resolve_meal_slot(
    p_user_id,
    coalesce(p_meal_slot_id,
             case when p_meal_slot_code is null and p_meal_slot_label is null
                  then v_template.meal_slot_id end),
    p_meal_slot_code, p_meal_slot_label);

  -- Insert item by item in template position order so the returned entries
  -- (and the diary grouping) follow the comida as the user built it.
  for v_item in
    select i.amount, i.portion_label, f.id as food_id, f.name as food_name,
           f.base_unit, f.kcal_100, f.protein_100, f.carbs_100, f.fat_100,
           case when f.base_unit = 'g' then i.cooking_method
                else 'raw'::public.food_cooking_method end as method
    from public.meal_template_items i
    join public.foods f on f.id = i.food_id
    where i.template_id = v_template.id
    order by i.position
  loop
    insert into public.food_log_entries (
      user_id, log_date, meal_slot_id, food_id, amount, portion_label, food_name,
      kcal, protein_g, carbs_g, fat_g, cooking_method, cooking_oil_retained_g,
      group_id, group_name, created_via)
    select p_user_id, p_log_date, v_slot, v_item.food_id, v_item.amount,
           v_item.portion_label, v_item.food_name,
           round(v_item.kcal_100 * v_item.amount / 100, 1) + c.added_kcal,
           round(v_item.protein_100 * v_item.amount / 100, 1),
           round(v_item.carbs_100 * v_item.amount / 100, 1),
           round(v_item.fat_100 * v_item.amount / 100, 1) + c.added_fat_g,
           v_item.method,
           case when v_item.method = 'raw' then null else c.added_fat_g end,
           v_group, btrim(v_template.name), 'agent'
    from public.cooking_impact(v_item.method, v_item.amount, p_user_id) c
    returning * into v_entry;
    v_entries := v_entries || public.agent_entry_json(v_entry);
  end loop;

  if jsonb_array_length(v_entries) = 0 then
    raise exception 'comida has no loggable items' using errcode = 'P0002';
  end if;

  return jsonb_build_object(
    'group_id', v_group,
    'group_name', btrim(v_template.name),
    'entries', v_entries,
    'meal_totals', public.agent_day_totals(p_user_id, p_log_date, v_slot),
    'day_totals', public.agent_day_totals(p_user_id, p_log_date));
end;
$$;

revoke execute on function public.agent_log_comida(uuid, uuid, date, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.agent_log_comida(uuid, uuid, date, uuid, text, text)
  to service_role;

-- ---------------------------------------------------------------------------
-- undo: deletes only this user's agent-created entries, by ids or group.
-- ---------------------------------------------------------------------------
create function public.agent_undo(
  p_user_id uuid,
  p_entry_ids uuid[] default null,
  p_group_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_deleted uuid[];
begin
  if (p_entry_ids is null or cardinality(p_entry_ids) = 0) and p_group_id is null then
    raise exception 'entry_ids or group_id is required' using errcode = '22023';
  end if;

  with deleted as (
    delete from public.food_log_entries e
    where e.user_id = p_user_id
      and e.created_via = 'agent'
      and (e.id = any (coalesce(p_entry_ids, array[]::uuid[]))
           or (p_group_id is not null and e.group_id = p_group_id))
    returning e.id
  )
  select coalesce(array_agg(id), array[]::uuid[]) into v_deleted from deleted;

  return jsonb_build_object(
    'deleted', coalesce(cardinality(v_deleted), 0),
    'entry_ids', to_jsonb(v_deleted));
end;
$$;

revoke execute on function public.agent_undo(uuid, uuid[], uuid) from public, anon, authenticated;
grant execute on function public.agent_undo(uuid, uuid[], uuid) to service_role;

-- ---------------------------------------------------------------------------
-- day_summary: the day's entries grouped by meal slot, with totals.
-- ---------------------------------------------------------------------------
create function public.agent_day_summary(p_user_id uuid, p_log_date date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_meals jsonb;
begin
  if p_log_date is null then
    raise exception 'log date is required' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(meal order by position), '[]'::jsonb) into v_meals
  from (
    select s.position,
      jsonb_build_object(
        'meal_slot_id', s.id,
        'code', s.code,
        'label', s.label,
        'entries', coalesce((
          select jsonb_agg(public.agent_entry_json(e) order by e.created_at, e.id)
          from public.food_log_entries e
          where e.user_id = p_user_id and e.log_date = p_log_date and e.meal_slot_id = s.id
        ), '[]'::jsonb),
        'totals', public.agent_day_totals(p_user_id, p_log_date, s.id)) as meal
    from public.meal_slots s
    where s.user_id = p_user_id
  ) meals;

  return jsonb_build_object(
    'date', p_log_date,
    'meals', v_meals,
    'totals', public.agent_day_totals(p_user_id, p_log_date));
end;
$$;

revoke execute on function public.agent_day_summary(uuid, date) from public, anon, authenticated;
grant execute on function public.agent_day_summary(uuid, date) to service_role;

-- ---------------------------------------------------------------------------
-- agent_mutate: atomic idempotency for mutations. The audit claim, the
-- mutation itself and the stored response commit in ONE transaction, so a
-- retry with the same key can never duplicate the diary entry (the claim is
-- never released after a committed mutation) and never stays blocked (a
-- crash rolls the claim back with everything else; there is no in-progress
-- state). A concurrent duplicate waits on the unique index and then replays
-- the committed response. Same key + different request hash raises 23505,
-- mapped to 409 by the Edge Function. A failed mutation rolls the claim
-- back too, so the caller may retry with the same key.
-- p_args carries the operation arguments exactly as validated by the
-- handler (without p_user_id, which is derived from the token).
-- ---------------------------------------------------------------------------
create function public.agent_mutate(
  p_user_id uuid,
  p_token_id uuid,
  p_operation text,
  p_idempotency_key text,
  p_request_hash text,
  p_args jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_claim_id uuid;
  v_existing_hash text;
  v_existing_response jsonb;
  v_result jsonb;
begin
  if p_operation not in ('log_food', 'log_comida', 'undo') then
    raise exception 'operation is not a mutation' using errcode = '22023';
  end if;
  if p_idempotency_key is null
     or char_length(p_idempotency_key) not between 8 and 128 then
    raise exception 'idempotency_key must have 8 to 128 characters'
      using errcode = '22023';
  end if;
  if p_request_hash is null or p_request_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'request_hash must be a SHA-256 hex digest'
      using errcode = '22023';
  end if;

  insert into public.agent_audit_log
    (user_id, token_id, operation, idempotency_key, request_hash)
  values (p_user_id, p_token_id, p_operation, p_idempotency_key, p_request_hash)
  on conflict (user_id, operation, idempotency_key)
    where idempotency_key is not null
  do nothing
  returning id into v_claim_id;

  if v_claim_id is null then
    select a.request_hash, a.response into v_existing_hash, v_existing_response
    from public.agent_audit_log a
    where a.user_id = p_user_id
      and a.operation = p_operation
      and a.idempotency_key = p_idempotency_key;
    if v_existing_hash is distinct from p_request_hash then
      raise exception 'idempotency_key was already used with a different request'
        using errcode = '23505';
    end if;
    if v_existing_response is null then
      -- Unreachable for rows written by this function (claim and response
      -- commit together); treat a legacy null claim as a conflict rather
      -- than re-running the mutation and risking a duplicate.
      raise exception 'idempotency_key was already used with a different request'
        using errcode = '23505';
    end if;
    return jsonb_build_object(
      'result', v_existing_response, 'idempotent_replay', true);
  end if;

  v_result := case p_operation
    when 'log_food' then public.agent_log_food(
      p_user_id,
      (p_args ->> 'p_food_id')::uuid,
      (p_args ->> 'p_log_date')::date,
      nullif(p_args ->> 'p_meal_slot_id', '')::uuid,
      p_args ->> 'p_meal_slot_code',
      p_args ->> 'p_meal_slot_label',
      (p_args ->> 'p_amount')::numeric,
      p_args ->> 'p_portion_label',
      coalesce(p_args ->> 'p_cooking_method', 'raw'))
    when 'log_comida' then public.agent_log_comida(
      p_user_id,
      (p_args ->> 'p_template_id')::uuid,
      (p_args ->> 'p_log_date')::date,
      nullif(p_args ->> 'p_meal_slot_id', '')::uuid,
      p_args ->> 'p_meal_slot_code',
      p_args ->> 'p_meal_slot_label')
    when 'undo' then public.agent_undo(
      p_user_id,
      case when jsonb_typeof(p_args -> 'p_entry_ids') = 'array'
           then array(select (jsonb_array_elements_text(p_args -> 'p_entry_ids'))::uuid)
      end,
      nullif(p_args ->> 'p_group_id', '')::uuid)
  end;

  update public.agent_audit_log
  set response = v_result
  where id = v_claim_id;

  return jsonb_build_object('result', v_result, 'idempotent_replay', false);
end;
$$;

revoke execute on function public.agent_mutate(uuid, uuid, text, text, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.agent_mutate(uuid, uuid, text, text, text, jsonb)
  to service_role;
