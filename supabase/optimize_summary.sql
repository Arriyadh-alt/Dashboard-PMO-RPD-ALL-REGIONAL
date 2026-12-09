-- Fast pure-SQL replacement for master_layered + refresh_public_summary (runs in ~1s)
create or replace view public.master_layered
with (security_invoker = true)
as
with base as (
  select
    m.pam_id, m.regional, m.area_bisnis, m.kelurahan, m.rw, m.rt,
    m.tarif, m.supply_category, m.address, m.lat, m.lng,
    m.ap_original, m.final_flag_arriyadh,
    m.tunggakan, m.denda_keterlambatan, m.total_tunggakan, m.denda_illegal,
    m.source_row, m.is_conflict, m.conflict_rows,
    upper(btrim(coalesce(d.minat, ''))) as minat_u,
    upper(btrim(coalesce(d.hasil_canvasing, ''))) as ao_u,
    upper(btrim(coalesce(m.final_flag_arriyadh, ''))) as flag_u
  from public.master_potensi m
  left join public.canvassing_detail d on d.pam_id = m.pam_id
),
scored as (
  select
    *,
    case
      when is_conflict then 'KONFLIK SUMBER'
      when minat_u = 'BERMINAT' or ao_u = 'BERMINAT' then 'BERMINAT'
      when ao_u <> '' and ao_u not in ('BELUM DIKETAHUI', 'BELUM TERIDENTIFIKASI', '-', '0') then ao_u
      when flag_u <> '' then flag_u
      else 'BELUM TERIDENTIFIKASI'
    end as layer_result
  from base
)
select
  pam_id, regional, area_bisnis, kelurahan, rw, rt,
  tarif, supply_category, address, lat, lng,
  ap_original, final_flag_arriyadh,
  tunggakan, denda_keterlambatan, total_tunggakan, denda_illegal,
  source_row, is_conflict, conflict_rows,
  layer_result,
  (flag_u = 'POTENSI') as is_baseline_potential,
  (minat_u = 'BERMINAT') as is_interested,
  (not is_conflict and flag_u = 'POTENSI' and layer_result in ('POTENSI', 'TIDAK BERMINAT', 'RNO (TIDAK KETEMU)')) as is_remaining,
  (not is_conflict and flag_u = 'POTENSI' and layer_result in ('BANGUNAN DIGABUNG', 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)')) as is_excluded
from scored;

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

  -- Single pass over master_layered into a temp table for instant aggregation
  create temp table _ml_tmp on commit drop as
  select regional, layer_result, is_baseline_potential, is_interested, is_remaining, is_excluded, is_conflict
  from public.master_layered;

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
    from _ml_tmp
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
      'potential', (select count(*)::int from _ml_tmp where is_baseline_potential),
      'matched', (select count(*)::int from _ml_tmp where is_baseline_potential and is_interested),
      'remaining', (select count(*)::int from _ml_tmp where is_remaining),
      'master', (select count(*)::int from _ml_tmp),
      'verify', (select count(*)::int from _ml_tmp where is_remaining and layer_result = 'POTENSI'),
      'excluded', (select count(*)::int from _ml_tmp where is_excluded)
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
  from (select layer_result, count(*)::int as cnt from _ml_tmp group by layer_result) t;

  with base_cats as (
    select layer_result, count(*)::int as cnt
    from _ml_tmp
    where is_baseline_potential
    group by layer_result
  )
  select jsonb_build_object(
    'baseline', (select count(*)::int from _ml_tmp where is_baseline_potential),
    'categories', coalesce((select jsonb_object_agg(layer_result, cnt) from base_cats), '{}'::jsonb),
    'pending', coalesce((select cnt from base_cats where layer_result = 'POTENSI'), 0),
    'notInterested', coalesce((select cnt from base_cats where layer_result = 'TIDAK BERMINAT'), 0),
    'rno', coalesce((select cnt from base_cats where layer_result = 'RNO (TIDAK KETEMU)'), 0),
    'merged', coalesce((select cnt from base_cats where layer_result = 'BANGUNAN DIGABUNG'), 0),
    'demolished', coalesce((select cnt from base_cats where layer_result = 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)'), 0),
    'interested', coalesce((select cnt from base_cats where layer_result = 'BERMINAT'), 0),
    'remaining', (select count(*)::int from _ml_tmp where is_remaining),
    'verifiedEligible', null,
    'rule', 'FINAL FLAG POTENSI sebagai baseline; AO terbaru diprioritaskan. Tidak Berminat dan RNO tetap calon tindak lanjut; bangunan digabung dikarantina untuk verifikasi.'
  ) into v_layering;

  select jsonb_build_object(
    'masterRawRows', greatest(coalesce(v_meta.master_raw_rows, 0), (select count(*)::int from _ml_tmp)),
    'masterUnique', (select count(*)::int from _ml_tmp),
    'conflictCount', (select count(*)::int from _ml_tmp where is_conflict),
    'interestInMaster', (select count(*)::int from _ml_tmp where is_interested),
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

-- Run immediately to populate public_summary_cache
select public.refresh_public_summary()->'totals' as live_totals;
