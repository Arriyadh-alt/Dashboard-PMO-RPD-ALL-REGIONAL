-- =============================================================================
-- Dashboard PMO RPD — Combined Performance, Security & Area Normalization Patch
-- Run once in Supabase SQL Editor. Idempotent and safe to re-run.
-- =============================================================================

-- 1. Materialized layering columns on master_potensi (eliminates 200k-row joins
--    at query time AND prevents cross-region survey visibility bugs for regional users)
alter table public.master_potensi
  add column if not exists layer_result text not null default 'BELUM TERIDENTIFIKASI',
  add column if not exists is_baseline_potential boolean not null default false,
  add column if not exists is_interested boolean not null default false,
  add column if not exists is_remaining boolean not null default false,
  add column if not exists is_excluded boolean not null default false;

create index if not exists idx_master_remaining
  on public.master_potensi (regional, area_bisnis, kelurahan, rw, rt)
  where is_remaining;

-- Normalize "AB Perdana" vs "Perdana" so master & Detail merge cleanly
create or replace function public.norm_area(val text)
returns text
language sql
immutable
as $$
  select nullif(regexp_replace(btrim(coalesce(val, '')), '^AB\s+', '', 'i'), '');
$$;

-- 2. InitPlan-cached RLS helper functions (1 call per query, not 200,000!)
--    and enforce detail-view permission on detail tables (blocks summary-only accounts)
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

create or replace function public.can_access_any_detail_view()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.user_profiles up
    where up.user_id = auth.uid()
      and (
        up.allowed_views is null
        or array_length(up.allowed_views, 1) is null
        or up.allowed_views && array['potential', 'locations', 'team', 'outstanding', 'lookup']::text[]
      )
  );
$$;

drop policy if exists "master_potensi_auth_read" on public.master_potensi;
create policy "master_potensi_auth_read"
  on public.master_potensi for select
  to authenticated
  using (
    (select public.is_registered_user())
    and (select public.can_access_any_detail_view())
    and (
      (select public.my_allowed_regions()) is null
      or regional = any(coalesce((select public.my_allowed_regions()), array[]::text[]))
    )
  );

drop policy if exists "canvassing_detail_auth_read" on public.canvassing_detail;
create policy "canvassing_detail_auth_read"
  on public.canvassing_detail for select
  to authenticated
  using (
    (select public.is_registered_user())
    and (select public.can_access_any_detail_view())
    and (
      (select public.my_allowed_regions()) is null
      or regional = any(coalesce((select public.my_allowed_regions()), array[]::text[]))
    )
  );

-- 3. Keep master_layered view backed directly by precomputed columns
create or replace view public.master_layered
with (security_invoker = true)
as
select
  pam_id, regional, area_bisnis, kelurahan, rw, rt,
  tarif, supply_category, address, lat, lng,
  ap_original, final_flag_arriyadh,
  tunggakan, denda_keterlambatan, total_tunggakan, denda_illegal,
  source_row, is_conflict, conflict_rows,
  layer_result, is_baseline_potential, is_interested, is_remaining, is_excluded
from public.master_potensi;

-- 4. Update refresh_public_summary() to refresh materialized layering columns + cache
create or replace function public.refresh_public_summary()
returns jsonb
language plpgsql
security definer
set search_path = public
set statement_timeout = '120s'
as $$
declare
  v_meta record;
  v_totals jsonb;
  v_regions jsonb;
  v_monthly jsonb;
  v_weekly jsonb;
  v_classification jsonb;
  v_layering jsonb;
  v_audit jsonb;
  v_payload jsonb;
  v_survey_from date;
  v_survey_through date;
  v_version text;
begin
  -- Refresh global layering columns on master_potensi in one pass
  with calc as (
    select
      m.pam_id,
      (upper(btrim(coalesce(m.final_flag_arriyadh, ''))) = 'POTENSI') as c_base,
      (upper(btrim(coalesce(d.minat, ''))) = 'BERMINAT') as c_int,
      case
        when m.is_conflict then 'KONFLIK SUMBER'
        when upper(btrim(coalesce(d.minat, ''))) = 'BERMINAT'
          or upper(btrim(coalesce(d.hasil_canvasing, ''))) = 'BERMINAT' then 'BERMINAT'
        when upper(btrim(coalesce(d.hasil_canvasing, ''))) <> ''
          and upper(btrim(coalesce(d.hasil_canvasing, ''))) not in ('BELUM DIKETAHUI', 'BELUM TERIDENTIFIKASI', '-', '0')
          then upper(btrim(d.hasil_canvasing))
        when upper(btrim(coalesce(m.final_flag_arriyadh, ''))) <> ''
          then upper(btrim(m.final_flag_arriyadh))
        else 'BELUM TERIDENTIFIKASI'
      end as c_layer
    from public.master_potensi m
    left join public.canvassing_detail d on d.pam_id = m.pam_id
  )
  update public.master_potensi m
  set
    layer_result = c.c_layer,
    is_baseline_potential = c.c_base,
    is_interested = c.c_int,
    is_remaining = (not m.is_conflict and c.c_base and c.c_layer in ('POTENSI', 'TIDAK BERMINAT', 'RNO (TIDAK KETEMU)')),
    is_excluded = (not m.is_conflict and c.c_base and c.c_layer in ('BANGUNAN DIGABUNG', 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)'))
  from calc c
  where m.pam_id = c.pam_id
    and (
      m.layer_result is distinct from c.c_layer
      or m.is_baseline_potential is distinct from c.c_base
      or m.is_interested is distinct from c.c_int
      or m.is_remaining is distinct from (not m.is_conflict and c.c_base and c.c_layer in ('POTENSI', 'TIDAK BERMINAT', 'RNO (TIDAK KETEMU)'))
      or m.is_excluded is distinct from (not m.is_conflict and c.c_base and c.c_layer in ('BANGUNAN DIGABUNG', 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)'))
    );

  select min(survey_date), max(survey_date)
    into v_survey_from, v_survey_through
  from public.canvassing_detail
  where survey_date is not null;

  v_version := substr(md5(coalesce(v_survey_through::text, '') || clock_timestamp()::text), 1, 16);

  insert into public.sync_metadata (id, survey_from, survey_through, version, updated_at)
  values (1, v_survey_from, v_survey_through, v_version, now())
  on conflict (id) do update set
    survey_from = excluded.survey_from,
    survey_through = excluded.survey_through,
    version = excluded.version,
    updated_at = now();

  select * into v_meta from public.sync_metadata where id = 1;

  with reg_list as (
    select unnest(array['Barat', 'Selatan', 'Pusat', 'Timur', 'Utara']) as name,
           generate_series(1, 5) as ord
  ),
  m_agg as (
    select
      regional as name,
      count(*)::int as master,
      count(*) filter (where is_baseline_potential)::int as potential,
      count(*) filter (where is_baseline_potential and is_interested)::int as matched,
      count(*) filter (where is_remaining)::int as remaining,
      count(*) filter (where is_remaining and layer_result = 'POTENSI')::int as verify,
      count(*) filter (where is_excluded)::int as excluded
    from public.master_potensi
    group by regional
  ),
  d_agg as (
    select
      regional as name,
      count(*)::int as canvassed,
      count(*) filter (where upper(btrim(minat)) = 'BERMINAT')::int as interested,
      count(*) filter (where tahap = 'Done')::int as installed,
      count(*) filter (where tahap = 'Assign FA')::int as assign,
      count(*) filter (where tahap = 'Outstanding')::int as outstanding,
      count(*) filter (where tahap = 'Cancel')::int as cancel
    from public.canvassing_detail
    group by regional
  ),
  reg_combined as (
    select
      r.ord, r.name,
      coalesce(d.canvassed, 0) as canvassed,
      coalesce(d.interested, 0) as interested,
      coalesce(d.installed, 0) as installed,
      coalesce(d.assign, 0) as assign,
      coalesce(d.outstanding, 0) as outstanding,
      coalesce(d.cancel, 0) as cancel,
      coalesce(m.potential, 0) as potential,
      coalesce(m.matched, 0) as matched,
      coalesce(m.remaining, 0) as remaining,
      coalesce(m.master, 0) as master,
      coalesce(m.verify, 0) as verify,
      coalesce(m.excluded, 0) as excluded
    from reg_list r
    left join d_agg d on d.name = r.name
    left join m_agg m on m.name = r.name
  )
  select
    jsonb_agg(
      jsonb_build_object(
        'name', name, 'canvassed', canvassed, 'interested', interested,
        'installed', installed, 'assign', assign, 'outstanding', outstanding,
        'cancel', cancel, 'potential', potential, 'matched', matched,
        'remaining', remaining, 'master', master, 'verify', verify, 'excluded', excluded
      ) order by ord
    ),
    jsonb_build_object(
      'name', 'DKI Jakarta',
      'canvassed', (select count(*)::int from public.canvassing_detail),
      'interested', (select count(*)::int from public.canvassing_detail where upper(btrim(minat)) = 'BERMINAT'),
      'installed', (select count(*)::int from public.canvassing_detail where tahap = 'Done'),
      'assign', (select count(*)::int from public.canvassing_detail where tahap = 'Assign FA'),
      'outstanding', (select count(*)::int from public.canvassing_detail where tahap = 'Outstanding'),
      'cancel', (select count(*)::int from public.canvassing_detail where tahap = 'Cancel'),
      'potential', (select count(*)::int from public.master_potensi where is_baseline_potential),
      'matched', (select count(*)::int from public.master_potensi where is_baseline_potential and is_interested),
      'remaining', (select count(*)::int from public.master_potensi where is_remaining),
      'master', (select count(*)::int from public.master_potensi),
      'verify', (select count(*)::int from public.master_potensi where is_remaining and layer_result = 'POTENSI'),
      'excluded', (select count(*)::int from public.master_potensi where is_excluded)
    )
  into v_regions, v_totals
  from reg_combined;

  select coalesce(jsonb_agg(row_obj order by m_name, region), '[]'::jsonb)
  into v_monthly
  from (
    select
      to_char(survey_date, 'YYYY-MM') as m_name,
      regional as region,
      jsonb_build_object(
        'name', to_char(survey_date, 'YYYY-MM'),
        'region', regional,
        'canvassed', count(*)::int,
        'interested', count(*) filter (where upper(btrim(minat)) = 'BERMINAT')::int,
        'installed', count(*) filter (where tahap = 'Done')::int,
        'assign', count(*) filter (where tahap = 'Assign FA')::int,
        'outstanding', count(*) filter (where tahap = 'Outstanding')::int,
        'cancel', count(*) filter (where tahap = 'Cancel')::int,
        'potential', 0, 'matched', 0, 'remaining', 0, 'master', 0, 'verify', 0, 'excluded', 0
      ) as row_obj
    from public.canvassing_detail
    where survey_date is not null
    group by 1, 2
  ) t;

  select coalesce(jsonb_agg(row_obj order by w_name, region), '[]'::jsonb)
  into v_weekly
  from (
    select
      to_char(public.week_monday(survey_date), 'YYYY-MM-DD') as w_name,
      regional as region,
      jsonb_build_object(
        'name', to_char(public.week_monday(survey_date), 'YYYY-MM-DD'),
        'month', to_char(survey_date, 'YYYY-MM'),
        'region', regional,
        'canvassed', count(*)::int,
        'interested', count(*) filter (where upper(btrim(minat)) = 'BERMINAT')::int,
        'installed', count(*) filter (where tahap = 'Done')::int,
        'assign', count(*) filter (where tahap = 'Assign FA')::int,
        'outstanding', count(*) filter (where tahap = 'Outstanding')::int,
        'cancel', count(*) filter (where tahap = 'Cancel')::int,
        'potential', 0, 'matched', 0, 'remaining', 0, 'master', 0, 'verify', 0, 'excluded', 0
      ) as row_obj
    from public.canvassing_detail
    where survey_date is not null
    group by 1, 2, to_char(survey_date, 'YYYY-MM')
  ) t;

  select coalesce(jsonb_object_agg(layer_result, cnt), '{}'::jsonb)
  into v_classification
  from (select layer_result, count(*)::int as cnt from public.master_potensi group by layer_result) t;

  with base_cats as (
    select layer_result, count(*)::int as cnt
    from public.master_potensi
    where is_baseline_potential
    group by layer_result
  )
  select jsonb_build_object(
    'baseline', (select count(*)::int from public.master_potensi where is_baseline_potential),
    'categories', coalesce((select jsonb_object_agg(layer_result, cnt) from base_cats), '{}'::jsonb),
    'pending', coalesce((select cnt from base_cats where layer_result = 'POTENSI'), 0),
    'notInterested', coalesce((select cnt from base_cats where layer_result = 'TIDAK BERMINAT'), 0),
    'rno', coalesce((select cnt from base_cats where layer_result = 'RNO (TIDAK KETEMU)'), 0),
    'merged', coalesce((select cnt from base_cats where layer_result = 'BANGUNAN DIGABUNG'), 0),
    'demolished', coalesce((select cnt from base_cats where layer_result = 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)'), 0),
    'interested', coalesce((select cnt from base_cats where layer_result = 'BERMINAT'), 0),
    'remaining', (select count(*)::int from public.master_potensi where is_remaining),
    'verifiedEligible', null,
    'rule', 'FINAL FLAG POTENSI sebagai baseline; AO terbaru diprioritaskan. Tidak Berminat dan RNO tetap calon tindak lanjut; bangunan digabung dikarantina untuk verifikasi.'
  ) into v_layering;

  select jsonb_build_object(
    'masterRawRows', greatest(coalesce(v_meta.master_raw_rows, 0), (select count(*)::int from public.master_potensi)),
    'masterUnique', (select count(*)::int from public.master_potensi),
    'conflictCount', (select count(*)::int from public.master_potensi where is_conflict),
    'interestInMaster', (select count(*)::int from public.master_potensi where is_interested),
    'interestOutsideMaster', (
      select count(*)::int
      from public.canvassing_detail d
      left join public.master_potensi m on m.pam_id = d.pam_id
      where upper(btrim(d.minat)) = 'BERMINAT' and m.pam_id is null
    )
  ) into v_audit;

  v_payload := jsonb_build_object(
    'version', v_meta.version,
    'source', v_meta.source_name,
    'surveyThrough', coalesce(v_meta.survey_through::text, ''),
    'surveyFrom', coalesce(v_meta.survey_from::text, ''),
    'totals', v_totals,
    'regions', v_regions,
    'monthly', v_monthly,
    'weekly', v_weekly,
    'classification', v_classification,
    'audit', v_audit,
    'referenceOldPotential', coalesce(nullif(v_meta.reference_old_potential, 0), (v_layering->>'baseline')::int),
    'layering', v_layering
  );

  insert into public.public_summary_cache (id, payload, updated_at)
  values (1, v_payload, now())
  on conflict (id) do update set
    payload = excluded.payload,
    updated_at = now();

  return v_payload;
end;
$$;

revoke all on function public.refresh_public_summary() from public, anon, authenticated;

-- 5. Fast get_potential_drilldown with normalized Area Bisnis ("AB Perdana" -> "Perdana")
create or replace function public.get_potential_drilldown(
  p_region text default '',
  p_period text default '',
  p_week text default '',
  p_path text[] default array[]::text[]
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_depth int := coalesce(array_length(p_path, 1), 0);
  v_rows jsonb;
  v_total jsonb;
begin
  if not public.can_access_view('potential') then
    raise exception 'Akses ditolak untuk menu Potensi Regional.';
  end if;

  if v_depth < 3 then
    with m_filtered as (
      select
        case v_depth
          when 0 then coalesce(nullif(regional, ''), 'Konflik sumber')
          when 1 then coalesce(public.norm_area(area_bisnis), 'Area tidak tercatat')
          else coalesce(nullif(kelurahan, ''), 'Kelurahan tidak tercatat')
        end as grp,
        count(*)::int as master,
        count(*) filter (where is_baseline_potential and (is_remaining or is_interested))::int as potential,
        count(*) filter (where is_baseline_potential and is_interested)::int as matched,
        count(*) filter (where is_remaining)::int as remaining
      from public.master_potensi
      where (coalesce(p_region, '') = '' or regional = p_region)
        and (v_depth < 1 or coalesce(nullif(regional, ''), 'Konflik sumber') = p_path[1])
        and (v_depth < 2 or coalesce(public.norm_area(area_bisnis), 'Area tidak tercatat') = p_path[2])
      group by 1
    ),
    d_filtered as (
      select
        case v_depth
          when 0 then coalesce(nullif(d.regional, ''), 'Konflik sumber')
          when 1 then coalesce(public.norm_area(d.area_bisnis), 'Area tidak tercatat')
          else coalesce(nullif(d.kelurahan, ''), 'Kelurahan tidak tercatat')
        end as grp,
        count(*)::int as canvassed,
        count(*) filter (where upper(btrim(d.minat)) = 'BERMINAT')::int as interested,
        count(*) filter (where d.tahap = 'Done')::int as installed
      from public.canvassing_detail d
      where (coalesce(p_region, '') = '' or d.regional = p_region)
        and (coalesce(p_period, '') = '' or to_char(d.survey_date, 'YYYY-MM') = p_period)
        and (coalesce(p_week, '') = '' or to_char(public.week_monday(d.survey_date), 'YYYY-MM-DD') = p_week)
        and (v_depth < 1 or coalesce(nullif(d.regional, ''), 'Konflik sumber') = p_path[1])
        and (v_depth < 2 or coalesce(public.norm_area(d.area_bisnis), 'Area tidak tercatat') = p_path[2])
      group by 1
    ),
    combined as (
      select
        coalesce(m.grp, d.grp) as name,
        coalesce(m.master, 0) as master,
        coalesce(m.potential, 0) as potential,
        coalesce(d.canvassed, 0) as canvassed,
        coalesce(d.interested, 0) as interested,
        coalesce(d.installed, 0) as installed,
        coalesce(m.remaining, 0) as remaining,
        true as has_children
      from m_filtered m
      full outer join d_filtered d on d.grp = m.grp
    )
    select
      coalesce(jsonb_agg(to_jsonb(combined) order by remaining desc, name asc), '[]'::jsonb),
      jsonb_build_object(
        'master', coalesce(sum(master), 0)::int,
        'potential', coalesce(sum(potential), 0)::int,
        'canvassed', coalesce(sum(canvassed), 0)::int,
        'interested', coalesce(sum(interested), 0)::int,
        'installed', coalesce(sum(installed), 0)::int,
        'remaining', coalesce(sum(remaining), 0)::int
      )
    into v_rows, v_total
    from combined;
  else
    with m_filtered as (
      select
        case v_depth
          when 3 then case when nullif(rw, '') is not null then 'RW ' || rw else 'RW tidak tercatat' end
          else case when nullif(rt, '') is not null then 'RT ' || rt else 'RT tidak tercatat' end
        end as grp,
        count(*)::int as master,
        count(*) filter (where is_baseline_potential and (is_remaining or is_interested))::int as potential,
        count(*) filter (where is_baseline_potential and is_interested)::int as matched,
        count(*) filter (where is_remaining)::int as remaining
      from public.master_potensi
      where (coalesce(p_region, '') = '' or regional = p_region)
        and coalesce(nullif(regional, ''), 'Konflik sumber') = p_path[1]
        and coalesce(public.norm_area(area_bisnis), 'Area tidak tercatat') = p_path[2]
        and coalesce(nullif(kelurahan, ''), 'Kelurahan tidak tercatat') = p_path[3]
        and (v_depth < 4 or (case when nullif(rw, '') is not null then 'RW ' || rw else 'RW tidak tercatat' end) = p_path[4])
      group by 1
    ),
    d_filtered as (
      select
        case v_depth
          when 3 then case when m.pam_id is not null and not m.is_conflict
                                and m.regional = d.regional
                                and upper(coalesce(public.norm_area(m.area_bisnis), '')) = upper(coalesce(public.norm_area(d.area_bisnis), ''))
                                and m.kelurahan = d.kelurahan
                                and nullif(m.rw, '') is not null
                           then 'RW ' || m.rw else 'RW tidak tercatat' end
          else case when m.pam_id is not null and not m.is_conflict
                         and m.regional = d.regional
                         and upper(coalesce(public.norm_area(m.area_bisnis), '')) = upper(coalesce(public.norm_area(d.area_bisnis), ''))
                         and m.kelurahan = d.kelurahan
                         and nullif(m.rt, '') is not null
                    then 'RT ' || m.rt else 'RT tidak tercatat' end
        end as grp,
        count(*)::int as canvassed,
        count(*) filter (where upper(btrim(d.minat)) = 'BERMINAT')::int as interested,
        count(*) filter (where d.tahap = 'Done')::int as installed
      from public.canvassing_detail d
      left join public.master_potensi m on m.pam_id = d.pam_id
      where (coalesce(p_region, '') = '' or d.regional = p_region)
        and (coalesce(p_period, '') = '' or to_char(d.survey_date, 'YYYY-MM') = p_period)
        and (coalesce(p_week, '') = '' or to_char(public.week_monday(d.survey_date), 'YYYY-MM-DD') = p_week)
        and coalesce(nullif(d.regional, ''), 'Konflik sumber') = p_path[1]
        and coalesce(public.norm_area(d.area_bisnis), 'Area tidak tercatat') = p_path[2]
        and coalesce(nullif(d.kelurahan, ''), 'Kelurahan tidak tercatat') = p_path[3]
        and (v_depth < 4 or (case when m.pam_id is not null and not m.is_conflict
                                       and m.regional = d.regional
                                       and upper(coalesce(public.norm_area(m.area_bisnis), '')) = upper(coalesce(public.norm_area(d.area_bisnis), ''))
                                       and m.kelurahan = d.kelurahan
                                       and nullif(m.rw, '') is not null
                                  then 'RW ' || m.rw else 'RW tidak tercatat' end) = p_path[4])
      group by 1
    ),
    combined as (
      select
        coalesce(m.grp, d.grp) as name,
        coalesce(m.master, 0) as master,
        coalesce(m.potential, 0) as potential,
        coalesce(d.canvassed, 0) as canvassed,
        coalesce(d.interested, 0) as interested,
        coalesce(d.installed, 0) as installed,
        coalesce(m.remaining, 0) as remaining,
        (v_depth < 4) as has_children
      from m_filtered m
      full outer join d_filtered d on d.grp = m.grp
    )
    select
      coalesce(jsonb_agg(to_jsonb(combined) order by remaining desc, name asc), '[]'::jsonb),
      jsonb_build_object(
        'master', coalesce(sum(master), 0)::int,
        'potential', coalesce(sum(potential), 0)::int,
        'canvassed', coalesce(sum(canvassed), 0)::int,
        'interested', coalesce(sum(interested), 0)::int,
        'installed', coalesce(sum(installed), 0)::int,
        'remaining', coalesce(sum(remaining), 0)::int
      )
    into v_rows, v_total
    from combined;
  end if;

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$$;

-- 6. Fast get_remaining_locations using normalized area & partial index
create or replace function public.get_remaining_locations(
  p_region text default '',
  p_path text[] default array[]::text[],
  p_query text default '',
  p_page int default 0,
  p_page_size int default 50
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_depth int := coalesce(array_length(p_path, 1), 0);
  v_q text := upper(btrim(coalesce(p_query, '')));
  v_q_pam text := case when btrim(coalesce(p_query, '')) ~ '^\d{1,9}$' then lpad(btrim(p_query), 9, '0') else '' end;
  v_total_scope int;
  v_total_filtered int;
  v_rows jsonb;
begin
  if not public.can_access_view('locations') then
    raise exception 'Akses ditolak untuk menu Alamat Sisa Potensi.';
  end if;

  with path_scoped as (
    select
      pam_id, regional, coalesce(public.norm_area(area_bisnis), area_bisnis) as area_bisnis,
      kelurahan, rw, rt, address, lat, lng, layer_result
    from public.master_potensi
    where is_remaining
      and (coalesce(p_region, '') = '' or regional = p_region)
      and (v_depth < 1 or coalesce(nullif(regional, ''), 'Konflik sumber') = p_path[1])
      and (v_depth < 2 or coalesce(public.norm_area(area_bisnis), 'Area tidak tercatat') = p_path[2])
      and (v_depth < 3 or coalesce(nullif(kelurahan, ''), 'Kelurahan tidak tercatat') = p_path[3])
      and (v_depth < 4 or (case when nullif(rw, '') is not null then 'RW ' || rw else 'RW tidak tercatat' end) = p_path[4])
      and (v_depth < 5 or (case when nullif(rt, '') is not null then 'RT ' || rt else 'RT tidak tercatat' end) = p_path[5])
  ),
  filtered as (
    select * from path_scoped
    where v_q = ''
       or pam_id = v_q_pam
       or upper(pam_id || ' ' || address || ' ' || kelurahan) like '%' || v_q || '%'
  )
  select
    (select count(*)::int from path_scoped),
    (select count(*)::int from filtered),
    coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'pam_id', pam_id, 'regional', regional, 'area_bisnis', area_bisnis,
          'kelurahan', kelurahan, 'rw', rw, 'rt', rt, 'address', address,
          'lat', lat, 'lng', lng, 'layer_result', layer_result
        )
      )
      from (
        select * from filtered
        order by pam_id asc
        limit greatest(1, least(p_page_size, 100))
        offset greatest(0, p_page) * greatest(1, least(p_page_size, 100))
      ) page_rows
    ), '[]'::jsonb)
  into v_total_scope, v_total_filtered, v_rows;

  return jsonb_build_object(
    'totalScope', v_total_scope,
    'totalFiltered', v_total_filtered,
    'rows', v_rows
  );
end;
$$;

-- 7. Fast get_surveyor_productivity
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

-- 8. Instant PK-indexed lookup_pam_ids with regional filtering on conflict_rows
create or replace function public.lookup_pam_ids(p_ids text[])
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_ids text[];
  v_allowed_regions text[];
begin
  if not public.can_access_view('lookup') then
    raise exception 'Akses ditolak untuk menu Cek Norek/Nomen.';
  end if;

  v_allowed_regions := public.my_allowed_regions();

  select array_agg(distinct lpad(btrim(x), 9, '0'))
    into v_ids
  from unnest(coalesce(p_ids, array[]::text[])) as x
  where btrim(x) ~ '^\d{1,9}$' and btrim(x)::bigint > 0;

  if v_ids is null or array_length(v_ids, 1) is null then
    return '[]'::jsonb;
  end if;

  if array_length(v_ids, 1) > 100 then
    v_ids := v_ids[1:100];
  end if;

  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'pam_id', u.id,
        'survey', case when d.pam_id is null then null else jsonb_build_object(
          'pam_id', d.pam_id,
          'survey_date', coalesce(d.survey_date::text, ''),
          'regional', d.regional,
          'area_bisnis', d.area_bisnis,
          'kelurahan', d.kelurahan,
          'surveyor', d.surveyor,
          'minat', d.minat,
          'tahap', d.tahap,
          'tgl_assign_fa', coalesce(d.tgl_assign_fa::text, ''),
          'tgl_terpasang', coalesce(d.tgl_terpasang::text, ''),
          'status_berkas', d.status_berkas,
          'flag_kendala', d.flag_kendala,
          'alasan_tidak_lengkap', d.alasan_tidak_lengkap,
          'flag_illegal', d.flag_illegal,
          'catatan_lapangan', d.catatan_lapangan,
          'source_row', d.source_row
        ) end,
        'master', case when m.pam_id is null then null else jsonb_build_object(
          'pam_id', m.pam_id,
          'regional', m.regional,
          'area_bisnis', m.area_bisnis,
          'kelurahan', m.kelurahan,
          'rw', m.rw,
          'rt', m.rt,
          'layer_result', m.layer_result,
          'tarif', m.tarif,
          'supply_category', m.supply_category,
          'source_row', m.source_row,
          'ap_original', m.ap_original,
          'final_flag_arriyadh', m.final_flag_arriyadh,
          'is_remaining', m.is_remaining,
          'address', m.address,
          'lat', m.lat,
          'lng', m.lng,
          'tunggakan', m.tunggakan,
          'denda_keterlambatan', m.denda_keterlambatan,
          'total_tunggakan', m.total_tunggakan,
          'denda_illegal', m.denda_illegal,
          'is_conflict', m.is_conflict,
          'conflict_rows', case
            when m.conflict_rows is null then null
            when v_allowed_regions is null or array_length(v_allowed_regions, 1) is null then m.conflict_rows
            else coalesce((
              select jsonb_agg(cr)
              from jsonb_array_elements(m.conflict_rows) as cr
              where (cr->>'regional') = any(v_allowed_regions)
            ), '[]'::jsonb)
          end
        ) end
      )
    )
    from unnest(v_ids) as u(id)
    left join public.canvassing_detail d on d.pam_id = u.id
    left join public.master_potensi m on m.pam_id = u.id
  ), '[]'::jsonb);
end;
$$;

-- Populate materialized columns and refresh summary cache now
select public.refresh_public_summary()->'totals' as live_totals;
