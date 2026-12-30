# Running a TCC node — community guide (chain 91338)

Two roles, in order. **Everyone starts as a follower.** A follower carries no risk:
it verifies every block, serves your own RPC, and cannot be slashed because it never
signs anything. Only once that has run cleanly for a week does becoming a validator
make sense.

> This is the **live** chain. It carries real TCC and real NFTs. A validator that
> misbehaves loses money permanently — read *Three rules that end a validator* before
> you stake anything.

---

## 0. What you need

| | Minimum | Notes |
|---|---|---|
| OS | Linux x86_64 | the binary is static (musl) — no runtime deps. **On Windows, see below.** |
| CPU | 4 cores | steady state is a fraction of ONE core — measured 6.4% and 13.9% on the two validators. The cores are headroom for state-sync and catch-up, not for running. **On 4 cores set `TCC_MAX_BACKGROUND_JOBS=2`** — see below. 6 cores is the comfortable number for a validator |
| RAM | 8 GB | steady state is ~1 GB per node; the margin absorbs sync bursts and leaves room for the OS |
| Disk | 100 GB SSD, growing | grows ~240 MB/day (measured across three nodes) ⇒ roughly fourteen months; SSD matters, spinning disks fall behind |
| Network | outbound internet; inbound `42600/tcp` **recommended, not required** | a node behind home NAT that can only dial out works, validators included (tested on testnet: a home-NAT validator signed 363 of 364 blocks). Opening the port gives you more peers and lets others sync from you |
| Uptime | 24/7 | a validator that is down gets jailed |

---

### Why the core count is about catch-up, not about running

A node at rest barely registers: measured across the two validators on this chain, the
process averages **6.4%** and **13.9% of a single core**. If steady state were all that
mattered, two cores would do.

The headroom is for the one moment it matters — **state-sync, and replaying a backlog
after downtime**. RocksDB compacts with `max_background_jobs = 4` by default, so during
a heavy write burst compaction alone can occupy four threads, on top of the node's own
~25. That burst is precisely when you cannot afford to be slow, because a node that
cannot catch up stays behind.

So on a 4-core machine, cap compaction rather than letting it take the whole box:

```bash
# in the systemd unit, or the environment the node runs in
Environment=TCC_MAX_BACKGROUND_JOBS=2
```

That trades a slower sync for a machine that stays responsive during one. A **follower**
on 4 cores with that setting is fine. For a **validator**, prefer 6: missing your slot
because compaction was busy is a real cost, and the extra cores are cheap next to it.

---

### Windows: run it under WSL2

**There is no native Windows build, and adding one would ship you a worse node.**
Three things the node depends on do not exist on Windows: it registers jemalloc as its
global allocator (the crate has no MSVC support, and running on an untested allocator
is what caused weeks of unexplained memory growth here before it was found), it reports
liveness to a systemd watchdog over a Unix socket so a hung node gets restarted, and it
creates its private key with `0600` permissions. A Windows port would silently drop all
three — on a validator, that is the part that costs money.

WSL2 is not a workaround for that. It runs the **same musl binary** with the same
allocator and the same systemd unit, so nothing above is lost.

```powershell
# in PowerShell as Administrator
wsl --install -d Ubuntu
```

Then, inside Ubuntu, enable systemd — the unit in this repo needs it, and WSL does not
turn it on by default:

```bash
sudo tee /etc/wsl.conf >/dev/null <<'EOF'
[boot]
systemd=true
EOF
```

Run `wsl --shutdown` in PowerShell, reopen Ubuntu, and follow this guide from section 1
unchanged.
The installer recognises WSL: if systemd is not running it stops and prints the exact fix,
and at the end it prints the WSL-specific networking steps below.

**Four things that will bite you, in the order they usually do:**

**Keep the data on the Linux filesystem.** Put `/opt/tcc` where the install puts it and
never on `/mnt/c/...`. Windows drives are reached over a translation layer that is an
order of magnitude slower for the many small synchronous writes RocksDB makes; a node
on `/mnt/c` falls behind the chain and never catches up.

**Inbound `42600/tcp` does not reach WSL on its own.** WSL2 sits behind NAT, so peers
dialling you hit Windows and stop there. The node still works without it — it dials out
to the seeds and keeps those connections — so the steps below are recommended, not required.

*Windows 11 (22H2 or newer) — preferred:* mirrored networking gives WSL the Windows
addresses, so there is nothing to forward and nothing that breaks on reboot. In
`%USERPROFILE%\.wslconfig`:

```ini
[wsl2]
networkingMode=mirrored
```

then `wsl --shutdown`, and allow the port in PowerShell as Administrator:

```powershell
New-NetFirewallRule -DisplayName "TCC node p2p" -Direction Inbound `
      -LocalPort 42600 -Protocol TCP -Action Allow
```

If peers still cannot reach you, the Hyper-V firewall in front of WSL is blocking it as well;
allow it there too (`New-NetFirewallHyperVRule`, see Microsoft's "Mirrored mode networking"
page). Also forward 42600/tcp on your home router to this PC.

*Windows 10 / older Windows 11:* forward it, replacing the address with what
`ip -4 addr show eth0` prints inside WSL:

```powershell
netsh interface portproxy add v4tov4 listenport=42600 listenaddress=0.0.0.0 `
      connectport=42600 connectaddress=<WSL_IP>
New-NetFirewallRule -DisplayName "TCC node p2p" -Direction Inbound `
      -LocalPort 42600 -Protocol TCP -Action Allow
```

⚠ The WSL IP **changes on every reboot**, which quietly breaks the rule. Re-run it after
a restart, or script it — a node that peers cannot dial back still syncs, but contributes
nothing and, as a validator, gets jailed.

**WSL does not start at boot.** Nothing runs until a user logs in and opens it. For a
follower that is merely annoying. For a validator it is disqualifying: see *Three rules
that end a validator*. Set the Ubuntu distro to start via Task Scheduler at boot, or do
not validate from this machine.

**Sleep and Windows Update stop the node.** A PC that sleeps after 30 minutes, or that
Windows Update restarts at night, takes the node down with it — and WSL does not come back
until someone opens it (above). Set Power → Sleep to *Never* and use *Active hours* /
*Pause updates* so restarts happen when you choose.

**The disk lives on `C:`.** WSL keeps Ubuntu's disk as a growing file on `C:`; the installer
wants 100 GB free *inside* WSL, so `C:` needs that much free too.

**Give it memory explicitly.** WSL2 claims up to half the host RAM and returns it
reluctantly. In `%USERPROFILE%\.wslconfig`:

```ini
[wsl2]
memory=8GB
swap=2GB
```

**Our recommendation:** WSL2 is a reasonable way to run a **follower** and to learn the
chain. For a **validator**, the uptime requirement is 24/7 and the two failure modes
above — reboot loses the port forward, login gates the whole VM — are exactly the ones
that get a validator jailed. Use a Linux VPS for that.

---

## 1. Install

**The quick way** — the installer does sections 1–3 for you (follower only):

```bash
curl -fsSL https://github.com/tccnetwork/node-releases/releases/latest/download/install-node.sh -o install-node.sh
less install-node.sh            # read it — it runs as root
sudo bash install-node.sh
```

It checks the binary's **checksum and signature**, creates user `tcc`, generates the
node key on this machine, writes `/opt/tcc/node.toml`, installs the service and starts
it. For a later release: `sudo bash install-node.sh --upgrade` — same key, same data,
and it rolls itself back if the new binary does not stay up.

**By hand:**

```bash
# 1. binary, checksum and signature
curl -LO https://github.com/tccnetwork/node-releases/releases/latest/download/tcc-node4
curl -LO https://github.com/tccnetwork/node-releases/releases/latest/download/tcc-node4.sha256
curl -LO https://github.com/tccnetwork/node-releases/releases/latest/download/tcc-node4.sig
sha256sum -c tcc-node4.sha256          # MUST print: tcc-node4: OK
echo 'tcc-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBj7uWF/FGm3ER/zqnyj7/4aiyOTiH49xA5HGF6SsP1q' > allowed_signers
ssh-keygen -Y verify -f allowed_signers -I tcc-release -n tcc-release -s tcc-node4.sig < tcc-node4
                                       # MUST print: Good "tcc-release" signature …
sudo install -m755 tcc-node4 /opt/tcc/tcc-node4

# 2. an unprivileged user for it
sudo useradd -r -s /usr/sbin/nologin -d /opt/tcc tcc || true
sudo mkdir -p /opt/tcc/data && sudo chown -R tcc:tcc /opt/tcc
```

Never skip either check. The checksum sits next to the binary, so on its own it only
proves the download was not damaged — anyone who could replace the binary could replace
the checksum too. The **signature** is made with a key that never touches GitHub, so it
proves the TCC maintainers built this file. The same signing key is published at
<https://pitoall.com/node-signing-key.txt> (fingerprint
`SHA256:l3QdfjiUGyd7asfujDnO6FMVagBlPS4sym/dxdts6uw`) — compare them; if they differ, stop.

---

## 2. Generate the node key

The node needs its own key to sign blocks. Generate it **on the server**, and never
copy it anywhere else.

```bash
# Sanity check: a static binary either runs on your kernel or it does not. With no
# arguments it prints its usage — that is the check. (There is no --version flag.)
/opt/tcc/tcc-node4

tcc-keygen node-key-seed --staking-seed "<a long random phrase you keep secret>"
```

It prints:

```
# put this in the node config, [node] section:
key_seed = "3f41…"   # SECRET
# it derives staking address 8a57… — must equal the REGISTERED one
```

**Why a dedicated command exists.** There are two different seed derivations in this
system — raw hex bytes for `key_seed`, and a blake3 KDF over a *string* for wallet
seeds. Deriving the node key the wrong way produces a node that signs with a public
key nobody registered: no error, no warning, and **the chain stops**. That happened at
height 22975. Use `tcc-keygen node-key-seed` and nothing else.

---

## 3. Run as a follower

`/opt/tcc/node.toml`:

```toml
chain_id            = 91338
block_interval_secs = 10
transport           = "libp2p"

# Bootstrap: state-sync from a public snapshot server instead of replaying
# 50k+ blocks from genesis. With this set you do NOT need a genesis file.
snapshot_peer         = "109.123.234.223:43700"
state_sync_lag_blocks = 1000

# Weak-subjectivity anchor — see "The anchor is not optional" below. Verify it
# from two independent sources before trusting it.
[checkpoint]
height     = 1340000
block_hash = "8afebb8db222e62b8bb2cd20e0e1eb22176627867430b8c2febe9a8197f4538f"

[node]
key_seed  = "PASTE_FROM_STEP_2"      # SECRET — never share, never reuse
data_dir  = "/opt/tcc/data"
listen    = "0.0.0.0:42600"          # open it inbound if you can (recommended, not required)
rpc       = "127.0.0.1:43600"        # LOOPBACK ONLY — see the security note
# Seeds are deliberately NOT validators. See "Why the seeds are not validators".
peers = [
  "46.250.231.130:42604",
  "109.123.234.223:42601",
]
```

**Rule activation heights are built into the binary** for chain 91338 (from v4.2.0):
locked voting 452,300 · contract rules 515,000 · state budget and node APY 574,000 · net
state budget 628,000 · intrusion response 808,200. Do not set those keys yourself — a node
with a different value applies different rules and forks off. Before v4.2.0 the template
had none of them, and every node built from it stopped at 515,000.

### The anchor is not optional

Notice what the config does NOT say: "trust whatever answers snapshot_peer". Without
an anchor a fresh node believes whatever chain that peer hands it, and the node tells
you so on first boot:

```
[fast-sync] ⚠ TRUST-ON-FIRST-USE: … NO weak-subjectivity checkpoint set —
            a hostile peer could feed a fake chain
```

The `[checkpoint]` block in the template is a `(height, block_hash)` you obtained
through a **different channel** than the peer serving the data — this repository. The
node refuses any snapshot whose block at that height does not hash to that value, so
a lying peer is caught rather than believed:

```
[fast-sync] from peer … → anchor height N == checkpoint; anchor hash will be VERIFIED
[boot-check] height=N state_root=88e9e4e2a13e anchor_block_state_root=88e9e4e2a13e match=true
```

*(captured from a real install; `N` was the anchor shipped at the time.)*

**Do not take our word for the anchor either.** Ask two independent sources and see
that they agree before you trust the value in the template:

```bash
printf 'blockhash 1340000\n' | nc 109.123.234.223 43700
curl -s -X POST https://rpc2.pitoall.com/rpc -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tcc_getBlockByHeight","params":[1340000]}'
```

An old anchor is still a real anchor — safety does not decay. What decays is your
patience: the node syncs state to exactly the anchor height and then **replays every
block after it**, measured at **~256 blocks/minute** on a small VPS. So:

| Anchor age | Blocks to replay | Catch-up |
|---|---|---|
| same day | ~5,000 | ~20 min |
| 1 week | ~60,000 | ~4 h |
| 1 month | ~260,000 | ~17 h |

That is the only cost of a stale anchor, and it is why the value here is refreshed —
not because an old one is unsafe. If yours is far behind, take a newer one from this
repo (and verify it) rather than waiting.

Install the service unit from `deploy/tcc-node.service`, then:

```bash
sudo systemctl daemon-reload && sudo systemctl enable --now tcc-node
journalctl -u tcc-node -f
```

You are healthy when your height tracks the public RPC:

```bash
printf 'finality\n' | nc -w3 127.0.0.1 43600
curl -s -X POST https://rpc2.pitoall.com/rpc -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tcc_getChainTip","params":[]}'
```

A gap of 1–2 blocks is normal. A gap that grows is not — see *Troubleshooting*.

### Dashboard and status check

The installer also sets up two tools:

- **`sudo tcc-node-status`**: a one-screen check in the terminal (running? in sync?
  peers, memory, disk, version, errors in the last hour). `--watch` refreshes every 10 s.
- **The dashboard**: a web page with your node's status and uptime record, your node
  rewards 2027 (status, streak, earned and paid, KYC-priority progress), **automatic daily
  mining** (Mining tab: sign in with your TCC account once and the dashboard presses MINT each
  time the 24-hour session ends, only while the dashboard and the node are running, in sync and
  connected; the password is never stored, only the sign-in token, readable by the node user),
  the rules of TCC validation, and the validator application form. It listens on **127.0.0.1:8090
  only**, because the node RPC behind it has no login. Open it:
  - on the server itself, or in Windows with WSL2: <http://localhost:8090>
  - from your computer to a VPS: run `ssh -L 8090:127.0.0.1:8090 <user>@<server-ip>`,
    keep that window open, then browse <http://localhost:8090>.

  **Never open port 8090 to the internet.** The dashboard never asks for a private key or
  recovery phrase; anyone who asks for yours is not TCC.

The dashboard records uptime every minute from the day it is installed. TCC reads that
record (it is included in the application) before admitting a validator, so install
early and keep the node running.

---

### Why the seeds are not validators

`snapshot_peer` and `peers` above point at machines that **sign nothing**. That is
deliberate, and it is the result of an outage rather than a preference.

A new node bootstraps by pulling a full state dump from whoever it is pointed at. On
2026-08-28 a single operator doing exactly that took the validator serving them from
0.9 GB to 8.2 GB, left the host with 823 MB of 12 GB free, stalled its consensus loop
for 79 seconds and wedged the chain at `votes=1` — the faucet went down with it. The
config shipped at the time named all three validators, so the guide itself was the
cause.

Onboarding cost now lands on nodes that cannot take the chain down. It also stops
publishing the validators' addresses to everyone who reads this file, which was never
a good idea on its own.

If you operate a node worth seeding from, tell us and it gets added here. More
non-validator seeds is strictly better; more validator seeds is not.

---
### Why the RPC must stay on loopback

The node's line RPC has **no authentication** and sheds connections past a fixed cap.
Exposing it to the internet gives strangers a control channel and, once the cap is
hit, your own node stops answering — which looks exactly like "the chain stopped".
If you want a public RPC, put the gateway in front of it, not the node.

---

## 4. Becoming a validator

Do this only after a week of clean follower operation.

### The four roles — this is the part worth understanding

A stake is not one wallet. It is four distinct things, and keeping them apart is what
makes a hacked server survivable:

| Role | What it is | Where it lives | What it can do |
|---|---|---|---|
| **owner** | a real wallet (cold) | **never on the server** | the ONLY key that may unbond, change payout, or rotate the consensus key |
| **consensus** | `key_seed` in `node.toml` | hot, on the node, 24/7 | signs blocks and votes — **cannot move a single coin** |
| **payout** | a wallet you choose | anywhere (cold recommended) | rewards land here, fixed on-chain |
| **staking address** | the vault | on-chain only | **has no private key**; it just holds the stake balance |

If your server is compromised, the attacker gets the consensus key — with which they
can sign blocks and nothing else. Your owner key, still cold, then rotates that key
out with `StakeRotateConsensusKey` and the attacker is locked out. Your stake and your
income were never reachable.

**This is why the old single-key registration (`StakeRegister`, 0x10) is not accepted
for community validators.** In that model the key that can withdraw your stake has to
sit hot on the box 24/7, and there is no rotation path: one compromised server and
everything is gone at once.

### What to send the network operators

The dashboard's **Become a validator** tab fills all of this in for you, adds your
uptime record, and produces the file to send.

1. **owner address** — the cold wallet that will sign the registration
2. **payout address** — where rewards land (may equal owner)
3. **consensus public key** — printed by step 2; **send the PUBKEY, never the seed**
4. **node name** and the **public IP** your node listens on

You do *not* pick the staking address from anyone — it is simply a fresh address you
name as the vault.

### Registering

Built by the gateway, signed by your **cold owner key** (never on the server):

```
tcc_buildUnsignedStakeRegister(
  owner,                # cold wallet
  staking_address,      # the vault (fresh, unused address)
  self_stake_wei,       # your self-bond
  commission_bps,       # 0..10000  (500 = 5%)
  consensus_pubkey_hex, # from step 2
  payout                # reward destination
)
```

This produces a `StakeRegisterV2` (0x16) — the three-key form.

### Then, in order

```bash
# 1. tell the node which stake it acts for
#    [node] staking_address = "<the vault address>"
sudo systemctl restart tcc-node

# 2. VERIFY BEFORE YOU TRUST IT — this is not optional
printf 'keycheck\n' | nc -w3 127.0.0.1 43600
```

`keycheck` answers whether the key on this box is the key the chain expects for that
stake. If it does not pass, **stop and fix it before the node is scheduled to
produce** — a validator signing under an unregistered key is how the chain halted at
22975.

Validators are admitted **one at a time, across epoch boundaries**, and the set is
rate-limited to 2 joins per epoch. Changing the validator set at an epoch boundary is
what deadlocked this chain on 2026-07-29; the limit is deliberate. Expect to wait.

---

## 5. Three rules that end a validator

**1. Never copy another node's `data/` directory.**
It carries that node's *pending double-sign accusations*. On 2026-07-30 a freshly
seeded node re-submitted a day-old accusation, an honest validator was slashed,
95,921 TCC were burned, the address was tombstoned forever, and the live set dropped
from 2 to 1. Always sync from scratch — that is what `snapshot_peer` is for.

**2. Never run two processes with the same key.**
Two instances signing at the same height is equivocation. The penalty is a
**permanent tombstone**: the stake is burned and that address can never validate
again, ever. There is no appeal and no recovery. This includes "just testing the new
server while the old one is still up".

**3. Never expose the node RPC.**
See §3.

---

## 6. Troubleshooting

**Height stopped advancing, RPC stopped answering.**
Gossip only pushes *new* blocks — nothing backfills a gap. A node that misses a
stretch of blocks rejects every tip block afterwards (it cannot know a future epoch's
validator set) and stays stuck. The service unit ships with a watchdog that detects
exactly this and restarts the node, whose boot path then state-syncs the gap away. If
you see `WITHHOLDING ping` followed by a restart in the log, that is the system
working, not failing.

**`[reject] proposer not in the validator set for its epoch`**
Almost always a symptom of *your node being behind*, not an error on the network. Ask
a healthy node for its height first: if the network is advancing, you are the one
stuck.

**`⛔ this genesis has ZERO validators`**
Your node started its own empty one-node chain and can never join. `snapshot_peer` was
unreachable or unset. Fix it, then wipe **both** `data/` and its sibling
`data.lastsign` before retrying.

**Jailed for downtime.**
Restart, catch up, and the owner key re-activates the stake. Downtime jail burns
self-stake only; delegations are untouched.

---

**`no stored snapshot at checkpoint height` or `peer does not support headers`**
Your `snapshot_peer` is old. It must be `109.123.234.223:43700` — the public fast-sync
gate, which answers only the read-only commands a new node needs. `sudo bash
install-node.sh --upgrade` fixes the line for you.

**Stopped at 515,000 / 574,000 / 628,000 / 808,200 with a state-root mismatch.**
You are on a release older than v4.2.0. Upgrade, then wipe `data/` and `data.lastsign`
and let it re-sync from the anchor.

---

## 7. Leaving cleanly

Deactivate with the owner key, wait out the unbonding period, then withdraw. Tell the
operators first: a validator vanishing without notice shrinks the active set, and a
set that gets too small cannot safely change itself.

## Node rewards 2027

Throughout 2027 (UTC) every node that stays online earns a bonus, followers and validators alike:
0.5 TCC per fully online hour, rising to 1 TCC per hour after 7 days in a row (at most 24 TCC a day).
More than 15 minutes offline starts the streak again. Eligible: a KYC-verified TCC account, or at
least 10,000 TCC delegated from the payout wallet. One rewarded node per account, wallet and IP;
up to 500 nodes, then a waiting list. Details: https://pitoall.com/run-a-node/#rewards

Rewards are **paid automatically once a day** (shortly after 00:30 UTC, for the previous UTC day)
straight to the payout wallet — there is nothing to claim.

Not KYC-verified yet? Link the node anyway: it shows as `candidate` and its uptime is counted (no
rewards). After 5 days online in a row, email help.tcc.network@gmail.com with your payout wallet to
get your KYC reviewed first (KYC is done in the TCC Network app); once approved, the node joins the
rewards within about an hour. Plan for the long run: a node with unstable internet or power keeps
restarting its streak — rent a small VPS instead.

```bash
sudo bash install-node.sh --upgrade          # v4.3.7: dashboard Rewards + Mining tabs (http://localhost:8090)
sudo tcc-reward link 0xYOUR_PAYOUT_WALLET     # prints a code + a link: sign once with that wallet
tcc-reward status                             # streak, rate, earnings, why a heartbeat did not count
```
`tcc-reward` keeps its own key in `/var/lib/tcc-reward` (never the node's `key_seed`) and sends a
signed heartbeat every 5 minutes with the node's height and the hash of a random recent block.
