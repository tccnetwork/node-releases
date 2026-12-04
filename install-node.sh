#!/usr/bin/env bash
# TCC node installer (chain 91338) — installs or upgrades a FOLLOWER.
#
# A follower verifies every block and serves your own RPC. It signs nothing, so it
# cannot be slashed. Becoming a validator is a separate, deliberate step and this
# script deliberately does not do it — see GUIDE.md (docs/community-node-onboarding.md).
#
#   curl -fsSL https://github.com/tccnetwork/node-releases/releases/latest/download/install-node.sh -o install-node.sh
#   less install-node.sh            # read it. it runs as root.
#   sudo bash install-node.sh            # fresh install
#   sudo bash install-node.sh --upgrade  # newer binary, same key and data
set -euo pipefail

REPO="tccnetwork/node-releases"
PREFIX="/opt/tcc"
SVC="tcc-node"
MODE="install"; [ "${1:-}" = "--upgrade" ] && MODE="upgrade"

# Public, read-only fast-sync endpoint (a gate in front of a node that answers only
# the six commands a new node needs). The node's own RPC port is not public.
SNAPSHOT_PEER="109.123.234.223:43700"
# Weak-subjectivity anchor: the node refuses a snapshot chain whose block at this
# height does not hash to this value. Read from three nodes on separate hosts and the
# public RPC on 2026-12-01 — check it yourself, see GUIDE.md. REFRESH EVERY RELEASE: a
# node replays every block after the anchor (~256 blocks/min on a small VPS).
CKPT_HEIGHT=1089000
CKPT_HASH="f2ec4e471396e65d59895a43e1bce89602a9b7372102f9b0fef5c9ea918cb36d"
# Public non-validator nodes. Validators are not listed on purpose.
PEERS='"109.123.234.223:42601", "46.250.231.130:42604"'
# Public RPC used only to show the network height. Several names: a domain can be taken away.
PUBLIC_RPC="https://rpc2.pitoall.com/rpc https://rpc3.pitoall.com/rpc"
# Release signing key (OpenSSH signature, namespace "tcc-release"). The same line is
# published in GUIDE.md and on https://pitoall.com/node-signing-key.txt — compare them.
SIGNER='tcc-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBj7uWF/FGm3ER/zqnyj7/4aiyOTiH49xA5HGF6SsP1q'

die() { echo "❌ $*" >&2; exit 1; }
say() { printf '  %-34s %s\n' "$1" "$2"; }

[ "$(id -u)" = 0 ] || die "run as root (sudo bash $0)"
[ "$(uname -m)" = "x86_64" ] || die "this build is x86_64 only (you are on $(uname -m))"
command -v systemctl >/dev/null || die "systemd required"
# WSL2 (Windows): the systemctl binary exists even when systemd is not running, and the
# install then fails at `systemctl enable` with a confusing bus error. Say what to do instead.
IS_WSL=0; grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease 2>/dev/null && IS_WSL=1
if [ ! -d /run/systemd/system ]; then
  if [ "$IS_WSL" = 1 ]; then
    die "WSL without systemd. In Ubuntu: printf '[boot]\nsystemd=true\n' | sudo tee /etc/wsl.conf ; then in PowerShell: wsl --shutdown ; reopen Ubuntu and run this again (GUIDE.md, 'Windows: run it under WSL2')"
  fi
  die "systemd is not running on this machine (PID 1 is $(ps -o comm= -p 1 2>/dev/null || echo unknown))"
fi
if [ "$IS_WSL" = 1 ]; then
  case "$(pwd)" in /mnt/[a-z]/*) echo "  ⚠ you are in a Windows folder ($(pwd)); the node itself installs under $PREFIX on the Linux disk, which is what it needs" ;; esac
fi
command -v ssh-keygen >/dev/null || die "ssh-keygen required to check the release signature (apt install openssh-client)"
case "$SIGNER" in *"PUBKEY"*|"tcc-release ") die "this installer has no signing key baked in — download the published one" ;; esac

if [ "$MODE" = install ]; then
  echo "== preflight =="
  # Steady running is cheap (~0.2 of one core); cores matter for the initial sync and
  # catch-up after downtime. A warning, not a refusal.
  CORES=$(nproc 2>/dev/null || echo 0)
  say "cpu cores" "$CORES"
  [ "${CORES:-0}" -ge 4 ] || echo "  ⚠ under 4 cores — fine while the chain is quiet, but sync and catch-up will crawl"
  # Running out of disk mid-write is how a DB gets corrupted, so refuse early.
  FREE_GB=$(df -BG --output=avail "$(dirname "$PREFIX")" | tail -1 | tr -dc '0-9')
  say "free disk" "${FREE_GB}G"
  [ "${FREE_GB:-0}" -ge 100 ] || die "need at least 100G free under $(dirname "$PREFIX")"
  RAM_MB=$(free -m | awk '/^Mem:/{print $2}')
  say "ram" "${RAM_MB}M"
  [ "${RAM_MB:-0}" -ge 7500 ] || echo "  ⚠ under 8G RAM — a follower may keep up, a validator will not"
fi

echo
echo "== download + verify =="
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
BASE="https://github.com/$REPO/releases/latest/download"
for f in tcc-node4 tcc-node4.sha256 tcc-node4.sig tcc-node.service; do
  curl -fsSL "$BASE/$f" -o "$TMP/$f" || die "download of $f failed"
done
( cd "$TMP" && sha256sum -c tcc-node4.sha256 >/dev/null ) || die "CHECKSUM MISMATCH — do not run this binary"
say "checksum" "OK"
# The checksum comes from the same place as the binary, so it only catches a broken
# download. The signature is what proves the release came from the TCC maintainers.
echo "$SIGNER" > "$TMP/allowed_signers"
ssh-keygen -Y verify -f "$TMP/allowed_signers" -I tcc-release -n tcc-release -s "$TMP/tcc-node4.sig" < "$TMP/tcc-node4" >/dev/null 2>&1 \
  || die "SIGNATURE INVALID — this binary was not signed by the TCC release key. Do not run it."
say "signature" "OK (tcc-release)"

if [ "$MODE" = upgrade ]; then
  [ -x "$PREFIX/tcc-node4" ] || die "no node at $PREFIX — run without --upgrade first"
  if cmp -s "$TMP/tcc-node4" "$PREFIX/tcc-node4"; then echo "  already on this release — nothing to do"; exit 0; fi
  echo
  echo "== upgrade =="
  BAK="$PREFIX/tcc-node4.prev"
  cp -p "$PREFIX/tcc-node4" "$BAK"
  # Old configs pointed fast-sync at a port that is no longer public and listed a peer
  # that moved. Fix those two lines only; everything else (key, data dir) is untouched.
  if grep -qE '109\.123\.234\.223:43601|46\.250\.231\.130:43604' "$PREFIX/node.toml"; then
    sed -i.bak-upgrade -E 's/109\.123\.234\.223:43601|46\.250\.231\.130:43604/109.123.234.223:43700/' "$PREFIX/node.toml"
    say "snapshot_peer" "moved to the public gate 109.123.234.223:43700"
  fi
  sed -i 's/"169\.58\.91\.239:42601",\{0,1\} *//' "$PREFIX/node.toml"
  install -m644 "$TMP/tcc-node.service" /etc/systemd/system/$SVC.service
  systemctl daemon-reload
  systemctl stop $SVC
  install -m755 "$TMP/tcc-node4" "$PREFIX/tcc-node4"
  systemctl start $SVC
  sleep 30
  if systemctl is-active --quiet $SVC; then
    say "service" "active on the new binary (previous kept at $BAK)"
  else
    echo "  ⚠ the new binary did not stay up — rolling back"
    install -m755 "$BAK" "$PREFIX/tcc-node4"; systemctl restart $SVC
    die "upgrade failed and was rolled back; journalctl -u $SVC -n 100 shows why"
  fi
else
  echo
  echo "== install =="
  id -u tcc >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d "$PREFIX" tcc
  [ -d "$PREFIX/data" ] || mkdir -p "$PREFIX/data"
  install -m755 "$TMP/tcc-node4" "$PREFIX/tcc-node4"
  chown tcc:tcc "$PREFIX" "$PREFIX/data" "$PREFIX/tcc-node4"
  say "binary" "$PREFIX/tcc-node4"

  # The node key is generated HERE and never leaves this machine. A follower never
  # signs, but the key is still its identity; a validator keeps using it.
  if [ ! -f "$PREFIX/node.toml" ]; then
    SEED=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
    umask 077
    cat > "$PREFIX/node.toml" <<EOF
chain_id            = 91338
block_interval_secs = 10
transport           = "libp2p"

# Rule activation heights are built into the binary for chain 91338; do not set them
# here unless the operators ask you to.

snapshot_peer         = "$SNAPSHOT_PEER"
state_sync_lag_blocks = 1000

[checkpoint]
height     = $CKPT_HEIGHT
block_hash = "$CKPT_HASH"

[node]
key_seed = "$SEED"          # SECRET — never copy this to another machine
data_dir = "$PREFIX/data"
listen   = "0.0.0.0:42600"
rpc      = "127.0.0.1:43600"   # LOOPBACK ONLY: the node RPC has no authentication
peers = [ $PEERS ]

# validators only, AFTER StakeRegisterV2 is accepted on chain:
# staking_address = "<the vault address you registered>"
EOF
    chown tcc:tcc "$PREFIX/node.toml"; chmod 600 "$PREFIX/node.toml"
    say "config" "$PREFIX/node.toml (new key generated)"
  else
    say "config" "$PREFIX/node.toml (kept — not overwritten)"
  fi
  install -m644 "$TMP/tcc-node.service" /etc/systemd/system/$SVC.service
  systemctl daemon-reload
  systemctl enable --now $SVC
  say "service" "$(systemctl is-active $SVC)"
fi

echo
echo "== status =="
echo "  A fresh node state-syncs from the gate, then replays from the anchor. Watch it:"
echo "    journalctl -u $SVC -f"
sleep 20
LOCAL=$(printf 'finality\n' | timeout 5 nc -w3 127.0.0.1 43600 2>/dev/null | awk '{print $2}' || true)
REMOTE=""
for u in $PUBLIC_RPC; do
  REMOTE=$(curl -s -m 10 -X POST "$u" -H 'content-type: application/json' \
    -d '{"jsonrpc":"2.0","id":1,"method":"tcc_getChainTip","params":[]}' 2>/dev/null \
    | grep -o '"finalized_height":[0-9]*' | cut -d: -f2 || true)
  [ -n "$REMOTE" ] && break
done
say "your height" "${LOCAL:-syncing…}"
say "network height" "${REMOTE:-unreachable (try again later)}"

echo
echo "Next:"
if [ "$IS_WSL" = 1 ]; then
  echo "  · WSL2: inbound 42600/tcp does not reach WSL by itself. Windows 11: put"
  echo "      [wsl2]"
  echo "      networkingMode=mirrored"
  echo "    in %USERPROFILE%\\.wslconfig (then wsl --shutdown) and allow 42600/tcp in Windows Firewall;"
  echo "    older Windows: netsh portproxy, re-run after every reboot (GUIDE.md, WSL2 section)"
  echo "  · WSL2: turn off Sleep, and start Ubuntu at boot (Task Scheduler) - nothing runs until it is open"
fi
echo "  · open port 42600/tcp inbound — peers must be able to dial you back"
echo "  · leave the RPC on 127.0.0.1; it has no authentication"
echo "  · upgrade later with:  sudo bash install-node.sh --upgrade"
echo "  · run as a follower for a week before considering validation"
echo "  · guide: https://github.com/$REPO/blob/main/GUIDE.md"
