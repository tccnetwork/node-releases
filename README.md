# TCC node — releases and operator guide

Everything needed to run a node on **TCC chain 91338**: the binary, its checksum, a
config template, a systemd unit, and the guide.

```bash
curl -fsSL https://raw.githubusercontent.com/tccnetwork/node-releases/main/install-node.sh -o install-node.sh
less install-node.sh          # read it — it runs as root
sudo bash install-node.sh
```

It also installs `tcc-node-status` and a local dashboard (http://localhost:8090 through
an SSH tunnel; see the guide).

That installs a **follower**: it verifies every block and serves your own RPC, signs
nothing, and cannot be slashed. Becoming a validator is a separate, deliberate step.

**On Windows?** There is no native Windows build, and one would be a worse node — it
would lose the allocator, the watchdog and the key file permissions the node relies on.
Run it under WSL2 instead, which uses this same binary: see
**[Windows: run it under WSL2](GUIDE.md#windows-run-it-under-wsl2)**.

**→ [Full guide](GUIDE.md)** — read it before staking anything. Chain 91338 carries
real TCC and real NFTs, and a validator that misbehaves loses money permanently.

## Tools

| | |
|---|---|
| **[Network status](https://tccnetwork.github.io/node-releases/status.html)** | who is validating, who is voting, and how much failure the chain can still absorb — read from the chain, so it needs no agent and cannot be faked |
| **[Config builder](https://tccnetwork.github.io/node-releases/config.html)** | generates your `node.toml`, with the weak-subjectivity anchor read live from the chain |

Neither can install or monitor a node *for* you: the node's RPC is a raw TCP line
protocol bound to loopback, so no web page — including ours — can talk to it. Checking
your own node happens on your own box:

```bash
printf 'metrics\n' | nc -w3 127.0.0.1 43600
```

## Auto-repair and auto-update (v4.4.0+)

The installer sets up two timers on your node. Both act only on your own machine.

**Auto-repair** (`tcc-nodeguard.timer`, every 2 minutes) is the same guard that watches
TCC's own nodes. It starts a failed node, restarts one that is stuck, far behind or not
answering for about 6–10 minutes, removes a memory cap, and re-syncs a node whose finalized
block is not the chain's (checked against rpc2, rpc3 and the snapshot peer; at most once a
day). It makes at most 1 restart an hour and 3 a day, then stops and says so. It never
touches keys or stake. A validator is restarted only while every other validator is voting,
and a validator you stopped yourself is never started again.

**Auto-update** (`tcc-autoupdate.timer`, once a day at a random time) installs a newer
`tcc-node4` only if it carries a valid signature from the TCC release key, the same check
the installer does. It never downloads or runs a script and never touches `node.toml`, keys
or data. If the new binary does not stay up for 2 minutes, it rolls back and does not try
that release again. It never goes back to a binary the node already ran, so an older signed
release cannot be pushed onto it.

```bash
tcc-node-status                                    # shows both
sudo touch /var/tmp/tcc-nodeguard.tcc-node.hold    # pause auto-repair (rm to resume)
sudo systemctl disable --now tcc-nodeguard.timer   # turn auto-repair off
sudo touch /opt/tcc/no-auto-update                 # turn auto-update off (rm to turn on)
journalctl -t tcc-nodeguard -t tcc-autoupdate      # what they did
```

## What is here

| File | |
|---|---|
| [GUIDE.md](GUIDE.md) | install, run, become a validator, and the three rules that end one |
| [node.toml.example](node.toml.example) | follower config, with the weak-subjectivity anchor |
| [tcc-node.service](tcc-node.service) | systemd unit — watchdog and memory budget included |
| [install-node.sh](install-node.sh) | does the above, with preflight checks |
| Releases | `tcc-node4` (static x86_64 musl) + `tcc-node4.sha256` |

## Verify what you run

**The checksum is not optional.** A node binary you did not verify is a node binary
somebody else chose for you:

```bash
sha256sum -c tcc-node4.sha256      # must print: tcc-node4: OK
```

**And do not trust this repository for the chain itself.** The config ships a
weak-subjectivity anchor — a `(height, block_hash)` your node checks the bootstrap
snapshot against, so a hostile snapshot peer is caught instead of believed. Confirm
that value from two independent sources before you trust it:

```bash
printf 'blockhash 1340000\n' | nc 109.123.234.223 43700
curl -s -X POST https://rpc2.pitoall.com/rpc -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tcc_getBlockByHeight","params":[1340000]}'
```

Both must return `8afebb8db222e62b8bb2cd20e0e1eb22176627867430b8c2febe9a8197f4538f`.

## What this repository does not give you

The node source is not published here, so **you cannot rebuild this binary and
compare it to the checksum yourself** — you are trusting that the published binary is
what it claims. Said plainly because a checksum you cannot independently reproduce
proves the download was not corrupted, not that the build is honest.

If reproducible builds matter to you, say so — it is a reasonable thing to ask for
and it is on the list.

## Network

| | |
|---|---|
| chain id | 91338 |
| block time | ~10s |
| public RPC | `https://rpc2.pitoall.com/rpc` |
| seed peers | `109.123.234.223:42601` · `46.250.231.130:42604` (non-validators) |
| snapshot peer | `109.123.234.223:43700` |
