-- ══════════════════════════════════════════════════════════════════════════
--  Driver schedules + driver phone sheets (2026-11-30). Additive only.
--  • drivers.schedule: weekly pattern + time off. Saving a roster WITHOUT a "schedule" key
--    (today's live app) leaves each driver's stored schedule untouched.
--  • driver_sheet_links: one random token per driver per day. get_driver_sheet(token) returns
--    that one driver's day, read-only, no login; links stop working the day after.
-- ══════════════════════════════════════════════════════════════════════════
alter table public.drivers add column if not exists schedule jsonb;

create or replace function public.save_drivers_for_dc(p_dc_slug text, p_drivers jsonb) returns void
language plpgsql security definer as $fn$
declare v_dc_id uuid; v_d jsonb;
begin
  select id into v_dc_id from public.dcs where slug = p_dc_slug;
  if v_dc_id is null then raise exception 'DC not found: %', p_dc_slug; end if;
  if not public.user_has_dc_access(v_dc_id) then
    raise exception 'Access denied for DC: %', p_dc_slug;
  end if;
  -- Deletions propagate: drop drivers no longer in the submitted roster. Guard against an
  -- empty payload wiping the whole roster (client always sends the full current roster).
  if jsonb_array_length(coalesce(p_drivers,'[]'::jsonb)) > 0 then
    delete from public.drivers where dc_id = v_dc_id
      and id not in (select value->>'id' from jsonb_array_elements(p_drivers) value);
  end if;
  for v_d in select * from jsonb_array_elements(p_drivers) loop
    insert into public.drivers
      (id, dc_id, name, home_base, restriction, max_loads, deadhead_miles, domicile_dest, on_vacation, arrival_time, priority, notes, active, schedule)
    values (
      v_d->>'id', v_dc_id, v_d->>'name', v_d->>'home_base', v_d->>'restriction',
      (v_d->>'max_loads')::int, (v_d->>'deadhead_miles')::int, v_d->>'domicile_dest',
      (v_d->>'on_vacation')::boolean, v_d->>'arrival_time', coalesce((v_d->>'priority')::int,1),
      v_d->>'notes', true, case when v_d ? 'schedule' then nullif(v_d->'schedule', 'null'::jsonb) end)
    on conflict (dc_id, id) do update set
      name=excluded.name, home_base=excluded.home_base, restriction=excluded.restriction,
      max_loads=excluded.max_loads, deadhead_miles=excluded.deadhead_miles,
      domicile_dest=excluded.domicile_dest, on_vacation=excluded.on_vacation,
      arrival_time=excluded.arrival_time, priority=excluded.priority, notes=excluded.notes,
      -- Only clients that know about schedules send the key; older ones leave it alone.
      schedule = case when v_d ? 'schedule' then nullif(v_d->'schedule', 'null'::jsonb) else drivers.schedule end,
      updated_at=now();
  end loop;
end;
$fn$;

create table if not exists public.driver_sheet_links (
  token       text primary key,
  dc_id       uuid not null references public.dcs(id) on delete cascade,
  driver_name text not null,
  plan_date   date not null,
  created_by  uuid,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null
);
create index if not exists driver_sheet_links_lookup on public.driver_sheet_links (dc_id, driver_name, plan_date);
alter table public.driver_sheet_links enable row level security;
revoke all on public.driver_sheet_links from anon, authenticated;

-- A planner with access to the crossdock gets (or re-gets) the link for one driver's day.
create or replace function public.create_driver_sheet_link(p_dc_slug text, p_driver_name text, p_date date) returns text
language plpgsql security definer set search_path = public as $fn$
declare v_dc uuid; v_tok text;
begin
  select id into v_dc from public.dcs where slug = p_dc_slug;
  if v_dc is null then raise exception 'Crossdock not found: %', p_dc_slug; end if;
  if not public.user_has_dc_access(v_dc) then raise exception 'Access denied for crossdock: %', p_dc_slug; end if;
  if not exists (select 1 from public.drivers where dc_id = v_dc and name = p_driver_name) then
    raise exception 'No driver named % at this crossdock.', p_driver_name;
  end if;
  if (p_date + 2)::timestamptz <= now() then raise exception 'That day is over, so there''s no sheet to send.'; end if;
  delete from public.driver_sheet_links where expires_at < now();
  select token into v_tok from public.driver_sheet_links
    where dc_id = v_dc and driver_name = p_driver_name and plan_date = p_date and expires_at > now() limit 1;
  if v_tok is null then
    v_tok := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    insert into public.driver_sheet_links (token, dc_id, driver_name, plan_date, created_by, expires_at)
    values (v_tok, v_dc, p_driver_name, p_date, auth.uid(), (p_date + 2)::timestamptz);
  end if;
  return v_tok;
end $fn$;

-- What a driver's phone sees: only their own loads for that one day. Works without login.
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
    'crossdock', d.name, 'date', l.plan_date, 'driver', l.driver_name, 'updated_at', dd.updated_at,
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
                 'dispatchTime', m->>'dispatchTime', 'actualOutTime', m->>'actualOutTime', 'seqMins', m->'seqMins', 'notes', m->>'notes'))
               from jsonb_array_elements(coalesce(dd.ad_hoc, '[]'::jsonb)) m where m->>'driverName' = l.driver_name), '[]'::jsonb)
  );
end $fn$;

grant execute on function public.create_driver_sheet_link(text, text, date) to authenticated;
grant execute on function public.get_driver_sheet(text) to anon, authenticated;
