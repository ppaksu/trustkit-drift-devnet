"""Wait for the existing Guardian case outbox to confirm Discord delivery.

The case sender already records failures and observes Retry-After. A demo must
give that retry loop time to run instead of treating the first `--once` as final.
"""

import sqlite3
import subprocess
import time


def wait_for_initial_alert(db, genesis, case_id, signature, deliver_once, timeout=90):
    deadline = time.monotonic() + timeout
    transport_error = None
    while True:
        try:
            deliver_once()
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
            transport_error = type(error).__name__
        with sqlite3.connect(db) as connection:
            row = connection.execute(
                """SELECT delivered_unix_ns, next_attempt_unix_ns, last_error
                   FROM discord_alert_delivery
                   WHERE genesis_hash=? AND case_id=? AND signature=?""",
                (genesis, case_id, signature),
            ).fetchone()
        if row and row[0] is not None:
            return
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            reason = row[2] if row and row[2] else transport_error or "no delivery receipt"
            raise RuntimeError(f"initial Discord alert not confirmed: {reason}")
        retry_at = row[1] if row else 0
        wait = max(0.5, min(3.0, (retry_at - time.time_ns()) / 1e9))
        time.sleep(min(wait, remaining))


def try_llm_followup(dry_route, live_route, readiness_timeout=120, attempts=3):
    """Best-effort analysis after defense; never change the defense verdict."""
    deadline = time.monotonic() + readiness_timeout
    while True:
        try:
            ready = dry_route()
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired):
            ready = {"route": "defer", "reason": "review RPC unavailable"}
        if ready.get("route") == "review":
            break
        if ready.get("route") != "defer":
            return {"status": "unavailable", "reason": ready.get("reason", "not reviewable")}
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return {"status": "unavailable", "reason": ready.get("reason", "finality timeout")}
        time.sleep(min(2, remaining))

    for attempt in range(attempts):
        try:
            result = live_route()
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
            return {"status": "unavailable", "reason": type(error).__name__}
        if result.get("llm_status") == "schema_validated" and result.get("discord_delivered"):
            return {"status": "delivered", "result": result}
        if result.get("llm_status") != "rejected_model_output":
            return {"status": "unavailable", "reason": result.get("reason", "delivery unconfirmed")}
        if attempt + 1 < attempts:
            time.sleep(2)
    return {"status": "unavailable", "reason": "model output failed validation"}
