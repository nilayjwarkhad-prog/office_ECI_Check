"""Check every State/UT on https://voters.eci.gov.in/download-eroll to see whether
additional form columns appear after selecting the state (beyond State and Year Of Revision).

Usage:
    python check_eroll_states.py
    python check_eroll_states.py --year 2026
    python check_eroll_states.py --headed
    python check_eroll_states.py --output report.csv --json report.json
"""

from __future__ import annotations

import argparse
import csv
import json
import sys
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path
from typing import List, Optional

from playwright.sync_api import Response, TimeoutError as PlaywrightTimeoutError, sync_playwright

HOME_URL = "https://voters.eci.gov.in/"
EROLL_URL = "https://voters.eci.gov.in/download-eroll"
BASE_SELECT_IDS = {"stateCode", "revyear"}
API_MARKER = "get-publish-eroll-type"


@dataclass
class StateCheckResult:
    index: int
    state_code: str
    state_name: str
    year: str
    total_selects: int
    extra_select_count: int
    extra_columns: str
    roll_types: str
    languages: str
    district_count: int
    ac_count: int
    api_status: Optional[int]
    status: str  # "DATA HAS COME" or "DATA HAS NOT COME"
    error: str = ""


def read_form_state(page) -> dict:
    """Return current dropdowns and their labels from the download-eroll form."""
    return page.evaluate(
        """() => {
            const selects = Array.from(document.querySelectorAll('select')).map((s) => {
                const lbl = s.id ? document.querySelector(`label[for="${s.id}"]`) : null;
                const labelText = lbl ? lbl.innerText.replace('*', '').trim() : (s.name || s.id || 'unknown');
                const options = Array.from(s.options).map((o) => ({
                    value: o.value,
                    text: o.text.trim(),
                }));
                return {
                    id: s.id,
                    name: s.name,
                    label: labelText,
                    value: s.value,
                    options,
                };
            });
            return { selects };
        }"""
    )


def open_eroll_page(page, max_attempts: int = 4) -> None:
    """Open the download-eroll page reliably (visiting homepage first and waiting for SPA mount)."""
    for attempt in range(1, max_attempts + 1):
        try:
            page.goto(HOME_URL, wait_until="load", timeout=60000)
            # Wait for homepage React app to mount before moving to /download-eroll.
            try:
                page.wait_for_function(
                    "() => document.body && document.body.innerText.trim().length > 100",
                    timeout=20000,
                )
            except PlaywrightTimeoutError:
                pass
            page.wait_for_timeout(1500)
            page.goto(EROLL_URL, wait_until="load", timeout=60000)
            page.wait_for_selector("#stateCode", state="visible", timeout=30000)
            page.wait_for_function(
                "() => { const s = document.getElementById('stateCode'); return s && s.options && s.options.length > 10; }",
                timeout=20000,
            )
            page.wait_for_timeout(1500)
            return
        except PlaywrightTimeoutError:
            if attempt == max_attempts:
                raise
            print(f"[warn] Page did not render on attempt {attempt}/{max_attempts}, retrying...")
            page.wait_for_timeout(2000 * attempt)


def check_all_states(
    year: Optional[str] = None,
    headed: bool = False,
    wait_timeout_ms: int = 15000,
    settle_ms: int = 500,
) -> List[StateCheckResult]:
    results: List[StateCheckResult] = []

    with sync_playwright() as p:
        # Use system Chrome if available; fall back to Playwright's bundled Chromium.
        try:
            browser = p.chromium.launch(channel="chrome", headless=not headed)
        except Exception:
            browser = p.chromium.launch(headless=not headed)

        context = browser.new_context(viewport={"width": 1440, "height": 900})
        page = context.new_page()

        print(f"Opening {EROLL_URL} ...")
        open_eroll_page(page)

        initial = read_form_state(page)
        state_select = next((s for s in initial["selects"] if s["id"] == "stateCode"), None)
        year_select = next((s for s in initial["selects"] if s["id"] == "revyear"), None)

        if not state_select:
            browser.close()
            raise RuntimeError("Could not find the State dropdown (#stateCode) on the page.")

        # Determine active revision year
        if year is not None:
            available_years = [o["value"] for o in (year_select["options"] if year_select else [])]
            if available_years and year not in available_years:
                browser.close()
                raise ValueError(f"Year '{year}' not found. Available years: {available_years}")
            page.locator("#revyear").select_option(value=year)
            page.wait_for_timeout(600)
            active_year = year
        else:
            active_year = year_select["value"] if year_select else "unknown"

        state_options = [
            o for o in state_select["options"] if o["value"] and o["text"].lower() != "select state"
        ]
        print(f"Year Of Revision : {active_year}")
        print(f"Initial dropdowns: {len(initial['selects'])} ({', '.join(s['label'] for s in initial['selects'])})")
        print(f"Total states/UTs : {len(state_options)}")
        print("-" * 95)

        for idx, opt in enumerate(state_options, start=1):
            code = opt["value"]
            name = opt["text"]
            api_status: Optional[int] = None
            error_msg = ""

            try:
                def is_eroll_api(resp: Response) -> bool:
                    return API_MARKER in resp.url

                with page.expect_response(is_eroll_api, timeout=wait_timeout_ms) as resp_info:
                    page.locator("#stateCode").select_option(value=code)
                api_status = resp_info.value.status
                # Wait briefly for React to finish adding/removing dependent dropdowns.
                page.wait_for_timeout(settle_ms)
                try:
                    page.wait_for_load_state("networkidle", timeout=5000)
                except PlaywrightTimeoutError:
                    pass
            except PlaywrightTimeoutError:
                error_msg = "Timed out waiting for roll-type API response"
                page.wait_for_timeout(1500)
            except Exception as exc:
                error_msg = str(exc)

            form = read_form_state(page)
            selects = form["selects"]
            extra_selects = [s for s in selects if s["id"] not in BASE_SELECT_IDS]

            roll_sel = next((s for s in selects if s["id"] == "roleType"), None)
            dist_sel = next((s for s in selects if s["id"] == "district"), None)
            ac_sel = next((s for s in selects if s["id"] == "constituency"), None)

            roll_types = [
                o["text"]
                for o in (roll_sel["options"] if roll_sel else [])
                if o["value"] and "select" not in o["text"].lower()
            ]
            district_count = sum(
                1
                for o in (dist_sel["options"] if dist_sel else [])
                if o["value"] and "select" not in o["text"].lower()
            )
            ac_options = [
                o["value"]
                for o in (ac_sel["options"] if ac_sel else [])
                if o["value"] and "select" not in o["text"].lower()
            ]
            ac_count = len(ac_options)

            # Fetch available languages from #langCd by selecting the first available AC.
            lang_sel = next((s for s in selects if s["id"] == "langCd"), None)
            languages_list: List[str] = [
                o["text"]
                for o in (lang_sel["options"] if lang_sel else [])
                if o["value"] and "select" not in o["text"].lower()
            ]
            if not languages_list and lang_sel and ac_options:
                try:
                    def is_lang_api(resp: Response) -> bool:
                        return "get-ac-languages" in resp.url

                    with page.expect_response(is_lang_api, timeout=8000):
                        page.locator("#constituency").select_option(value=ac_options[0])
                    page.wait_for_timeout(350)
                    lang_form = read_form_state(page)
                    lang_sel_after = next((s for s in lang_form["selects"] if s["id"] == "langCd"), None)
                    languages_list = [
                        o["text"]
                        for o in (lang_sel_after["options"] if lang_sel_after else [])
                        if o["value"] and "select" not in o["text"].lower()
                    ]
                except Exception:
                    # Language lookup is best-effort; never fail the whole state check.
                    pass

            has_data = len(extra_selects) > 0
            status = "DATA HAS COME" if has_data else "DATA HAS NOT COME"
            extra_cols_str = ", ".join(s["label"] for s in extra_selects)
            roll_types_str = "; ".join(roll_types)
            languages_str = ", ".join(languages_list)

            result = StateCheckResult(
                index=idx,
                state_code=code,
                state_name=name,
                year=active_year,
                total_selects=len(selects),
                extra_select_count=len(extra_selects),
                extra_columns=extra_cols_str,
                roll_types=roll_types_str,
                languages=languages_str,
                district_count=district_count,
                ac_count=ac_count,
                api_status=api_status,
                status=status,
                error=error_msg,
            )
            results.append(result)

            details = f"cols={len(selects)}"
            if has_data:
                details += f" | districts={district_count}, ACs={ac_count}"
                if languages_str:
                    details += f" | lang={languages_str}"
                if roll_types:
                    details += f" | roll={roll_types_str}"
            if error_msg:
                details += f" | WARN: {error_msg}"

            print(f"[{idx:02d}/{len(state_options):02d}] {name:<38} ({code}) -> {status:<17} | {details}")

        browser.close()

    return results


def save_csv(results: List[StateCheckResult], path: Path) -> None:
    if not results:
        return
    with path.open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=list(asdict(results[0]).keys()))
        writer.writeheader()
        for r in results:
            writer.writerow(asdict(r))


def save_json(results: List[StateCheckResult], path: Path) -> None:
    payload = {
        "checked_at": datetime.now().isoformat(timespec="seconds"),
        "url": EROLL_URL,
        "year": results[0].year if results else None,
        "total_states": len(results),
        "data_has_come_count": sum(1 for r in results if r.status == "DATA HAS COME"),
        "data_has_not_come_count": sum(1 for r in results if r.status == "DATA HAS NOT COME"),
        "results": [asdict(r) for r in results],
    }
    path.write_text(json.dumps(payload, indent=2, ensure_ascii=False), encoding="utf-8")


def print_summary(results: List[StateCheckResult]) -> None:
    has_data = [r for r in results if r.status == "DATA HAS COME"]
    no_data = [r for r in results if r.status == "DATA HAS NOT COME"]

    print("\n" + "=" * 95)
    print(f"SUMMARY (Year: {results[0].year if results else 'N/A'})")
    print("=" * 95)
    print(f"Total States/UTs checked : {len(results)}")
    print(f"DATA HAS COME            : {len(has_data)}")
    print(f"DATA HAS NOT COME        : {len(no_data)}")

    print("\nStates/UTs where DATA HAS COME:")
    for r in has_data:
        print(f"  + {r.state_name} ({r.state_code}) — {r.extra_select_count} extra column(s) [{r.extra_columns}]")

    print("\nStates/UTs where DATA HAS NOT COME:")
    for r in no_data:
        print(f"  - {r.state_name} ({r.state_code})")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Check every State/UT on voters.eci.gov.in/download-eroll for available roll columns."
    )
    parser.add_argument(
        "--year",
        type=str,
        default=None,
        help="Year Of Revision to check (e.g. 2027, 2026, 2025, 2024). Defaults to the page's default year.",
    )
    parser.add_argument(
        "--headed",
        action="store_true",
        help="Show the Chrome browser window while running.",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("eroll_state_report.csv"),
        help="Path to save CSV report (default: eroll_state_report.csv).",
    )
    parser.add_argument(
        "--json",
        dest="json_output",
        type=Path,
        default=Path("eroll_state_report.json"),
        help="Path to save JSON report (default: eroll_state_report.json).",
    )
    parser.add_argument(
        "--settle-ms",
        type=int,
        default=500,
        help="Wait time in ms after API response for DOM update (default: 500).",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    results = check_all_states(year=args.year, headed=args.headed, settle_ms=args.settle_ms)
    print_summary(results)
    save_csv(results, args.output)
    save_json(results, args.json_output)
    print(f"\nSaved CSV report to : {args.output.resolve()}")
    print(f"Saved JSON report to: {args.json_output.resolve()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
