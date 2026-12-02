-- Phone sheet: ad hoc moves also carry their trailer # and route #.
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
      'receiverWindows', coalesce(dd.settings->'receiverWindows', d.config->'settings'->'receiverWindows')),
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
