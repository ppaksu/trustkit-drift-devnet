# TRUSTKIT — Drift attack pattern, replayed on Solana Devnet

The April 2026 Drift incident drained $295.7M without a single invalid
signature. Admin signatures were collected in advance as durable-nonce
transactions, they never expired, the security council timelock was zero, and
the moment the transactions landed the admin settings changed.

This repository replays that sequence on Solana Devnet and asks one question:
**does anything stop it if the signature is valid?**

The attack runs twice against two settings accounts that share one admin key:

- **A — unguarded.** Zero timelock, the shape Drift had at the time.
- **B — guarded.** Admin authority delegated to TRUSTKIT's config guard.

## What it does NOT touch

The demo sends **zero instructions** to Drift's own program. It reads
`dRiftyHA39MWEi3m9aunc5MzRF1JYuBsbn6VPcn33UH` once, read-only, to show that its
upgrade authority is a single key — the authority class the guard is built to
protect — and then replays the attack sequence against *our own* reference DeFi
program. No third-party protocol and no real funds are involved. Every run
records `drift_instructions_sent: 0` in its report.

## Verified run — 2026-12-09

Every link is a real Devnet transaction.

| Step | Result | Evidence |
| --- | --- | --- |
| A, pre-signed transaction submitted after expiry | Succeeds instantly. Withdrawal cap → `u64::MAX`, oracle → attacker | [tx](https://explorer.solana.com/tx/2gkPhUyBHK6VAsci5SXjhheVmBF96tXe3oiRnheN2ozofqwCUAAtSWKFS7zAjzpbHwtK9LtuzDthG1iYXikHx318?cluster=devnet) |
| B-1, the same signature | Rejected: `MissingRequiredSignature` | [failed tx](https://explorer.solana.com/tx/5z6pb9f2zUVhCAraTMeAWMqdTpgr4o8rTb3MjKD6AsqqGFiy4nuYq9c4N5njLHwn4EdB23ZZ7k4mmhiwtXa2Jvhg?cluster=devnet) |
| B-2, stolen key proposes the same change | Guardian cancels it before ETA | [cancel tx](https://explorer.solana.com/tx/2ApH9qUQASNdbFspRPhc6DJGPevqbiayppWyShLuqUjUTjKeRBizpSDhWmokByPiNyNsrsNPzW2LhMuSAXLsPVWW?cluster=devnet) |
| B-2a | Discord defense alert, then an LLM follow-up (impact: CRITICAL) | delivery receipt in the run's SQLite outbox |
| B-3, **guardian worker killed**, proposal reaches ETA | Execute still rejected: `gf-config-guard: delay or Ack window`, `ack_expiry_slot=0` | program log in `execute-2.log` |

Addresses from that run: guard `MbGawDg95S17iri2UF97DgvqEJA4bFYvuWRjKMxZPZK`,
guarded state `E57n8bNc6fRfBPrCeAPK5XRpMLVZ924AdApB3a9b4Z1Z`, unguarded state
`95rZKqC5SUJLfZ1B4AobPH85NAm7mjgbFdb9sbjHvLDE`.

B-3 is the point of the whole demo. The watcher was not running, nobody
cancelled, the delay had passed — and the chain still refused, because the
guard requires an on-chain Ack that only the guardian can give. A defense that
depends on a bot being alive is not the same thing.

## Verify it yourself, without trusting this demo

`verify_guarded_state.py` reads Devnet over plain JSON-RPC. It does not use the
demo's CLI, logs or reports, so it cannot inherit a mistake from them.

```bash
python3 verify_guarded_state.py \
  MbGawDg95S17iri2UF97DgvqEJA4bFYvuWRjKMxZPZK \
  5n6uhgqxdB2YNjASKVgbfexXBeRmzhcmX86yKgt4saF3 \
  E57n8bNc6fRfBPrCeAPK5XRpMLVZ924AdApB3a9b4Z1Z
```

It prints four things: the account's owning program, who the admin authority
is, the current settings, and **every transaction that ever touched the
account**. On the guarded account that history is the proof — the last
*successful* write is older than every demo run, and each replayed attack
appears as a failure.

As checked on 2026-12-09 (9 transactions in the account's entire history):

- admin authority is `EUrcbuKsp1FSyKjqqyNu5sorU7gK9tDXSE3bouch3JYK`, which is
  the guard's PDA for seeds `["op-authority", state]` at bump 253. A PDA has no
  private key, so holding the admin key is not enough to write.
- last successful write: slot 530747979 — before the first demo run.
- 3 failures at slots 531344908, 531348449, 531350316, all
  `MissingRequiredSignature`: the three replayed attacks.
- settings unchanged: cap 11, oracle unset, data hash `f98f7d1515ae3eb0…`.

## Running the demo

It needs the TRUSTKIT programs and a private Devnet fixture, so it does not run
from a fresh clone:

- [`guardian-kit`](https://github.com/ppaksu/guardian-kit) checked out beside
  this directory, or `GUARDIAN_KIT_DIR` pointing at it. The script builds `gf`,
  `guardian-feed-worker` and the `drift_presign` example from it.
- A Devnet config-guard fixture directory (`GUARDIAN_DEFI_FIXTURE_DIR`) holding
  `.gf-config.json`, `policy.json` and the operator keys. It contains keypairs
  and is deliberately not published.
- A funded Devnet payer keypair (`DRIFT_DEMO_PAYER`). One run costs about
  0.2 SOL in fees and rent.
- Optional: `GUARDIAN_DISCORD_WEBHOOK_URL` and an LLM key in a private `.env`
  (`GUARDIAN_DEMO_ENV_FILE`) for the alert steps. Without the webhook the demo
  still runs and says so.

```bash
./drift-demo-devnet.sh
```

About 5 minutes, most of it waiting: 200 slots of holding the signature, then
the proposal ETA. Each run writes a private `results/` directory with the
transaction logs, the alert outbox and a `report.json`; those are untracked.

The script cleans up after itself — it vetoes the proposal it left pending and
reclaims the nonce-account rent.

## Limits, stated plainly

- Devnet, against our own reference program. The attack *sequence* is Drift's;
  the program is not.
- Only authority that has been delegated to the guard is protected.
- If two of three operators sign off on a dangerous value themselves, it passes
  — inside the approved envelope and before the approval expires (at most 3,600
  slots). What this stops is a stolen key, a pre-signed transaction, and a
  watcher that is switched off.
