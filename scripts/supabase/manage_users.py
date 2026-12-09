#!/usr/bin/env python3
"""Create or update dashboard accounts in Supabase Auth + public.user_profiles."""
from __future__ import annotations

import argparse
from supabase_client import SupabaseAdmin


def main() -> None:
    ap = argparse.ArgumentParser(description="Create/update a Supabase dashboard user with role & regional scope.")
    ap.add_argument("--email", required=True, help="Login email (e.g. admin@rpd.local or surveyor.barat@rpd.local)")
    ap.add_argument("--password", required=True, help="Account password (min 6 chars)")
    ap.add_argument("--name", required=True, help="Display name shown in dashboard")
    ap.add_argument("--role", required=True, choices=["Administrator", "PMO", "Regional", "Surveyor"])
    ap.add_argument("--regions", default="", help="Comma-separated allowed regions (e.g. 'Barat,Utara'); blank = all regions")
    ap.add_argument("--views", default="", help="Comma-separated allowed views override; blank = role default")
    args = ap.parse_args()

    sb = SupabaseAdmin()
    uid = sb.create_or_update_auth_user(args.email, args.password, args.name)

    allowed_regions = [x.strip() for x in args.regions.split(",") if x.strip()] or None
    allowed_views = [x.strip() for x in args.views.split(",") if x.strip()] or None

    sb.upsert_batches(
        "user_profiles",
        [{
            "user_id": uid,
            "email": args.email,
            "display_name": args.name,
            "role": args.role,
            "allowed_regions": allowed_regions,
            "allowed_views": allowed_views,
        }],
        on_conflict="user_id",
        batch_size=1,
    )
    print(f"Account ready: {args.email} | role={args.role} | regions={allowed_regions or 'ALL'} | views={allowed_views or 'ROLE_DEFAULT'}")


if __name__ == "__main__":
    main()
