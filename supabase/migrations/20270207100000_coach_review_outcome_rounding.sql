-- Fix: the block review's outcomes compare the figure the app shows (one decimal), so a weight average of 80.12 kg
-- against an 80.1 kg target is reached instead of "No conseguido". The stored current_value stays as measured (2 dp).
--  * coach_block_review_build (body of 20270202100000_coach_block_review_progress.sql with only the comparisons
--    changed): weight and e1rm outcomes round both sides to 1 decimal before comparing, keeping the direction of the
--    weight rate and the 3-weigh-in gate (reached null under 3 weigh-in days).
--  * Backfill of the pre-computed coach_block_reviews.inputs.outcomes[].reached for schema_version 1 and 2, only rows
--    whose inputs change: version 2 keeps the weight days_last gate; version 1 (no progress) uses the stored
--    inputs.weight.target_rate_kg_week. Self-check counts in the notice; the review row count is verified unchanged.
-- Same function signature (create or replace keeps its revoke); no table, check or RLS change.

create or replace function public.coach_block_review_build(p_plan_id uuid, p_today date, p_end date default null)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  v_uid       uuid := (select auth.uid());
  v_plan      public.coach_plans;
  v_start     date;
  v_end       date;
  v_weeks     integer;
  v_pweeks    jsonb;
  v_adh       jsonb;
  v_lifts     jsonb := '[]'::jsonb;
  v_lift      record;
  v_wk        jsonb;
  v_groups    jsonb;
  v_first_avg numeric;
  v_last_avg  numeric;
  v_trend     jsonb;
  v_rate      numeric;
  v_slope     numeric;
  v_weight    jsonb;
  v_outcomes  jsonb := '[]'::jsonb;
  v_o         jsonb;
  v_kind      text;
  v_key       text;
  v_target    numeric;
  v_current   numeric;
  v_reached   boolean;
  v_wl        numeric;
  v_wd        date;
  v_wp        numeric;
  v_wpd       date;
  v_waist     jsonb := null;
  v_stalled   uuid[];
  v_stalls    jsonb;
  v_calph     text;
  v_deficit   integer;
  v_floor     integer;
  v_prop      jsonb := null;
  v_row       record;
  v_blocks    integer := 0;
  v_after_cut boolean := false;
  v_goal      text;
  v_wstart    date;
  v_bw        jsonb;
  v_strength  jsonb;
  v_lifts2    jsonb;
  v_records   jsonb;
  v_bwaist    jsonb;
  v_ctx       jsonb;
  v_missing   jsonb;
  v_headline  jsonb;
  v_progress  jsonb;
  v_ups       integer;
  v_compared  integer;
  v_wdl       date;
  v_wown      text;
begin
  select * into v_plan from public.coach_plans where id = p_plan_id and user_id = v_uid;
  v_start := coalesce(v_plan.training_start, v_plan.block_start);
  select max(s.week) into v_weeks from public.coach_plan_sessions s where s.plan_id = p_plan_id and s.user_id = v_uid;
  if p_end is null then
    v_end := public.coach_block_end(p_plan_id, p_today);
  else
    -- Early review (T-239): the block is read up to p_end and only the plan weeks started so far count.
    v_end := p_end;
    v_weeks := greatest(least(public.coach_plan_week(p_plan_id, p_today), v_weeks), 1);
  end if;

  -- Adherence over every plan week, a deload week included (an early review: the weeks started so far).
  v_pweeks := public.coach_plan_weeks(p_plan_id, p_today);
  select jsonb_build_object('completed', coalesce(sum((w->>'completed')::int), 0),
                            'planned', coalesce(sum((w->>'planned')::int), 0),
                            'pct', case when coalesce(sum((w->>'planned')::int), 0) = 0 then null
                                        else round(sum((w->>'completed')::int) * 100.0 / sum((w->>'planned')::int)) end)
  into v_adh
  from jsonb_array_elements(v_pweeks) w
  where p_end is null or (w->>'week')::int <= v_weeks;

  select coalesce(array_agg(l.lift_id), '{}') into v_stalled from public.coach_stalled_lifts(p_plan_id, v_weeks) l;

  -- Main lifts of the block (role main in week 1, in order of appearance); weekly best e1RM without deload weeks.
  for v_lift in
    select x.id::uuid as eid
    from (select e.value->>'exercise_id' as id, min(s.session_index * 100 + e.ordinality) as first_pos
          from public.coach_plan_sessions s
          cross join lateral jsonb_array_elements(s.exercises) with ordinality e(value, ordinality)
          where s.plan_id = p_plan_id and s.user_id = v_uid and s.week = 1 and e.value->>'role' = 'main'
          group by e.value->>'exercise_id') x
    order by x.first_pos
  loop
    select coalesce(jsonb_agg(jsonb_build_object('week', b.wk, 'e1rm', b.e) order by b.wk), '[]'::jsonb)
    into v_wk
    from (select public.coach_plan_week_of_date_for(v_uid, p_plan_id, (ws.started_at at time zone 'utc')::date) as wk,
                 max(public.coach_e1rm(st.weight_kg, st.reps)) as e
          from public.workout_sessions ws
          join public.workout_sets st on st.session_id = ws.id
          where ws.user_id = v_uid and ws.status = 'completed' and st.exercise_id = v_lift.eid
            and st.completed_at is not null
            and (st.set_type <> 'warm_up' or public.warm_up_included())
            and (ws.started_at at time zone 'utc')::date between v_start and v_end
          group by 1) b
    where b.e is not null
      and not exists (select 1 from public.coach_plan_sessions s
                      where s.plan_id = p_plan_id and s.user_id = v_uid and s.week = b.wk and s.deload);
    v_lifts := v_lifts || jsonb_build_array(jsonb_build_object(
      'exercise_id', v_lift.eid,
      'weeks', v_wk,
      'first_e1rm', v_wk->0->'e1rm',
      'last_e1rm', v_wk->(jsonb_array_length(v_wk) - 1)->'e1rm',
      'change_kg', case when jsonb_array_length(v_wk) = 0 then null
                        else to_jsonb((v_wk->(jsonb_array_length(v_wk) - 1)->>'e1rm')::numeric
                                      - (v_wk->0->>'e1rm')::numeric) end,
      'stalled', v_lift.eid = any (v_stalled)));
  end loop;

  select coalesce(jsonb_agg(jsonb_build_object('muscle_group', g.muscle_group, 'sets', g.sets)
                            order by g.sets desc, g.muscle_group), '[]'::jsonb)
  into v_groups
  from public.muscle_group_sets(v_start, v_end, true) g;

  -- Weight: average of the daily means in plan week 1 and in the last plan week; trend up to the last day.
  select round(avg(d.w), 2) into v_first_avg
  from (select avg(weight_kg) as w from public.body_measurements
        where user_id = v_uid and (measured_at at time zone 'UTC')::date between v_start and public.coach_plan_window_end_for(v_uid, p_plan_id, v_start)
        group by (measured_at at time zone 'UTC')::date) d;
  select round(avg(d.w), 2) into v_last_avg
  from (select avg(weight_kg) as w from public.body_measurements
        where user_id = v_uid and (measured_at at time zone 'UTC')::date between v_end - 6 and v_end
        group by (measured_at at time zone 'UTC')::date) d;
  v_trend := public.coach_weight_trend(v_end);
  v_rate := nullif(v_plan.nutrition->>'rate_kg_week', '')::numeric;
  v_slope := (v_trend->>'slope')::numeric;
  v_weight := jsonb_build_object('first_avg_kg', v_first_avg, 'last_avg_kg', v_last_avg,
                                 'slope_kg_week', v_trend->'slope', 'interval_low', v_trend->'low',
                                 'interval_high', v_trend->'high', 'target_rate_kg_week', to_jsonb(v_rate));

  -- Progress sections (`07` section 3 "Other reports: progress first" (A)), as of v_end, by the T-313 builders. The
  -- compared week is the block's last plan week (so the block to date); records and waist read the whole block.
  select w.start_date into v_wstart
  from public.coach_plan_windows_for(v_uid, p_plan_id, v_end) w where w.week = v_weeks;
  v_wstart := coalesce(v_wstart, v_start);
  v_bw := public.coach_progress_block_weight_for(v_uid, p_plan_id, v_start, v_end);
  -- The weight outcome's one deadline, in progress.weight.outcome and in outcomes[]: its own, else the block's real
  -- last day (an early review's v_end is only today).
  v_wdl := public.coach_block_end(p_plan_id, p_today);
  select o.value->>'deadline' into v_wown
  from jsonb_array_elements(v_plan.outcomes) with ordinality o(value, i)
  where o.value->>'kind' = 'weight' order by o.i limit 1;
  if v_bw->'outcome' is not null and v_bw->'outcome' <> 'null'::jsonb then
    v_bw := jsonb_set(v_bw, '{outcome,deadline}', to_jsonb(coalesce(v_wown, v_wdl::text)));
  end if;
  v_strength := public.coach_progress_strength_for(v_uid, p_plan_id, v_weeks, v_wstart, v_end);
  v_lifts2 := public.coach_progress_lifts_for(v_uid, p_plan_id, v_weeks, v_wstart, v_end);
  v_records := public.coach_progress_block_records_for(v_uid, v_start, v_end);
  v_bwaist := public.coach_progress_waist_for(v_uid, p_plan_id, v_weeks, v_start, v_end);
  -- Context over every plan week of the block: the weekly line summed (sets_planned null when any week has no match).
  select jsonb_build_object(
           'sessions_done', coalesce(sum((c.x->>'sessions_done')::int), 0)::int,
           'sessions_planned', coalesce(sum((c.x->>'sessions_planned')::int), 0)::int,
           'sets_done', coalesce(sum((c.x->>'sets_done')::int), 0)::int,
           'sets_planned', case when count(*) > 0 and bool_and(c.x->>'sets_planned' is not null)
                                then sum((c.x->>'sets_planned')::int)::int end)
  into v_ctx
  from (select public.coach_progress_context_for(v_uid, p_plan_id, g.n, v_start, v_end) as x
        from generate_series(1, v_weeks) g(n)) c;
  -- Gates of `07` section 2: the block weight change needs two qualifying weeks; fewer than 5 complete diary days.
  v_missing := to_jsonb(array_remove(array[
    case when v_bw is null or v_bw->'change_kg' = 'null'::jsonb then 'weigh_ins' end,
    case when (select count(*) from public.coach_complete_days(v_uid, v_end)) < 5 then 'diary' end], null));
  select count(*) filter (where e->>'state' = 'up')::int, count(*) filter (where e->>'state' <> 'uncompared')::int
  into v_ups, v_compared
  from jsonb_array_elements(v_strength->'groups') g
  cross join lateral jsonb_array_elements(g->'exercises') e;
  v_headline := jsonb_build_object(
    'ups', case when v_weeks > 1 then v_ups end,
    'total', case when v_weeks > 1 then v_compared end,
    'main_lift', (select jsonb_build_object('exercise_id', l->'exercise_id', 'change_kg', l->'change_kg',
                                            'change_pct', l->'change_pct')
                  from jsonb_array_elements(v_lifts2) l
                  where l->>'state' = 'up'
                  order by (l->>'change_pct')::numeric desc, l->>'exercise_id'
                  limit 1),
    'weight_change_kg', v_bw->'change_kg');
  v_progress := jsonb_build_object(
    'as_of', v_end, 'intention', v_plan.intention,
    'phase', coalesce(v_plan.nutrition->>'phase', v_plan.phase::text),
    'missing', v_missing, 'headline', v_headline, 'context', v_ctx, 'strength', v_strength, 'lifts', v_lifts2,
    'records', v_records, 'weight', v_bw, 'waist', v_bwaist);


  -- Outcomes: informational only (nothing reads "reached" as a trigger). The weight outcome reads the last plan week's
  -- average, the figure the weight card shows (T-317), and falls back to the block's last day as its deadline. Both
  -- sides compare rounded to 1 decimal, the precision the app displays, so 80.12 kg meets an 80.1 kg target.
  for v_o in select value from jsonb_array_elements(v_plan.outcomes) loop
    v_kind := v_o->>'kind';
    v_key := v_o->>'key';
    v_target := nullif(v_o->>'target_value', '')::numeric;
    v_current := null;
    v_reached := false;
    if v_kind = 'weight' then
      v_current := (v_bw->>'avg_last_kg')::numeric;
      v_reached := v_current is not null and v_target is not null and v_rate is not null
                   and case when v_rate < 0 then round(v_current, 1) <= round(v_target, 1)
                            when v_rate > 0 then round(v_current, 1) >= round(v_target, 1)
                            else false end;
      -- The weight gate of the card (`07` section 2): under 3 weigh-in days in the last plan week the average is shown
      -- but is no verdict, so `reached` is null (no chip).
      if coalesce((v_bw->>'days_last')::int, 0) < 3 then
        v_reached := null;
      end if;
    elsif v_kind = 'e1rm' then
      select max(public.coach_e1rm(st.weight_kg, st.reps)) into v_current
      from public.workout_sessions ws
      join public.workout_sets st on st.session_id = ws.id
      join public.exercises e on e.id = st.exercise_id
      where ws.user_id = v_uid and ws.status = 'completed' and coalesce(e.key, e.id::text) = v_key
        and st.completed_at is not null
        and (st.set_type <> 'warm_up' or public.warm_up_included())
        and (ws.started_at at time zone 'utc')::date between v_start and v_end;
      v_reached := v_current is not null and v_target is not null
                   and round(v_current, 1) >= round(v_target, 1);
    end if;
    v_outcomes := v_outcomes || jsonb_build_array(jsonb_build_object(
      'kind', v_kind, 'key', v_key, 'target_value', v_target, 'unit', v_o->>'unit',
      'deadline', case when v_kind = 'weight' then coalesce(v_o->>'deadline', v_wdl::text) else v_o->>'deadline' end,
      'current_value', v_current, 'reached', v_reached));
  end loop;

  -- Waist: the latest on or before the last day against the latest one at least 28 days older. Never a trigger.
  select c.value_cm, (c.measured_at at time zone 'UTC')::date into v_wl, v_wd
  from public.body_circumferences c
  where c.user_id = v_uid and c.site = 'waist' and (c.measured_at at time zone 'UTC')::date <= v_end
  order by c.measured_at desc limit 1;
  if v_wd is not null then
    select c.value_cm, (c.measured_at at time zone 'UTC')::date into v_wp, v_wpd
    from public.body_circumferences c
    where c.user_id = v_uid and c.site = 'waist' and (c.measured_at at time zone 'UTC')::date <= v_wd - 28
    order by c.measured_at desc limit 1;
    if v_wpd is not null then
      v_waist := jsonb_build_object('delta_cm', v_wl - v_wp, 'from_date', v_wpd, 'to_date', v_wd,
                                    'within_margin', abs(v_wl - v_wp) < 3.0);
    end if;
  end if;

  select coalesce(jsonb_agg(s.e order by s.ord), '[]'::jsonb) into v_stalls
  from jsonb_array_elements(public.coach_stall_diagnosis(p_plan_id, v_weeks)) with ordinality s(e, ord)
  where not exists (select 1 from public.coach_open_discomforts_for(v_uid, v_end) d
                    where d.exercise_id = (s.e->>'exercise_id')::uuid);

  -- Phase proposal: the first rule that fires, on measured data only (07 section 12.3).
  v_calph := coalesce(v_plan.nutrition->>'phase', v_plan.phase::text);
  if p_end is not null then
    -- An early review proposes no phase change: the goal pick is the phase change.
    null;
  elsif v_calph = 'cut' then
    v_deficit := (public.coach_phase_history(p_today)->>'deficit_weeks_done')::int;
    v_floor := nullif(v_plan.nutrition->>'floor_kcal', '')::int;
    if v_deficit >= 12 then
      v_prop := jsonb_build_object('to_phase', 'maintenance', 'reason', 'cut_length',
                                   'figures', jsonb_build_object('deficit_weeks', v_deficit));
    elsif v_plan.nutrition->>'limited_by' = 'floor' and v_rate is not null and v_rate < 0 and v_slope is not null
          and v_slope > 0.5 * v_rate
          and not exists (select 1 from public.coach_recommendations r
                          where r.user_id = v_uid and r.plan_id = p_plan_id and r.kind = 'calorie_change'
                            and r.status = 'accepted' and v_floor is not null
                            and (r.payload->>'to_kcal')::int > v_floor) then
      v_prop := jsonb_build_object('to_phase', 'maintenance', 'reason', 'floor_limited',
                                   'figures', jsonb_build_object('slope_kg_week', v_slope,
                                                                 'target_rate_kg_week', v_rate));
    end if;
  elsif v_calph = 'maintenance' then
    v_goal := case v_plan.intention when 'fat_loss' then 'cut' when 'muscle' then 'gain'
                                    when 'recomposition' then 'recomposition' else null end;
    if v_goal is not null then
      for v_row in
        select coalesce(p.nutrition->>'phase', p.phase::text) as cp
        from public.coach_plans p
        where p.user_id = v_uid and p.status in ('superseded', 'accepted')
          and exists (select 1 from public.coach_plan_sessions s where s.plan_id = p.id)
          and (p.block_start, p.created_at) <= (v_plan.block_start, v_plan.created_at)
        order by p.block_start desc, p.created_at desc
      loop
        if v_row.cp = 'maintenance' then
          v_blocks := v_blocks + 1;
        else
          v_after_cut := v_row.cp = 'cut';
          exit;
        end if;
      end loop;
      if v_after_cut and v_blocks >= 1 then
        v_prop := jsonb_build_object('to_phase', v_goal, 'reason', 'back_to_goal',
                                     'figures', jsonb_build_object('blocks_in_maintenance', v_blocks));
      end if;
    end if;
  end if;

  return jsonb_build_object(
    'inputs', jsonb_build_object('adherence', v_adh, 'lifts', v_lifts, 'groups', v_groups, 'weight', v_weight,
                                 'outcomes', v_outcomes, 'waist', v_waist, 'stalls', v_stalls,
                                 'schema_version', 2, 'progress', v_progress),
    'phase_proposal', v_prop);
end;
$$;

do $$
declare
  v_total_before     integer;
  v_eligible_reviews integer;
  v_eligible_outcomes integer;
  v_updated          integer;
begin
  select count(*) into v_total_before from public.coach_block_reviews;
  select count(*), coalesce(sum(jsonb_array_length(r.inputs->'outcomes')), 0)::int
  into v_eligible_reviews, v_eligible_outcomes
  from public.coach_block_reviews r
  where jsonb_typeof(r.inputs->'outcomes') = 'array'
    and coalesce(r.inputs->>'schema_version', '1') in ('1', '2');

  with fixed as (
    select
      r.id,
      jsonb_set(
        r.inputs,
        '{outcomes}',
        coalesce((
          select jsonb_agg(
            case
              when jsonb_typeof(o.e) <> 'object' then o.e
              when o.e->>'kind' = 'weight'
                   and coalesce(r.inputs->>'schema_version', '1') = '2'
                   and coalesce((r.inputs->'progress'->'weight'->>'days_last')::int, 0) < 3
                then jsonb_set(o.e, '{reached}', 'null'::jsonb)
              when o.e->>'kind' = 'weight' then
                jsonb_set(o.e, '{reached}', case
                  when nullif(o.e->>'current_value', '') is null
                    or nullif(o.e->>'target_value', '') is null
                    or nullif(r.inputs->'weight'->>'target_rate_kg_week', '') is null
                    then 'false'::jsonb
                  when (r.inputs->'weight'->>'target_rate_kg_week')::numeric < 0
                    then to_jsonb(round((o.e->>'current_value')::numeric, 1)
                                  <= round((o.e->>'target_value')::numeric, 1))
                  when (r.inputs->'weight'->>'target_rate_kg_week')::numeric > 0
                    then to_jsonb(round((o.e->>'current_value')::numeric, 1)
                                  >= round((o.e->>'target_value')::numeric, 1))
                  else 'false'::jsonb
                end)
              when o.e->>'kind' = 'e1rm' then
                jsonb_set(o.e, '{reached}', case
                  when nullif(o.e->>'current_value', '') is null
                    or nullif(o.e->>'target_value', '') is null
                    then 'false'::jsonb
                  else to_jsonb(round((o.e->>'current_value')::numeric, 1)
                                >= round((o.e->>'target_value')::numeric, 1))
                end)
              else o.e
            end
            order by o.ord
          )
          from jsonb_array_elements(r.inputs->'outcomes') with ordinality o(e, ord)
        ), '[]'::jsonb)
      ) as inputs
    from public.coach_block_reviews r
    where jsonb_typeof(r.inputs->'outcomes') = 'array'
      and coalesce(r.inputs->>'schema_version', '1') in ('1', '2')
  ),
  changed as (
    select f.id, f.inputs
    from fixed f
    join public.coach_block_reviews r on r.id = f.id
    where f.inputs is distinct from r.inputs
  )
  update public.coach_block_reviews r
  set inputs = c.inputs
  from changed c
  where c.id = r.id;

  get diagnostics v_updated = row_count;

  if (select count(*) from public.coach_block_reviews) <> v_total_before then
    raise exception 'coach_block_reviews row count changed during the outcome rounding backfill';
  end if;
  raise notice 'coach_block_review outcomes rounding backfill: % reviews (% outcomes) checked, % reviews updated; review count unchanged (%)',
    v_eligible_reviews, v_eligible_outcomes, v_updated, v_total_before;
end
$$;
