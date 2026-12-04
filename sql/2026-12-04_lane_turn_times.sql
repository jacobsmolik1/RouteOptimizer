-- Turn time at the dock, learned per lane from out stamps (no return times needed).
-- For each driver's consecutive stamped loads: (next out - this out) - planned round trip of this load
-- = the extra time that cycle took (unload, hook, paperwork, slower driving). Per lane: median over the
-- last 60 days (through yesterday, so numbers don't move mid-shift), outliers outside -30..240 min dropped,
-- thin lanes blended toward the crossdock median (weight 10 pairs). A crossdock whose stamps show many
-- impossible cycles (next out > 30 min before the truck could be back) is marked not reliable.
create or replace function public._lane_turn_times(p_dc uuid, p_window int default 60)
returns jsonb language sql stable set search_path = public as $fn$
with s as (
  select dd.date, coalesce(nullif(a->>'override',''), a->>'autoDriver') drv,
         nullif(a->>'hrs','')::numeric hrs, a->>'dest' dest,
         coalesce((a->>'homeReturn')::boolean, false) home, (a->>'actualOutTime')::timestamptz t
  from public.dispatch_days dd, jsonb_array_elements(coalesce(dd.result->'assignments', '[]'::jsonb)) a
  where dd.dc_id = p_dc and dd.date >= current_date - p_window and dd.date < current_date
    and coalesce(a->>'actualOutTime', '') <> '' and coalesce(a->>'hrs', '') <> ''),
p as (select *, lead(t) over (partition by date, drv order by t) t_next from s),
g as (select dest, extract(epoch from (t_next - t)) / 60 - hrs * 60 as extra from p where t_next is not null and not home),
q as (select count(*) total, count(*) filter (where extra < -30) bad from g),
v as (select * from g where extra between -30 and 240),
dcm as (select percentile_cont(0.5) within group (order by extra) med from v),
lanes as (select dest, count(*) n, percentile_cont(0.5) within group (order by extra) med from v group by dest)
select jsonb_build_object(
  'windowDays', p_window, 'asOf', current_date - 1,
  'pairs', (select total from q), 'badPairs', (select bad from q),
  'reliable', (select total >= 20 and bad::numeric / greatest(total, 1) <= 0.2 from q),
  'dcMedian', (select case when med is null then null else round(greatest(med, 0))::int end from dcm),
  'lanes', coalesce((select jsonb_object_agg(l.dest, jsonb_build_object('n', l.n, 'median', round(greatest(l.med, 0))::int,
      'mins', round(greatest((l.n * l.med + 10 * dcm.med) / (l.n + 10), 0))::int)) from lanes l, dcm), '{}'::jsonb));
$fn$;
revoke all on function public._lane_turn_times(uuid, int) from public, anon, authenticated;

create or replace function public.get_lane_turn_times(p_dc_slug text)
returns jsonb language plpgsql stable security definer set search_path = public as $fn$
declare v_dc uuid;
begin
  select id into v_dc from public.dcs where slug = p_dc_slug;
  if v_dc is null then raise exception 'Crossdock not found: %', p_dc_slug; end if;
  if not public.user_has_dc_access(v_dc) then raise exception 'Access denied for crossdock: %', p_dc_slug; end if;
  return public._lane_turn_times(v_dc);
end $fn$;
revoke all on function public.get_lane_turn_times(text) from public, anon;
grant execute on function public.get_lane_turn_times(text) to authenticated;

-- Phone sheet: also send the learned turn times and the crossdock's pins/default so the driver's times match the planner's.
create or replace function public.get_driver_sheet(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $fn$
declare l public.driver_sheet_links; d public.dcs; dd public.dispatch_days; drv public.drivers;
begin
  select * into l from public.driver_sheet_links where token = p_token and expires_at > now();
  if l.token is null then raise exception 'This link has expired or isn''t valid. Ask your dispatcher for a new one.'; end if;
  select * into d from public.dcs where id = l.dc_id;
  select * into dd from public.dispatch_days where dc_id = l.dc_id and date = l.plan_date;
  select * into drv from public.drivers where dc_id = l.dc_id and name = l.driver_name limit 1;
  return jsonb_build_object(
    'crossdock', d.name, 'slug', d.slug, 'date', l.plan_date, 'driver', l.driver_name, 'updated_at', dd.updated_at,
    'driverInfo', jsonb_build_object('homeBase', drv.home_base, 'arrivalTime', drv.arrival_time,
                                     'deadheadMiles', drv.deadhead_miles, 'domicileDest', drv.domicile_dest),
    'settings', jsonb_build_object(
      'avgSpeed', coalesce(dd.settings->'avgSpeed', d.config->'settings'->'avgSpeed'),
      'receiverWindows', coalesce(dd.settings->'receiverWindows', d.config->'settings'->'receiverWindows'),
      'turnPins', coalesce(dd.settings->'turnPins', d.config->'settings'->'turnPins'),
      'turnDefaultMins', coalesce(dd.settings->'turnDefaultMins', d.config->'settings'->'turnDefaultMins')),
    'turnTimes', public._lane_turn_times(l.dc_id),
    'destinations', coalesce((select jsonb_agg(jsonb_build_object('code', x->>'code', 'name', x->>'name', 'address', x->>'address',
                                                                  'miles1Way', x->'miles1Way', 'avgSpeed', x->'avgSpeed'))
                              from jsonb_array_elements(coalesce(dd.result->'snapshot'->'destinations', d.config->'destinations', '[]'::jsonb)) x), '[]'::jsonb),
    'loads', coalesce((select jsonb_agg(jsonb_build_object(
                 'dest', a->>'dest', 'phase', a->>'phase', 'loadNum', a->'loadNum', 'hrs', a->'hrs',
                 'dispatchTime', a->>'dispatchTime', 'actualOutTime', a->>'actualOutTime',
                 'homeReturn', coalesce((a->>'homeReturn')::boolean, false), 'driverLoadNum', a->'driverLoadNum',
                 'manualSeq', coalesce((a->>'manualSeq')::boolean, false),
                 'trailerNum', a->>'trailerNum', 'routeNum', a->>'routeNum'))
               from jsonb_array_elements(coalesce(dd.result->'assignments', '[]'::jsonb)) a
               where coalesce(nullif(a->>'override', ''), a->>'autoDriver') = l.driver_name), '[]'::jsonb),
    'manual', coalesce((select jsonb_agg(jsonb_build_object('dest', b->>'dest', 'phase', b->>'phase', 'hrs', b->'hrs',
                 'dispatchTime', b->>'dispatchTime', 'actualOutTime', b->>'actualOutTime',
                 'trailerNum', b->>'trailerNum', 'routeNum', b->>'routeNum'))
               from jsonb_array_elements(coalesce(dd.bucket_assignments, '[]'::jsonb)) b where b->>'driverName' = l.driver_name), '[]'::jsonb),
    'adhoc', coalesce((select jsonb_agg(jsonb_build_object('destName', m->>'destName', 'type', m->>'type', 'hrs', m->'hrs',
                 'dispatchTime', m->>'dispatchTime', 'actualOutTime', m->>'actualOutTime', 'seqMins', m->'seqMins', 'notes', m->>'notes',
                 'trailerNum', m->>'trailerNum', 'routeNum', m->>'routeNum'))
               from jsonb_array_elements(coalesce(dd.ad_hoc, '[]'::jsonb)) m where m->>'driverName' = l.driver_name), '[]'::jsonb)
  );
end $fn$;
