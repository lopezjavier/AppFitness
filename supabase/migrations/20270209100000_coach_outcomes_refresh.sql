-- T-335: outcomes of a new block without a goal change stay frozen. coach_begin_next_block clones the previous
-- plan (nutrition and outcomes) when "Bloque nuevo" keeps the same goal, so the weight/e1RM targets of every later
-- block keep the first block's basis and deadline. Fix (option 1): the coach function kind plan_outcomes_refresh
-- rebuilds the outcomes with the same pure rules as plan_nutrition (current weight, stored rate/phase/intention)
-- and stores them through one of these two RPCs; the nutrition itself is never rewritten here.
--   (1) propose_outcomes_refresh: for the NEXT block. Like propose_goal_switch it stores one PROPOSED plan (the
--       vehicle of the new block), but with the accepted plan's intention and nutrition copied as they are and only
--       the outcomes new. A saved intention that differs from the plan's is a goal switch, not a refresh: refused,
--       so the two previews can never be mixed up. Nothing touches the accepted plan or nutrition_goals until the
--       new block is saved (save_built_coach_block / coach_begin_next_block then accept this proposal as usual).
--   (2) refresh_accepted_plan_outcomes: for the CURRENT block, whose outcomes may already be stale (cloned from an
--       earlier block, or missing the weight outcome although the plan moves the weight). It rewrites only the
--       outcomes column, in place, and only while the block is still running and no review has been opened for it
--       (a review freezes the outcomes it judges). Fresh outcomes are left alone: refreshed=false, no error, so the
--       client can call it on every load of the current block.

-- ---------------------------------------------------------------------------
-- (1) propose_outcomes_refresh: the figures come from the coach function (plan_outcomes_refresh, no model, no
-- usage); propose_coach_plan re-checks every invariant and stores the new PROPOSED plan, tagged
-- method.source = outcomes_refresh. An older proposal is superseded by propose_coach_plan.
-- ---------------------------------------------------------------------------
create function public.propose_outcomes_refresh(
  p_today date,
  p_outcomes jsonb,
  p_method jsonb,
  p_input_summary jsonb
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid   uuid := public.coach_guard(p_today);
  v_plan  public.coach_plans;
  v_saved public.training_intention;
  v_res   jsonb;
begin
  select * into v_plan from public.coach_plans
    where user_id = v_uid and status = 'accepted' and folder_id is not null;
  if not found then
    raise exception 'no saved block' using errcode = '55000';
  end if;
  select tp.intention into v_saved from public.training_preferences tp where tp.user_id = v_uid;
  if v_saved is not null and v_saved <> v_plan.intention then
    raise exception 'goal changed' using errcode = '22023';
  end if;
  if p_method is null or jsonb_typeof(p_method) <> 'object'
     or p_outcomes is null or jsonb_typeof(p_outcomes) <> 'array' then
    raise exception 'invalid plan' using errcode = '22023';
  end if;

  perform set_config('app.coach_next_plan', 'on', true);
  v_res := public.propose_coach_plan(p_today, v_plan.intention, v_plan.nutrition, p_outcomes,
                                     p_method || jsonb_build_object('source', 'outcomes_refresh'), p_input_summary);
  perform set_config('app.coach_next_plan', 'off', true);

  return jsonb_build_object('plan_id', v_res->'plan_id', 'recommendation_id', v_res->'recommendation_id');
end;
$$;

revoke execute on function public.propose_outcomes_refresh(date, jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.propose_outcomes_refresh(date, jsonb, jsonb, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- (2) refresh_accepted_plan_outcomes: rewrites the accepted plan's outcomes in place when they are stale for the
-- block that is running now. Stale means no outcome reaches the last week of this block (deadline at least
-- start + 21, so cloned outcomes of an earlier block qualify), or there is no weight outcome although the stored
-- rate moves the weight. Anything else (a review already opened, the block already over, fresh outcomes) answers
-- refreshed=false and writes nothing. The new outcomes pass coach_assert_plan against the stored nutrition and the
-- block start, exactly as a proposed plan would.
-- ---------------------------------------------------------------------------
create function public.refresh_accepted_plan_outcomes(
  p_today date,
  p_outcomes jsonb
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid   uuid := public.coach_guard(p_today);
  v_plan  public.coach_plans;
  v_start date;
  v_end   date;
  v_stale boolean;
begin
  select * into v_plan from public.coach_plans
    where user_id = v_uid and status = 'accepted' and folder_id is not null
    for update;
  if not found then
    raise exception 'no saved block' using errcode = '55000';
  end if;
  if p_outcomes is null or jsonb_typeof(p_outcomes) <> 'array' then
    raise exception 'invalid plan' using errcode = '22023';
  end if;
  v_start := coalesce(v_plan.training_start, v_plan.block_start);

  if exists (select 1 from public.coach_block_reviews r
             where r.plan_id = v_plan.id and r.user_id = v_uid) then
    return jsonb_build_object('plan_id', v_plan.id, 'refreshed', false);
  end if;
  v_end := public.coach_block_end(v_plan.id, p_today);
  if v_end is null or p_today > v_end then
    return jsonb_build_object('plan_id', v_plan.id, 'refreshed', false);
  end if;

  v_stale := (jsonb_array_length(v_plan.outcomes) > 0
              and not exists (select 1 from jsonb_array_elements(v_plan.outcomes) o
                              where o->>'deadline' ~ '^\d{4}-\d{2}-\d{2}$'
                                and o->>'deadline' >= (v_start + 21)::text))
             or (not exists (select 1 from jsonb_array_elements(v_plan.outcomes) o
                             where o->>'kind' = 'weight')
                 and jsonb_typeof(v_plan.nutrition->'rate_kg_week') = 'number'
                 and (v_plan.nutrition->>'rate_kg_week')::numeric <> 0);
  if not v_stale then
    return jsonb_build_object('plan_id', v_plan.id, 'refreshed', false);
  end if;

  perform public.coach_assert_plan(v_uid, v_plan.intention, v_start, v_plan.nutrition, p_outcomes);
  update public.coach_plans set outcomes = p_outcomes
    where id = v_plan.id and user_id = v_uid;
  return jsonb_build_object('plan_id', v_plan.id, 'refreshed', true);
end;
$$;

revoke execute on function public.refresh_accepted_plan_outcomes(date, jsonb) from public, anon;
grant execute on function public.refresh_accepted_plan_outcomes(date, jsonb) to authenticated;
