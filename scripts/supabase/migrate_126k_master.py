#!/usr/bin/env python3
"""Migrate fixed 126,951-potential / 199,659-master Detail workbook to Supabase while preserving arrears."""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import zipfile
from pathlib import Path
from typing import Any, Dict, List

from supabase_client import SupabaseAdmin
from xlsx_stream import (
    _load_shared_strings,
    excel_date_to_iso,
    iter_sheet_rows,
    norm_pam_id,
    norm_region,
    norm_space,
    norm_tahap,
    norm_upper,
    parse_coords,
)


def norm_phone(val: Any) -> str:
    raw = norm_space(val)
    digits = "".join(ch for ch in raw if ch.isdigit())
    if len(digits) < 7:
        return ""
    return raw


def row_hash(rec: Dict[str, Any]) -> str:
    payload = json.dumps(rec, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:24]


import urllib.parse

def fetch_existing_arrears(sb: SupabaseAdmin) -> Dict[str, Dict[str, Any]]:
    """Fetch existing arrears (tunggakan/denda) per pam_id from Supabase so we never lose them."""
    print("Fetching existing arrears from Supabase master_potensi...", flush=True)
    arrears: Dict[str, Dict[str, Any]] = {}
    last_id = ""
    page = 0
    while True:
        params = {
            "select": "pam_id,tunggakan,denda_keterlambatan,total_tunggakan,denda_illegal",
            "order": "pam_id.asc",
            "limit": "1000",
        }
        if last_id:
            params["pam_id"] = f"gt.{last_id}"
        q = urllib.parse.urlencode(params)
        rows = sb._request("GET", f"/rest/v1/master_potensi?{q}") or []
        if not rows:
            break
        for r in rows:
            pid = r["pam_id"]
            if any(r.get(k) is not None for k in ("tunggakan", "denda_keterlambatan", "total_tunggakan", "denda_illegal")):
                arrears[pid] = {
                    "tunggakan": r.get("tunggakan"),
                    "denda_keterlambatan": r.get("denda_keterlambatan"),
                    "total_tunggakan": r.get("total_tunggakan"),
                    "denda_illegal": r.get("denda_illegal"),
                }
        last_id = rows[-1]["pam_id"]
        page += 1
        if page % 50 == 0:
            print(f"  scanned {page * 1000:,} master rows (with arrears: {len(arrears):,})...", flush=True)
        if len(rows) < 1000:
            break
    print(f"  Preserved arrears for {len(arrears):,} PAM IDs.", flush=True)
    return arrears


def main() -> None:
    ap = argparse.ArgumentParser(description="Migrate fixed 126,951 potential / 199,659 Detail workbook to Supabase.")
    ap.add_argument("workbook", help="Path to the latest 199,659-row Detail .xlsx workbook")
    ap.add_argument("--batch-size", type=int, default=1000)
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    wb_path = Path(args.workbook)
    if not wb_path.exists():
        sys.exit(f"File not found: {wb_path}")

    sb = None if args.dry_run else SupabaseAdmin()
    existing_arrears = {} if args.dry_run else fetch_existing_arrears(sb)

    print(f"Loading sharedStrings from {wb_path.name}...", flush=True)
    with zipfile.ZipFile(wb_path, "r") as zf:
        ss = _load_shared_strings(zf)

    master_rows: List[Dict[str, Any]] = []
    detail_rows: List[Dict[str, Any]] = []
    seen_ids = set()
    potensi_count = 0
    berminat_count = 0
    phone_count = 0

    for rnum, row in iter_sheet_rows(str(wb_path), "Detail", shared_strings=ss):
        if rnum == 1:
            continue
        pid = norm_pam_id(row.get("G"))
        if not pid or pid in seen_ids:
            continue
        seen_ids.add(pid)

        regional = norm_region(row.get("D"))
        area = norm_space(row.get("E"))
        kelurahan = norm_space(row.get("I"))
        rw = norm_space(row.get("O")).lstrip("0") or norm_space(row.get("O"))
        rt = norm_space(row.get("N")).lstrip("0") or norm_space(row.get("N"))
        tarif = norm_space(row.get("J") or row.get("K"))
        supply = norm_space(row.get("AL"))
        address = norm_space(row.get("M"))
        lat, lng = parse_coords(row.get("AS"), row.get("AT"), "")
        phone = norm_phone(row.get("Z"))
        if phone:
            phone_count += 1

        flag_potensi = norm_space(row.get("BE"))
        is_nb_potensi = norm_space(row.get("BG")) == "1"
        is_berkas_berminat = norm_space(row.get("BJ")) == "1"

        if is_nb_potensi:
            potensi_count += 1
        non_pot_flag = flag_potensi if norm_upper(flag_potensi) != "POTENSI" else ""
        final_flag = "POTENSI" if is_nb_potensi else (non_pot_flag or "NON POTENSI")

        minat_raw = norm_space(row.get("W"))
        minat = "Berminat" if is_berkas_berminat else minat_raw
        if norm_upper(minat) == "BERMINAT":
            berminat_count += 1

        konfirmasi = norm_space(row.get("AO"))
        tahap = norm_tahap(konfirmasi, minat)
        surveyor = norm_space(row.get("F"))
        hasil_cv = norm_space(row.get("AU")) or flag_potensi

        arr = existing_arrears.get(pid, {})
        master_rows.append({
            "pam_id": pid,
            "regional": regional,
            "area_bisnis": area,
            "kelurahan": kelurahan,
            "rw": rw,
            "rt": rt,
            "tarif": tarif,
            "supply_category": supply,
            "address": address,
            "lat": lat,
            "lng": lng,
            "phone": phone,
            "ap_original": flag_potensi,
            "final_flag_arriyadh": final_flag,
            "tunggakan": arr.get("tunggakan"),
            "denda_keterlambatan": arr.get("denda_keterlambatan"),
            "total_tunggakan": arr.get("total_tunggakan"),
            "denda_illegal": arr.get("denda_illegal"),
            "source_row": rnum,
            "is_conflict": False,
            "conflict_rows": None,
        })

        drec: Dict[str, Any] = {
            "pam_id": pid,
            "survey_date": excel_date_to_iso(row.get("A")),
            "regional": regional,
            "area_bisnis": area,
            "kelurahan": kelurahan,
            "surveyor": surveyor,
            "surveyor_norm": norm_upper(surveyor),
            "minat": minat,
            "tahap": tahap,
            "hasil_canvasing": hasil_cv,
            "status_berkas": norm_space(row.get("AW")),
            "flag_kendala": norm_space(row.get("AX")),
            "alasan_tidak_lengkap": norm_space(row.get("AY")),
            "flag_illegal": norm_space(row.get("AQ")),
            "catatan_lapangan": norm_space(row.get("AD")),
            "tgl_assign_fa": excel_date_to_iso(row.get("BA")),
            "tgl_terpasang": excel_date_to_iso(row.get("BC")),
            "flag_potensi": flag_potensi,
            "phone": phone,
            "source_row": rnum,
        }
        drec["row_hash"] = row_hash(drec)
        detail_rows.append(drec)

    print(
        f"Parsed {len(master_rows):,} unique PAM IDs | Potensi Fix={potensi_count:,} | "
        f"Berminat={berminat_count:,} | Sisa={potensi_count - berminat_count:,} | Phone={phone_count:,}",
        flush=True,
    )
    if args.dry_run:
        return

    assert sb is not None
    # Delete obsolete PAM IDs no longer in the fixed 199,659 set
    print("Checking obsolete PAM IDs in Supabase master_potensi & canvassing_detail...", flush=True)
    for table in ("master_potensi", "canvassing_detail"):
        obsolete: List[str] = []
        last_id = ""
        while True:
            params = {"select": "pam_id", "order": "pam_id.asc", "limit": "1000"}
            if last_id:
                params["pam_id"] = f"gt.{last_id}"
            q = urllib.parse.urlencode(params)
            rows = sb._request("GET", f"/rest/v1/{table}?{q}") or []
            if not rows:
                break
            for r in rows:
                if r["pam_id"] not in seen_ids:
                    obsolete.append(r["pam_id"])
            last_id = rows[-1]["pam_id"]
            if len(rows) < 1000:
                break
        if obsolete:
            print(f"  Deleting {len(obsolete):,} obsolete rows from {table}...", flush=True)
            sb.delete_by_ids(table, "pam_id", obsolete, batch_size=200, label=table)

    print(f"Upserting {len(master_rows):,} rows to master_potensi...", flush=True)
    sb.upsert_batches("master_potensi", master_rows, on_conflict="pam_id", batch_size=args.batch_size, label="master_potensi")

    print(f"Upserting {len(detail_rows):,} rows to canvassing_detail...", flush=True)
    sb.upsert_batches("canvassing_detail", detail_rows, on_conflict="pam_id", batch_size=args.batch_size, label="canvassing_detail")

    sb.upsert_batches(
        "sync_metadata",
        [{
            "id": 1,
            "source_name": "Master RPD Fix 126Rb (Detail 199.659)",
            "master_raw_rows": len(master_rows),
            "reference_old_potential": potensi_count,
        }],
        on_conflict="id",
        batch_size=1,
    )

    print("Refreshing public_summary_cache via RPC refresh_public_summary()...", flush=True)
    summary = sb.rpc("refresh_public_summary")
    print("DONE! Live totals:", json.dumps(summary.get("totals", {}), indent=2), flush=True)


if __name__ == "__main__":
    main()
