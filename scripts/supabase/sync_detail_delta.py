#!/usr/bin/env python3
"""Daily/live delta sync: reads ONLY sheet 'Detail' from Report RPD.xlsx and upserts changed rows to Supabase."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional

from supabase_client import SupabaseAdmin
from xlsx_stream import (
    excel_date_to_iso,
    iter_sheet_rows,
    norm_pam_id,
    norm_region,
    norm_space,
    norm_tahap,
    norm_upper,
)


def default_cache_path(supabase_url: str = "") -> Path:
    base = Path(os.environ.get("LOCALAPPDATA") or Path.home()) / ".rpd-supabase-sync"
    base.mkdir(parents=True, exist_ok=True)
    suffix = hashlib.sha256(supabase_url.strip().lower().encode("utf-8")).hexdigest()[:12] if supabase_url else "default"
    return base / f"detail_hashes_{suffix}.json"


def find_latest_report_rpd() -> Optional[Path]:
    home = Path.home()
    roots = [home / "Downloads"]
    for p in home.iterdir():
        if p.is_dir() and ("onedrive" in p.name.lower() or "pam jaya" in p.name.lower()):
            roots.append(p)
    found: List[Path] = []
    for root in roots:
        if not root.exists():
            continue
        for p in root.rglob("*Report RPD*.xlsx"):
            if not p.name.startswith("~$"):
                found.append(p)
    if not found:
        return None
    found.sort(key=lambda x: x.stat().st_mtime, reverse=True)
    return found[0]


def row_hash(rec: Dict[str, Any]) -> str:
    payload = json.dumps(rec, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:24]


def _find_col(header: Dict[str, str], candidates: List[str], fallback: str) -> str:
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
    return fallback


def _norm_phone(val: Any) -> str:
    raw = norm_space(val)
    digits = "".join(ch for ch in raw if ch.isdigit())
    return raw if len(digits) >= 7 else ""


def parse_detail_sheet(xlsx_path: Path) -> Dict[str, Dict[str, Any]]:
    """Stream ONLY sheet 'Detail', keeping the latest record per unique normalized PAM ID."""
    latest_by_id: Dict[str, Dict[str, Any]] = {}
    raw_count = 0
    cols: Dict[str, str] = {}

    for rnum, row in iter_sheet_rows(str(xlsx_path), "Detail"):
        if rnum == 1:
            cols = {
                "date": _find_col(row, ["1. TANGGAL SURVEY", "TANGGAL SURVEY"], "A"),
                "regional": _find_col(row, ["2. REGIONAL", "REGIONAL"], "D"),
                "area": _find_col(row, ["3. AREA BISNIS", "AREA BISNIS"], "E"),
                "surveyor": _find_col(row, ["4. NAMA SURVEYOR", "NAMA SURVEYOR"], "F"),
                "pam": _find_col(row, ["5. PAM ID", "PAM ID", "NOREK"], "G"),
                "kelurahan": _find_col(row, ["KELURAHAN"], "I"),
                "minat": _find_col(row, ["BAGAIMANA MINAT EX PD", "MINAT"], "Q"),
                "berkas_berminat": _find_col(row, ["BERKAS BERMINAT"], ""),
                "phone": _find_col(row, ["16. NO TELP PELANGGAN", "NO TELP", "TELEPON"], ""),
                "konfirmasi": _find_col(row, ["KONFIRMASI PEMASANGAN"], "AI"),
                "hasil": _find_col(row, ["HASIL CANVASING"], "AO"),
                "status_berkas": _find_col(row, ["STATUS BERKAS"], "AQ"),
                "kendala": _find_col(row, ["FLAG KENDALA"], "AR"),
                "alasan": _find_col(row, ["KETERANGAN ALASAN TIDAK LENGKAP", "ALASAN TIDAK LENGKAP"], "AS"),
                "illegal": _find_col(row, ["FLAG ILLEGAL"], "AK"),
                "catatan": _find_col(row, ["20. KETERANGAN LAPANGAN", "KETERANGAN LAPANGAN", "CATATAN LAPANGAN"], "X"),
                "tgl_fa": _find_col(row, ["TANGGAL ASSIGN FA"], "AU"),
                "tgl_pasang": _find_col(row, ["TANGGAL METER TERPASANG", "TANGGAL TERPASANG"], "AW"),
                "flag_potensi": _find_col(row, ["FLAG POTENSI"], "AY"),
            }
            continue
        pid = norm_pam_id(row.get(cols["pam"]))
        if not pid:
            continue
        raw_count += 1
        survey_date = excel_date_to_iso(row.get(cols["date"]))
        minat = norm_space(row.get(cols["minat"]))
        if cols["berkas_berminat"] and norm_space(row.get(cols["berkas_berminat"])) == "1":
            minat = "Berminat"
        konfirmasi = norm_space(row.get(cols["konfirmasi"]))
        tahap = norm_tahap(konfirmasi, minat)
        surveyor = norm_space(row.get(cols["surveyor"]))
        phone = _norm_phone(row.get(cols["phone"])) if cols["phone"] else ""

        rec: Dict[str, Any] = {
            "pam_id": pid,
            "survey_date": survey_date,
            "regional": norm_region(row.get(cols["regional"])),
            "area_bisnis": norm_space(row.get(cols["area"])),
            "kelurahan": norm_space(row.get(cols["kelurahan"])),
            "surveyor": surveyor,
            "surveyor_norm": norm_upper(surveyor),
            "minat": minat,
            "tahap": tahap,
            "hasil_canvasing": norm_space(row.get(cols["hasil"])),
            "status_berkas": norm_space(row.get(cols["status_berkas"])),
            "flag_kendala": norm_space(row.get(cols["kendala"])),
            "alasan_tidak_lengkap": norm_space(row.get(cols["alasan"])),
            "flag_illegal": norm_space(row.get(cols["illegal"])),
            "catatan_lapangan": norm_space(row.get(cols["catatan"])),
            "tgl_assign_fa": excel_date_to_iso(row.get(cols["tgl_fa"])),
            "tgl_terpasang": excel_date_to_iso(row.get(cols["tgl_pasang"])),
            "flag_potensi": norm_space(row.get(cols["flag_potensi"])),
            "phone": phone,
            "source_row": rnum,
        }

        prev = latest_by_id.get(pid)
        if prev is None:
            latest_by_id[pid] = rec
        else:
            prev_date = prev["survey_date"] or ""
            cur_date = rec["survey_date"] or ""
            if cur_date > prev_date or (cur_date == prev_date and rnum >= prev["source_row"]):
                latest_by_id[pid] = rec

    for rec in latest_by_id.values():
        rec["row_hash"] = row_hash(rec)

    print(f"  Parsed Detail: {raw_count:,} valid rows -> {len(latest_by_id):,} unique PAM IDs.", flush=True)
    return latest_by_id


def main() -> None:
    ap = argparse.ArgumentParser(description="Delta sync sheet 'Detail' from Report RPD.xlsx to Supabase.")
    ap.add_argument("workbook", nargs="?", help="Path to Report RPD.xlsx (auto-detects latest in OneDrive/Downloads if omitted)")
    ap.add_argument("--full", action="store_true", help="Ignore local hash cache and upload all rows")
    ap.add_argument("--batch-size", type=int, default=1000)
    ap.add_argument("--dry-run", action="store_true", help="Compute delta without uploading")
    args = ap.parse_args()

    wb_path = Path(args.workbook) if args.workbook else find_latest_report_rpd()
    if not wb_path or not wb_path.exists():
        sys.exit("Could not find Report RPD.xlsx. Pass the file path explicitly.")

    print(f"Source workbook: {wb_path}", flush=True)
    records = parse_detail_sheet(wb_path)

    sb = None if args.dry_run else SupabaseAdmin()
    cache_file = default_cache_path(sb.url if sb else os.environ.get("SUPABASE_URL", ""))
    prev_hashes: Dict[str, str] = {}
    if not args.full and cache_file.exists():
        try:
            prev_hashes = json.loads(cache_file.read_text(encoding="utf-8"))
        except Exception:
            prev_hashes = {}

    changed: List[Dict[str, Any]] = [
        rec for pid, rec in records.items() if prev_hashes.get(pid) != rec["row_hash"]
    ]
    removed: List[str] = [pid for pid in prev_hashes if pid not in records] if prev_hashes else []
    print(f"  Delta detected: {len(changed):,} new/changed, {len(removed):,} removed PAM IDs (out of {len(records):,}).", flush=True)

    if args.dry_run:
        print("Dry-run complete. Nothing uploaded.")
        return

    assert sb is not None
    if changed:
        sb.upsert_batches("canvassing_detail", changed, on_conflict="pam_id", batch_size=args.batch_size, label="canvassing_detail")
    if removed:
        sb.delete_by_ids("canvassing_detail", "pam_id", removed, label="canvassing_detail")
    if changed or removed:
        sb.upsert_batches(
            "sync_metadata",
            [{"id": 1, "source_name": wb_path.name}],
            on_conflict="id",
            batch_size=1,
        )
        print("Refreshing public_summary_cache...", flush=True)
        summary = sb.rpc("refresh_public_summary")
        if isinstance(summary, dict) and "totals" in summary:
            t = summary["totals"]
            print(
                f"  Live summary updated -> Survey through: {summary.get('surveyThrough')} | "
                f"Canvassing: {t.get('canvassed'):,} | Berminat: {t.get('interested'):,} | "
                f"Terpasang: {t.get('installed'):,} | Sisa potensi: {t.get('remaining'):,}",
                flush=True,
            )
    else:
        print("No changes detected since last sync — Supabase is already up to date!", flush=True)

    new_hashes = {pid: rec["row_hash"] for pid, rec in records.items()}
    cache_file.write_text(json.dumps(new_hashes), encoding="utf-8")
    print(f"Saved delta hash cache to {cache_file}", flush=True)


if __name__ == "__main__":
    main()
