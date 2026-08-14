#!/usr/bin/env bash
# TCC node installer (chain 91338) — installs a FOLLOWER.
#
# A follower verifies every block and serves your own RPC. It signs nothing, so it
# cannot be slashed. Becoming a validator is a separate, deliberate step and this
# script deliberately does not do it — see docs/community-node-onboarding.md.
#
#   curl -fsSL <raw-url>/install-node.sh -o install-node.sh
#   less install-node.sh          # read it. it runs as root.
#   sudo bash install-node.sh
set -euo pipefail

REPO="tccnetwork/node-releases"
PREFIX="/opt/tcc"
SVC="tcc-node"
SNAPSHOT_PEER="109.123.234.223:43601"
# Weak-subjectivity anchor. Without it the node believes whatever the snapshot peer
# hands it — the node says so itself on first boot. Verified against two validators
# independently on 2026-08-04; GUIDE.md shows how to check it yourself.
CKPT_HEIGHT=69120
CKPT_HASH="d4208b57f24be7a83ec8327e290ee0f5483f0a399dede67bc2d42061c9e3fb7e"
PEERS='"207.180.221.2:42600", "109.123.234.223:42601", "169.58.91.239:42601"'

die() { echo "❌ $*" >&2; exit 1; }
say() { printf '  %-34s %s\n' "$1" "$2"; }

[ "$(id -u)" = 0 ] || die "run as root (sudo bash $0)"
[ "$(uname -m)" = "x86_64" ] || die "this build is x86_64 only (you are on $(uname -m))"
command -v systemctl >/dev/null || die "systemd required"

echo "== preflight =="
# CPU. Measured on the live chain 2026-08-14: a node averages ~0.2 of one core, and
# about 0.4 with blocks full (ML-DSA-65 verification is 0.56 ms per signature, so a
# full 4096-tx block costs ~2.3 s of CPU against a 10 s block). Steady running is
# therefore cheap — the requirement exists for the two phases that are NOT steady:
# the initial state-sync, and catching up after downtime. A warning, not a refusal:
# a smaller box will follow a quiet chain, it just has no margin.
CORES=$(nproc 2>/dev/null || echo 0)
say "cpu cores" "$CORES"
[ "${CORES:-0}" -ge 6 ] || echo "  ⚠ under 6 cores — fine while the chain is quiet, but state-sync and catch-up will crawl"
# Disk. The chain is tens of GB and grows; running out mid-write is how a DB gets
# corrupted, so refuse early rather than fail halfway. Growth is ~240 MB/day measured
# across three nodes, so 100G is roughly fourteen months before you must plan.
FREE_GB=$(df -BG --output=avail "$(dirname "$PREFIX")" | tail -1 | tr -dc '0-9')
say "free disk" "${FREE_GB}G"
[ "${FREE_GB:-0}" -ge 100 ] || die "need at least 100G free under $(dirname "$PREFIX")"
# RAM. Steady state is ~1 GB per node; 8 GB leaves room for sync bursts and the OS.
RAM_MB=$(free -m | awk '/^Mem:/{print $2}')
say "ram" "${RAM_MB}M"
[ "${RAM_MB:-0}" -ge 7500 ] || echo "  ⚠ under 8G RAM — a follower may keep up, a validator will not"

echo
echo "== download + verify =="
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
BASE="https://github.com/$REPO/releases/latest/download"
curl -fsSL "$BASE/tcc-node4"        -o "$TMP/tcc-node4"        || die "download failed"
curl -fsSL "$BASE/tcc-node4.sha256" -o "$TMP/tcc-node4.sha256" || die "checksum download failed"
( cd "$TMP" && sha256sum -c tcc-node4.sha256 >/dev/null ) \
  || die "CHECKSUM MISMATCH — do not run this binary"
say "checksum" "OK"

echo
echo "== install =="
id -u tcc >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d "$PREFIX" tcc
mkdir -p "$PREFIX/data"
install -m755 "$TMP/tcc-node4" "$PREFIX/tcc-node4"
chown -R tcc:tcc "$PREFIX"
say "binary" "$PREFIX/tcc-node4"

# The node key is generated HERE and never leaves this machine. Deriving it any
# other way produces a node that signs under a key nobody registered — silent, and
# it halted this chain once (height 22975).
if [ ! -f "$PREFIX/node.toml" ]; then
  SEED=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
  umask 077
  cat > "$PREFIX/node.toml" <<EOF
chain_id            = 91338
block_interval_secs = 10
transport           = "libp2p"

snapshot_peer         = "$SNAPSHOT_PEER"
state_sync_lag_blocks = 1000

[checkpoint]
height     = $CKPT_HEIGHT
block_hash = "$CKPT_HASH"

[node]
key_seed = "$SEED"          # SECRET — never copy this to another machine
data_dir = "$PREFIX/data"
listen   = "0.0.0.0:42600"
rpc      = "127.0.0.1:43600"
peers = [ $PEERS ]

# validators only, AFTER StakeRegisterV2 is accepted on chain:
# staking_address = "<the vault address you registered>"
EOF
  chown tcc:tcc "$PREFIX/node.toml"; chmod 600 "$PREFIX/node.toml"
  say "config" "$PREFIX/node.toml (new key generated)"
else
  say "config" "$PREFIX/node.toml (kept — not overwritten)"
fi

install -m644 "$(dirname "$0")/tcc-node.service" /etc/systemd/system/$SVC.service 2>/dev/null \
  || curl -fsSL "$BASE/tcc-node.service" -o /etc/systemd/system/$SVC.service \
  || die "could not install the unit file"
systemctl daemon-reload
systemctl enable --now $SVC
say "service" "$(systemctl is-active $SVC)"

echo
echo "== syncing =="
echo "  A fresh node state-syncs from the snapshot peer, then follows. This takes"
echo "  a few minutes; watch it with:  journalctl -u $SVC -f"
sleep 20
LOCAL=$(printf 'finality\n' | timeout 5 nc -w3 127.0.0.1 43600 2>/dev/null | awk '{print $2}')
REMOTE=$(curl -s -m 10 -X POST https://rpc2.tcc-coin.com/rpc -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tcc_getChainTip","params":[]}' 2>/dev/null \
  | grep -o '"height":[0-9]*' | cut -d: -f2)
say "your height" "${LOCAL:-syncing…}"
say "network height" "${REMOTE:-unreachable}"

echo
echo "Next:"
echo "  · open port 42600/tcp inbound — peers must be able to dial you back"
echo "  · leave the RPC on 127.0.0.1; it has no authentication"
echo "  · run as a follower for a week before considering validation"
echo "  · docs: https://github.com/$REPO/blob/main/GUIDE.md"
