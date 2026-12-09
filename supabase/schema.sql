-- =============================================================================
-- Dashboard PMO RPD All Regional — Supabase Live Data Schema, RLS & RPCs
-- =============================================================================
-- Run this once in Supabase SQL Editor (Project -> SQL Editor -> New Query).
-- =============================================================================

-- 1. TABLES -------------------------------------------------------------------

create table if not exists public.master_potensi (
  pam_id text primary key, -- 9-digit zero-padded NOREK/PAM ID
  regional text not null default '',
  area_bisnis text not null default '',
  kelurahan text not null default '',
  rw text not null default '',
  rt text not null default '',
  tarif text not null default '',
  supply_category text not null default '',
  address text not null default '',
  lat double precision,
  lng double precision,
  ap_original text not null default '',
  final_flag_arriyadh text not null default '',
  tunggakan numeric,
  denda_keterlambatan numeric,
  total_tunggakan numeric,
  denda_illegal numeric,
  source_row integer,
  is_conflict boolean not null default false,
  conflict_rows jsonb,
  updated_at timestamptz not null default now()
);

create index if not exists idx_master_regional on public.master_potensi (regional);
create index if not exists idx_master_geo on public.master_potensi (regional, area_bisnis, kelurahan, rw, rt);
create index if not exists idx_master_flag on public.master_potensi (final_flag_arriyadh);

create table if not exists public.surveyors (
  name_norm text primary key,
  name text not null,
  koordinator text not null default '',
  status text not null default '',
  updated_at timestamptz not null default now()
);

create table if not exists public.canvassing_detail (
  pam_id text primary key, -- 9-digit zero-padded latest record per PAM ID
  survey_date date,
  regional text not null default '',
  area_bisnis text not null default '',
  kelurahan text not null default '',
  surveyor text not null default '',
  surveyor_norm text not null default '',
  minat text not null default '',
  tahap text not null default '', -- Done | Assign FA | Outstanding | Cancel | ''
  hasil_canvasing text not null default '',
  status_berkas text not null default '',
  flag_kendala text not null default '',
  alasan_tidak_lengkap text not null default '',
  flag_illegal text not null default '',
  catatan_lapangan text not null default '',
  tgl_assign_fa date,
  tgl_terpasang date,
  flag_potensi text not null default '',
  source_row integer,
  row_hash text not null default '',
  updated_at timestamptz not null default now()
);

create index if not exists idx_detail_regional on public.canvassing_detail (regional);
create index if not exists idx_detail_date on public.canvassing_detail (survey_date);
create index if not exists idx_detail_tahap on public.canvassing_detail (tahap);
create index if not exists idx_detail_surveyor on public.canvassing_detail (surveyor_norm);
create index if not exists idx_detail_minat on public.canvassing_detail (minat);

create table if not exists public.sync_metadata (
  id integer primary key default 1 check (id = 1),
  source_name text not null default 'Report RPD.xlsx',
  survey_from date,
  survey_through date,
  master_raw_rows integer not null default 0,
  reference_old_potential integer not null default 0,
  version text not null default '',
  updated_at timestamptz not null default now()
);

create table if not exists public.user_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text not null default '',
  display_name text not null default '',
  role text not null default 'Surveyor' check (role in ('Administrator', 'PMO', 'Regional', 'Surveyor')),
  allowed_regions text[], -- NULL means all regions
  allowed_views text[],   -- NULL uses default per role
  created_at timestamptz not null default now()
);

create table if not exists public.public_summary_cache (
  id integer primary key default 1 check (id = 1),
  payload jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

-- 2. HELPER FUNCTIONS FOR LAYERING & ACCESS -----------------------------------

create or replace function public.norm_label(val text)
returns text
language sql
immutable
as $$
  select upper(regexp_replace(trim(coalesce(val, '')), '\s+', ' ', 'g'));
$$;

create or replace function public.week_monday(d date)
returns date
language sql
immutable
as $$
  select case when d is null then null else (d - ((extract(isodow from d)::int) - 1)) end;
$$;

create or replace function public.compute_layer_result(
  p_is_conflict boolean,
  p_minat text,
  p_hasil_ao text,
  p_final_flag text
)
returns text
language plpgsql
immutable
as $$
declare
  v_minat text := public.norm_label(p_minat);
  v_ao text := public.norm_label(p_hasil_ao);
  v_flag text := public.norm_label(p_final_flag);
begin
  if coalesce(p_is_conflict, false) then
    return 'KONFLIK SUMBER';
  end if;
  if v_minat = 'BERMINAT' or v_ao = 'BERMINAT' then
    return 'BERMINAT';
  end if;
  if v_ao <> '' and v_ao not in ('BELUM DIKETAHUI', 'BELUM TERIDENTIFIKASI', '-', '0') then
    return v_ao;
  end if;
  if v_flag <> '' then
    return v_flag;
  end if;
  return 'BELUM TERIDENTIFIKASI';
end;
$$;

-- Helper view combining master_potensi with latest canvassing_detail layering
create or replace view public.master_layered
with (security_invoker = true)
as
select
  m.pam_id,
  m.regional,
  m.area_bisnis,
  m.kelurahan,
  m.rw,
  m.rt,
  m.tarif,
  m.supply_category,
  m.address,
  m.lat,
  m.lng,
  m.ap_original,
  m.final_flag_arriyadh,
  m.tunggakan,
  m.denda_keterlambatan,
  m.total_tunggakan,
  m.denda_illegal,
  m.source_row,
  m.is_conflict,
  m.conflict_rows,
  public.compute_layer_result(m.is_conflict, d.minat, d.hasil_canvasing, m.final_flag_arriyadh) as layer_result,
  (public.norm_label(m.final_flag_arriyadh) = 'POTENSI') as is_baseline_potential,
  (public.norm_label(d.minat) = 'BERMINAT') as is_interested,
  (
    not m.is_conflict
    and public.norm_label(m.final_flag_arriyadh) = 'POTENSI'
    and public.compute_layer_result(m.is_conflict, d.minat, d.hasil_canvasing, m.final_flag_arriyadh)
        in ('POTENSI', 'TIDAK BERMINAT', 'RNO (TIDAK KETEMU)')
  ) as is_remaining,
  (
    not m.is_conflict
    and public.norm_label(m.final_flag_arriyadh) = 'POTENSI'
    and public.compute_layer_result(m.is_conflict, d.minat, d.hasil_canvasing, m.final_flag_arriyadh)
        in ('BANGUNAN DIGABUNG', 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)')
  ) as is_excluded
from public.master_potensi m
left join public.canvassing_detail d on d.pam_id = m.pam_id;

-- 3. ROW LEVEL SECURITY (RLS) -------------------------------------------------

alter table public.master_potensi enable row level security;
alter table public.surveyors enable row level security;
alter table public.canvassing_detail enable row level security;
alter table public.sync_metadata enable row level security;
alter table public.user_profiles enable row level security;
alter table public.public_summary_cache enable row level security;

-- Helper: check whether current auth user can read a given region
create or replace function public.can_access_region(p_region text)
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
        up.allowed_regions is null
        or array_length(up.allowed_regions, 1) is null
        or p_region = any(up.allowed_regions)
      )
  );
$$;

create or replace function public.can_access_view(p_view text)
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
        case
          when up.allowed_views is not null and array_length(up.allowed_views, 1) is not null
            then p_view = any(up.allowed_views)
          when up.role = 'Surveyor'
            then p_view in ('overview', 'atlas', 'potential', 'locations', 'lookup')
          else true
        end
      )
  );
$$;

-- Public summary cache: readable by everyone (anon + authenticated)
drop policy if exists "public_summary_read" on public.public_summary_cache;
create policy "public_summary_read"
  on public.public_summary_cache for select
  to anon, authenticated
  using (true);

-- User profiles: authenticated user can read only their own profile
drop policy if exists "user_profiles_self_read" on public.user_profiles;
create policy "user_profiles_self_read"
  on public.user_profiles for select
  to authenticated
  using (auth.uid() = user_id);

-- Sync metadata: readable by authenticated users
drop policy if exists "sync_metadata_auth_read" on public.sync_metadata;
create policy "sync_metadata_auth_read"
  on public.sync_metadata for select
  to authenticated
  using (true);

-- Master potensi: ONLY authenticated users with matching region scope
drop policy if exists "master_potensi_auth_read" on public.master_potensi;
create policy "master_potensi_auth_read"
  on public.master_potensi for select
  to authenticated
  using (public.can_access_region(regional));

-- Canvassing detail: ONLY authenticated users with matching region scope
drop policy if exists "canvassing_detail_auth_read" on public.canvassing_detail;
create policy "canvassing_detail_auth_read"
  on public.canvassing_detail for select
  to authenticated
  using (public.can_access_region(regional));

-- Surveyors: ONLY authenticated users allowed to see 'team' view
drop policy if exists "surveyors_auth_read" on public.surveyors;
create policy "surveyors_auth_read"
  on public.surveyors for select
  to authenticated
  using (public.can_access_view('team'));

-- 4. REFRESH PUBLIC SUMMARY (CALLED BY SYNC SCRIPT WITH SERVICE_ROLE) ---------

create or replace function public.refresh_public_summary()
returns jsonb
language plpgsql
security definer
set search_path = public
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
    from public.master_layered
    group by regional
  ),
  d_agg as (
    select
      regional as name,
      count(*)::int as canvassed,
      count(*) filter (where public.norm_label(minat) = 'BERMINAT')::int as interested,
      count(*) filter (where tahap = 'Done')::int as installed,
      count(*) filter (where tahap = 'Assign FA')::int as assign,
      count(*) filter (where tahap = 'Outstanding')::int as outstanding,
      count(*) filter (where tahap = 'Cancel')::int as cancel
    from public.canvassing_detail
    group by regional
  ),
  reg_combined as (
    select
      r.ord,
      r.name,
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
      'interested', (select count(*)::int from public.canvassing_detail where public.norm_label(minat) = 'BERMINAT'),
      'installed', (select count(*)::int from public.canvassing_detail where tahap = 'Done'),
      'assign', (select count(*)::int from public.canvassing_detail where tahap = 'Assign FA'),
      'outstanding', (select count(*)::int from public.canvassing_detail where tahap = 'Outstanding'),
      'cancel', (select count(*)::int from public.canvassing_detail where tahap = 'Cancel'),
      'potential', (select count(*)::int from public.master_layered where is_baseline_potential),
      'matched', (select count(*)::int from public.master_layered where is_baseline_potential and is_interested),
      'remaining', (select count(*)::int from public.master_layered where is_remaining),
      'master', (select count(*)::int from public.master_potensi),
      'verify', (select count(*)::int from public.master_layered where is_remaining and layer_result = 'POTENSI'),
      'excluded', (select count(*)::int from public.master_layered where is_excluded)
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
        'interested', count(*) filter (where public.norm_label(minat) = 'BERMINAT')::int,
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
        'interested', count(*) filter (where public.norm_label(minat) = 'BERMINAT')::int,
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
  from (
    select layer_result, count(*)::int as cnt
    from public.master_layered
    group by layer_result
  ) t;

  with base_cats as (
    select layer_result, count(*)::int as cnt
    from public.master_layered
    where is_baseline_potential
    group by layer_result
  )
  select jsonb_build_object(
    'baseline', (select count(*)::int from public.master_layered where is_baseline_potential),
    'categories', coalesce((select jsonb_object_agg(layer_result, cnt) from base_cats), '{}'::jsonb),
    'pending', coalesce((select cnt from base_cats where layer_result = 'POTENSI'), 0),
    'notInterested', coalesce((select cnt from base_cats where layer_result = 'TIDAK BERMINAT'), 0),
    'rno', coalesce((select cnt from base_cats where layer_result = 'RNO (TIDAK KETEMU)'), 0),
    'merged', coalesce((select cnt from base_cats where layer_result = 'BANGUNAN DIGABUNG'), 0),
    'demolished', coalesce((select cnt from base_cats where layer_result = 'SUDAH TIDAK ADA (EKS GUSURAN/RELOKASI)'), 0),
    'interested', coalesce((select cnt from base_cats where layer_result = 'BERMINAT'), 0),
    'remaining', (select count(*)::int from public.master_layered where is_remaining),
    'verifiedEligible', null,
    'rule', 'FINAL FLAG POTENSI sebagai baseline; AO terbaru diprioritaskan. Tidak Berminat dan RNO tetap calon tindak lanjut; bangunan digabung dikarantina untuk verifikasi.'
  ) into v_layering;

  select jsonb_build_object(
    'masterRawRows', greatest(coalesce(v_meta.master_raw_rows, 0), (select count(*)::int from public.master_potensi)),
    'masterUnique', (select count(*)::int from public.master_potensi),
    'conflictCount', (select count(*)::int from public.master_potensi where is_conflict),
    'interestInMaster', (
      select count(*)::int
      from public.canvassing_detail d
      join public.master_potensi m on m.pam_id = d.pam_id
      where public.norm_label(d.minat) = 'BERMINAT'
    ),
    'interestOutsideMaster', (
      select count(*)::int
      from public.canvassing_detail d
      left join public.master_potensi m on m.pam_id = d.pam_id
      where public.norm_label(d.minat) = 'BERMINAT' and m.pam_id is null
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

-- 5. AUTHENTICATED RPC ENDPOINTS (FAST SERVER-SIDE QUERIES WITH RLS) ----------

-- 5a. Logged-in user profile & permissions
create or replace function public.get_my_profile()
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_row public.user_profiles%rowtype;
  v_views text[];
begin
  select * into v_row from public.user_profiles where user_id = auth.uid();
  if not found then
    raise exception 'Akun belum terdaftar pada user_profiles.';
  end if;
  v_views := coalesce(
    v_row.allowed_views,
    case
      when v_row.role = 'Surveyor' then array['overview', 'atlas', 'potential', 'locations', 'lookup']
      else array['overview', 'atlas', 'potential', 'locations', 'team', 'outstanding', 'lookup', 'method']
    end
  );
  return jsonb_build_object(
    'email', v_row.email,
    'display_name', v_row.display_name,
    'role', v_row.role,
    'allowed_regions', v_row.allowed_regions,
    'allowed_views', v_views
  );
end;
$$;

-- 5b. Potential drilldown: Regional -> Area Bisnis -> Kelurahan -> RW -> RT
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

  with m_nodes as (
    select
      coalesce(nullif(regional, ''), 'Konflik sumber') as l1,
      coalesce(nullif(area_bisnis, ''), 'Area tidak tercatat') as l2,
      coalesce(nullif(kelurahan, ''), 'Kelurahan tidak tercatat') as l3,
      case when nullif(rw, '') is not null then 'RW ' || rw else 'RW tidak tercatat' end as l4,
      case when nullif(rt, '') is not null then 'RT ' || rt else 'RT tidak tercatat' end as l5,
      1 as master,
      case when is_baseline_potential and (is_remaining or is_interested) then 1 else 0 end as potential,
      case when is_baseline_potential and is_interested then 1 else 0 end as matched,
      case when is_remaining then 1 else 0 end as remaining
    from public.master_layered
    where (coalesce(p_region, '') = '' or regional = p_region)
  ),
  m_filtered as (
    select
      case v_depth
        when 0 then l1 when 1 then l2 when 2 then l3 when 3 then l4 else l5
      end as grp,
      sum(master)::int as master,
      sum(potential)::int as potential,
      sum(matched)::int as matched,
      sum(remaining)::int as remaining
    from m_nodes
    where (v_depth < 1 or l1 = p_path[1])
      and (v_depth < 2 or l2 = p_path[2])
      and (v_depth < 3 or l3 = p_path[3])
      and (v_depth < 4 or l4 = p_path[4])
    group by 1
  ),
  d_nodes as (
    select
      coalesce(nullif(d.regional, ''), 'Konflik sumber') as l1,
      coalesce(nullif(d.area_bisnis, ''), 'Area tidak tercatat') as l2,
      coalesce(nullif(d.kelurahan, ''), 'Kelurahan tidak tercatat') as l3,
      case when m.pam_id is not null and not m.is_conflict
                and m.regional = d.regional
                and public.norm_label(m.area_bisnis) = public.norm_label(d.area_bisnis)
                and m.kelurahan = d.kelurahan
                and nullif(m.rw, '') is not null
           then 'RW ' || m.rw else 'RW tidak tercatat' end as l4,
      case when m.pam_id is not null and not m.is_conflict
                and m.regional = d.regional
                and public.norm_label(m.area_bisnis) = public.norm_label(d.area_bisnis)
                and m.kelurahan = d.kelurahan
                and nullif(m.rt, '') is not null
           then 'RT ' || m.rt else 'RT tidak tercatat' end as l5,
      1 as canvassed,
      case when public.norm_label(d.minat) = 'BERMINAT' then 1 else 0 end as interested,
      case when d.tahap = 'Done' then 1 else 0 end as installed,
      case when d.tahap = 'Assign FA' then 1 else 0 end as assign,
      case when d.tahap = 'Outstanding' then 1 else 0 end as outstanding
    from public.canvassing_detail d
    left join public.master_potensi m on m.pam_id = d.pam_id
    where (coalesce(p_region, '') = '' or d.regional = p_region)
      and (coalesce(p_period, '') = '' or to_char(d.survey_date, 'YYYY-MM') = p_period)
      and (coalesce(p_week, '') = '' or to_char(public.week_monday(d.survey_date), 'YYYY-MM-DD') = p_week)
  ),
  d_filtered as (
    select
      case v_depth
        when 0 then l1 when 1 then l2 when 2 then l3 when 3 then l4 else l5
      end as grp,
      sum(canvassed)::int as canvassed,
      sum(interested)::int as interested,
      sum(installed)::int as installed,
      sum(assign)::int as assign,
      sum(outstanding)::int as outstanding
    from d_nodes
    where (v_depth < 1 or l1 = p_path[1])
      and (v_depth < 2 or l2 = p_path[2])
      and (v_depth < 3 or l3 = p_path[3])
      and (v_depth < 4 or l4 = p_path[4])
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

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$$;

-- 5c. Remaining potential locations (paginated 50 rows)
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
  v_q text := public.norm_label(p_query);
  v_q_pam text := case when trim(coalesce(p_query, '')) ~ '^\d{1,9}$' then lpad(trim(p_query), 9, '0') else '' end;
  v_total_scope int;
  v_total_filtered int;
  v_rows jsonb;
begin
  if not public.can_access_view('locations') then
    raise exception 'Akses ditolak untuk menu Alamat Sisa Potensi.';
  end if;

  with scoped as (
    select
      pam_id, regional, area_bisnis, kelurahan, rw, rt, address, lat, lng, layer_result,
      coalesce(nullif(regional, ''), 'Konflik sumber') as l1,
      coalesce(nullif(area_bisnis, ''), 'Area tidak tercatat') as l2,
      coalesce(nullif(kelurahan, ''), 'Kelurahan tidak tercatat') as l3,
      case when nullif(rw, '') is not null then 'RW ' || rw else 'RW tidak tercatat' end as l4,
      case when nullif(rt, '') is not null then 'RT ' || rt else 'RT tidak tercatat' end as l5
    from public.master_layered
    where is_remaining
      and (coalesce(p_region, '') = '' or regional = p_region)
  ),
  path_scoped as (
    select * from scoped
    where (v_depth < 1 or l1 = p_path[1])
      and (v_depth < 2 or l2 = p_path[2])
      and (v_depth < 3 or l3 = p_path[3])
      and (v_depth < 4 or l4 = p_path[4])
      and (v_depth < 5 or l5 = p_path[5])
  ),
  filtered as (
    select * from path_scoped
    where v_q = ''
       or pam_id = v_q_pam
       or public.norm_label(pam_id || ' ' || address || ' ' || kelurahan) like '%' || v_q || '%'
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

-- 5d. Surveyor productivity table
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
  v_q text := public.norm_label(p_query);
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
      count(*) filter (where public.norm_label(minat) = 'BERMINAT')::int as interest,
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
      where (v_q = '' or public.norm_label(name) like '%' || v_q || '%')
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

-- 5e. Surveyor weekly detail
create or replace function public.get_surveyor_weekly(
  p_surveyor text,
  p_region text default '',
  p_period text default '',
  p_week text default ''
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
begin
  if not public.can_access_view('team') then
    raise exception 'Akses ditolak untuk menu Produktifitas Surveyor.';
  end if;

  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'week', w, 'village', village,
        'canvassed', canvassed, 'interested', interested, 'installed', installed
      )
      order by w desc, canvassed desc
    )
    from (
      select
        to_char(public.week_monday(survey_date), 'YYYY-MM-DD') as w,
        kelurahan as village,
        count(*)::int as canvassed,
        count(*) filter (where public.norm_label(minat) = 'BERMINAT')::int as interested,
        count(*) filter (where tahap = 'Done')::int as installed
      from public.canvassing_detail
      where surveyor_norm = public.norm_label(p_surveyor)
        and survey_date is not null
        and (coalesce(p_region, '') = '' or regional = p_region)
        and (coalesce(p_period, '') = '' or to_char(survey_date, 'YYYY-MM') = p_period)
        and (coalesce(p_week, '') = '' or to_char(public.week_monday(survey_date), 'YYYY-MM-DD') = p_week)
      group by 1, 2
    ) t
  ), '[]'::jsonb);
end;
$$;

-- 5f. Outstanding breakdown & paginated list
create or replace function public.get_outstanding(
  p_region text default '',
  p_period text default '',
  p_week text default '',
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
  v_total int;
  v_reasons jsonb;
  v_rows jsonb;
begin
  if not public.can_access_view('outstanding') then
    raise exception 'Akses ditolak untuk menu Outstanding.';
  end if;

  with scoped as (
    select
      pam_id, regional, area_bisnis, kelurahan, surveyor,
      status_berkas, flag_kendala, alasan_tidak_lengkap, survey_date,
      coalesce(nullif(flag_kendala, ''), nullif(alasan_tidak_lengkap, ''), nullif(status_berkas, ''), 'Belum ada keterangan') as reason
    from public.canvassing_detail
    where tahap = 'Outstanding'
      and (coalesce(p_region, '') = '' or regional = p_region)
      and (coalesce(p_period, '') = '' or to_char(survey_date, 'YYYY-MM') = p_period)
      and (coalesce(p_week, '') = '' or to_char(public.week_monday(survey_date), 'YYYY-MM-DD') = p_week)
  )
  select
    (select count(*)::int from scoped),
    coalesce((
      select jsonb_agg(jsonb_build_object('label', reason, 'count', cnt) order by cnt desc, reason asc)
      from (select reason, count(*)::int as cnt from scoped group by reason) r
    ), '[]'::jsonb),
    coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'pam_id', pam_id, 'regional', regional, 'area_bisnis', area_bisnis,
          'kelurahan', kelurahan, 'surveyor', surveyor, 'status_berkas', status_berkas,
          'kendala', coalesce(nullif(flag_kendala, ''), nullif(alasan_tidak_lengkap, ''), 'Belum ada keterangan')
        )
      )
      from (
        select * from scoped
        order by survey_date desc nulls last, pam_id asc
        limit greatest(1, least(p_page_size, 100))
        offset greatest(0, p_page) * greatest(1, least(p_page_size, 100))
      ) p
    ), '[]'::jsonb)
  into v_total, v_reasons, v_rows;

  return jsonb_build_object(
    'total', v_total,
    'reasons', v_reasons,
    'rows', v_rows
  );
end;
$$;

-- 5g. Instant PAM ID lookup (up to 100 IDs)
create or replace function public.lookup_pam_ids(p_ids text[])
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_ids text[];
begin
  if not public.can_access_view('lookup') then
    raise exception 'Akses ditolak untuk menu Cek Norek/Nomen.';
  end if;

  select array_agg(distinct lpad(trim(x), 9, '0'))
    into v_ids
  from unnest(coalesce(p_ids, array[]::text[])) as x
  where trim(x) ~ '^\d{1,9}$' and trim(x)::bigint > 0;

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
          'conflict_rows', m.conflict_rows
        ) end
      )
    )
    from unnest(v_ids) as u(id)
    left join public.canvassing_detail d on d.pam_id = u.id
    left join public.master_layered m on m.pam_id = u.id
  ), '[]'::jsonb);
end;
$$;
