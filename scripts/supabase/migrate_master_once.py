#!/usr/bin/env python3
"""One-time baseline importer: Potensi master 212Rb + Update Arriyadh + Nama Surveyor -> Supabase."""
from __future__ import annotations

import argparse
import sys
import zipfile
from pathlib import Path
from typing import Any, Dict, List

from supabase_client import SupabaseAdmin
from xlsx_stream import (
    _load_shared_strings,
    iter_sheet_rows,
    norm_pam_id,
    norm_region,
    norm_space,
    norm_upper,
    parse_coords,
    parse_number,
)


def find_col(header: Dict[str, str], candidates: List[str]) -> str:
    norm_map = {col: norm_upper(val) for col, val in header.items()}
    for cand in candidates:
        c_up = cand.upper()
        for col, h in norm_map.items():
            if h == c_up:
                return col
    for cand in candidates:
        c_up = cand.upper()
        for col, h in norm_map.items():
            if c_up in h:
                return col
    return ""


def main() -> None:
    ap = argparse.ArgumentParser(description="One-time migration of master_potensi and surveyors to Supabase.")
    ap.add_argument("workbook", help="Path to RPD New Update.xlsx")
    ap.add_argument("--batch-size", type=int, default=1000)
    ap.add_argument("--dry-run", action="store_true", help="Parse workbook without uploading to Supabase")
    args = ap.parse_args()

    wb_path = Path(args.workbook)
    if not wb_path.exists():
        sys.exit(f"File not found: {wb_path}")

    print(f"Loading sharedStrings from {wb_path.name}...", flush=True)
    with zipfile.ZipFile(wb_path, "r") as zf:
        ss = _load_shared_strings(zf)
    print(f"  Loaded {len(ss):,} shared strings.", flush=True)

    # 1. Read Update Arriyadh for static FINAL FLAG fallback
    print("Reading 'Update Arriyadh' (FINAL FLAG fallback)...", flush=True)
    final_flags: Dict[str, str] = {}
    ref_old_potential = 0
    ua_header: Dict[str, str] = {}
    ua_pam_col = ""
    ua_flag_col = ""
    for rnum, row in iter_sheet_rows(str(wb_path), "Update Arriyadh", shared_strings=ss):
        if rnum == 1:
            ua_header = row
            ua_pam_col = find_col(ua_header, ["NOREK", "PAM ID", "PAM_ID", "NOMEN"])
            ua_flag_col = find_col(ua_header, ["FINAL FLAG", "POTENSI FIX", "FLAG"])
            print(f"  Update Arriyadh columns: PAM={ua_pam_col} ({ua_header.get(ua_pam_col)}), FLAG={ua_flag_col} ({ua_header.get(ua_flag_col)})", flush=True)
            continue
        pid = norm_pam_id(row.get(ua_pam_col))
        if not pid:
            continue
        flag = norm_space(row.get(ua_flag_col))
        if flag:
            final_flags[pid] = flag
    ref_old_potential = sum(1 for v in final_flags.values() if norm_upper(v) == "POTENSI")
    print(f"  Mapped {len(final_flags):,} FINAL FLAG entries ({ref_old_potential:,} POTENSI).", flush=True)

    # 2. Read Potensi master 212Rb
    print("Reading 'Potensi master 212Rb'...", flush=True)
    master_by_id: Dict[str, Dict[str, Any]] = {}
    conflicts: Dict[str, List[Dict[str, Any]]] = {}
    raw_rows = 0

    for rnum, row in iter_sheet_rows(str(wb_path), "Potensi master 212Rb", shared_strings=ss):
        if rnum == 1:
            continue
        pid = norm_pam_id(row.get("I"))
        if not pid:
            continue
        raw_rows += 1
        regional = norm_region(row.get("R"))
        area = norm_space(row.get("S"))
        kelurahan = norm_space(row.get("U"))
        rw = norm_space(row.get("O")).lstrip("0") or norm_space(row.get("O"))
        rt = norm_space(row.get("N")).lstrip("0") or norm_space(row.get("N"))
        tarif = norm_space(row.get("G") or row.get("F"))
        supply = norm_space(row.get("AG") or row.get("AF"))
        address = norm_space(row.get("M"))
        lat, lng = parse_coords(row.get("AL"), row.get("AM"), row.get("AH"))
        ap_orig = norm_space(row.get("AP"))
        fflag = final_flags.get(pid, ap_orig)

        rec: Dict[str, Any] = {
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
            "ap_original": ap_orig,
            "final_flag_arriyadh": fflag,
            "tunggakan": parse_number(row.get("Y")),
            "denda_keterlambatan": parse_number(row.get("Z")),
            "total_tunggakan": parse_number(row.get("AA")),
            "denda_illegal": parse_number(row.get("AB")),
            "source_row": rnum,
            "is_conflict": False,
            "conflict_rows": None,
        }

        if pid in master_by_id:
            prev = master_by_id[pid]
            sig_prev = (prev["regional"], norm_upper(prev["area_bisnis"]), norm_upper(prev["kelurahan"]), norm_upper(prev["ap_original"]))
            sig_cur = (rec["regional"], norm_upper(rec["area_bisnis"]), norm_upper(rec["kelurahan"]), norm_upper(rec["ap_original"]))
            if sig_prev != sig_cur:
                if pid not in conflicts:
                    conflicts[pid] = [
                        {"row": prev["source_row"], "regional": prev["regional"], "area_bisnis": prev["area_bisnis"], "kelurahan": prev["kelurahan"], "ap_original": prev["ap_original"]}
                    ]
                conflicts[pid].append(
                    {"row": rec["source_row"], "regional": rec["regional"], "area_bisnis": rec["area_bisnis"], "kelurahan": rec["kelurahan"], "ap_original": rec["ap_original"]}
                )
        else:
            master_by_id[pid] = rec

    for pid, crows in conflicts.items():
        master_by_id[pid]["is_conflict"] = True
        master_by_id[pid]["conflict_rows"] = crows

    print(f"  Master raw rows: {raw_rows:,} -> unique PAM IDs: {len(master_by_id):,} (conflicts: {len(conflicts):,}).", flush=True)

    # 3. Read Nama Surveyor
    print("Reading 'Nama Surveyor'...", flush=True)
    surveyors_by_norm: Dict[str, Dict[str, Any]] = {}
    for rnum, row in iter_sheet_rows(str(wb_path), "Nama Surveyor", shared_strings=ss):
        if rnum == 1:
            continue
        name = norm_space(row.get("A"))
        if not name:
            continue
        nn = norm_upper(name)
        surveyors_by_norm[nn] = {
            "name_norm": nn,
            "name": name,
            "koordinator": norm_space(row.get("B")),
            "status": norm_space(row.get("C")),
        }
    print(f"  Surveyors loaded: {len(surveyors_by_norm):,}.", flush=True)

    if args.dry_run:
        print("Dry-run complete. Nothing uploaded.")
        return

    sb = SupabaseAdmin()
    print("Uploading surveyors to Supabase...", flush=True)
    sb.upsert_batches("surveyors", list(surveyors_by_norm.values()), on_conflict="name_norm", batch_size=args.batch_size, label="surveyors")

    print("Uploading master_potensi to Supabase...", flush=True)
    sb.upsert_batches("master_potensi", list(master_by_id.values()), on_conflict="pam_id", batch_size=args.batch_size, label="master_potensi")

    print("Updating sync_metadata...", flush=True)
    sb.upsert_batches(
        "sync_metadata",
        [{
            "id": 1,
            "source_name": wb_path.name,
            "master_raw_rows": raw_rows,
            "reference_old_potential": ref_old_potential,
        }],
        on_conflict="id",
        batch_size=1,
    )
    print("Refreshing public_summary_cache...", flush=True)
    sb.rpc("refresh_public_summary")
    print("One-time master migration COMPLETE!", flush=True)


if __name__ == "__main__":
    main()
