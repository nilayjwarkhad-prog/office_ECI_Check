# ECI Electoral Roll Monitor (Cloud + Firebase + Android APK)

Monitors every State/UT on `https://voters.eci.gov.in/download-eroll` and alerts your Android phone whenever a pending state's electoral roll data goes live (extra dropdown columns appear beyond `State` and `Year Of Revision`).

## Architecture

```text
GitHub Actions (9:00 AM & 9:00 PM IST daily + on-demand from app Refresh)
  └── cloud_sync.py -> check_eroll_states.py (Playwright)
        ├── Updates Firestore: eroll_monitor/latest
        ├── Logs changes:      eroll_monitor/latest/events
        └── Sends FCM push:    topic "eroll_updates" (only on new data!)
                                     ↓
              eroll_monitor_app (Flutter Android APK)
              • Output-only live dashboard (All / Live / Pending / New)
              • Expandable state details (districts, ACs, roll type)
              • Notification history sheet + instant push alerts
```

## Project Structure

- [check_eroll_states.py](check_eroll_states.py) — Playwright checker across all 36 States/UTs.
- [cloud_sync.py](cloud_sync.py) — Cloud wrapper that compares against Firestore, avoids duplicate alerts, updates the live snapshot, and sends FCM push notifications.
- [.github/workflows/check_and_notify.yml](.github/workflows/check_and_notify.yml) — Scheduled GitHub Actions workflow (**9:00 AM & 9:00 PM IST** daily + manual/app-triggered `workflow_dispatch`).
- [firestore.rules](firestore.rules) — Read-only Firestore security rules for the mobile app.
- [eroll_monitor_app/](eroll_monitor_app/) — Native Android Flutter app (shows local snapshot until `google-services.json` is added, then switches automatically to live Firestore + FCM).
- [SETUP_GUIDE.md](SETUP_GUIDE.md) — Step-by-step instructions to connect Firebase, build the APK, and activate the cloud schedule.

## Quick Local Commands

```powershell
# Run the Playwright checker directly (default year: 2027)
.\.venv\Scripts\python.exe check_eroll_states.py

# Check a different year or watch Chrome visibly
.\.venv\Scripts\python.exe check_eroll_states.py --year 2026 --headed

# Run cloud_sync in dry-run mode (no Firebase writes/alerts)
.\.venv\Scripts\python.exe cloud_sync.py --dry-run

# Send a test FCM push notification (after Firebase setup)
.\.venv\Scripts\python.exe cloud_sync.py --test-notify
```
