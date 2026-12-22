# Setup Guide: Cloud Runner + Firebase + Android APK

Everything is already built in this folder. Follow these **4 short steps** to connect your live cloud checker and receive instant push notifications on your Android phone.

---

## Step 1: Create a Free Firebase Project (~3 min)

1. Go to [Firebase Console](https://console.firebase.google.com/) and click **Add project** (e.g., `eci-roll-monitor`).
2. **Enable Firestore Database:**
   - Open **Build → Firestore Database → Create database**.
   - Choose **Start in production mode** and pick the **`asia-south1` (Mumbai)** location.
   - Open the **Rules** tab and paste the contents of [firestore.rules](firestore.rules), then click **Publish**.
3. **Register Your Android App:**
   - Click **Project Settings (gear icon) → General → Your apps → Add Android app**.
   - **Android package name** *(exact match)*: `in.datacheck.eroll_monitor_app`
   - **App nickname:** `ECI Roll Monitor`
   - Download **`google-services.json`**.
   - Place it at:
     ```
     eroll_monitor_app\android\app\google-services.json
     ```
     *(Our Gradle config automatically detects this file and enables Firebase + FCM — no code edits needed!)*
4. **Download Service Account Key (for the cloud runner):**
   - Open **Project Settings → Service accounts → Generate new private key**.
   - Save the downloaded JSON file securely (do **not** commit it to GitHub — `.gitignore` already protects it).
   - For local commands, rename/copy it to `firebase-service-account.json` in the project root.

---

## Step 2: Seed Initial Data to Firestore (~1 min)

Install `firebase-admin` in `.venv` and upload your latest verified 36-state snapshot:

```powershell
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
.\.venv\Scripts\python.exe cloud_sync.py --seed-from eroll_state_report.json
```

---

## Step 3: Build & Install the Android APK

```powershell
cd eroll_monitor_app
flutter build apk --release
```

Your installable APK will be generated at:
```
eroll_monitor_app\build\app\outputs\flutter-apk\app-release.apk
```

Transfer it to your Android phone, install it, and allow **Notifications** when prompted.
The app automatically:
- Shows **LIVE CLOUD SYNC** with all 36 states from Firestore
- Subscribes to the FCM topic **`eroll_updates`**

---

## Step 4: Turn On the 24/7 Cloud Checker (GitHub Actions)

1. Push this folder to a **GitHub repository** (private or public).
   *(Because of `.gitignore`, your `google-services.json` and `firebase-service-account.json` will NOT be uploaded.)*
2. Go to **GitHub Repo → Settings → Secrets and variables → Actions → New repository secret**:
   - **Name:** `FIREBASE_SERVICE_ACCOUNT_JSON`
   - **Value:** paste the entire contents of your Firebase service account JSON file.
3. Go to **Actions → Check ECI Roll Status & Notify → Run workflow**:
   - First run with `test_notify = true` → your phone should receive **"ECI Roll Monitor Connected"** within seconds!
   - Next run with `dry_run = true` → verify that `voters.eci.gov.in` loads cleanly from GitHub's cloud server.
4. Once both pass, the workflow automatically runs **every 30 minutes** (`*/30 * * * *`), updates Firestore, and sends a push alert ONLY when a pending state turns **DATA HAS COME** (or gets a new Roll Type).

> **Note if `.gov.in` blocks GitHub's cloud IP:**
> Indian government portals sometimes block foreign datacenter IPs. If the `dry_run` test times out on GitHub Actions, run the exact same `cloud_sync.py` script via cron on an **India (Mumbai)** region VM (e.g., Oracle Cloud Free Tier Mumbai or AWS EC2 `ap-south-1`), or via Windows Task Scheduler on your PC every 30 minutes.
