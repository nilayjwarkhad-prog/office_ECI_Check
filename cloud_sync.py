"""Cloud runner wrapper for ECI Electoral Roll monitoring.

What it does:
1. Runs `check_all_states()` from check_eroll_states.py.
2. Reads the previous snapshot from Firebase Firestore (`eroll_monitor/latest`).
3. Detects states that newly flipped from `DATA HAS NOT COME` -> `DATA HAS COME`
   (or gained a new Roll Type).
4. Saves the updated snapshot to Firestore (`eroll_monitor/latest`) and logs an
   entry under `eroll_monitor/latest/events` when changes occur.
5. Sends a Firebase Cloud Messaging (FCM) push notification to topic
   `eroll_updates` ONLY when new data arrives (or when `--test-notify` is passed).

Required env / credentials (choose one):
- FIREBASE_SERVICE_ACCOUNT_JSON : Raw JSON string of your Firebase service account (best for GitHub Actions)
- GOOGLE_APPLICATION_CREDENTIALS: Path to your service account JSON file (default fallback: ./firebase-service-account.json)

Usage:
    # Full cloud check + Firestore update + FCM push on changes
    python cloud_sync.py

    # Dry-run without touching Firestore or sending FCM (just compares local snapshot)
    python cloud_sync.py --dry-run

    # Send a test push notification to your phone right away
    python cloud_sync.py --test-notify

    # Push the existing eroll_state_report.json to Firestore without re-scraping
    python cloud_sync.py --seed-from eroll_state_report.json
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from dataclasses import asdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Tuple

import firebase_admin
from firebase_admin import credentials, firestore, messaging

from check_eroll_states import EROLL_URL, check_all_states, save_csv, save_json

COLLECTION = "eroll_monitor"
LATEST_DOC = "latest"
EVENTS_SUBCOLLECTION = "events"
FCM_TOPIC = os.environ.get("FCM_TOPIC", "eroll_updates")
ANDROID_CHANNEL_ID = "eroll_updates_channel"
DEFAULT_KEY_PATH = Path("firebase-service-account.json")


def init_firebase() -> firestore.Client:
    """Initialize Firebase Admin SDK from env var or local JSON key file."""
    if not firebase_admin._apps:
        raw_json = os.environ.get("FIREBASE_SERVICE_ACCOUNT_JSON", "").strip()
        cred_path = os.environ.get("GOOGLE_APPLICATION_CREDENTIALS", "").strip()

        if raw_json:
            cert_dict = json.loads(raw_json)
            cred = credentials.Certificate(cert_dict)
        elif cred_path and Path(cred_path).exists():
            cred = credentials.Certificate(cred_path)
        elif DEFAULT_KEY_PATH.exists():
            cred = credentials.Certificate(str(DEFAULT_KEY_PATH))
        else:
            raise RuntimeError(
                "Firebase credentials not found. Set FIREBASE_SERVICE_ACCOUNT_JSON env var, "
                "GOOGLE_APPLICATION_CREDENTIALS path, or place 'firebase-service-account.json' "
                "in the project root."
            )

        firebase_admin.initialize_app(cred)

    return firestore.client()


def build_snapshot(
    results: List[Dict[str, Any]],
    year: str,
    checked_at: str | None = None,
    newly_live_codes: List[str] | None = None,
) -> Dict[str, Any]:
    ts = checked_at or datetime.now(timezone.utc).isoformat(timespec="seconds")
    live_count = sum(1 for r in results if r.get("status") == "DATA HAS COME")
    pending_count = sum(1 for r in results if r.get("status") != "DATA HAS COME")
    return {
        "checked_at": ts,
        "url": EROLL_URL,
        "year": str(year),
        "total_states": len(results),
        "data_has_come_count": live_count,
        "data_has_not_come_count": pending_count,
        "newly_live_codes": newly_live_codes or [],
        "results": results,
    }


def detect_changes(
    previous_results: List[Dict[str, Any]],
    current_results: List[Dict[str, Any]],
) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    """Return (newly_live_states, new_roll_type_states).

    Ignores states whose current check encountered an error so transient timeouts
    never trigger false alerts or overwrite good status data.
    """
    prev_map = {r["state_code"]: r for r in previous_results if r.get("state_code")}
    newly_live: List[Dict[str, Any]] = []
    new_rolls: List[Dict[str, Any]] = []

    for cur in current_results:
        if cur.get("error"):
            continue
        code = cur["state_code"]
        prev = prev_map.get(code)
        if not prev:
            continue

        was_live = prev.get("status") == "DATA HAS COME"
        is_live = cur.get("status") == "DATA HAS COME"

        if not was_live and is_live:
            newly_live.append(cur)
        elif was_live and is_live:
            prev_rolls = {x.strip() for x in (prev.get("roll_types") or "").split(";") if x.strip()}
            cur_rolls = {x.strip() for x in (cur.get("roll_types") or "").split(";") if x.strip()}
            added = sorted(cur_rolls - prev_rolls)
            if added:
                item = dict(cur)
                item["added_roll_types"] = added
                new_rolls.append(item)

    return newly_live, new_rolls


def merge_preserving_errors(
    previous_results: List[Dict[str, Any]],
    current_results: List[Dict[str, Any]],
) -> List[Dict[str, Any]]:
    """If a state timed out during this run, keep its previous good reading."""
    prev_map = {r["state_code"]: r for r in previous_results if r.get("state_code")}
    merged: List[Dict[str, Any]] = []
    for cur in current_results:
        if cur.get("error") and cur["state_code"] in prev_map:
            kept = dict(prev_map[cur["state_code"]])
            kept["last_error"] = cur["error"]
            merged.append(kept)
        else:
            merged.append(cur)
    return merged


def send_fcm_notification(
    title: str,
    body: str,
    data: Dict[str, str] | None = None,
    notification_count: int = 1,
) -> str:
    """Send a high-priority push notification to all devices subscribed to FCM_TOPIC."""
    badge_count = max(1, int(notification_count))
    msg = messaging.Message(
        notification=messaging.Notification(title=title, body=body),
        data={k: str(v) for k, v in (data or {}).items()},
        topic=FCM_TOPIC,
        android=messaging.AndroidConfig(
            priority="high",
            notification=messaging.AndroidNotification(
                channel_id=ANDROID_CHANNEL_ID,
                priority="high",
                sound="default",
                notification_count=badge_count,
            ),
        ),
    )
    message_id = messaging.send(msg)
    print(f"[fcm] Sent notification (badge={badge_count}) to topic '{FCM_TOPIC}' -> {message_id}")
    return message_id


def format_change_message(
    year: str,
    newly_live: List[Dict[str, Any]],
    new_rolls: List[Dict[str, Any]],
    pending_count: int,
) -> Tuple[str, str]:
    lines: List[str] = []
    if newly_live:
        names = ", ".join(s["state_name"] for s in newly_live[:5])
        if len(newly_live) > 5:
            names += f" +{len(newly_live) - 5} more"
        lines.append(f"New LIVE: {names}")
    if new_rolls:
        rolls_desc = ", ".join(
            f"{s['state_name']} ({', '.join(s['added_roll_types'])})" for s in new_rolls[:3]
        )
        lines.append(f"New roll type: {rolls_desc}")
    lines.append(f"Pending remaining: {pending_count} state(s)")

    if newly_live:
        title = (
            f"ECI Data LIVE ({year}): {newly_live[0]['state_name']}"
            if len(newly_live) == 1
            else f"ECI Data LIVE ({year}): {len(newly_live)} new states!"
        )
    else:
        title = f"ECI Roll Update ({year})"

    return title, "\n".join(lines)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Cloud sync ECI roll status to Firestore & FCM.")
    parser.add_argument("--year", type=str, default=None, help="Year Of Revision (default: site default).")
    parser.add_argument("--dry-run", action="store_true", help="Check states locally without writing to Firebase.")
    parser.add_argument("--test-notify", action="store_true", help="Send a test FCM push notification and exit.")
    parser.add_argument(
        "--seed-from",
        type=Path,
        default=None,
        help="Upload an existing JSON report (e.g. eroll_state_report.json) to Firestore without scraping.",
    )
    parser.add_argument("--notify-on-first-run", action="store_true", help="Send summary push even if no prior snapshot exists.")
    return parser.parse_args()


def main() -> int:
    args = parse_args()

    if args.test_notify:
        db = init_firebase()
        title = "ECI Roll Monitor Connected"
        body = "Test alert from your cloud monitor. You'll be notified when new state data goes live!"
        db.collection(COLLECTION).document(LATEST_DOC).collection(EVENTS_SUBCOLLECTION).add(
            {
                "timestamp": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                "year": args.year or "2027",
                "title": title,
                "body": body,
                "source": "test",
            }
        )
        send_fcm_notification(
            title=title,
            body=body,
            data={"type": "test"},
            notification_count=1,
        )
        return 0

    if args.seed_from:
        payload = json.loads(args.seed_from.read_text(encoding="utf-8"))
        snapshot = build_snapshot(
            results=payload["results"],
            year=str(payload.get("year") or "2027"),
            checked_at=payload.get("checked_at"),
        )
        db = init_firebase()
        db.collection(COLLECTION).document(LATEST_DOC).set(snapshot)
        print(
            f"[firestore] Seeded {COLLECTION}/{LATEST_DOC} with {snapshot['total_states']} states "
            f"({snapshot['data_has_come_count']} live, {snapshot['data_has_not_come_count']} pending)."
        )
        return 0

    # Run live Playwright check
    checked = check_all_states(year=args.year, headed=False)
    current_results = [asdict(r) for r in checked]
    year = checked[0].year if checked else (args.year or "unknown")

    # Always save local CSV/JSON outputs (useful for debugging / artifacts)
    save_csv(checked, Path("eroll_state_report.csv"))
    save_json(checked, Path("eroll_state_report.json"))

    error_count = sum(1 for r in current_results if r.get("error"))
    if error_count == len(current_results) and current_results:
        print("[error] All state checks failed — aborting Firestore update to prevent bad data.")
        return 1

    if args.dry_run:
        snapshot = build_snapshot(current_results, year=year)
        print(
            f"[dry-run] Checked {snapshot['total_states']} states: "
            f"{snapshot['data_has_come_count']} LIVE, {snapshot['data_has_not_come_count']} PENDING."
        )
        return 0

    db = init_firebase()
    doc_ref = db.collection(COLLECTION).document(LATEST_DOC)
    prev_doc = doc_ref.get()
    previous_results: List[Dict[str, Any]] = []
    if prev_doc.exists:
        previous_results = (prev_doc.to_dict() or {}).get("results", [])

    # Guard against partial timeouts overwriting good readings
    merged_results = merge_preserving_errors(previous_results, current_results) if previous_results else current_results
    newly_live, new_rolls = detect_changes(previous_results, current_results) if previous_results else ([], [])

    snapshot = build_snapshot(
        results=merged_results,
        year=year,
        newly_live_codes=[s["state_code"] for s in newly_live],
    )
    doc_ref.set(snapshot)
    print(
        f"[firestore] Updated {COLLECTION}/{LATEST_DOC}: "
        f"{snapshot['data_has_come_count']} LIVE, {snapshot['data_has_not_come_count']} PENDING "
        f"(newly_live={len(newly_live)}, new_rolls={len(new_rolls)})"
    )

    if newly_live or new_rolls:
        title, body = format_change_message(
            year=year,
            newly_live=newly_live,
            new_rolls=new_rolls,
            pending_count=snapshot["data_has_not_come_count"],
        )
        doc_ref.collection(EVENTS_SUBCOLLECTION).add(
            {
                "timestamp": snapshot["checked_at"],
                "year": year,
                "title": title,
                "body": body,
                "newly_live_states": [
                    {"state_code": s["state_code"], "state_name": s["state_name"], "roll_types": s.get("roll_types", "")}
                    for s in newly_live
                ],
                "new_roll_states": [
                    {
                        "state_code": s["state_code"],
                        "state_name": s["state_name"],
                        "added_roll_types": s.get("added_roll_types", []),
                    }
                    for s in new_rolls
                ],
            }
        )
        send_fcm_notification(
            title=title,
            body=body,
            data={
                "type": "eroll_update",
                "year": year,
                "newly_live_codes": ",".join(s["state_code"] for s in newly_live),
                "change_count": str(len(newly_live) + len(new_rolls)),
            },
            notification_count=max(1, len(newly_live) + len(new_rolls)),
        )
    elif not prev_doc.exists and args.notify_on_first_run:
        send_fcm_notification(
            title=f"ECI Monitor Started ({year})",
            body=(
                f"Tracking {snapshot['total_states']} states: "
                f"{snapshot['data_has_come_count']} LIVE, {snapshot['data_has_not_come_count']} pending."
            ),
            data={"type": "initial_sync", "year": year},
        )
    else:
        print("[info] No new state changes detected — skipping notification.")

    return 0


if __name__ == "__main__":
    sys.exit(main())
