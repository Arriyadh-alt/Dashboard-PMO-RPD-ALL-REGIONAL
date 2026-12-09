#!/usr/bin/env python3
"""Minimal zero-dependency Supabase PostgREST & Auth Admin client."""
from __future__ import annotations

import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional


def load_env_file(env_path: Optional[Path] = None) -> None:
    candidates = [env_path] if env_path else [
        Path.cwd() / ".env.supabase",
        Path(__file__).resolve().parents[2] / ".env.supabase",
        Path.home() / ".rpd-supabase.env",
    ]
    for p in candidates:
        if p and p.exists():
            for line in p.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                k = k.strip()
                v = v.strip().strip('"').strip("'")
                os.environ.setdefault(k, v)


class SupabaseAdmin:
    def __init__(self, url: Optional[str] = None, service_role_key: Optional[str] = None):
        load_env_file()
        self.url = (url or os.environ.get("SUPABASE_URL", "")).rstrip("/")
        self.key = service_role_key or os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "")
        if not self.url or not self.key:
            raise RuntimeError(
                "Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY. "
                "Set them in environment variables or in .env.supabase."
            )

    def _request(
        self,
        method: str,
        path: str,
        body: Any = None,
        extra_headers: Optional[Dict[str, str]] = None,
        retries: int = 3,
    ) -> Any:
        url = f"{self.url}{path}"
        headers = {
            "apikey": self.key,
            "Authorization": f"Bearer {self.key}",
            "Content-Type": "application/json",
        }
        if extra_headers:
            headers.update(extra_headers)
        data = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None

        last_err: Optional[Exception] = None
        for attempt in range(1, retries + 1):
            req = urllib.request.Request(url, data=data, headers=headers, method=method)
            try:
                with urllib.request.urlopen(req, timeout=120) as resp:
                    raw = resp.read().decode("utf-8")
                    return json.loads(raw) if raw.strip() else None
            except urllib.error.HTTPError as e:
                detail = e.read().decode("utf-8", errors="replace")
                if e.code in (429, 500, 502, 503, 504) and attempt < retries:
                    time.sleep(2 * attempt)
                    last_err = RuntimeError(f"HTTP {e.code} on {path}: {detail}")
                    continue
                raise RuntimeError(f"HTTP {e.code} on {path}: {detail}") from e
            except Exception as e:
                if attempt < retries:
                    time.sleep(2 * attempt)
                    last_err = e
                    continue
                raise
        if last_err:
            raise last_err

    def upsert_batches(
        self,
        table: str,
        rows: List[Dict[str, Any]],
        on_conflict: str,
        batch_size: int = 1000,
        label: str = "",
    ) -> int:
        total = len(rows)
        if not total:
            return 0
        sent = 0
        q = urllib.parse.urlencode({"on_conflict": on_conflict})
        path = f"/rest/v1/{table}?{q}"
        headers = {"Prefer": "resolution=merge-duplicates,return=minimal"}
        for i in range(0, total, batch_size):
            chunk = rows[i : i + batch_size]
            self._request("POST", path, body=chunk, extra_headers=headers)
            sent += len(chunk)
            if label and (sent % (batch_size * 10) == 0 or sent == total):
                print(f"  [{label}] {sent:,} / {total:,} rows upserted", flush=True)
        return sent

    def delete_by_ids(
        self,
        table: str,
        id_col: str,
        ids: List[str],
        batch_size: int = 200,
        label: str = "",
    ) -> int:
        total = len(ids)
        if not total:
            return 0
        deleted = 0
        headers = {"Prefer": "return=minimal"}
        for i in range(0, total, batch_size):
            chunk = ids[i : i + batch_size]
            in_expr = "(" + ",".join(chunk) + ")"
            q = urllib.parse.urlencode({id_col: f"in.{in_expr}"})
            self._request("DELETE", f"/rest/v1/{table}?{q}", extra_headers=headers)
            deleted += len(chunk)
            if label and (deleted % (batch_size * 10) == 0 or deleted == total):
                print(f"  [{label}] {deleted:,} / {total:,} obsolete rows deleted", flush=True)
        return deleted

    def rpc(self, fn_name: str, params: Optional[Dict[str, Any]] = None) -> Any:
        return self._request("POST", f"/rest/v1/rpc/{fn_name}", body=params or {})

    def create_or_update_auth_user(self, email: str, password: str, display_name: str) -> str:
        # List users to see if email already exists
        res = self._request("GET", f"/auth/v1/admin/users?page=1&per_page=200")
        users = res.get("users", []) if isinstance(res, dict) else []
        for u in users:
            if (u.get("email") or "").lower() == email.lower():
                uid = u["id"]
                self._request(
                    "PUT",
                    f"/auth/v1/admin/users/{uid}",
                    body={"password": password, "user_metadata": {"display_name": display_name}},
                )
                return uid
        created = self._request(
            "POST",
            "/auth/v1/admin/users",
            body={
                "email": email,
                "password": password,
                "email_confirm": True,
                "user_metadata": {"display_name": display_name},
            },
        )
        return created["id"]
