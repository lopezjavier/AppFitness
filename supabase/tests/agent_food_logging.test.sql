-- pgTAP: scoped agent tokens + agent food logging (T-333, ADR-115).
-- Covers token mint/list/revoke/cap, hash-only storage, search ranking inputs,
-- snapshot math (incl. cooking impact), comida grouping, agent-only undo and
-- cross-user isolation of the service-role-only agent_* functions.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public;

select plan(55);

insert into auth.users (id, email) values
  ('11111111-1111-4111-8111-111111111111', 'ana@example.com'),
  ('22222222-2222-4222-8222-222222222222', 'bea@example.com');

-- Fixtures (as postgres): Ana's breakfast slot, personal foods, a saved comida
-- "Tostada con aguacate", an OFF food she has logged, and Bea's private food/comida.
insert into public.meal_slots (id, user_id, code, label, position) values
  ('a0000000-0000-4000-8000-0000000000a1', '11111111-1111-4111-8111-111111111111', 'breakfast', 'Desayuno', 0),
  ('a0000000-0000-4000-8000-0000000000a2', '22222222-2222-4222-8222-222222222222', 'breakfast', 'Desayuno', 0);

insert into public.foods (id, source, name, base_unit, kcal_100, protein_100, carbs_100, fat_100, created_by) values
  ('f0000000-0000-4000-8000-0000000000f1', 'user', 'Pan de masa madre', 'g', 250, 10, 45, 5,
   '11111111-1111-4111-8111-111111111111'),
  ('f0000000-0000-4000-8000-0000000000f2', 'user', 'Aguacate', 'g', 160, 2, 9, 15,
   '11111111-1111-4111-8111-111111111111'),
  ('f0000000-0000-4000-8000-0000000000f3', 'user', 'Tostada secreta de Bea', 'g', 200, 8, 30, 6,
   '22222222-2222-4222-8222-222222222222');
insert into public.foods (id, source, barcode, name, base_unit, kcal_100, protein_100, carbs_100, fat_100, created_by) values
  ('f0000000-0000-4000-8000-0000000000f4', 'off', '8410000000001', 'Yogur natural', 'g', 60, 4, 5, 3, null);

insert into public.meal_templates (id, user_id, name, meal_slot_id) values
  ('b0000000-0000-4000-8000-0000000000b1', '11111111-1111-4111-8111-111111111111',
   'Tostada con aguacate', 'a0000000-0000-4000-8000-0000000000a1'),
  ('b0000000-0000-4000-8000-0000000000b2', '22222222-2222-4222-8222-222222222222',
   'Tostada con aguacate de Bea', 'a0000000-0000-4000-8000-0000000000a2');
insert into public.meal_template_items (template_id, food_id, amount, portion_label, position, cooking_method) values
  ('b0000000-0000-4000-8000-0000000000b1', 'f0000000-0000-4000-8000-0000000000f1', 80, '1 tostada', 0, 'griddle'),
  ('b0000000-0000-4000-8000-0000000000b1', 'f0000000-0000-4000-8000-0000000000f2', 50, null, 1, 'raw'),
  ('b0000000-0000-4000-8000-0000000000b2', 'f0000000-0000-4000-8000-0000000000f3', 60, null, 0, 'raw');

-- Ana logged the OFF yogur before (so search may surface it) and one app entry.
insert into public.food_log_entries
  (id, user_id, log_date, meal_slot_id, food_id, amount, food_name, kcal, protein_g, carbs_g, fat_g) values
  ('e0000000-0000-4000-8000-0000000000e1', '11111111-1111-4111-8111-111111111111', '2027-02-06',
   'a0000000-0000-4000-8000-0000000000a1', 'f0000000-0000-4000-8000-0000000000f4', 125, 'Yogur natural', 75, 5, 6.3, 3.8);

select is((select created_via from public.food_log_entries
           where id = 'e0000000-0000-4000-8000-0000000000e1'), 'app',
  'existing diary inserts default to created_via=app');
select ok(not has_table_privilege('authenticated', 'public.agent_tokens', 'select'),
  'authenticated cannot read agent_tokens (hashes stay hidden)');
select ok(not has_table_privilege('authenticated', 'public.agent_audit_log', 'select'),
  'authenticated cannot read agent_audit_log');
select ok(not has_function_privilege('authenticated',
    'public.agent_log_food(uuid,uuid,date,uuid,text,text,numeric,text,text)', 'execute'),
  'authenticated cannot execute agent_log_food');
select ok(has_function_privilege('service_role',
    'public.agent_log_food(uuid,uuid,date,uuid,text,text,numeric,text,text)', 'execute'),
  'service_role can execute agent_log_food');
select ok(has_function_privilege('authenticated',
    'public.create_agent_token(text,timestamptz,text[])', 'execute'),
  'authenticated can mint its own agent token');
select ok(not has_function_privilege('authenticated',
    'public.agent_search_candidates(uuid,text,int)', 'execute'),
  'authenticated cannot execute agent_search_candidates');
select ok(not has_function_privilege('authenticated',
    'public.agent_log_comida(uuid,uuid,date,uuid,text,text)', 'execute'),
  'authenticated cannot execute agent_log_comida');
select ok(not has_function_privilege('authenticated',
    'public.agent_undo(uuid,uuid[],uuid)', 'execute'),
  'authenticated cannot execute agent_undo');
select ok(not has_function_privilege('authenticated',
    'public.agent_day_summary(uuid,date)', 'execute'),
  'authenticated cannot execute agent_day_summary');
select ok(not has_function_privilege('authenticated',
    'public.agent_mutate(uuid,uuid,text,text,text,jsonb)', 'execute'),
  'authenticated cannot execute agent_mutate');
select ok(has_function_privilege('service_role',
    'public.agent_mutate(uuid,uuid,text,text,text,jsonb)', 'execute'),
  'service_role can execute agent_mutate');
select ok((select relrowsecurity and relforcerowsecurity from pg_class
           where oid = 'public.agent_tokens'::regclass),
  'agent_tokens has RLS enabled and forced');
select ok((select relrowsecurity and relforcerowsecurity from pg_class
           where oid = 'public.agent_audit_log'::regclass),
  'agent_audit_log has RLS enabled and forced');

-- ---------------------------------------------------------------------------
-- Token lifecycle as Ana
-- ---------------------------------------------------------------------------
create temp table minted (id uuid, token text, name text, scopes text[], expires_at timestamptz);
grant insert, select on minted to authenticated;

set local role authenticated;
select set_config('request.jwt.claims',
  json_build_object('sub', '11111111-1111-4111-8111-111111111111', 'role', 'authenticated')::text, true);
insert into minted select * from public.create_agent_token('Muse', null, null);

select ok((select token like 'af_agent_%' and char_length(token) = 73 from minted),
  'minted token has the af_agent_ prefix and 32 bytes of entropy');
select is((select count(*)::int from public.list_agent_tokens()), 1,
  'list_agent_tokens shows Ana her token');
select is((select name from public.list_agent_tokens()), 'Muse',
  'listed token keeps its name');

-- Bea sees none of Ana's tokens and cannot revoke them.
select set_config('request.jwt.claims',
  json_build_object('sub', '22222222-2222-4222-8222-222222222222', 'role', 'authenticated')::text, true);
select is((select count(*)::int from public.list_agent_tokens()), 0,
  'list_agent_tokens hides other users tokens');
select is(public.revoke_agent_token((select id from minted)), false,
  'another user cannot revoke Ana''s token');

select set_config('request.jwt.claims',
  json_build_object('sub', '11111111-1111-4111-8111-111111111111', 'role', 'authenticated')::text, true);
select is(public.revoke_agent_token((select id from minted)), true,
  'owner can revoke her token');
select is(public.revoke_agent_token((select id from minted)), false,
  'revoking twice is a no-op');

-- Cap: five active tokens, the sixth is refused.
do $$
begin
  for i in 1..5 loop
    perform public.create_agent_token('cap-' || i, null, null);
  end loop;
end $$;
select throws_ok(
  $$ select public.create_agent_token('one-too-many', null, null) $$,
  '54000', 'too many active agent tokens',
  'the sixth active token is refused');
select throws_ok(
  $$ select public.create_agent_token('bad-scope', null, array['food:delete']) $$,
  '22023', 'unknown scope',
  'unknown scopes are refused');
reset role;

select is(
  (select token_hash from public.agent_tokens where id = (select id from minted)),
  (select encode(extensions.digest(token, 'sha256'), 'hex') from minted),
  'only the SHA-256 hash of the token is stored');
select ok(
  (select token_hash <> token from public.agent_tokens t join minted m on m.id = t.id),
  'the plaintext token is not stored');

-- ---------------------------------------------------------------------------
-- Search
-- ---------------------------------------------------------------------------
select is(
  public.agent_search_candidates('11111111-1111-4111-8111-111111111111', 'tostada con aguacate')
    -> 'comidas' -> 0 ->> 'name',
  'Tostada con aguacate',
  'search finds the saved comida by name');
select is(
  (public.agent_search_candidates('11111111-1111-4111-8111-111111111111', 'tostada con aguacate')
    -> 'comidas' -> 0 ->> 'item_count')::int,
  2,
  'comida candidate reports its item count');
select ok(
  (public.agent_search_candidates('11111111-1111-4111-8111-111111111111', 'yogur')
    -> 'foods') @> '[{"name": "Yogur natural", "last_amount": 125}]'::jsonb,
  'search surfaces a previously logged OFF food with its last amount');
select ok(
  not (public.agent_search_candidates('11111111-1111-4111-8111-111111111111', 'tostada')::text
       like '%Bea%'),
  'search never leaks another user''s foods or comidas');

-- ---------------------------------------------------------------------------
-- log_food snapshot math: 80 g bread on the griddle (default 1% fat).
-- kcal 250*0.8=200 + round(0.8g fat*9,1)=7.2 -> 207.2; fat 5*0.8+0.8=4.8.
-- ---------------------------------------------------------------------------
create temp table logged as
  select public.agent_log_food(
    '11111111-1111-4111-8111-111111111111',
    'f0000000-0000-4000-8000-0000000000f1',
    '2027-02-07', null, 'breakfast', null, 80, '1 tostada', 'griddle') as result;

select is((select (result -> 'entry' ->> 'kcal')::numeric from logged), 207.2::numeric,
  'log_food snapshot includes the cooking impact');
select is((select (result -> 'entry' ->> 'fat_g')::numeric from logged), 4.8::numeric,
  'log_food fat snapshot includes retained cooking fat');
select is((select result -> 'entry' ->> 'created_via' from logged), 'agent',
  'agent entries are marked created_via=agent');
select is((select (result -> 'day_totals' ->> 'kcal')::numeric from logged), 207.2::numeric,
  'log_food returns the day totals after inserting');
select throws_ok(
  $$ select public.agent_log_food(
       '11111111-1111-4111-8111-111111111111',
       'f0000000-0000-4000-8000-0000000000f3',
       '2027-02-07', null, 'breakfast', null, 60, null, 'raw') $$,
  'P0002', 'food not found',
  'log_food refuses another user''s personal food');
select throws_ok(
  $$ select public.agent_log_food(
       '11111111-1111-4111-8111-111111111111',
       'f0000000-0000-4000-8000-0000000000f1',
       '2027-02-07', null, 'brunch', null, 60, null, 'raw') $$,
  '22023', 'unknown meal slot code',
  'log_food refuses an unknown meal slot code');

-- ---------------------------------------------------------------------------
-- log_comida grouping + undo
-- ---------------------------------------------------------------------------
create temp table comida as
  select public.agent_log_comida(
    '11111111-1111-4111-8111-111111111111',
    'b0000000-0000-4000-8000-0000000000b1',
    '2027-02-07', null, 'breakfast', null) as result;

select is((select jsonb_array_length(result -> 'entries') from comida), 2,
  'log_comida expands the comida into one entry per item');
select is((select result -> 'entries' -> 0 ->> 'food_name' from comida),
  'Pan de masa madre',
  'log_comida entries follow template position order');
select is((select result -> 'entries' -> 1 ->> 'food_name' from comida),
  'Aguacate',
  'log_comida second entry is the second template item');
select is(
  (select count(distinct group_id)::int from public.food_log_entries
   where user_id = '11111111-1111-4111-8111-111111111111' and group_name = 'Tostada con aguacate'),
  1,
  'comida entries share one group_id');
-- 207.2 (bread, griddle) + 80 (50 g avocado) = 287.2 meal kcal, plus the 207.2 logged above.
select is((select (result -> 'meal_totals' ->> 'kcal')::numeric from comida), 494.4::numeric,
  'log_comida returns meal totals including earlier entries');
select throws_ok(
  $$ select public.agent_log_comida(
       '11111111-1111-4111-8111-111111111111',
       'b0000000-0000-4000-8000-0000000000b2',
       '2027-02-07', null, 'breakfast', null) $$,
  'P0002', 'comida not found',
  'log_comida refuses another user''s comida');

-- An app-created entry sharing the group must survive agent undo.
insert into public.food_log_entries
  (id, user_id, log_date, meal_slot_id, food_id, amount, food_name, kcal, protein_g, carbs_g, fat_g,
   group_id, group_name, created_via)
select 'e0000000-0000-4000-8000-0000000000e2', '11111111-1111-4111-8111-111111111111', '2027-02-07',
       'a0000000-0000-4000-8000-0000000000a1', 'f0000000-0000-4000-8000-0000000000f2', 50, 'Aguacate',
       80, 1, 4.5, 7.5, (result ->> 'group_id')::uuid, 'Tostada con aguacate', 'app'
from comida;

select is(
  (public.agent_undo('11111111-1111-4111-8111-111111111111', null,
     (select (result ->> 'group_id')::uuid from comida)) ->> 'deleted')::int,
  2,
  'undo by group deletes the agent entries');
select ok(exists (select 1 from public.food_log_entries
                  where id = 'e0000000-0000-4000-8000-0000000000e2'),
  'undo never deletes app-created entries');
select is(
  (public.agent_undo('11111111-1111-4111-8111-111111111111',
     array['e0000000-0000-4000-8000-0000000000e1'::uuid], null) ->> 'deleted')::int,
  0,
  'undo by id refuses app-created entries');
select is(
  (public.agent_day_summary('11111111-1111-4111-8111-111111111111', '2027-02-07')
     -> 'totals' ->> 'entries')::int,
  2,
  'day_summary counts the remaining entries');

select ok(
  public.agent_day_summary('11111111-1111-4111-8111-111111111111', '2027-02-07')::text
    not like '%ana@example.com%'
  and public.agent_day_summary('11111111-1111-4111-8111-111111111111', '2027-02-07')::text
    not like '%11111111-1111-4111-8111-111111111111%',
  'agent responses contain no email and no user id');

-- A comida containing another user's personal food fails loudly instead of
-- silently logging a partial comida.
insert into public.meal_templates (id, user_id, name, meal_slot_id) values
  ('b0000000-0000-4000-8000-0000000000b3', '11111111-1111-4111-8111-111111111111',
   'Comida con item ajeno', 'a0000000-0000-4000-8000-0000000000a1');
insert into public.meal_template_items (template_id, food_id, amount, position, cooking_method) values
  ('b0000000-0000-4000-8000-0000000000b3', 'f0000000-0000-4000-8000-0000000000f3', 60, 0, 'raw');
select throws_ok(
  $$ select public.agent_log_comida(
       '11111111-1111-4111-8111-111111111111',
       'b0000000-0000-4000-8000-0000000000b3',
       '2027-02-07', null, 'breakfast', null) $$,
  '22023', 'comida contains foods that are not available',
  'log_comida refuses a comida with a non-owned item instead of skipping it');

-- ---------------------------------------------------------------------------
-- agent_mutate: claim + mutation + stored response are atomic.
-- ---------------------------------------------------------------------------
create temp table mutated as
  select public.agent_mutate(
    '11111111-1111-4111-8111-111111111111', (select id from minted),
    'log_food', 'voice-atomic-1', repeat('a', 64),
    jsonb_build_object(
      'p_food_id', 'f0000000-0000-4000-8000-0000000000f2',
      'p_log_date', '2027-02-08',
      'p_meal_slot_id', null,
      'p_meal_slot_code', 'breakfast',
      'p_meal_slot_label', null,
      'p_amount', 50,
      'p_portion_label', null,
      'p_cooking_method', 'raw')) as result;

select is((select (result ->> 'idempotent_replay')::boolean from mutated), false,
  'agent_mutate first call is not a replay');
select is(
  (public.agent_mutate(
     '11111111-1111-4111-8111-111111111111', (select id from minted),
     'log_food', 'voice-atomic-1', repeat('a', 64),
     jsonb_build_object(
       'p_food_id', 'f0000000-0000-4000-8000-0000000000f2',
       'p_log_date', '2027-02-08',
       'p_meal_slot_code', 'breakfast',
       'p_amount', 50)) ->> 'idempotent_replay')::boolean,
  true,
  'agent_mutate replay returns the stored response');
select is(
  (select count(*)::int from public.food_log_entries
   where user_id = '11111111-1111-4111-8111-111111111111'
     and log_date = '2027-02-08' and created_via = 'agent'),
  1,
  'agent_mutate replay does not duplicate the diary entry');
select is(
  (select response is not null from public.agent_audit_log
   where user_id = '11111111-1111-4111-8111-111111111111'
     and operation = 'log_food' and idempotency_key = 'voice-atomic-1'),
  true,
  'agent_mutate stores the response with the claim');
select throws_ok(
  $$ select public.agent_mutate(
       '11111111-1111-4111-8111-111111111111', null,
       'log_food', 'voice-atomic-1', repeat('b', 64),
       jsonb_build_object('p_food_id', 'f0000000-0000-4000-8000-0000000000f2',
                          'p_log_date', '2027-02-08',
                          'p_meal_slot_code', 'breakfast', 'p_amount', 120)) $$,
  '23505', 'idempotency_key was already used with a different request',
  'agent_mutate same key with a different request conflicts');

-- A failed mutation rolls its claim back: the same key can be retried.
select throws_ok(
  $$ select public.agent_mutate(
       '11111111-1111-4111-8111-111111111111', null,
       'log_food', 'voice-atomic-2', repeat('c', 64),
       jsonb_build_object('p_food_id', 'f0000000-0000-4000-8000-0000000000f3',
                          'p_log_date', '2027-02-08',
                          'p_meal_slot_code', 'breakfast', 'p_amount', 60)) $$,
  'P0002', 'food not found',
  'agent_mutate propagates the mutation failure');
select is(
  (select count(*)::int from public.agent_audit_log
   where user_id = '11111111-1111-4111-8111-111111111111'
     and idempotency_key = 'voice-atomic-2'),
  0,
  'a failed agent_mutate leaves no claim behind');
select is(
  (public.agent_mutate(
     '11111111-1111-4111-8111-111111111111', null,
     'log_food', 'voice-atomic-2', repeat('c', 64),
     jsonb_build_object('p_food_id', 'f0000000-0000-4000-8000-0000000000f2',
                        'p_log_date', '2027-02-08',
                        'p_meal_slot_code', 'breakfast', 'p_amount', 50))
     ->> 'idempotent_replay')::boolean,
  false,
  'the same key succeeds after a failed mutation');

select * from finish();
rollback;
