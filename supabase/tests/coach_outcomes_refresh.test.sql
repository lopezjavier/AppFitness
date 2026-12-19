-- pgTAP: outcomes refresh without a goal change (T-335). propose_outcomes_refresh stores the next block's vehicle
-- with the accepted nutrition copied and only the outcomes new; refresh_accepted_plan_outcomes rewrites the current
-- block's stale outcomes in place, and only then. Fixtures are written directly, as coach_block_new.test.sql does.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public;

select plan(31);

-- ---------------------------------------------------------------------------
-- Fixture helpers
-- ---------------------------------------------------------------------------
create function pg_temp.u(n int) returns uuid language sql as $$
  select ('d9000000-0000-4000-8000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.as_user(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', pg_temp.u(n), 'role', 'authenticated')::text, true) $$;
create function pg_temp.d0() returns date language sql as $$ select (now() at time zone 'utc')::date $$;
create function pg_temp.sq() returns uuid language sql as $$
  select id from public.exercises where not is_custom and movement_pattern::text = 'squat' order by key limit 1 $$;

-- Persisted nutrition JSON at 80 kg, floor 1500 (as coach_block_new.test.sql): a cut whose rate moves the weight.
create function pg_temp.nut() returns jsonb language sql as $$
  select jsonb_build_object(
    'intention', 'fat_loss', 'weight_kg', 80, 'expenditure_kcal', 3000, 'expenditure_source', 'formula',
    'rate_pct_week', 0.568, 'rate_kg_week', -500 * 7 / 7700.0, 'target_rate_pct', 0.5, 'limited_by', null,
    'floor_kcal', 1500, 'target_kcal', 2500, 'calorie_adjustment', -500, 'strategy', 'deficit',
    'protein_pct', 33, 'carbs_pct', 42, 'fat_pct', 25, 'protein_g', 176, 'carbs_g', 231, 'fat_g', 61,
    'protein_g_per_kg', 2.2, 'distribution', jsonb_build_object('per_meal_g', 32, 'g_per_kg', 0.4, 'min_meals', 4),
    'requires_confirmation', false, 'unconfirmed', '[]'::jsonb, 'edited_by_user', false, 'calorie_changes', 0,
    'phase', 'cut', 'phase_reason', 'intention',
    'phase_options', jsonb_build_object('cut_rate_pct', 0.5, 'diet_break', false)) $$;

create function pg_temp.outc(p_deadline date, p_kind text default 'weight') returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'kind', p_kind, 'key', p_kind, 'target_value', 78.4, 'unit', 'kg',
    'reason', 'Perdiendo unos 0,45 kg por semana, en 4 semanas llegarias a 78,4 kg.',
    'deadline', p_deadline::text, 'basis', '{}'::jsonb)) $$;

-- An accepted block with one session per week and a saved folder, started p_start (training_start mirrors it,
-- unless p_training is false). The user trained in every elapsed window, so the calendar numbering holds.
create function pg_temp.mk(u int, p_start date, p_outcomes jsonb, p_training boolean default true) returns uuid
language plpgsql as $$
declare
  v_plan uuid := gen_random_uuid();
  v_folder uuid;
  v_r uuid;
  w int;
begin
  insert into public.routine_folders (user_id, name) values (pg_temp.u(u), 'Bloque ' || u) returning id into v_folder;
  insert into public.coach_plans (id, user_id, block_start, training_start, intention, nutrition, outcomes, status,
                                  folder_id, phase, phase_options)
  values (v_plan, pg_temp.u(u), p_start, case when p_training then p_start end, 'fat_loss', pg_temp.nut(),
          p_outcomes, 'accepted', v_folder, 'cut', jsonb_build_object('cut_rate_pct', 0.5, 'diet_break', false));
  insert into public.routines (user_id, name, folder_id) values (pg_temp.u(u), 'R' || u, v_folder) returning id into v_r;
  for w in 1..4 loop
    insert into public.coach_plan_sessions (plan_id, user_id, week, session_index, name, exercises, routine_id)
    values (v_plan, pg_temp.u(u), w, 1, 'Sesion',
            jsonb_build_array(jsonb_build_object('exercise_id', pg_temp.sq(), 'role', 'main', 'sets', 3)), v_r);
  end loop;
  insert into public.workout_sessions (user_id, name, status, started_at, ended_at)
  select pg_temp.u(u), 'Filler', 'completed', (p_start + 7 * k + 1 + make_interval(hours => 10)) at time zone 'utc',
         (p_start + 7 * k + 1 + make_interval(hours => 11)) at time zone 'utc'
  from generate_series(0, greatest((pg_temp.d0() - p_start) / 7, 0) - 1) k;
  return v_plan;
end $$;

create function pg_temp.pref(u int, p_intention text) returns void language sql as $$
  insert into public.training_preferences (user_id, place, equipment, intention)
  values (pg_temp.u(u), 'gym', '{}', p_intention::public.training_intention) $$;

create function pg_temp.plan_of(n int) returns uuid language sql as $$
  select id from public.coach_plans where user_id = pg_temp.u(n) and status = 'accepted' $$;
create function pg_temp.proposed_of(n int) returns uuid language sql as $$
  select id from public.coach_plans where user_id = pg_temp.u(n) and status = 'proposed' $$;
create function pg_temp.outcomes_of(p_id uuid) returns jsonb language sql as $$
  select outcomes from public.coach_plans where id = p_id $$;

-- The calls the Edge function makes: next-block outcomes end today + 28; current-block ones at p_deadline.
create function pg_temp.propose(u int) returns jsonb language plpgsql as $$
begin
  perform pg_temp.as_user(u);
  return public.propose_outcomes_refresh(pg_temp.d0(), pg_temp.outc(pg_temp.d0() + 28),
                                         '{"model":null,"attempts":0,"cost_eur":0,"constants_version":1}', '{}');
end $$;
create function pg_temp.refresh(u int, p_deadline date) returns jsonb language plpgsql as $$
begin
  perform pg_temp.as_user(u);
  return public.refresh_accepted_plan_outcomes(pg_temp.d0(), pg_temp.outc(p_deadline));
end $$;

grant execute on all functions in schema pg_temp to authenticated;

-- ---------------------------------------------------------------------------
-- Fixture data (owner). Blocks in week 2 started d0 - 8, so fresh outcomes end d0 + 20 and cloned ones (from a
-- block started d0 - 36) end d0 - 8.
-- ---------------------------------------------------------------------------
insert into auth.users (id, email)
select pg_temp.u(n), 'outcomesrefresh' || n || '@example.com' from generate_series(1, 10) n;
update public.profiles
set sex = 'male', birth_date = pg_temp.d0() - interval '30 years', height_cm = 178, onboarding_completed = true
where id in (select pg_temp.u(n) from generate_series(1, 10) n);

-- 1: stale cloned outcomes. 2: fresh outcomes. 3: stale, but a review is already open.
select pg_temp.mk(1, pg_temp.d0() - 8, pg_temp.outc(pg_temp.d0() - 8));
select pg_temp.mk(2, pg_temp.d0() - 8, pg_temp.outc(pg_temp.d0() + 20));
select pg_temp.mk(3, pg_temp.d0() - 8, pg_temp.outc(pg_temp.d0() - 8));
insert into public.coach_block_reviews (user_id, plan_id, ended_on, inputs)
values (pg_temp.u(3), pg_temp.plan_of(3), pg_temp.d0(), '{}');
-- 4: propose with the saved intention unchanged. 5: saved intention differs (a goal switch). 7: none saved.
select pg_temp.mk(4, pg_temp.d0() - 8, pg_temp.outc(pg_temp.d0() - 8));
select pg_temp.pref(4, 'fat_loss');
select pg_temp.mk(5, pg_temp.d0() - 8, pg_temp.outc(pg_temp.d0() - 8));
select pg_temp.pref(5, 'muscle');
select pg_temp.mk(7, pg_temp.d0() - 8, pg_temp.outc(pg_temp.d0() - 8));
-- 8: only a fresh e1RM outcome although the rate moves the weight (and no training_start). 9: block already over.
select pg_temp.mk(8, pg_temp.d0() - 8, pg_temp.outc(pg_temp.d0() + 20, 'e1rm'), false);
select pg_temp.mk(9, pg_temp.d0() - 28, pg_temp.outc(pg_temp.d0() - 8));
-- 6 has no plan at all.

-- ---------------------------------------------------------------------------
-- Structure and privileges
-- ---------------------------------------------------------------------------
select ok(not has_function_privilege('anon', 'public.propose_outcomes_refresh(date,jsonb,jsonb,jsonb)', 'execute'),
  'anon cannot propose an outcomes refresh');
select ok(not has_function_privilege('anon', 'public.refresh_accepted_plan_outcomes(date,jsonb)', 'execute'),
  'anon cannot refresh the accepted outcomes');
select ok(has_function_privilege('authenticated', 'public.propose_outcomes_refresh(date,jsonb,jsonb,jsonb)', 'execute'),
  'a signed-in user can propose an outcomes refresh');
select ok(has_function_privilege('authenticated', 'public.refresh_accepted_plan_outcomes(date,jsonb)', 'execute'),
  'a signed-in user can refresh the accepted outcomes');

set local role authenticated;
select throws_ok($$select public.propose_outcomes_refresh(current_date, '[]', '{}', '{}')$$, '28000', null,
  'proposing needs a signed-in user');

-- ---------------------------------------------------------------------------
-- propose_outcomes_refresh (user 4): the next block's vehicle, nutrition copied, outcomes new
-- ---------------------------------------------------------------------------
select pg_temp.as_user(4);
select throws_ok(
  $$select public.propose_outcomes_refresh(pg_temp.d0(), '[]', '"x"', '{}')$$, '22023', 'invalid plan',
  'a non-object method is refused');
create temp table pr4 as select pg_temp.propose(4) as r;
grant select on pr4 to authenticated;
select is((select r->>'plan_id' from pr4), pg_temp.proposed_of(4)::text, 'the answer names the proposed plan');
select is((select p.status || '/' || p.intention || '/' || (p.method->>'source') || '/' || p.block_start
           from public.coach_plans p where p.id = pg_temp.proposed_of(4)),
  'proposed/fat_loss/outcomes_refresh/' || pg_temp.d0(),
  'one proposed plan with the accepted intention, tagged outcomes_refresh, starting today');
select is((select nutrition from public.coach_plans where id = pg_temp.proposed_of(4)),
  (select nutrition from public.coach_plans where id = pg_temp.plan_of(4)),
  'the nutrition is copied from the accepted plan as it is');
select is(pg_temp.outcomes_of(pg_temp.proposed_of(4)), pg_temp.outc(pg_temp.d0() + 28),
  'and the outcomes are the new ones');
select is(pg_temp.outcomes_of(pg_temp.plan_of(4)), pg_temp.outc(pg_temp.d0() - 8),
  'while the accepted plan keeps its outcomes until the save');
select is((select count(*)::int from public.coach_recommendations
           where plan_id = pg_temp.proposed_of(4) and status = 'pending'), 1,
  'with one pending recommendation for the proposal');

-- A changed saved intention is a goal switch, not a refresh (user 5); none saved still refreshes (user 7).
select throws_ok($$select pg_temp.propose(5)$$, '22023', 'goal changed',
  'a saved intention that differs from the plan''s is refused');
select is(pg_temp.proposed_of(5), null, 'and nothing is proposed');
select ok((pg_temp.propose(7)->>'plan_id') is not null, 'with no saved intention the refresh still proposes');
select is((select count(*)::int from public.coach_plans where user_id = pg_temp.u(7) and status = 'proposed'), 1,
  'leaving a single proposal');

-- Without a saved block both RPCs refuse (user 6).
select throws_ok($$select pg_temp.propose(6)$$, '55000', 'no saved block', 'proposing needs a saved block');
select throws_ok($$select pg_temp.refresh(6, pg_temp.d0())$$, '55000', 'no saved block',
  'refreshing the current block needs one too');

-- ---------------------------------------------------------------------------
-- refresh_accepted_plan_outcomes: stale outcomes of the running block are rewritten in place (user 1)
-- ---------------------------------------------------------------------------
select is(pg_temp.refresh(1, pg_temp.d0() + 20),
  jsonb_build_object('plan_id', pg_temp.plan_of(1), 'refreshed', true),
  'stale cloned outcomes are refreshed');
select is(pg_temp.outcomes_of(pg_temp.plan_of(1)), pg_temp.outc(pg_temp.d0() + 20),
  'the accepted plan now carries the new outcomes');
select is((select nutrition from public.coach_plans where id = pg_temp.plan_of(1)), pg_temp.nut(),
  'and its nutrition is untouched');
select is(pg_temp.refresh(1, pg_temp.d0() + 20)->>'refreshed', 'false',
  'a second call finds them fresh and writes nothing');

-- Fresh outcomes are left alone (user 2).
select pg_temp.as_user(2);
select throws_ok(
  $$select public.refresh_accepted_plan_outcomes(pg_temp.d0(), '{}')$$, '22023', 'invalid plan',
  'non-array outcomes are refused');
select is(pg_temp.refresh(2, pg_temp.d0() + 20)->>'refreshed', 'false', 'fresh outcomes are not refreshed');
select is(pg_temp.outcomes_of(pg_temp.plan_of(2)), pg_temp.outc(pg_temp.d0() + 20), 'and stay as they were');

-- An open review freezes the outcomes it judges (user 3).
select is(pg_temp.refresh(3, pg_temp.d0() + 20)->>'refreshed', 'false',
  'with a review open the stale outcomes are not refreshed');
select is(pg_temp.outcomes_of(pg_temp.plan_of(3)), pg_temp.outc(pg_temp.d0() - 8), 'and stay as they were');

-- No weight outcome although the rate moves the weight is stale too (user 8).
select is(pg_temp.refresh(8, pg_temp.d0() + 20)->>'refreshed', 'true',
  'a missing weight outcome is refreshed');
select is(pg_temp.outcomes_of(pg_temp.plan_of(8)), pg_temp.outc(pg_temp.d0() + 20),
  'the accepted plan now carries the weight outcome');

-- After the block ends nothing is rewritten (user 9).
select is(pg_temp.refresh(9, pg_temp.d0())->>'refreshed', 'false',
  'after the block end the stale outcomes are not refreshed');
select is(pg_temp.outcomes_of(pg_temp.plan_of(9)), pg_temp.outc(pg_temp.d0() - 8), 'and stay as they were');

select * from finish();
rollback;
