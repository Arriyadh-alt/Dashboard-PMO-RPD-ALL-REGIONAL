-- =============================================================================
-- Migration: Potensi Fix 126.951 Layering + Phone Number on PAM ID Lookup
-- Run once in Supabase SQL Editor. Idempotent and safe to re-run.
-- =============================================================================

-- 1. Add phone column to master_potensi and canvassing_detail
alter table public.master_potensi
  add column if not exists phone text not null default '';

alter table public.canvassing_detail
  add column if not exists phone text not null default '';

-- 2. Expose phone in master_layered view (append at end so CREATE OR REPLACE VIEW preserves column order)
create or replace view public.master_layered
with (security_invoker = true)
as
select
  pam_id, regional, area_bisnis, kelurahan, rw, rt,
  tarif, supply_category, address, lat, lng,
  ap_original, final_flag_arriyadh,
  tunggakan, denda_keterlambatan, total_tunggakan, denda_illegal,
  source_row, is_conflict, conflict_rows,
  layer_result, is_baseline_potential, is_interested, is_remaining, is_excluded,
  phone
from public.master_potensi;

-- 3. Update refresh_public_summary() for Potensi Fix 126.951 -> Sisa = Baseline - Berminat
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
        when upper(btrim(coalesce(m.ap_original, ''))) <> ''
          then upper(btrim(m.ap_original))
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
    is_remaining = (not m.is_conflict and c.c_base and not c.c_int and c.c_layer <> 'BERMINAT'),
    is_excluded = (not m.is_conflict and not c.c_base)
  from calc c
  where m.pam_id = c.pam_id
    and (
      m.layer_result is distinct from c.c_layer
      or m.is_baseline_potential is distinct from c.c_base
      or m.is_interested is distinct from c.c_int
      or m.is_remaining is distinct from (not m.is_conflict and c.c_base and not c.c_int and c.c_layer <> 'BERMINAT')
      or m.is_excluded is distinct from (not m.is_conflict and not c.c_base)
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
      count(*) filter (where is_remaining and layer_result in ('POTENSI', 'BELUM DIKETAHUI', 'RDK (RUMAH DIKUNCI)'))::int as verify,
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
      'verify', (select count(*)::int from public.master_potensi where is_remaining and layer_result in ('POTENSI', 'BELUM DIKETAHUI', 'RDK (RUMAH DIKUNCI)')),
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
    'pending', coalesce((select sum(cnt)::int from base_cats where layer_result in ('POTENSI', 'BELUM DIKETAHUI', 'RDK (RUMAH DIKUNCI)')), 0),
    'notInterested', coalesce((select cnt from base_cats where layer_result = 'TIDAK BERMINAT'), 0),
    'rno', coalesce((select cnt from base_cats where layer_result = 'RNO (TIDAK KETEMU)'), 0),
    'merged', coalesce((select cnt from base_cats where layer_result = 'BANGUNAN DIGABUNG'), 0),
    'demolished', coalesce((select cnt from base_cats where layer_result = 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)'), 0),
    'interested', coalesce((select cnt from base_cats where layer_result = 'BERMINAT'), 0),
    'remaining', (select count(*)::int from public.master_potensi where is_remaining),
    'verifiedEligible', null,
    'rule', 'Potensi Fix 126.951 sebagai baseline final; setiap PAM ID Berminat langsung mengurangi Sisa Potensi (126.951 - Berminat). RNO, Bangunan Digabung, Tanah/Rumah Kosong, dan Sudah Ada Meter Air dikeluarkan dari baseline.'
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

-- 4. Update lookup_pam_ids() to include customer phone number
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
          'phone', coalesce(d.phone, ''),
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
          'phone', coalesce(nullif(d.phone, ''), m.phone, ''),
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
