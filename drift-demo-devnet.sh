#!/usr/bin/env bash
# Drift-style replay on Solana Devnet, against our own reference DeFi program.
#
#   A) a fresh, UNGUARDED settings account (zero timelock, like Drift at the time)
#   B) the existing settings account whose admin authority is delegated to
#      Guardian Kit's config guard (MbGaw...)
# The same admin key pre-signs a durable-nonce transaction for each, the
# transactions are held, then submitted. Every step prints an explorer link.
# No third-party program and no real funds are touched.
set -euo pipefail
umask 077
DEMO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "${GUARDIAN_KIT_DIR:-"$DEMO_ROOT/../guardian-kit"}" && pwd)
FIXTURE=$(cd "${GUARDIAN_DEFI_FIXTURE_DIR:-"$DEMO_ROOT/../guardian-kit-demo/results/devnet-defi-current-20261208"}" && pwd)
PAYER=${DRIFT_DEMO_PAYER:-"$DEMO_ROOT/../guardian-feed/results/devnet-live-20261205/deployer.json"}
RPC=https://api.devnet.solana.com
GENESIS=EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrZBG
HOLD_SLOTS=${HOLD_SLOTS:-200}
CTX="$FIXTURE/.gf-config.json"
# Read-only reference point: Drift v2's own Devnet program. The demo never sends
# it an instruction; it is read to show the authority class the guard protects.
DRIFT_PROGRAM=${DRIFT_PROGRAM:-dRiftyHA39MWEi3m9aunc5MzRF1JYuBsbn6VPcn33UH}

# Discord delivery needs the private webhook. Never echo these values.
ENV_FILE=${GUARDIAN_DEMO_ENV_FILE:-"$DEMO_ROOT/../guardian-feed/.env"}
if [ -f "$ENV_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  set +a
fi
ALERTS=1
[ -n "${GUARDIAN_DISCORD_WEBHOOK_URL:-}" ] || { ALERTS=0; echo "no Discord webhook in private .env — running without alerts" >&2; }

cargo build --quiet --manifest-path "$ROOT/worker/Cargo.toml" \
  --bin gf --bin guardian-feed-worker --example drift_presign
GF="$ROOT/worker/target/debug/gf"
WORKER="$ROOT/worker/target/debug/guardian-feed-worker"
PRESIGN="$ROOT/worker/target/debug/examples/drift_presign"
CASES="$ROOT/scripts/guardian-cases.py"
LLM="$ROOT/scripts/guardian-llm-route.py"
for f in "$GF" "$WORKER" "$PRESIGN" "$CASES" "$LLM" "$DEMO_ROOT/demo_alerts.py" \
         "$CTX" "$FIXTURE/policy.json" "$PAYER" \
         "$FIXTURE/r1.json" "$FIXTURE/r2.json" "$FIXTURE/r3.json"; do
  [ -e "$f" ] || { echo "missing $f" >&2; exit 1; }
done
[ "$(solana -u "$RPC" genesis-hash)" = "$GENESIS" ] || { echo "RPC is not Devnet" >&2; exit 1; }

read -r GUARD TARGET STATE_G ADMIN_KP GUARDIAN_KP < <(python3 - "$CTX" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert c["rpc"] == "https://api.devnet.solana.com" and c["target_kind"] == 0
print(c["guard"], c["target"], c["state"], c["admin_keypair"], c["guardian_keypair"])
PY
)
ADMIN=$(solana-keygen pubkey "$ADMIN_KP")
export GUARDIAN_OPERATOR_PUBKEYS="$(for n in 1 2 3; do solana-keygen pubkey "$FIXTURE/r$n.json"; done | paste -sd, -)"
export GUARDIAN_OPERATOR_THRESHOLD=2
MAX_CAP=18446744073709551615

OUT="$DEMO_ROOT/results/devnet-drift-$(date -u +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"; chmod 700 "$OUT"
WORKER_PID=
cleanup() {
  status=$?; trap - EXIT
  [ -z "$WORKER_PID" ] || { kill "$WORKER_PID" 2>/dev/null || true; wait "$WORKER_PID" 2>/dev/null || true; }
  exec 3>&- 2>/dev/null || true
  echo "증거 폴더: $OUT"
  exit "$status"
}
trap cleanup EXIT

say()  { printf '%s\n' "$*"; }
line() { say "======================================================================"; }
tx()   { say "    https://explorer.solana.com/tx/$1?cluster=devnet"; }
sol()  { solana -u "$RPC" -k "$PAYER" "$@"; }
slot() { sol slot --commitment confirmed; }
wait_slot() { while [ "$(slot)" -lt "$1" ]; do sleep 2; done; }
gfc()  { GF_CONFIG_CONTEXT="$CTX" "$GF" config "$@"; }
show_state() {
  sol account "$1" --output json-compact --commitment confirmed | python3 -c '
import base64, hashlib, json, struct, sys
d = base64.b64decode(json.load(sys.stdin)["account"]["data"][0])
alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
def b58(b):
    n = int.from_bytes(b, "big"); s = ""
    while n: n, r = divmod(n, 58); s = alphabet[r] + s
    return "1" * (len(b) - len(b.lstrip(b"\0"))) + s
oracle = d[66:98]
oracle_text = b58(oracle) if any(oracle) else "(미설정)"
cap = struct.unpack("<Q", d[98:106])[0]
digest = hashlib.sha256(d).hexdigest()[:16]
print(f"    출금 한도: {cap:,}")
print(f"    가격 오라클: {oracle_text}")
print(f"    설정 해시: {digest}…")
'
}

# --- preparation (fees and rent from the dev wallet) ---------------------------
for n in state_u nonce_u nonce_g attacker_oracle; do
  solana-keygen new --no-bip39-passphrase --silent -o "$OUT/$n.json" >/dev/null
done
STATE_U=$(solana-keygen pubkey "$OUT/state_u.json")
EVIL_ORACLE=$(solana-keygen pubkey "$OUT/attacker_oracle.json")
for who in "$ADMIN" "$(solana-keygen pubkey "$GUARDIAN_KP")"; do
  bal=$(solana -u "$RPC" balance "$who" | awk '{print $1}')
  python3 -c "import sys; sys.exit(0 if float('$bal') >= 0.05 else 1)" \
    || sol transfer --allow-unfunded-recipient "$who" 0.1 >/dev/null
done
"$GF" config demo-init "$RPC" "$TARGET" "$OUT/state_u.json" "$ADMIN_KP" >"$OUT/init-u.log"
for _ in $(seq 60); do sol account "$STATE_U" --commitment finalized >/dev/null 2>&1 && break; sleep 2; done
"$GF" config demo-set "$RPC" "$TARGET" "$STATE_U" "$ADMIN_KP" withdraw-cap 10 >"$OUT/set-u.log"
for s in u g; do
  sol create-nonce-account "$OUT/nonce_$s.json" 0.0015 --nonce-authority "$ADMIN" >/dev/null
done
gfc status >"$OUT/guard-status-before.log"
grep -q '^released=false$' "$OUT/guard-status-before.log"
DELAY=$(sed -n 's/^delay_slots=//p' "$OUT/guard-status-before.log")

# --- the demo ------------------------------------------------------------------
clear 2>/dev/null || true
line
say "TRUSTKIT  |  DRIFT 공격 패턴 재현  |  SOLANA DEVNET"
say "대상: 프로젝트의 참조 DeFi 프로그램 (실서비스 아님) · 같은 관리자 키, 설정 계정 2개"
say "  A) 보호 없음 (타임락 0, Drift 당시 구조): $STATE_U"
say "  B) Guardian Kit 적용 (가드 $GUARD, 지연 ${DELAY}슬롯): $STATE_G"
say "  관리자 키: $ADMIN"
say "  공격자 오라클: $EVIL_ORACLE"
line

say ""
say "[0] 참고 — 실제 Drift 프로그램 (읽기 전용, 명령 전송 없음)"
solana -u "$RPC" program show "$DRIFT_PROGRAM" >"$OUT/drift-program.log"
say "    프로그램: $DRIFT_PROGRAM"
say "    업그레이드 권한: $(sed -n 's/^Authority: //p' "$OUT/drift-program.log") (단일 권한자)"
say "    → 이 데모는 Drift에 아무 명령도 보내지 않습니다. 같은 '관리 권한' 구조를"
say "      저희 참조 프로그램에 만들어 공격 순서만 재현합니다."

say ""
say "[1] 사전 — 공격자가 관리자 서명을 durable nonce 거래로 받아 둠"
say "    내용: 가격 오라클 → 공격자 오라클, 출금 한도 → 최대값 (체인에 아직 안 보냄)"
"$PRESIGN" presign "$RPC" "$TARGET" "$STATE_U" "$ADMIN_KP" "$(solana-keygen pubkey "$OUT/nonce_u.json")" \
  "$EVIL_ORACLE" "$MAX_CAP" "$OUT/presigned-A.b64" >"$OUT/presign-A.log"
"$PRESIGN" presign "$RPC" "$TARGET" "$STATE_G" "$ADMIN_KP" "$(solana-keygen pubkey "$OUT/nonce_g.json")" \
  "$EVIL_ORACLE" "$MAX_CAP" "$OUT/presigned-B.b64" >"$OUT/presign-B.log"
SIGNED=$(sed -n 's/^signed_slot=//p' "$OUT/presign-A.log")
say "    서명 시점 슬롯: $SIGNED"

say ""
say "[2] 보관 — ${HOLD_SLOTS}슬롯 대기 (일반 blockhash 거래였다면 이미 만료)"
wait_slot $((SIGNED + HOLD_SLOTS))
say "    현재 슬롯: $(slot) · durable nonce 거래는 여전히 유효"

say ""
line
say "[A] 보호 없는 설정 — 보관해 둔 거래 실행"
say "  실행 전:"; show_state "$STATE_U"
"$PRESIGN" submit "$RPC" "$OUT/presigned-A.b64" >"$OUT/submit-A.log" 2>&1 \
  || { say "  (예상과 달리 실패)"; cat "$OUT/submit-A.log"; exit 1; }
say "  → 거래 성공:"; tx "$(sed -n 's/^submitted=//p' "$OUT/submit-A.log")"
say "  실행 후:"; show_state "$STATE_U"
say "  결과: 타임락 0 → 위험한 설정 즉시 반영. 다음 단계가 자산 유출."

say ""
line
say "[B] Guardian Kit 적용 설정 — 같은 공격 순서"
mkfifo "$OUT/feed"
GUARDIAN_REPLAY_LOG_PATH="$OUT/cancel-replay.jsonl" GUARDIAN_ACTION_LOG_PATH="$OUT/action-replay.jsonl" \
  "$WORKER" "$FIXTURE/policy.json" <"$OUT/feed" >"$OUT/worker.log" 2>&1 &
WORKER_PID=$!
exec 3>"$OUT/feed"
sleep 5
kill -0 "$WORKER_PID" || { echo "guardian worker exited"; tail "$OUT/worker.log"; exit 1; }
say "  실행 전:"; show_state "$STATE_G"

say ""
say "[B-1] 보관해 둔 관리자 서명 거래 실행 (실패해도 체인에 기록되도록 전송)"
if "$PRESIGN" submit "$RPC" "$OUT/presigned-B.b64" --skip-preflight >"$OUT/submit-B.log" 2>&1; then
  say "  (예상과 달리 성공)"; exit 1
fi
say "  → 거부: 관리 권한이 가드 PDA에 있어 관리자 키만으로는 변경 불가"
FAILED=$(sed -n 's/^failed_signature=//p' "$OUT/submit-B.log")
[ -n "$FAILED" ] && tx "$FAILED"

say ""
say "[B-2] 탈취한 관리자 키로 가드에 같은 변경을 '제안' (운영팀 2/3 승인 없음)"
ID1=$(gfc status | sed -n 's/^next_id=//p')
gfc propose withdraw-cap "$MAX_CAP" >"$OUT/propose-1.log"
say "  제안 #$ID1 Devnet 포함"
for _ in $(seq 75); do
  gfc status "$ID1" >"$OUT/status-1.log" 2>/dev/null || true
  grep -q '^status=1$' "$OUT/status-1.log" && break
  sleep 2
done
grep -q '^status=1$' "$OUT/status-1.log" || { say "  취소 기록 없음"; exit 1; }
CASE_ID=; CANCEL_SIG=
read -r CASE_ID CANCEL_SIG < <(python3 - "$OUT/worker.log" "$ID1" <<'PY'

import json, sys
for line in open(sys.argv[1], errors="replace"):
    try: item = json.loads(line)
    except json.JSONDecodeError: continue
    if item.get("kind") == "guardian_case" and item.get("proposal_id") == int(sys.argv[2]) \
       and item.get("action") == "cancel":
        print(item["case_id"], item["evidence"]["signature"]); break
PY
) || true
say "  → Guardian이 ETA 전에 취소 (status=CANCELLED):"
[ -n "$CANCEL_SIG" ] && tx "$CANCEL_SIG"

if [ "$ALERTS" = 1 ] && [ -n "$CASE_ID" ]; then
  say ""
  say "[B-2a] Discord 방어 알림 전송 — 확인 응답을 받을 때까지 재시도"
  python3 - "$DEMO_ROOT" "$CASES" "$OUT/cases.sqlite" "$GENESIS" "$CASE_ID" \
           "$CANCEL_SIG" "$OUT/worker.log" "$RPC" >"$OUT/alert.log" 2>&1 <<'PY'
import subprocess, sys
demo, cases, db, genesis, case_id, signature, log, rpc = sys.argv[1:9]
sys.path.insert(0, demo)
from demo_alerts import wait_for_initial_alert

def case(*args):
    subprocess.run([sys.executable, cases, "--db", db, *args], check=True, timeout=150)

case("sync", "--log", log, "--rpc-url", rpc)
case("reinspect", "--rpc-url", rpc, "--once")
wait_for_initial_alert(db, genesis, case_id, signature,
                       lambda: case("deliver", "--discord", "--once"))
print("delivered")
PY
  if grep -q '^delivered$' "$OUT/alert.log"; then
    say "  → Discord 1차 방어 알림 전송 확인 (case $CASE_ID)"
    ALERT_OK=1
  else
    say "  → Discord 전송 실패: $(tail -1 "$OUT/alert.log")"
    ALERT_OK=0
  fi
  # Optional second message. A model or transport failure never changes the
  # on-chain defense verdict above.
  if [ "$ALERT_OK" = 1 ] && [ -n "${OPENROUTER_API_KEY:-}${LLM_API_KEY:-}" ]; then
    IMPACT=$(python3 - "$DEMO_ROOT" "$LLM" "$OUT/cases.sqlite" "$CASE_ID" \
                      "$FIXTURE/policy.json" "$RPC" 2>>"$OUT/llm.log" <<'PY'
import json, subprocess, sys
demo, llm, db, case_id, policy, rpc = sys.argv[1:7]
sys.path.insert(0, demo)
from demo_alerts import try_llm_followup

def route(*extra):
    out = subprocess.run([sys.executable, llm, "--db", db, "--case-id", case_id,
                          "--policy", policy, "--rpc-url", rpc, *extra],
                         text=True, capture_output=True, timeout=150)
    if out.returncode:
        raise RuntimeError(out.stderr[-200:])
    return json.loads(out.stdout.strip().splitlines()[-1])

followup = try_llm_followup(lambda: route("--dry-run"), lambda: route("--notify-discord"))
print(followup["result"]["verdict"]["impact_assessment"]
      if followup["status"] == "delivered" else "")
PY
    ) || IMPACT=
    if [ -n "$IMPACT" ]; then
      say "  → Discord 2차 LLM 사후 분석 전송: 잠재 영향 $IMPACT"
    else
      say "  → LLM 사후 분석 보류 · 온체인 방어 결과에는 영향 없음"
    fi
  fi
fi

say ""
say "[B-3] 감시자가 꺼져 있어도? — Guardian 워커 중단 후 다시 제안"
kill "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true; WORKER_PID=
ID2=$(gfc status | sed -n 's/^next_id=//p')
gfc propose oracle "$EVIL_ORACLE" >"$OUT/propose-2.log"
gfc status "$ID2" >"$OUT/status-2.log"
ETA=$(sed -n 's/^eta_slot=//p' "$OUT/status-2.log")
say "  제안 #$ID2 포함 · 아무도 취소하지 않음 · ETA 슬롯 $ETA 까지 대기 (약 $(( (ETA - $(slot)) * 4 / 10 ))초)"
wait_slot $((ETA + 2))
if gfc execute "$ID2" >"$OUT/execute-2.log" 2>&1; then
  say "  (예상과 달리 실행 성공)"; exit 1
fi
gfc status "$ID2" >"$OUT/status-2b.log"
say "  → ETA가 지나도 실행 거부: 온체인 guardian Ack 없음 (ack_expiry_slot=$(sed -n 's/^ack_expiry_slot=//p' "$OUT/status-2b.log"))"
say "    가드 프로그램 로그: $(grep -o 'gf-config-guard: [^"]*' "$OUT/execute-2.log" | head -1)"

say ""
say "  실행 후:"; show_state "$STATE_G"
line
say "결과"
say "  A) 보호 없음    : 미리 받은 서명 1건으로 오라클·출금 한도 즉시 변경"
say "  B) Guardian Kit : 같은 서명 거부, 제안 취소, 감시자가 꺼져도 Ack 없이는 실행 불가"
[ "${ALERT_OK:-0}" = 1 ] && say "  방어 즉시 Discord 알림 전송 확인 (case $CASE_ID)"
say "  Drift 실제 프로그램: 읽기만 함 · 보낸 명령 0건"
say "  한계: 가드에 위임한 권한만 보호. 운영팀 2/3가 직접 승인한 값은 승인 범위·만료 안에서 통과."
line

# tidy: veto the still-pending demo proposal and reclaim the nonce rent
gfc veto "$ID2" >"$OUT/cleanup-veto.log" 2>&1 || true
for s in u g; do
  solana -u "$RPC" -k "$PAYER" withdraw-from-nonce-account "$OUT/nonce_$s.json" \
    "$(solana-keygen pubkey "$PAYER")" 0.0015 --nonce-authority "$ADMIN_KP" >/dev/null 2>&1 || true
done
python3 - "$OUT" "$STATE_U" "$STATE_G" "$GUARD" "$ID1" "$ID2" "${CANCEL_SIG:-}" "${FAILED:-}" \
         "${ALERT_OK:-0}" "$DRIFT_PROGRAM" <<'PY'
import json, pathlib, sys
out, su, sg, guard, id1, id2, cancel, failed, alert, drift = sys.argv[1:]
sub = pathlib.Path(out, "submit-A.log").read_text()
report = {"network": "solana-devnet", "fixture": "controlled DeFi example program",
          "drift_program_read_only": drift, "drift_instructions_sent": 0,
          "unguarded_state": su, "guarded_state": sg, "guard": guard,
          "unguarded_presigned_tx": next((l.split("=",1)[1] for l in sub.splitlines() if l.startswith("submitted=")), None),
          "guarded_presigned_failed_tx": failed or None,
          "cancelled_proposal": int(id1), "guardian_cancel_tx": cancel or None,
          "discord_alert_delivered": alert == "1",
          "worker_off_proposal": int(id2), "worker_off_execute_rejected": True, "passed": True}
pathlib.Path(out, "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
PY
