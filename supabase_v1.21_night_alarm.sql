-- v1.21: 밤 수유 간격 (config.alarm.night = {enabled,start,end,mode:'auto'|'fixed',fixedMin})
create or replace function public._alarm_calc()
 returns json language plpgsql security definer set search_path to 'public' as $function$
declare
  cfg jsonb; al jsonb; nt jsonb;
  feed_types text[]; dur_types text[];
  v_enabled bool; v_mode text; v_fixed numeric; v_lead numeric; v_days int;
  v_last_end timestamptz; v_last_start timestamptz; v_open bool; v_first timestamptz;
  v_auto numeric; v_samples int; v_interval numeric; v_source text; v_due timestamptz;
  n_on bool; n_st time; n_en time; n_mode text; n_fixed numeric; n_auto numeric; n_samples int; v_night bool := false;
begin
  select data into cfg from app_config where id = 1;
  al := coalesce(cfg->'alarm', '{}'::jsonb);
  v_enabled := coalesce((al->>'enabled')::bool, false);
  v_mode    := coalesce(al->>'mode', 'auto');
  v_fixed   := coalesce((al->>'fixedMin')::numeric, 120);
  v_lead    := coalesce((al->>'leadMin')::numeric, 0);
  v_days    := greatest(1, least(30, coalesce((al->>'statsDays')::int, 3)));
  nt := coalesce(al->'night', '{}'::jsonb);
  n_on := coalesce((nt->>'enabled')::bool, false);
  n_st := coalesce(nullif(nt->>'start',''), '22:00')::time;
  n_en := coalesce(nullif(nt->>'end',''), '06:00')::time;
  n_mode := coalesce(nt->>'mode', 'auto');
  n_fixed := coalesce((nt->>'fixedMin')::numeric, 240);

  select array_agg(t->>'id') into feed_types
    from jsonb_array_elements(coalesce(cfg->'types', '[]'::jsonb)) t where (t->>'feed')::bool is true;
  feed_types := coalesce(feed_types, array['breast','formula']);
  select array_agg(t->>'id') into dur_types
    from jsonb_array_elements(coalesce(cfg->'types', '[]'::jsonb)) t where t->>'kind' = 'duration';
  dur_types := coalesce(dur_types, array['breast','sleep','tummy']);

  v_open := exists (select 1 from events where type = any(feed_types) and type = any(dur_types)
                     and end_at is null and start_at > now() - interval '24 hours');
  select max(case when type = any(dur_types) then end_at else start_at end), max(start_at) into v_last_end, v_last_start
    from events where type = any(feed_types) and start_at > now() - interval '7 days';
  select min(start_at) into v_first from events where type = any(feed_types);

  with f as (
    select start_at s, case when type = any(dur_types) then coalesce(end_at, start_at) else start_at end e
      from events
     where type = any(feed_types) and start_at > now() - make_interval(days => greatest(v_days, 7))
       and not (type = any(dur_types) and end_at is null)
  ), m as (
    select s, e, max(e) over (order by s rows between unbounded preceding and 1 preceding) pe from f
  ), g as (
    select s, e, sum(case when pe is null or s > pe + interval '30 minutes' then 1 else 0 end) over (order by s) grp from m
  ), ss as (
    select min(s) s, max(e) e from g group by grp
  ), gaps as (
    select s, extract(epoch from (lead(s) over (order by s) - e)) / 60 gap from ss
  ), tagged as (
    select s, gap, case when n_st > n_en then ((s at time zone 'Asia/Seoul')::time >= n_st or (s at time zone 'Asia/Seoul')::time < n_en)
                        else ((s at time zone 'Asia/Seoul')::time >= n_st and (s at time zone 'Asia/Seoul')::time < n_en) end isn
      from gaps where gap > 0
  )
  select
    percentile_cont(0.5) within group (order by gap) filter (where s > now() - make_interval(days => v_days) and (not n_on or not isn)),
    count(*) filter (where s > now() - make_interval(days => v_days) and (not n_on or not isn)),
    percentile_cont(0.5) within group (order by gap) filter (where isn and s > now() - make_interval(days => greatest(v_days, 3))),
    count(*) filter (where isn and s > now() - make_interval(days => greatest(v_days, 3)))
  into v_auto, v_samples, n_auto, n_samples from tagged;

  if v_mode = 'auto' and v_first <= now() - interval '24 hours' and v_samples >= 3 then
    v_interval := greatest(45, least(300, round(v_auto))); v_source := 'auto';
  else
    v_interval := v_fixed; v_source := 'fixed';
  end if;

  if n_on and v_last_start is not null and (case when n_st > n_en
        then ((v_last_start at time zone 'Asia/Seoul')::time >= n_st or (v_last_start at time zone 'Asia/Seoul')::time < n_en)
        else ((v_last_start at time zone 'Asia/Seoul')::time >= n_st and (v_last_start at time zone 'Asia/Seoul')::time < n_en) end) then
    v_night := true;
    if n_mode = 'auto' and coalesce(n_samples,0) >= 3 then
      v_interval := greatest(60, least(480, round(n_auto))); v_source := 'night_auto';
    else
      v_interval := n_fixed; v_source := 'night_fixed';
    end if;
  end if;

  if v_last_end is not null then v_due := v_last_end + make_interval(mins => (v_interval - v_lead)::int); end if;

  return json_build_object('enabled', v_enabled, 'mode', v_mode, 'source', v_source,
    'interval_min', v_interval, 'auto_min', round(v_auto), 'samples', coalesce(v_samples, 0),
    'stats_days', v_days, 'lead_min', v_lead, 'last_end', v_last_end, 'open_feed', v_open,
    'due_at', v_due, 'first_feed', v_first, 'night', v_night,
    'night_auto_min', round(n_auto), 'night_samples', coalesce(n_samples, 0));
end $function$;

-- check_alarm 푸시 문구: source 'night_auto' → '🌙 최근 밤 보통 간격', 'night_fixed' → '🌙 밤 설정 간격' (replace로 적용됨)
