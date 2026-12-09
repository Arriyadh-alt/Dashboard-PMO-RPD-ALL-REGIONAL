-- Optimize RLS policies with 0-arg InitPlan caching (1 call per query instead of 200,000 calls!)
create or replace function public.my_allowed_regions()
returns text[]
language sql
stable
security definer
set search_path = public
as $$
  select allowed_regions
  from public.user_profiles
  where user_id = auth.uid();
$$;

create or replace function public.is_registered_user()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.user_profiles where user_id = auth.uid());
$$;

drop policy if exists "master_potensi_auth_read" on public.master_potensi;
create policy "master_potensi_auth_read"
  on public.master_potensi for select
  to authenticated
  using (
    (select public.is_registered_user())
    and (
      (select public.my_allowed_regions()) is null
      or regional = any((select public.my_allowed_regions()))
    )
  );

drop policy if exists "canvassing_detail_auth_read" on public.canvassing_detail;
create policy "canvassing_detail_auth_read"
  on public.canvassing_detail for select
  to authenticated
  using (
    (select public.is_registered_user())
    and (
      (select public.my_allowed_regions()) is null
      or regional = any((select public.my_allowed_regions()))
    )
  );

-- Also optimize get_surveyor_productivity to avoid norm_label() per row
create or replace function public.get_surveyor_productivity(
  p_region text default '',
  p_period text default '',
  p_week text default '',
  p_history boolean default false,
  p_korlap text default '',
  p_status text default '',
  p_query text default ''
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_q text := upper(btrim(coalesce(p_query, '')));
  v_rows jsonb;
  v_korlaps jsonb;
  v_statuses jsonb;
  v_weeks jsonb;
  v_roster_count int;
begin
  if not public.can_access_view('team') then
    raise exception 'Akses ditolak untuk menu Produktifitas Surveyor.';
  end if;

  select count(*)::int into v_roster_count from public.surveyors;

  select coalesce(jsonb_agg(distinct w order by w), '[]'::jsonb)
  into v_weeks
  from (
    select to_char(public.week_monday(survey_date), 'YYYY-MM-DD') as w
    from public.canvassing_detail
    where survey_date is not null
      and (coalesce(p_region, '') = '' or regional = p_region)
      and (coalesce(p_period, '') = '' or to_char(survey_date, 'YYYY-MM') = p_period)
  ) t;

  with d_agg as (
    select
      surveyor_norm,
      max(surveyor) as raw_name,
      count(*)::int as visits,
      count(*) filter (where upper(btrim(minat)) = 'BERMINAT')::int as interest,
      count(*) filter (where tahap = 'Done')::int as installed,
      count(distinct survey_date)::int as days
    from public.canvassing_detail
    where (coalesce(p_region, '') = '' or regional = p_region)
      and (coalesce(p_period, '') = '' or to_char(survey_date, 'YYYY-MM') = p_period)
      and (coalesce(p_week, '') = '' or to_char(public.week_monday(survey_date), 'YYYY-MM-DD') = p_week)
    group by surveyor_norm
  ),
  merged as (
    select
      coalesce(s.name, d.raw_name, d.surveyor_norm) as name,
      coalesce(s.koordinator, 'Di luar daftar saat ini') as korlap,
      coalesce(s.status, 'Historis') as status,
      coalesce(d.visits, 0) as visits,
      coalesce(d.interest, 0) as interest,
      coalesce(d.installed, 0) as installed,
      coalesce(d.days, 0) as days,
      (s.name_norm is not null) as in_roster
    from public.surveyors s
    full outer join d_agg d on d.surveyor_norm = s.name_norm
  ),
  scoped_mode as (
    select * from merged
    where (p_history and not in_roster) or (not p_history and in_roster)
  )
  select
    coalesce((select jsonb_agg(distinct korlap order by korlap) from scoped_mode), '[]'::jsonb),
    coalesce((select jsonb_agg(distinct status order by status) from scoped_mode), '[]'::jsonb),
    coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'name', name, 'korlap', korlap, 'status', status,
          'visits', visits, 'interest', interest, 'installed', installed, 'days', days
        )
        order by interest desc, visits desc, name asc
      )
      from scoped_mode
      where (v_q = '' or upper(name) like '%' || v_q || '%')
        and (coalesce(p_korlap, '') = '' or korlap = p_korlap)
        and (coalesce(p_status, '') = '' or status = p_status)
    ), '[]'::jsonb)
  into v_korlaps, v_statuses, v_rows;

  return jsonb_build_object(
    'rosterCount', v_roster_count,
    'korlaps', v_korlaps,
    'statuses', v_statuses,
    'weeks', v_weeks,
    'rows', v_rows
  );
end;
$$;

select 'RLS_OPTIMIZED' as status;
