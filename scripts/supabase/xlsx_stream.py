#!/usr/bin/env python3
"""Zero-dependency streaming XLSX reader & RPD field normalizers."""
from __future__ import annotations

import datetime as dt
import re
import xml.etree.ElementTree as ET
import zipfile
from typing import Dict, Iterator, List, Optional, Tuple

NS_MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
NS_REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
COL_RE = re.compile(r"^([A-Z]+)")
PAM_RE = re.compile(r"^\d{1,9}$")
ISO_DATE_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})")
DMY_DATE_RE = re.compile(r"^(\d{1,2})[/-](\d{1,2})[/-](\d{2,4})")
COORD_RE = re.compile(r"(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)")

EXCEL_EPOCH = dt.date(1899, 12, 30)

REGION_MAP = {
    "BARAT": "Barat",
    "REGIONAL BARAT": "Barat",
    "SELATAN": "Selatan",
    "REGIONAL SELATAN": "Selatan",
    "PUSAT": "Pusat",
    "REGIONAL PUSAT": "Pusat",
    "TIMUR": "Timur",
    "REGIONAL TIMUR": "Timur",
    "UTARA": "Utara",
    "REGIONAL UTARA": "Utara",
}


def norm_space(val: Optional[str]) -> str:
    if val is None:
        return ""
    return re.sub(r"\s+", " ", str(val).replace("\xa0", " ")).strip()


def norm_upper(val: Optional[str]) -> str:
    return norm_space(val).upper()


def norm_pam_id(val: Optional[str]) -> str:
    s = norm_space(val)
    if not s:
        return ""
    if s.endswith(".0") and s[:-2].isdigit():
        s = s[:-2]
    s = re.sub(r"[^0-9]", "", s) if s.replace(" ", "").isdigit() else s
    if PAM_RE.match(s) and int(s) > 0:
        return s.zfill(9)
    return ""


def norm_region(val: Optional[str]) -> str:
    u = norm_upper(val)
    if u in REGION_MAP:
        return REGION_MAP[u]
    for k, v in REGION_MAP.items():
        if k in u:
            return v
    return norm_space(val)


def norm_tahap(konfirmasi: Optional[str], minat: Optional[str]) -> str:
    if norm_upper(minat) != "BERMINAT":
        return ""
    k = norm_upper(konfirmasi)
    if not k or "OUTSTANDING" in k or "BELUM" in k or "PROSES" in k or "PENDING" in k:
        return "Outstanding"
    if "DONE" in k or "TERPASANG" in k or "SELESAI" in k:
        return "Done"
    if "ASSIGN" in k or "FA" in k:
        return "Assign FA"
    if "CANCEL" in k or "BATAL" in k:
        return "Cancel"
    return "Outstanding"


def excel_date_to_iso(val: Optional[str]) -> Optional[str]:
    s = norm_space(val)
    if not s:
        return None
    m = ISO_DATE_RE.match(s)
    if m:
        try:
            d = dt.date(int(m.group(1)), int(m.group(2)), int(m.group(3)))
            if 2000 <= d.year <= 2035:
                return d.isoformat()
        except ValueError:
            pass
    m2 = DMY_DATE_RE.match(s)
    if m2:
        d1, d2, y = int(m2.group(1)), int(m2.group(2)), int(m2.group(3))
        if y < 100:
            y += 2000
        try:
            d = dt.date(y, d2, d1)
            if 2000 <= d.year <= 2035:
                return d.isoformat()
        except ValueError:
            try:
                d = dt.date(y, d1, d2)
                if 2000 <= d.year <= 2035:
                    return d.isoformat()
            except ValueError:
                pass
    try:
        num = float(s)
        if 36526 <= num <= 50000:  # 2000-01-01 to ~2036
            return (EXCEL_EPOCH + dt.timedelta(days=int(num))).isoformat()
    except ValueError:
        pass
    return None


def parse_number(val: Optional[str]) -> Optional[float]:
    s = norm_space(val)
    if not s or s in ("-", "N/A", "#N/A", "#REF!", "#VALUE!"):
        return None
    try:
        return float(s)
    except ValueError:
        cleaned = s.replace(",", "")
        try:
            return float(cleaned)
        except ValueError:
            return None


def parse_coords(lat_raw: Optional[str], lng_raw: Optional[str], gis_raw: Optional[str] = None) -> Tuple[Optional[float], Optional[float]]:
    lat = parse_number(lat_raw)
    lng = parse_number(lng_raw)
    if lat is not None and lng is not None and -6.6 <= lat <= -5.8 and 106.4 <= lng <= 107.2:
        return lat, lng
    if gis_raw:
        m = COORD_RE.search(norm_space(gis_raw))
        if m:
            a, b = float(m.group(1)), float(m.group(2))
            if -6.6 <= a <= -5.8 and 106.4 <= b <= 107.2:
                return a, b
            if -6.6 <= b <= -5.8 and 106.4 <= a <= 107.2:
                return b, a
    return None, None


def _load_shared_strings(zf: zipfile.ZipFile) -> List[str]:
    if "xl/sharedStrings.xml" not in zf.namelist():
        return []
    strings: List[str] = []
    si_tag = f"{{{NS_MAIN}}}si"
    t_tag = f"{{{NS_MAIN}}}t"
    with zf.open("xl/sharedStrings.xml") as f:
        for event, elem in ET.iterparse(f, events=("end",)):
            if elem.tag == si_tag:
                parts = [t.text or "" for t in elem.iter(t_tag)]
                strings.append("".join(parts))
                elem.clear()
    return strings


def _resolve_sheet_target(zf: zipfile.ZipFile, sheet_name: str) -> str:
    wb = ET.fromstring(zf.read("xl/workbook.xml"))
    rels = ET.fromstring(zf.read("xl/_rels/workbook.xml.rels"))
    rel_map = {r.attrib["Id"]: r.attrib["Target"] for r in rels}
    for s in wb.iter(f"{{{NS_MAIN}}}sheet"):
        if s.attrib.get("name", "").strip().lower() == sheet_name.strip().lower():
            rid = s.attrib[f"{{{NS_REL}}}id"]
            target = rel_map[rid].lstrip("/")
            return target if target.startswith("xl/") else f"xl/{target}"
    available = [s.attrib.get("name", "") for s in wb.iter(f"{{{NS_MAIN}}}sheet")]
    raise ValueError(f"Sheet '{sheet_name}' not found. Available: {available}")


def iter_sheet_rows(
    xlsx_path: str,
    sheet_name: str,
    shared_strings: Optional[List[str]] = None,
) -> Iterator[Tuple[int, Dict[str, str]]]:
    """Yield (row_number, {col_letter: text_value}) for every non-empty row."""
    with zipfile.ZipFile(xlsx_path, "r") as zf:
        ss = shared_strings if shared_strings is not None else _load_shared_strings(zf)
        target = _resolve_sheet_target(zf, sheet_name)
        row_tag = f"{{{NS_MAIN}}}row"
        c_tag = f"{{{NS_MAIN}}}c"
        v_tag = f"{{{NS_MAIN}}}v"
        is_tag = f"{{{NS_MAIN}}}is"
        t_tag = f"{{{NS_MAIN}}}t"

        with zf.open(target) as f:
            for event, elem in ET.iterparse(f, events=("end",)):
                if elem.tag == row_tag:
                    rnum = int(elem.attrib.get("r", "0") or 0)
                    row_vals: Dict[str, str] = {}
                    for c in elem.findall(c_tag):
                        ref = c.attrib.get("r", "")
                        m = COL_RE.match(ref)
                        if not m:
                            continue
                        col = m.group(1)
                        ctype = c.attrib.get("t", "")
                        if ctype == "inlineStr":
                            is_el = c.find(is_tag)
                            if is_el is not None:
                                row_vals[col] = "".join(t.text or "" for t in is_el.iter(t_tag))
                        else:
                            v_el = c.find(v_tag)
                            if v_el is None or v_el.text is None:
                                continue
                            if ctype == "s":
                                idx = int(v_el.text)
                                row_vals[col] = ss[idx] if 0 <= idx < len(ss) else ""
                            else:
                                row_vals[col] = v_el.text
                    if row_vals:
                        yield rnum, row_vals
                    elem.clear()
