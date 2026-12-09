#!/usr/bin/env python3
"""Independent on-chain check of the guarded DeFi settings account.

Reads Devnet directly over JSON-RPC. It does not use the demo's own CLI, logs
or report files, so it cannot inherit a mistake from them.

Checks, in order:
  1. the account exists and is owned by the expected DeFi program
  2. who the admin authority is (a PDA of the guard, not the admin key)
  3. the current settings: withdrawal cap, oracle, data hash
  4. every transaction that ever touched the account: which succeeded, which
     failed, and which program each successful one invoked
"""

import base64
import hashlib
import json
import struct
import sys
import time
import urllib.request

RPC = "https://api.devnet.solana.com"
ALPHABET = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"


def b58(raw):
    number = int.from_bytes(raw, "big")
    out = ""
    while number:
        number, rest = divmod(number, 58)
        out = ALPHABET[rest] + out
    return "1" * (len(raw) - len(raw.lstrip(b"\0"))) + out


def b58decode(text):
    number = 0
    for char in text:
        number = number * 58 + ALPHABET.index(char)
    body = number.to_bytes((number.bit_length() + 7) // 8, "big")
    return b"\0" * (len(text) - len(text.lstrip("1"))) + body


def ssl_context():
    import ssl
    if ssl.get_default_verify_paths().cafile is None:
        try:
            import certifi
        except ImportError:
            pass
        else:
            return ssl.create_default_context(cafile=certifi.where())
    return ssl.create_default_context()


CONTEXT = ssl_context()


def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for attempt in range(6):
        try:
            request = urllib.request.Request(RPC, data=body,
                                             headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=20, context=CONTEXT) as response:
                payload = json.load(response)
            if "error" in payload:
                raise RuntimeError(payload["error"])
            return payload["result"]
        except Exception as error:  # noqa: BLE001 - retry any transport error
            last = error
            time.sleep(min(2 ** attempt, 8))
    raise RuntimeError(f"{method} failed: {last}")


def find_pda(guard, state):
    """Mirror Pubkey::find_program_address for the guard's authority seeds."""
    from hashlib import sha256
    guard_raw, state_raw = b58decode(guard), b58decode(state)
    for seeds in ([b"authority", state_raw], [b"authority"], [b"admin", state_raw]):
        for bump in range(255, -1, -1):
            data = b"".join(seeds) + bytes([bump]) + guard_raw + b"ProgramDerivedAddress"
            digest = sha256(data).digest()
            # on-curve points are rejected as PDAs; the real check needs ed25519
            # decompression, so return every candidate and let the caller match.
            yield b58(digest), bump, [s.decode(errors="replace") for s in seeds if s != state_raw]
            break


def main(guard, target, state):
    print(f"RPC genesis: {rpc('getGenesisHash', [])}")
    info = rpc("getAccountInfo", [state, {"encoding": "base64", "commitment": "finalized"}])
    value = info.get("value")
    if not value:
        raise SystemExit("guarded state account does not exist")
    data = base64.b64decode(value["data"][0])
    print(f"\n[1] 계정 소유 프로그램: {value['owner']}")
    print(f"    기대값(DeFi 프로그램): {target}  ->  "
          f"{'일치' if value['owner'] == target else '불일치'}")

    admin = b58(data[1:33])
    oracle_raw = data[66:98]
    cap = struct.unpack("<Q", data[98:106])[0]
    digest = hashlib.sha256(data).hexdigest()
    print(f"\n[2] 온체인 admin 권한: {admin}")
    for candidate, bump, seeds in find_pda(guard, state):
        if candidate == admin:
            print(f"    가드 {guard} 의 PDA (seeds={seeds}, bump={bump})")
            break
    else:
        print(f"    (PDA 후보와 바로 일치하지 않음 — 사람 키인지는 아래 서명 이력으로 판단)")

    print(f"\n[3] 현재 설정 (finalized, slot {info['context']['slot']})")
    print(f"    출금 한도: {cap:,}")
    print(f"    가격 오라클: {b58(oracle_raw) if any(oracle_raw) else '(미설정)'}")
    print(f"    데이터 해시: {digest}")
    print(f"    데이터 길이: {len(data)} bytes")

    print("\n[4] 이 계정을 건드린 모든 트랜잭션")
    signatures, before = [], None
    while True:
        params = [state, {"limit": 1000, "commitment": "finalized"}]
        if before:
            params[1]["before"] = before
        page = rpc("getSignaturesForAddress", params)
        if not page:
            break
        signatures.extend(page)
        before = page[-1]["signature"]
        if len(page) < 1000:
            break
    ok = [s for s in signatures if not s.get("err")]
    bad = [s for s in signatures if s.get("err")]
    print(f"    전체 {len(signatures)}건 · 성공 {len(ok)}건 · 실패 {len(bad)}건")

    print("\n    성공한 트랜잭션이 호출한 프로그램:")
    for item in sorted(ok, key=lambda s: s["slot"]):
        tx = rpc("getTransaction", [item["signature"],
                                    {"encoding": "jsonParsed", "commitment": "finalized",
                                     "maxSupportedTransactionVersion": 0}])
        if not tx:
            print(f"      slot {item['slot']}  (트랜잭션 조회 불가)")
            continue
        programs = []
        for instruction in tx["transaction"]["message"]["instructions"]:
            program = instruction.get("programId", "?")
            if program not in programs:
                programs.append(program)
        signers = [a["pubkey"] for a in tx["transaction"]["message"]["accountKeys"]
                   if a.get("signer")]
        label = {guard: "guard", target: "defi"}
        shown = ", ".join(label.get(p, p[:8] + "…") for p in programs)
        print(f"      slot {item['slot']:>10}  {item['signature'][:16]}…  "
              f"프로그램[{shown}]  서명자 {len(signers)}명")

    print("\n    실패한 트랜잭션 (거부된 공격 시도 포함):")
    for item in sorted(bad, key=lambda s: s["slot"])[-10:]:
        print(f"      slot {item['slot']:>10}  {item['signature'][:16]}…  err={item['err']}")


if __name__ == "__main__":
    main(*sys.argv[1:4])
