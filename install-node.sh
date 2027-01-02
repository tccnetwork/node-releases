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
# height does not hash to this value. Read from seven nodes on five hosts and the
# public RPC on 2026-12-24 — check it yourself, see GUIDE.md. REFRESH EVERY RELEASE: a
# node replays every block after the anchor (~256 blocks/min on a small VPS).
CKPT_HEIGHT=1340000
CKPT_HASH="8afebb8db222e62b8bb2cd20e0e1eb22176627867430b8c2febe9a8197f4538f"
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

# ── tools installed with the node ─────────────────────────────────────────
# tcc-node-status : one-screen health check on the command line (read-only).
# tcc-dashboard   : web dashboard on 127.0.0.1:8090 ONLY (status, rules, validator
#                   application). Runs as the unprivileged `tcc` user and never asks for
#                   a private key. The only thing it can make root do is restart tcc-node,
#                   through the tcc-node-restart.path unit below, after it has written a
#                   staking_address the chain already knows.
# Both are written out of this file (sources: tcc-node-status / tcc-dashboard in the
# repo; embed-tools.py copies them in), so reading this installer reads them too.
install_tools() {
  cat > /usr/local/bin/tcc-node-status <<'TCC_STATUS_EOF'
#!/usr/bin/env bash
# tcc-node-status — one-screen health check for a TCC node (chain 91338).
#
#   tcc-node-status            # once
#   tcc-node-status --watch    # refresh every 10 s (Ctrl-C to stop)
#
# Read-only: it asks your node's local RPC (127.0.0.1) and the public RPC for the
# network height. It opens no port, changes nothing, and never prints your key.
# Run it with sudo to see everything (the config and the journal are root-only).
set -uo pipefail

SVC="${TCC_SVC:-tcc-node}"
PREFIX="${TCC_PREFIX:-/opt/tcc}"
REPO="tccnetwork/node-releases"
PUBLIC_RPC="https://rpc2.pitoall.com/rpc https://rpc3.pitoall.com/rpc"
RPC="${TCC_RPC:-}"

if [ "${1:-}" = "--watch" ]; then
  while :; do out=$("$0" --once 2>&1); clear; echo "$out"; echo; echo "  refreshing every 10 s — Ctrl-C to stop"; sleep 10; done
fi
case "${1:-}" in -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac

if [ -t 1 ]; then G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; B=$'\e[1m'; D=$'\e[2m'; N=$'\e[0m'; else G= Y= R= B= D= N=; fi
row() { printf '  %-18s %s\n' "$1" "$2"; }
num() { printf "%'d" "$1" 2>/dev/null || echo "$1"; }
ask() { printf '%s\n' "$1" | timeout 5 nc -w3 "${RPC%:*}" "${RPC##*:}" 2>/dev/null | head -c 4000; }
field() { awk -v k="$2" '{for(i=1;i<NF;i++) if($i==k){print $(i+1); exit}}' <<<"$1"; }

# The RPC address the node really listens on (node.toml is root-only; fall back to the default).
if [ -z "$RPC" ]; then
  RPC=$(grep -E '^\s*rpc\s*=' "$PREFIX/node.toml" 2>/dev/null | head -1 | grep -oE '[0-9.]+:[0-9]+' || true)
  RPC="${RPC:-127.0.0.1:43600}"
fi
P2P=$(grep -E '^\s*listen\s*=' "$PREFIX/node.toml" 2>/dev/null | head -1 | grep -oE ':[0-9]+"' | tr -dc '0-9')
P2P="${P2P:-42600}"

PROBLEMS=0; WARN=0
bad()  { PROBLEMS=$((PROBLEMS+1)); }
warn() { WARN=$((WARN+1)); }

echo
echo "${B}TCC node status${N}  ${D}$(date '+%Y-%m-%d %H:%M:%S %Z') · $(hostname)${N}"
echo

# ── service ─────────────────────────────────────────────────────────────────
ACTIVE=$(systemctl is-active "$SVC" 2>/dev/null || true)
if [ "$ACTIVE" = active ]; then
  SINCE=$(systemctl show -p ActiveEnterTimestamp --value "$SVC" 2>/dev/null)
  RESTARTS=$(systemctl show -p NRestarts --value "$SVC" 2>/dev/null)
  UP=""; if [ -n "$SINCE" ]; then s=$(( $(date +%s) - $(date -d "$SINCE" +%s 2>/dev/null || date +%s) ));
    UP=$(printf '%dd %dh %dm' $((s/86400)) $((s%86400/3600)) $((s%3600/60))); fi
  row "service" "${G}running${N} ${D}(up $UP)${N}"
  if [ "${RESTARTS:-0}" -gt 0 ] 2>/dev/null; then row "" "${Y}restarted $RESTARTS time(s) by systemd since boot${N}"; warn; fi
else
  row "service" "${R}${ACTIVE:-not installed}${N}  → sudo systemctl start $SVC ; journalctl -u $SVC -n 50"
  bad
fi

# ── chain ──────────────────────────────────────────────────────────────────
ST=$(ask status)
if [ -z "$ST" ]; then
  row "local RPC" "${R}no answer on $RPC${N} (still starting? first sync can take a while)"
  bad
else
  FIN=$(field "$ST" finalized); HEAD=$(field "$ST" head); BEHIND=$(field "$ST" behind); CHAIN=$(field "$ST" chain_id)
  NET=""
  for u in $PUBLIC_RPC; do
    NET=$(curl -s -m 8 -X POST "$u" -H 'content-type: application/json' \
      -d '{"jsonrpc":"2.0","id":1,"method":"tcc_getChainTip","params":[]}' 2>/dev/null \
      | grep -o '"finalized_height":[0-9]*' | cut -d: -f2)
    [ -n "$NET" ] && break
  done
  [ "$CHAIN" = 91338 ] || { row "chain id" "${R}$CHAIN (expected 91338)${N}"; bad; }
  row "your height" "$(num "${FIN:-0}") finalized · head $(num "${HEAD:-0}")"
  if [ -n "$NET" ]; then
    GAP=$(( NET - ${FIN:-0} ))
    row "network height" "$(num "$NET")"
    if   [ "$GAP" -le 3 ];   then row "sync" "${G}in sync${N} ${D}(gap $GAP)${N}"
    elif [ "$GAP" -le 100 ]; then row "sync" "${Y}catching up — $(num $GAP) blocks behind${N}"; warn
    else
      # replay speed on a small VPS is ~256 blocks/min (GUIDE.md); give a rough ETA
      row "sync" "${Y}catching up — $(num $GAP) blocks behind (~$(( GAP/256/60 ))h $(( GAP/256%60 ))m at ~256 blocks/min)${N}"; warn
    fi
  else
    row "network height" "${D}public RPC unreachable — peers report you are ${BEHIND:-?} behind${N}"
  fi
  # A node whose height does not move while the network does is stuck, not slow.
  H1=${FIN:-0}; sleep 12; H2=$(field "$(ask status)" finalized)
  if [ -n "$H2" ] && [ "$H2" -gt "$H1" ]; then row "progress" "${G}+$(( H2-H1 )) blocks in 12 s${N}"
  elif [ -n "$NET" ] && [ "${GAP:-0}" -gt 3 ]; then row "progress" "${R}height did not move in 12 s while behind — stuck?${N} journalctl -u $SVC -n 100"; bad
  else row "progress" "${D}no new block in 12 s (blocks are ~10 s apart; run again)${N}"; fi
fi

# ── peers ──────────────────────────────────────────────────────────────────
PE=$(ask peers)
if [ -n "$PE" ]; then
  CONN=$(grep -o '|connected|' <<<"$PE" | wc -l)
  if [ "$CONN" -ge 2 ]; then row "peers" "${G}$CONN connected${N}"
  elif [ "$CONN" -eq 1 ]; then row "peers" "${Y}1 connected — fragile${N}"; warn
  else row "peers" "${R}0 connected${N} — check outbound $P2P/tcp and the peers list in $PREFIX/node.toml"; bad; fi
fi
if command -v ss >/dev/null; then
  if ss -ltn 2>/dev/null | grep -q ":$P2P "; then row "p2p port" "listening on $P2P ${D}(opening it inbound is recommended: more peers; not required)${N}"
  else row "p2p port" "${Y}not listening on $P2P${N}"; warn; fi
  if ss -ltn 2>/dev/null | grep -E ":${RPC##*:} " | grep -qvE '127\.0\.0\.1|\[::1\]'; then
    row "RPC exposure" "${R}RPC listens beyond 127.0.0.1 — it has no authentication; set rpc = \"127.0.0.1:43600\"${N}"; bad
  fi
fi

# ── role ───────────────────────────────────────────────────────────────────
KC=$(ask keycheck)
case "$KC" in
  "") ;;
  observer*|*"NOT in the active set"*) row "role" "follower ${D}(verifies blocks, signs nothing)${N}" ;;
  *"match true"*)  row "role" "${G}validator — key matches the registration${N}" ;;
  *"match false"*) row "role" "${R}validator KEY MISMATCH — this node cannot vote; see GUIDE.md before restarting${N}"; bad ;;
  *) row "role" "$KC" ;;
esac

# ── machine ────────────────────────────────────────────────────────────────
MEM=$(systemctl show -p MemoryCurrent --value "$SVC" 2>/dev/null)
case "$MEM" in ''|'[not set]'|infinity) MEM=$(ps -o rss= -p "$(pgrep -f "$PREFIX/tcc-node4" | head -1)" 2>/dev/null | awk '{if($1) print $1*1024}') ;; esac
TOTAL=$(free -b 2>/dev/null | awk '/^Mem:/{print $2}')
[ -n "$MEM" ] && [ -n "$TOTAL" ] && row "node memory" "$(( MEM/1048576 )) MB of $(( TOTAL/1048576 )) MB"
DF=$(df -B1 --output=avail,size "$PREFIX/data" 2>/dev/null | tail -1)
if [ -n "$DF" ]; then
  AV=$(awk '{print $1}' <<<"$DF"); SZ=$(awk '{print $2}' <<<"$DF")
  PCT=$(( AV*100/SZ ))
  if [ "$AV" -lt $((20*1024*1024*1024)) ]; then row "disk free" "${R}$(( AV/1073741824 )) GB (${PCT}%) — a full disk corrupts the database${N}"; bad
  elif [ "$AV" -lt $((50*1024*1024*1024)) ]; then row "disk free" "${Y}$(( AV/1073741824 )) GB (${PCT}%)${N}"; warn
  else row "disk free" "$(( AV/1073741824 )) GB (${PCT}%)"; fi
fi

# ── software ───────────────────────────────────────────────────────────────
if [ -r "$PREFIX/tcc-node4" ]; then
  MINE=$(sha256sum "$PREFIX/tcc-node4" | cut -c1-64)
  LATEST=$(curl -fsSL -m 10 "https://github.com/$REPO/releases/latest/download/tcc-node4.sha256" 2>/dev/null | cut -c1-64)
  TAG=$(curl -fsSI -m 10 "https://github.com/$REPO/releases/latest" 2>/dev/null | grep -i '^location:' | grep -oE '[^/]+$' | tr -d '\r')
  if [ -z "$LATEST" ]; then row "version" "${D}could not reach GitHub to compare${N}"
  elif [ "$MINE" = "$LATEST" ]; then row "version" "${G}latest${N} ${D}(${TAG:-release})${N}"
  else row "version" "${Y}update available (${TAG:-new release})${N} → sudo bash install-node.sh --upgrade"; warn; fi
fi

# ── auto-repair / auto-update ──────────────────────────────────────────────
if systemctl is-enabled --quiet tcc-nodeguard.timer 2>/dev/null; then
  EV="/var/tmp/tcc-nodeguard.$SVC.events"
  if [ -e "/var/tmp/tcc-nodeguard.$SVC.hold" ]; then row "auto-repair" "${Y}paused${N} → sudo rm /var/tmp/tcc-nodeguard.$SVC.hold"; warn
  elif [ -r "$EV" ] && [ -s "$EV" ]; then
    LAST=$(tail -1 "$EV"); T=${LAST%% *}; MSG=${LAST#* }
    row "auto-repair" "on ${D}· last: $(date -d "@$T" '+%d %b %H:%M' 2>/dev/null) ${MSG:0:70}${N}"
  else row "auto-repair" "${G}on${N} ${D}(nothing to repair so far)${N}"; fi
else
  row "auto-repair" "${Y}off${N} → sudo systemctl enable --now tcc-nodeguard.timer"; warn
fi
if [ -e "$PREFIX/no-auto-update" ]; then row "auto-update" "off ${D}($PREFIX/no-auto-update)${N}"
elif systemctl is-enabled --quiet tcc-autoupdate.timer 2>/dev/null; then row "auto-update" "${G}on${N} ${D}(signed releases, daily)${N}"
else row "auto-update" "${D}not installed${N}"; fi

# ── recent log ─────────────────────────────────────────────────────────────
if [ "$(id -u)" = 0 ] || id -nG 2>/dev/null | grep -qwE 'systemd-journal|adm'; then
  ERRS=$(journalctl -u "$SVC" --since "-1h" --no-pager -q 2>/dev/null | grep -ciE 'panic|error|fatal' || true)
  if [ "${ERRS:-0}" -gt 0 ]; then row "log (last hour)" "${Y}$ERRS error line(s)${N} → journalctl -u $SVC --since -1h | grep -iE 'panic|error'"; warn
  else row "log (last hour)" "no errors"; fi
else
  row "log" "${D}run with sudo to scan the journal${N}"
fi

echo
if   [ "$PROBLEMS" -gt 0 ]; then echo "  ${R}${B}✖ needs attention${N} — see the red lines above"
elif [ "$WARN" -gt 0 ];     then echo "  ${Y}${B}● working, with warnings${N}"
else                             echo "  ${G}${B}✔ healthy${N}"; fi
echo "  ${D}network-wide view: https://tccnetwork.github.io/node-releases/status.html${N}"
if systemctl is-active --quiet tcc-dashboard 2>/dev/null; then echo "  ${D}dashboard: http://localhost:8090 on this machine (from your computer: ssh -L 8090:127.0.0.1:8090 <user>@<server>)${N}"; fi
echo
[ "$PROBLEMS" -eq 0 ]
TCC_STATUS_EOF
  chmod 755 /usr/local/bin/tcc-node-status

  if ! command -v python3 >/dev/null && command -v apt-get >/dev/null; then
    apt-get install -y -qq python3 >/dev/null 2>&1 || true
  fi
  if ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 7))' 2>/dev/null; then
    echo "  ⚠ python3 3.7+ not found — the web dashboard is skipped (tcc-node-status still works)"; return 0
  fi
  cat > /usr/local/bin/tcc-dashboard <<'TCC_DASHBOARD_EOF'
#!/usr/bin/env python3
"""TCC node dashboard (chain 91338) - installed with the node by install-node.sh.

Listens on 127.0.0.1:8090 ONLY. The node RPC behind it has no authentication, so the
dashboard is never exposed: open it on the machine itself, or from your computer through
an SSH tunnel:   ssh -L 8090:127.0.0.1:8090 <you>@<server>   then http://localhost:8090

What it does:
  * Status  - is the node running, in sync, connected; memory, disk, version, uptime.
  * Rules   - how TCC validation works, what earns, and what ends a validator.
  * Validator - prepare the application TCC needs (owner + payout wallet, node name/IP,
    this node's consensus PUBLIC key, uptime record). No private key is ever asked for,
    stored or shown: the owner wallet stays in the customer's own wallet app.
    After TCC approves and the registration is on chain, it points the node at the
    stake (staking_address) and verifies the key with `keycheck`.

Python 3 standard library only. Runs as the unprivileged `tcc` user.
"""
import http.server, json, os, re, secrets, shutil, socket, subprocess, threading, time, urllib.request

PREFIX = os.environ.get("TCC_PREFIX", "/opt/tcc")
SVC = os.environ.get("TCC_SVC", "tcc-node")
LISTEN = ("127.0.0.1", int(os.environ.get("TCC_DASH_PORT", "8090")))
STATE_DIR = os.environ.get("TCC_DASH_DIR", PREFIX + "/dashboard")
CONF = PREFIX + "/node.toml"
APP_FILE = STATE_DIR + "/application.json"
UPTIME_FILE = STATE_DIR + "/uptime.log"
RESTART_REQ = STATE_DIR + "/restart-request"
REPO = "tccnetwork/node-releases"
PUBLIC_RPC = ["https://rpc2.pitoall.com/rpc", "https://rpc3.pitoall.com/rpc"]
SUPPORT = "help.tcc.network@gmail.com"
WALLET_PAGE = "https://network3.pitoall.com/wallet/validator.html"
# Community validator program (testnet 91338): consent lives here; tcc-reward sends it (signed).
VP_FILE = STATE_DIR + "/validator-program.json"
VP_OWNER = os.environ.get("TCC_VP_OWNER", "0x609f7ab156fc6b159a2b242f76fb30014af5d7b00719bf535bbdcf9cc677db16").lower().removeprefix("0x")   # TCC program wallet
VP_TAG = b"tcc-vp-vault-v1:"
REWARD_DIR = os.environ.get("TCC_REWARD_DIR", "/var/lib/tcc-reward")
REWARD_API = os.environ.get("TCC_REWARD_API", "https://pitoall.com/run-a-node/api/rewards")
ACCOUNT_API = os.environ.get("TCC_ACCOUNT_API", "https://ram2.pitoall.com")
MINE_FILE = STATE_DIR + "/mining.json"
HEX64 = re.compile(r"^(0x)?[0-9a-fA-F]{64}$")

os.makedirs(STATE_DIR, exist_ok=True)
# Cloudflare refuses the default Python-urllib agent.
_op = urllib.request.build_opener(); _op.addheaders = [("User-Agent", "tcc-dashboard/1")]; urllib.request.install_opener(_op)


# ---------------------------------------------------------------- node access
def conf_value(key):
    try:
        for line in open(CONF):
            m = re.match(r'\s*%s\s*=\s*"([^"]*)"' % re.escape(key), line)
            if m:
                return m.group(1)
    except OSError:
        pass
    return None


def rpc_addr():
    v = os.environ.get("TCC_RPC") or conf_value("rpc") or "127.0.0.1:43600"
    h, p = v.rsplit(":", 1)
    return h, int(p)


def ask(cmd, timeout=4):
    try:
        with socket.create_connection(rpc_addr(), timeout=timeout) as s:
            s.sendall((cmd + "\n").encode())
            s.settimeout(timeout)
            buf = b""
            while len(buf) < 64000:
                chunk = s.recv(8192)
                if not chunk:
                    break
                buf += chunk
                if buf.endswith(b"\n"):
                    break
            return buf.decode(errors="replace").strip()
    except OSError:
        return ""


def fields(line):
    t = line.split()
    return {t[i]: t[i + 1] for i in range(0, len(t) - 1)}


def sh(*args):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=10).stdout.strip()
    except Exception:
        return ""


_cache = {}


def cached(key, ttl, fn):
    now = time.time()
    hit = _cache.get(key)
    if hit and now - hit[0] < ttl:
        return hit[1]
    val = fn()
    _cache[key] = (now, val)
    return val


def network_height():
    for u in PUBLIC_RPC:
        try:
            req = urllib.request.Request(u, data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tcc_getChainTip", "params": []}).encode(),
                                         headers={"content-type": "application/json"})
            with urllib.request.urlopen(req, timeout=8) as r:
                return int(json.load(r)["result"]["finalized_height"])
        except Exception:
            continue
    return None


def latest_release():
    out = {"tag": None, "sha": None}
    try:
        with urllib.request.urlopen("https://github.com/%s/releases/latest/download/tcc-node4.sha256" % REPO, timeout=10) as r:
            out["sha"] = r.read().decode()[:64]
        with urllib.request.urlopen("https://github.com/%s/releases/latest" % REPO, timeout=10) as r:
            out["tag"] = r.geturl().rstrip("/").rsplit("/", 1)[-1]
    except Exception:
        pass
    return out


def my_sha():
    import hashlib
    try:
        h = hashlib.sha256()
        with open(PREFIX + "/tcc-node4", "rb") as f:
            for b in iter(lambda: f.read(1 << 20), b""):
                h.update(b)
        return h.hexdigest()
    except OSError:
        return None


def public_ip():
    for u in ("https://api.ipify.org", "https://ifconfig.me/ip"):
        try:
            with urllib.request.urlopen(u, timeout=6) as r:
                ip = r.read().decode().strip()
                if re.match(r"^[0-9a-fA-F:.]+$", ip):
                    return ip
        except Exception:
            continue
    return ""


# ---------------------------------------------------------------- uptime record
def sample_ok():
    if sh("systemctl", "is-active", SVC) != "active":
        return 0
    st = fields(ask("status"))
    m = fields(ask("metrics"))
    try:
        return 1 if int(st.get("behind", "999")) <= 3 and int(m.get("peer_count", "0")) > 0 else 0
    except ValueError:
        return 0


def uptime_loop():
    while True:
        try:
            with open(UPTIME_FILE, "a") as f:
                f.write("%d %d\n" % (int(time.time()), sample_ok()))
            # keep 30 days
            if os.path.getsize(UPTIME_FILE) > 2_000_000:
                lines = open(UPTIME_FILE).read().splitlines()[-43200:]
                open(UPTIME_FILE, "w").write("\n".join(lines) + "\n")
        except Exception:
            pass
        time.sleep(60)


def uptime_summary():
    now = time.time()
    try:
        rows = [tuple(map(int, l.split())) for l in open(UPTIME_FILE) if l.strip()]
    except OSError:
        rows = []
    out = {"since": rows[0][0] if rows else None}
    for label, secs in (("24h", 86400), ("7d", 7 * 86400), ("30d", 30 * 86400)):
        sel = [ok for ts, ok in rows if ts >= now - secs]
        # minutes never sampled (machine off) count as down
        expected = min(secs, now - rows[0][0]) / 60 if rows else 0
        out[label] = round(100.0 * sum(sel) / max(expected, len(sel), 1), 1) if rows else None
    out["days_recorded"] = round((now - rows[0][0]) / 86400, 1) if rows else 0
    # last 7 days, one cell per hour, for the strip on the Status tab
    cells = []
    for i in range(168, 0, -1):
        a, b = now - i * 3600, now - (i - 1) * 3600
        sel = [ok for ts, ok in rows if a <= ts < b]
        cells.append(None if not sel else round(sum(sel) / len(sel), 2))
    out["hours"] = cells
    return out


# ---------------------------------------------------------------- status
def status():
    s = {"service": sh("systemctl", "is-active", SVC) or "unknown"}
    s["since"] = sh("systemctl", "show", "-p", "ActiveEnterTimestamp", "--value", SVC)
    s["restarts"] = sh("systemctl", "show", "-p", "NRestarts", "--value", SVC)
    st = fields(ask("status"))
    s["chain_id"] = st.get("chain_id")
    s["finalized"] = int(st["finalized"]) if st.get("finalized", "").isdigit() else None
    s["head"] = int(st["head"]) if st.get("head", "").isdigit() else None
    s["behind"] = int(st["behind"]) if st.get("behind", "").isdigit() else None
    s["validators"] = st.get("validators")
    s["network"] = cached("net", 10, network_height)
    pe = ask("peers")
    s["peers"] = pe.count("|connected|")
    kc = ask("keycheck")
    if not kc:
        s["role"] = "unknown"
    elif kc.startswith("observer") or "NOT in the active set" in kc:
        s["role"] = "follower"
    elif "match true" in kc:
        s["role"] = "validator"
    else:
        s["role"] = "key-mismatch"
    s["staking_address"] = conf_value("staking_address")
    # Zero-weight probation (from the chain's probation_height): the node appends
    # "probation stage S since H seen Q stage_from F" to `stake` while it applies.
    s["probation"] = None
    if s["staking_address"]:
        st_raw = ask("stake " + s["staking_address"])
        w = (st_raw or "").split()
        if "probation" in w:
            i = w.index("probation")
            try:
                s["probation"] = {"stage": int(w[i + 2]), "since": int(w[i + 4]),
                                  "seen": int(w[i + 6]), "stage_from": int(w[i + 8])}
            except (IndexError, ValueError):
                pass
    pk = fields(ask("pubkey").replace("\n", " "))
    s["consensus_pubkey"] = pk.get("pubkey")
    mem = sh("systemctl", "show", "-p", "MemoryCurrent", "--value", SVC)
    s["mem_mb"] = int(mem) // 1048576 if mem.isdigit() else None
    try:
        s["mem_total_mb"] = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") // 1048576
    except Exception:
        s["mem_total_mb"] = None
    try:
        du = shutil.disk_usage(PREFIX + "/data")
        s["disk_free_gb"], s["disk_total_gb"] = du.free // 2**30, du.total // 2**30
    except OSError:
        s["disk_free_gb"] = s["disk_total_gb"] = None
    rel = cached("rel", 3600, latest_release)
    mine = cached("mysha", 300, my_sha)
    s["version_latest"] = None if not rel["sha"] or not mine else (rel["sha"] == mine)
    s["release_tag"] = rel["tag"]
    s["uptime"] = uptime_summary()
    s["checked"] = int(time.time())
    return s


# ---------------------------------------------------------------- application
def rewards():
    """Node rewards 2027, read-only: the PUBLIC half of tcc-reward's key, its last heartbeat,
    and the reward server's status for that key. Never touches the private key."""
    try:
        pk = " ".join(open(REWARD_DIR + "/key.pub").read().split()[:2])
    except OSError:
        return {"joined": False, "installed": os.path.exists("/usr/local/bin/tcc-reward")}
    out = {"joined": True}
    try:
        out["last"] = json.load(open(REWARD_DIR + "/state.json")).get("last")
    except (OSError, ValueError):
        out["last"] = None
    from urllib.parse import quote
    try:
        with urllib.request.urlopen(REWARD_API + "/status?pk=" + quote(pk), timeout=10) as r:
            out["server"] = json.load(r)
    except urllib.error.HTTPError as e:
        out["server_error"] = "not registered on the reward server" if e.code == 404 else "reward server answered %d" % e.code
    except Exception:
        out["server_error"] = "reward server unreachable - try again later"
    return out


# ---------------------------------------------------------------- daily mining (auto-mint)
# The TCC account's sign-in TOKEN (never the password) is kept in MINE_FILE (mode 600, user tcc).
# A token cannot move coins (coins on chain need the wallet key, which is never here), and deleting
# the account or changing its e-mail asks for the password again. It mints only while this dashboard
# runs AND the node is healthy (running, in sync, connected).
_mine_lock = threading.Lock()


def mine_load():
    try:
        return json.load(open(MINE_FILE))
    except (OSError, ValueError):
        return {}


def mine_save(m):
    tmp = MINE_FILE + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(m, f)
    os.replace(tmp, MINE_FILE)


def account_call(path, body=None, token=None):
    h = {"Content-Type": "application/json", "User-Agent": "tcc-dashboard/1"}
    if token:
        h["Authorization"] = "Bearer " + token
    req = urllib.request.Request(ACCOUNT_API + path, data=json.dumps(body or {}).encode(), headers=h, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.load(e)
        except ValueError:
            return e.code, {}
    except Exception as e:
        return 0, {"msg": "account server unreachable (%s)" % type(e).__name__}


def mine_note(m, ok, msg):
    m["last"] = {"t": int(time.time()), "ok": ok, "msg": msg}
    m.setdefault("history", []).append(m["last"])
    m["history"] = m["history"][-30:]


def mine_signed_in(d):
    tok, user = d.get("token"), d.get("user")
    if not tok or not user:
        return None
    with _mine_lock:
        m = {"user": user, "token": tok, "on": True, "since": int(time.time()), "refreshed": int(time.time()), "due": 0}
        mine_note(m, True, "signed in")
        mine_save(m)
    _cache.pop("mining", None)
    return m


def mine_login(body):
    user, pwd = str(body.get("user", "")).strip(), str(body.get("pwd", ""))
    if not user or not pwd:
        return False, "enter your TCC account name and password", None
    code, r = account_call("/login", {"user": user, "pwd": pwd})
    if r.get("can_2fa") and r.get("ve"):
        return False, "enter the 6-digit code from your authenticator app", r["ve"]
    if code == 200 and r.get("result") and mine_signed_in(r.get("data") or {}):
        return True, "signed in as %s" % r["data"]["user"], None
    return False, r.get("msg") or "sign-in failed (%d)" % code, None


def mine_login_2fa(body):
    ve, ma = str(body.get("ve", "")).strip(), re.sub(r"\s", "", str(body.get("code", "")))
    if not ve or not ma:
        return False, "enter the 6-digit code"
    code, r = account_call("/login/2fa", {"ve": ve, "ma": ma})
    if code == 200 and r.get("result") and mine_signed_in(r.get("data") or {}):
        return True, "signed in as %s" % r["data"]["user"]
    return False, r.get("msg") or "code not accepted (%d)" % code


def mine_once():
    """One pass of the auto-mint loop. Returns quietly when there is nothing to do."""
    with _mine_lock:
        m = mine_load()
        if not m.get("token") or not m.get("on"):
            return
        now = int(time.time())
        if now < m.get("due", 0):
            return
        if not sample_ok():
            m["waiting"] = "node not healthy (stopped, behind or no peers): mining waits for it"
            mine_save(m)
            return
        m.pop("waiting", None)
        if now - m.get("refreshed", 0) > 86400:          # the token lives 30 days; renew it daily
            code, r = account_call("/refresh", {}, m["token"])
            if code == 200 and r.get("token"):
                m["token"], m["refreshed"] = r["token"], now
            elif code == 401:
                m.pop("token", None)
                mine_note(m, False, "signed out by the account server: sign in again")
                mine_save(m)
                return
        code, r = account_call("/mint", {}, m["token"])
        if code == 200 and r.get("result"):
            m["last_mint"], m["due"] = now, now + 86400 + 60
            mine_note(m, True, "minted - next session in 24 h")
        elif code == 429 and r.get("next_in_minutes") is not None:
            m["due"] = now + int(r["next_in_minutes"]) * 60 + 90
            mine_note(m, True, "session still running: next mint in %s" % _mins(int(r["next_in_minutes"])))
        elif code == 401:
            m.pop("token", None)
            mine_note(m, False, "sign-in expired: sign in again")
        else:
            m["due"] = now + 900
            mine_note(m, False, (r.get("msg") or "mint failed (%d)" % code) + " - retrying in 15 min")
        mine_save(m)
    _cache.pop("mining", None)


def _mins(n):
    return "%d h %02d min" % (n // 60, n % 60) if n >= 60 else "%d min" % n


def mining_loop():
    time.sleep(20)
    while True:
        try:
            mine_once()
        except Exception:
            pass
        time.sleep(120)


def mining_status():
    m = mine_load()
    return {"signed_in": bool(m.get("token")), "user": m.get("user"), "on": bool(m.get("on")),
            "last_mint": m.get("last_mint"), "due": m.get("due"), "waiting": m.get("waiting"),
            "last": m.get("last"), "history": (m.get("history") or [])[-10:][::-1], "node_ok": bool(sample_ok())}


def load_app():
    try:
        return json.load(open(APP_FILE))
    except Exception:
        return {}


def norm_addr(a):
    a = (a or "").strip()
    if not HEX64.match(a):
        return None
    a = a.lower()
    return a[2:] if a.startswith("0x") else a


def save_app(body):
    app = load_app()
    errors = []
    for k in ("owner", "payout"):
        v = norm_addr(body.get(k))
        if v is None:
            errors.append("%s: a TCC address is 64 hex characters (0x… optional)" % k)
        else:
            app[k] = v
    name = (body.get("name") or "").strip()
    if not (2 <= len(name) <= 40) or not re.match(r"^[\w .\-]+$", name):
        errors.append("node name: 2-40 letters, digits, space, dot or dash")
    else:
        app["name"] = name
    ip = (body.get("ip") or "").strip()
    if ip and not re.match(r"^[0-9a-fA-F:.]{3,45}$", ip):
        errors.append("public IP looks wrong")
    else:
        app["ip"] = ip
    try:
        c = float(body.get("commission", 5))
        assert 0 <= c <= 100
        app["commission_bps"] = int(round(c * 100))
    except Exception:
        errors.append("commission: a percentage from 0 to 100")
    app["contact"] = (body.get("contact") or "").strip()[:120]
    if errors:
        return None, errors
    # The vault (staking address) holds the stake and has NO private key: any fresh,
    # unused 32-byte address works. Chosen once and kept.
    app.setdefault("staking_address", secrets.token_hex(32))
    app["saved"] = int(time.time())
    tmp = APP_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(app, f, indent=2)
    os.replace(tmp, APP_FILE)
    return app, []


def application_packet():
    app = load_app()
    s = status()
    return {
        "chain_id": 91338,
        "node_name": app.get("name"),
        "public_ip": app.get("ip"),
        "p2p_port": 42600,
        "owner_address": app.get("owner"),
        "payout_address": app.get("payout"),
        "staking_address": app.get("staking_address"),
        "commission_bps": app.get("commission_bps"),
        "consensus_pubkey": s.get("consensus_pubkey"),
        "contact": app.get("contact"),
        "uptime_7d_percent": s["uptime"].get("7d"),
        "days_recorded": s["uptime"].get("days_recorded"),
        "node_height": s.get("finalized"),
        "release": s.get("release_tag"),
        "prepared_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "sign_link": sign_link(app, s.get("consensus_pubkey")),
    }


def sign_link(app, pk):
    """Wallet page that signs the registration once TCC has approved. The link carries
    the payout and a fingerprint of THIS node's key, so the page refuses an approval
    that differs from what this node prepared."""
    if not (app.get("staking_address") and app.get("payout") and pk):
        return None
    import hashlib
    fp = hashlib.sha256(bytes.fromhex(pk)).hexdigest()[:16]
    return "%s?vault=%s&payout=%s&pk=%s" % (WALLET_PAGE, app["staking_address"], app["payout"], fp)


def chain_stake(addr):
    r = ask("stake " + addr)
    if not r or r == "none" or r.startswith("err"):
        return None
    return fields(r)


def activate():
    """Point the node at its registered stake - only once the chain shows that stake."""
    app = load_app()
    vault = app.get("staking_address")
    if not vault:
        return False, "Save the application first."
    sa = chain_stake(vault)
    if not sa:
        return False, "The chain has no stake at %s yet. Wait until TCC confirms your registration is on chain." % vault
    if sa.get("owner", "").lower() != app.get("owner"):
        return False, "The stake at that address belongs to a different owner than your application. Nothing was changed."
    if conf_value("staking_address") == vault:
        return True, "Already set. Check the Status tab: the role should become validator once you enter the set (at an epoch boundary)."
    set_staking(vault)
    return True, "staking_address set. The node is restarting; in about a minute the Status tab shows the key check."


def set_staking(vault):
    text = open(CONF).read()
    if re.search(r'^\s*staking_address\s*=', text, re.M):
        text = re.sub(r'^\s*staking_address\s*=.*$', 'staking_address = "%s"' % vault, text, count=1, flags=re.M)
    else:
        text = re.sub(r'^(\s*\[node\]\s*)$', r'\1\nstaking_address = "%s"' % vault, text, count=1, flags=re.M)
    shutil.copy2(CONF, CONF + ".bak-dashboard")
    tmp = CONF + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, 0o600)
    os.replace(tmp, CONF)
    # A root-owned systemd path unit watches this file and restarts the node: the
    # dashboard itself has no privilege to do it.
    open(RESTART_REQ, "w").write(str(int(time.time())))


# ---------------------------------------------------------------- validator program
def vp_load():
    try:
        return json.load(open(VP_FILE))
    except (OSError, ValueError):
        return {}


def vp_save(d):
    tmp = VP_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f)
    os.replace(tmp, VP_FILE)


def my_cpk():
    pk = fields(ask("pubkey").replace("\n", " ")).get("pubkey") or ""
    return pk.lower() if re.fullmatch(r"[0-9a-fA-F]{3904}", pk) else None


def vp_vault(cpk):
    import hashlib
    return hashlib.sha256(VP_TAG + bytes.fromhex(cpk)).hexdigest()


def vp_adopt_once():
    """When TCC has registered a program stake for THIS node's key, point the node at it (one restart).
    Checks: consent on, no staking_address set yet, stake exists at the vault derived from our own key,
    its owner is the TCC program wallet, and the node is in sync."""
    d = vp_load()
    if not d.get("optin") or conf_value("staking_address") or len(VP_OWNER) != 64:
        return
    cpk = my_cpk()
    if not cpk:
        return
    vault = vp_vault(cpk)
    sa = chain_stake(vault)
    if not sa or sa.get("owner", "").lower().removeprefix("0x") != VP_OWNER:
        return
    st = fields(ask("status"))
    net = cached("net", 10, network_height)
    fin = int(st["finalized"]) if st.get("finalized", "").isdigit() else None
    if fin is None or net is None or net - fin > 3:
        return                      # wait until in sync: a restart while behind only costs more catch-up
    set_staking(vault)
    d.update({"adopted": int(time.time()), "vault": vault}); vp_save(d)


def vp_loop():
    time.sleep(60)
    while True:
        try:
            vp_adopt_once()
        except Exception as e:
            print("vp_adopt:", e, flush=True)
        time.sleep(600)


def vp_info():
    d = vp_load()
    out = {"optin": d.get("optin"), "asked": "optin" in d, "adopted": d.get("adopted"),
           "staking_address": conf_value("staking_address")}
    try:
        pk = " ".join(open(REWARD_DIR + "/key.pub").read().split()[:2])
    except OSError:
        out["error"] = "not joined: run  sudo tcc-reward link 0xYOUR_PAYOUT_WALLET  first"
        return out
    try:
        out["sent"] = json.load(open(REWARD_DIR + "/state.json")).get("vp")
    except (OSError, ValueError):
        out["sent"] = None
    from urllib.parse import quote
    try:
        with urllib.request.urlopen(REWARD_API + "/validator/status?pk=" + quote(pk), timeout=10) as r:
            out["road"] = json.load(r)
    except urllib.error.HTTPError as e:
        out["error"] = "not registered on the reward server" if e.code == 404 else "reward server answered %d" % e.code
    except Exception:
        out["error"] = "reward server unreachable - try again later"
    return out


# ---------------------------------------------------------------- http
class H(http.server.BaseHTTPRequestHandler):
    server_version = "tcc-dashboard"

    def log_message(self, *a):
        pass

    def _host_ok(self):
        # Defeat DNS rebinding: only answer requests addressed to localhost.
        host = (self.headers.get("Host") or "").rsplit(":", 1)[0].strip("[]")
        return host in ("127.0.0.1", "localhost", "::1")

    def _send(self, code, body, ctype="application/json"):
        b = body if isinstance(body, bytes) else (json.dumps(body) if ctype == "application/json" else body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype + ("; charset=utf-8" if "charset" not in ctype else ""))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'unsafe-inline' 'self'; style-src 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if not self._host_ok():
            return self._send(403, {"error": "open the dashboard as http://localhost:%d" % LISTEN[1]})
        if self.path == "/" or self.path.startswith("/?"):
            return self._send(200, PAGE, "text/html")
        if self.path == "/api/status":
            return self._send(200, status())
        if self.path == "/api/application":
            return self._send(200, {"app": load_app(), "packet": application_packet(), "support": SUPPORT})
        if self.path == "/api/mining":
            return self._send(200, mining_status())
        if self.path == "/api/rewards":
            return self._send(200, cached("rewards", 60, rewards))
        if self.path == "/api/vp":
            return self._send(200, cached("vp", 30, vp_info))
        if self.path == "/api/ip":
            return self._send(200, {"ip": cached("ip", 3600, public_ip)})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        # The custom header forces a CORS preflight, which this server never answers,
        # so another website open in the same browser cannot post here.
        if not self._host_ok() or self.headers.get("X-TCC-Dashboard") != "1":
            return self._send(403, {"error": "forbidden"})
        try:
            n = min(int(self.headers.get("Content-Length", "0")), 20000)
            body = json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            return self._send(400, {"error": "bad request"})
        if self.path == "/api/application":
            app, errors = save_app(body)
            return self._send(200 if app else 400, {"app": app, "errors": errors})
        if self.path == "/api/mining/login":
            ok, msg, ve = mine_login(body)
            threading.Thread(target=mine_once, daemon=True).start() if ok else None
            return self._send(200 if ok else 400, {"ok": ok, "message": msg, "ve": ve})
        if self.path == "/api/mining/2fa":
            ok, msg = mine_login_2fa(body)
            threading.Thread(target=mine_once, daemon=True).start() if ok else None
            return self._send(200 if ok else 400, {"ok": ok, "message": msg})
        if self.path == "/api/mining/toggle":
            with _mine_lock:
                m = mine_load()
                if m:
                    m["on"] = bool(body.get("on"))
                    if m["on"]:
                        m["due"] = 0
                    mine_note(m, True, "auto-mint " + ("on" if m["on"] else "off"))
                    mine_save(m)
            threading.Thread(target=mine_once, daemon=True).start()
            return self._send(200, {"ok": True})
        if self.path == "/api/mining/logout":
            with _mine_lock:
                try:
                    os.remove(MINE_FILE)
                except OSError:
                    pass
            return self._send(200, {"ok": True})
        if self.path == "/api/vp/optin":
            d = vp_load(); d.update({"optin": bool(body.get("on")), "at": int(time.time())}); vp_save(d)
            _cache.pop("vp", None)
            return self._send(200, {"ok": True, "optin": d["optin"]})
        if self.path == "/api/activate":
            ok, msg = activate()
            return self._send(200 if ok else 409, {"ok": ok, "message": msg})
        return self._send(404, {"error": "not found"})


PAGE = r"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>TCC node</title>
<style>
:root{--bg:#f6f4f9;--card:#fff;--ink:#23123a;--mute:#6b6080;--acc:#d2742f;--ok:#1f8a4c;--warn:#b7791f;--bad:#c0392b;--line:#ece7f3}
@media(prefers-color-scheme:dark){:root{--bg:#141019;--card:#1e1826;--ink:#efe9f7;--mute:#a497b8;--line:#2d2538}}
*{box-sizing:border-box}body{margin:0;font:15px/1.55 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;background:var(--bg);color:var(--ink)}
header{display:flex;align-items:center;gap:14px;padding:16px 22px;border-bottom:1px solid var(--line);background:var(--card)}
header h1{font-size:18px;margin:0;color:var(--acc)}#pill{font-size:13px;padding:3px 10px;border-radius:99px;background:var(--line)}
nav{display:flex;gap:4px;padding:0 18px;background:var(--card);border-bottom:1px solid var(--line)}
nav button{border:0;background:none;padding:12px 14px;font:inherit;color:var(--mute);cursor:pointer;border-bottom:2px solid transparent}
nav button.on{color:var(--ink);border-color:var(--acc)}
main{max-width:980px;margin:0 auto;padding:20px}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(210px,1fr));gap:12px}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:14px 16px}
.k{font-size:12px;color:var(--mute);text-transform:uppercase;letter-spacing:.04em}.v{font-size:22px;font-weight:600;margin-top:2px}.s{font-size:13px;color:var(--mute)}
.ok{color:var(--ok)}.warn{color:var(--warn)}.bad{color:var(--bad)}
h2{font-size:17px;margin:22px 0 8px}.card h3{margin:0 0 6px;font-size:15px}
#strip{display:flex;gap:1px;height:26px;margin-top:8px}#strip i{flex:1;border-radius:1px;background:var(--line)}
table{border-collapse:collapse;width:100%}td,th{padding:7px 8px;border-bottom:1px solid var(--line);text-align:left;vertical-align:top;font-size:14px}
label{display:block;font-size:13px;color:var(--mute);margin:10px 0 3px}input{width:100%;padding:9px 10px;border:1px solid var(--line);border-radius:8px;background:var(--bg);color:var(--ink);font:inherit}
button.p{background:var(--acc);color:#fff;border:0;border-radius:8px;padding:10px 16px;font:inherit;cursor:pointer;margin-top:12px}
button.g{background:none;border:1px solid var(--line);color:var(--ink);border-radius:8px;padding:9px 14px;font:inherit;cursor:pointer;margin:12px 6px 0 0}
code,.mono{font-family:ui-monospace,Menlo,monospace;font-size:12.5px;word-break:break-all}
.steps li{margin:6px 0}.note{background:var(--line);border-radius:10px;padding:10px 14px;font-size:14px}
.hide{display:none}
</style></head><body>
<header><h1>TCC node</h1><span id="pill">loading…</span><span class="s" id="checked"></span></header>
<nav><button data-t="status" class="on">Status</button><button data-t="rewards">Rewards</button><button data-t="mining">Mining</button><button data-t="rules">Rules</button><button data-t="validator">Validator roadmap</button></nav>
<main>
<section id="t-status">
  <div class="grid" id="cards"></div>
  <h2>Uptime</h2>
  <div class="card"><div id="uptxt" class="s"></div><div id="strip" title="last 7 days, one bar per hour"></div>
  <div class="s" style="margin-top:6px">Recorded every minute by this dashboard: the node counts as up when it is running, within 3 blocks of its peers and connected. TCC looks at this record before admitting a validator.</div></div>
  <h2>Network</h2>
  <div class="card s">Who is validating and how much failure the network can absorb: <a href="https://tccnetwork.github.io/node-releases/status.html" target="_blank" rel="noopener">network status</a>. Command line on the server: <code>sudo tcc-node-status</code></div>
</section>

<section id="t-rewards" class="hide">
  <div class="note"><b>Node rewards 2027:</b> 0.5 TCC for each fully online hour, rising to 1 TCC/h after 7 days in a row, up to 24 TCC a day. Offline for more than 15 minutes starts the streak again. Recorded every day and paid to your payout wallet after TCC mainnet launches (date to be announced) - <b>nothing to claim</b>. Planned for mainnet: a 10,000 TCC stake per rewarded node, which can be built up from rewards. Runs 1 January - 31 December 2027 (UTC).</div>
  <div class="grid" id="rwcards" style="margin-top:12px"></div>
  <div class="card" id="rwnote" style="margin-top:12px"></div>
  <p class="s">Command line on the server: <code>tcc-reward status</code> · Rules: <a href="https://pitoall.com/run-a-node/#rewards" target="_blank" rel="noopener">pitoall.com/run-a-node</a></p>
</section>

<section id="t-mining" class="hide">
  <div class="note"><b>Daily mining, automatic.</b> Sign in with your TCC account once: the dashboard presses MINT for you each time the 24-hour session ends - only while this dashboard and your node are running, in sync and connected. Your password is sent to TCC once and never stored; only the sign-in token is kept on this server (readable by the node user only). A token cannot move coins, and deleting the account or changing its e-mail still asks for the password.</div>
  <div class="card" id="mnbox" style="margin-top:12px"></div>
  <h2>Recent</h2>
  <div class="card"><table id="mnhist"></table></div>
</section>

<section id="t-rules" class="hide">
  <h2>What your node is today</h2>
  <div class="card">A <b>follower</b>: it downloads and checks every block itself and serves your own RPC on this machine. It signs nothing, so it can never be punished. It earns nothing either: rewards go to stake that validates.</div>
  <h2>Keys and roles - the part worth understanding</h2>
  <div class="card"><table>
   <tr><th>Role</th><th>Where it lives</th><th>What it can do</th></tr>
   <tr><td><b>Owner</b> wallet</td><td>your wallet app, <b>never on this server</b></td><td>the only key that can register, unbond, change payout or replace the node key</td></tr>
   <tr><td><b>Consensus</b> key</td><td><code>key_seed</code> in node.toml, on this server</td><td>signs blocks and votes; <b>cannot move a single coin</b></td></tr>
   <tr><td><b>Payout</b> wallet</td><td>any wallet you choose</td><td>receives the rewards; fixed on chain at registration</td></tr>
   <tr><td><b>Staking address</b> (vault)</td><td>on chain only</td><td>holds the stake; has no private key</td></tr>
  </table><p class="s">If this server is ever hacked, the attacker gets only the consensus key. Your owner wallet replaces it and your stake and rewards were never reachable. That is why this dashboard never asks for a private key or recovery phrase - <b>anyone who asks for yours is not TCC</b>.</p></div>
  <h2>How validation works</h2>
  <div class="card"><ul class="steps">
   <li>Blocks every ~10 s. A block is final when validators holding at least <b>2/3</b> of the voting weight sign it.</li>
   <li>No single validator counts for more than <b>1/3</b> of the vote, however large its stake.</li>
   <li>The validator set changes only at <b>epoch</b> boundaries (32 blocks, about 5 minutes), and at most <b>2</b> new validators join per epoch.</li>
   <li>Rewards: a validator in the active set earns <b>16% a year</b> on its stake (self-bond + delegations), paid to the payout wallet. Delegators earn their own rate separately.</li>
   <li>A validator that stops signing for <b>128 blocks</b> (~21 minutes) is jailed and stops earning until it is back.</li>
   <li>A new validator starts on <b>probation</b>: for 7 days it signs every block but its vote carries no weight, so it cannot stop the chain. If it signed at least <b>98%</b> of those blocks it graduates to 25% of its weight, then 50%, then full weight one day apart. It earns the standby rate (14%) while on probation. Being jailed puts it back at the start.</li>
  </ul></div>
  <h2>Three rules that end a validator</h2>
  <div class="card"><ol class="steps">
   <li><b>Never run two machines with the same key.</b> Two signatures at one height is double-signing: the stake is burned and the address is banned forever. This includes "testing the new server while the old one still runs".</li>
   <li><b>Never copy another node's <code>data/</code> folder.</b> Always sync from scratch.</li>
   <li><b>Never expose the node RPC</b> (port 43600) or this dashboard to the internet. Both have no login.</li>
  </ol></div>
  <h2>The path</h2>
  <div class="card"><ol class="steps">
   <li><b>Follower</b>: join the validator program (tab <i>Validator roadmap</i>), keep the node online 7 days in a row, with a KYC-verified account.</li>
   <li><b>Testnet validator</b>: TCC registers the node with TCC's own test stake - nothing to sign. The dashboard points the node at it by itself (one restart). 7 days of zero-weight probation, then full weight.</li>
   <li><b>Mainnet candidate</b>: 30 days as a stable testnet validator puts you first in line for mainnet (own stake; rules published before launch).</li>
  </ol><p class="s">Prefer your own stake now? Use the application at the bottom of <i>Validator roadmap</i>.</p><p class="s">Full guide: <a href="https://github.com/tccnetwork/node-releases/blob/main/GUIDE.md" target="_blank" rel="noopener">GUIDE.md</a></p></div>
</section>

<section id="t-validator" class="hide">
  <h2>Your validator roadmap</h2>
  <div class="card" id="vpcard"><span class="s">Loading…</span></div>
  <div class="card" style="margin-top:12px"><h3>Validator program</h3>
   <div class="s">TCC promotes nodes <b>one per day</b> and keeps community validators under <b>25%</b> of the vote, so a node that goes offline can never stop the chain. Nothing to sign, nothing to pay on testnet.</div>
   <div id="vpopt" style="margin-top:8px"></div></div>
  <details style="margin-top:18px"><summary class="s" style="cursor:pointer">Advanced: apply as a validator with your OWN stake</summary>
  <div class="note" style="margin-top:10px">Becoming a validator is by application while the network grows: a validator that goes offline can stop the chain for everyone, so TCC admits new validators one at a time. Nothing here needs a private key.</div>
  <h2>1 · Your application</h2>
  <div class="card">
   <label>Owner wallet address - the wallet that will sign the registration (keep it off this server)</label><input id="owner" placeholder="64 hex characters">
   <label>Payout wallet address - where rewards are paid (may be the same as owner)</label><input id="payout" placeholder="64 hex characters">
   <label>Node name</label><input id="name" maxlength="40" placeholder="e.g. hanoi-node-1">
   <label>Public IP of this server (optional - leave empty if it is behind NAT)</label><input id="ip">
   <label>Commission on delegators' rewards, %</label><input id="commission" type="number" min="0" max="100" step="0.5" value="5">
   <label>Contact (e-mail or Telegram) so TCC can reply</label><input id="contact" maxlength="120">
   <button class="p" id="save">Save</button> <span id="saveMsg" class="s"></span>
  </div>
  <h2>2 · Send it to TCC</h2>
  <div class="card"><div id="pk" class="s"></div>
   <button class="g" id="dl">Download application (.json)</button><button class="g" id="copy">Copy</button><a class="g" id="mail" style="display:inline-block;text-decoration:none;margin:12px 6px 0 0;padding:9px 14px;border:1px solid var(--line);border-radius:8px;color:var(--ink)">E-mail TCC</a>
   <p class="s">Attach the downloaded file to the e-mail. TCC replies with the next step and the amount to self-bond.</p></div>
  <h2>3 · When TCC approves: sign the registration</h2>
  <div class="card s">Open this link in the browser where your <b>owner</b> wallet is (it shows exactly what you sign and refuses anything that does not match this node):
   <div id="signlink" class="mono" style="margin-top:6px">save the application first</div>
   <button class="g" id="copylink">Copy link</button></div>
  <h2>4 · After the registration is on chain</h2>
  <div class="card"><div id="stake" class="s"></div><button class="p" id="act">Point this node at my stake</button> <span id="actMsg" class="s"></span>
   <p class="s">This writes your staking address into node.toml and restarts the node once. It refuses unless the chain already has that stake under your owner wallet.</p></div>
  </details>
</section>
</main>
<script>
const $=id=>document.getElementById(id), esc=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const fmt=n=>n==null?'–':Number(n).toLocaleString('en-US');
document.querySelectorAll('nav button').forEach(b=>b.onclick=()=>{document.querySelectorAll('nav button').forEach(x=>x.classList.toggle('on',x===b));
  ['status','rewards','mining','rules','validator'].forEach(t=>$('t-'+t).classList.toggle('hide',t!==b.dataset.t)); if(b.dataset.t==='validator'){loadApp();loadVP()} if(b.dataset.t==='rewards')loadRewards(); if(b.dataset.t==='mining')loadMining();});
const post=(u,b)=>fetch(u,{method:'POST',headers:{'Content-Type':'application/json','X-TCC-Dashboard':'1'},body:JSON.stringify(b||{})}).then(r=>r.json());
function card(k,v,s,cls){return `<div class="card"><div class="k">${k}</div><div class="v ${cls||''}">${v}</div><div class="s">${s||''}</div></div>`}
function dur(s){s=Math.max(0,s|0);const d=Math.floor(s/86400),h=Math.floor(s%86400/3600);return d?d+' d '+h+' h':h+' h'}
async function loadVP(){
  let v;try{v=await fetch('/api/vp').then(r=>r.json())}catch(e){$('vpcard').innerHTML='<span class="warn">dashboard unreachable</span>';return}
  const on=!!v.optin;
  $('vpopt').innerHTML=`Status: <b class="${on?'ok':'warn'}">${on?'joined':(v.asked?'not joined':'not asked yet')}</b>
    <button class="${on?'g':'p'}" id="vptog">${on?'Leave the program':'Join the program'}</button>
    ${v.sent?`<div class="s">Last sent to TCC ${new Date(v.sent.t*1000).toLocaleString()}: ${v.sent.ok?'<span class="ok">received</span>':'<span class="warn">'+esc(v.sent.error||'error')+'</span>'}</div>`:(on?'<div class="s">The reward service sends your choice to TCC within 5 minutes.</div>':'')}`;
  $('vptog').onclick=async()=>{if(on&&!confirm('Leave the validator program? A program stake, if any, is withdrawn and the node becomes a follower again.'))return;
    await post('/api/vp/optin',{on:!on});setTimeout(loadVP,300)};
  if(v.error||!v.road){$('vpcard').innerHTML=`<span class="warn">${esc(v.error||'no data yet')}</span>`;return}
  const R=v.road,t1=R.tier1,t2=R.tier2,ck=b=>b?'<span class="ok">✔</span>':'<span class="s">○</span>';
  const pct=Math.min(100,Math.round(100*t1.streak_secs/t1.streak_needed));
  const step=(n,title,body,cur,done)=>`<div style="display:flex;gap:12px;padding:10px 0;border-bottom:1px solid var(--line)">
     <div style="min-width:30px;height:30px;border-radius:99px;display:flex;align-items:center;justify-content:center;font-weight:600;
       background:${done?'var(--ok)':cur?'var(--acc)':'var(--line)'};color:${done||cur?'#fff':'var(--mute)'}">${done?'✔':n}</div>
     <div style="flex:1"><b>${title}</b>${cur?' <span class="s">(you are here)</span>':''}<div class="s">${body}</div></div></div>`;
  const vsDays=t2.validator_since?Math.floor((Date.now()/1000-t2.validator_since)/86400):0;
  $('vpcard').innerHTML=
    step(1,'Follower - testnet 91338',
      `${ck(t1.optin)} joined the validator program<br>${ck(t1.kyc_active)} account KYC-verified and rewards <i>active</i><br>
       ${ck(t1.streak_secs>=t1.streak_needed)} online 7 days in a row: ${dur(t1.streak_secs)} of 7 d
       <div style="height:6px;background:var(--line);border-radius:9px;margin:4px 0 2px"><div style="height:6px;width:${pct}%;background:var(--acc);border-radius:9px"></div></div>
       ${t1.queue_position&&R.tier===1&&t1.optin&&t1.kyc_active?`Place in line: <b>${t1.queue_position}</b> (TCC promotes one node per day while the chain is healthy).`:''}
       ${R.reason?'<br><span class="warn">'+esc(R.reason)+'</span>':''}${R.stage==='demoted'?'<br><span class="warn">The program stake was withdrawn. Keep the node stable for a week, then e-mail help.tcc.network@gmail.com to be considered again.</span>':''}`,
      R.tier===1,R.tier>1)+
    step(2,'Testnet validator',
      `TCC registers this node with a ${fmt(t2.self_stake_tcc)} TCC test stake (owned by TCC) - nothing to sign.
       The dashboard then points the node at it by itself (one restart).<br>
       7 days of <b>probation</b> at zero weight (sign at least 98% of blocks), then weight 25% → 50% → 100%, one day each.
       ${t2.vault?`<br>Stake address <span class="mono">${esc(t2.vault)}</span>`:''}
       ${t2.validator_since?`<br>Validator for <b>${vsDays}</b> of ${t2.days_needed} days · jailed ${t2.jails_7d}× in the last 7 days (3 = stake withdrawn)`:''}
       ${v.adopted?'<br><span class="ok">Node pointed at the stake '+new Date(v.adopted*1000).toLocaleString()+'</span>':''}`,
      R.tier===2,R.tier>2)+
    step(3,'Mainnet validator',
      `After ${t2.days_needed} days as a stable testnet validator you are first in line for mainnet. ${esc(R.tier3.note)}`,
      R.tier===3,false);
}
let S={};
async function refresh(){
  try{S=await fetch('/api/status').then(r=>r.json())}catch(e){$('pill').textContent='dashboard unreachable';return}
  const gap=(S.network!=null&&S.finalized!=null)?S.network-S.finalized:null;
  let verdict='healthy',cls='ok';
  if(S.service!=='active'){verdict='node stopped';cls='bad'}else if(S.finalized==null){verdict='starting / syncing';cls='warn'}
  else if(gap!=null&&gap>3){verdict='catching up';cls='warn'}else if(S.peers===0){verdict='no peers';cls='bad'}else if(S.role==='key-mismatch'){verdict='KEY MISMATCH';cls='bad'}
  $('pill').textContent=verdict;$('pill').className=cls;
  $('checked').textContent='updated '+new Date(S.checked*1000).toLocaleTimeString();
  const sync=gap==null?'–':gap<=3?'in sync':fmt(gap)+' behind';
  const eta=gap>100?'about '+Math.round(gap/256)+' min at ~256 blocks/min':'';
  const role={follower:'Follower',validator:'Validator','key-mismatch':'Key mismatch',unknown:'–'}[S.role];
  const disk=S.disk_free_gb==null?'–':S.disk_free_gb+' GB free';
  $('cards').innerHTML=
    card('Service',S.service==='active'?'Running':esc(S.service),S.restarts>0?'restarted '+S.restarts+'× since boot':'',S.service==='active'?'ok':'bad')+
    card('Sync',sync,'your block '+fmt(S.finalized)+' · network '+fmt(S.network)+(eta?' · '+eta:''),gap!=null&&gap<=3?'ok':'warn')+
    card('Peers',fmt(S.peers),S.peers>=2?'connected':S.peers===1?'only one - fragile':'check port 42600',S.peers>=2?'ok':S.peers===1?'warn':'bad')+
    card('Role',role,S.role==='follower'?'verifies, signs nothing':S.role==='validator'?(S.probation?probText(S.probation,S.finalized):'key matches the registration'):S.role==='key-mismatch'?'this node cannot vote':'',S.role==='key-mismatch'?'bad':'')+
    card('Memory',S.mem_mb==null?'–':fmt(S.mem_mb)+' MB','of '+fmt(S.mem_total_mb)+' MB')+
    card('Disk',disk,'of '+fmt(S.disk_total_gb)+' GB',S.disk_free_gb!=null&&S.disk_free_gb<20?'bad':S.disk_free_gb<50?'warn':'')+
    card('Version',S.version_latest==null?'–':S.version_latest?'Latest':'Update available',S.version_latest===false?'sudo bash install-node.sh --upgrade':esc(S.release_tag||''),S.version_latest===false?'warn':'ok')+
    card('Uptime 7 days',S.uptime['7d']==null?'–':S.uptime['7d']+'%','recorded for '+S.uptime.days_recorded+' days',S.uptime['7d']>=99?'ok':S.uptime['7d']>=95?'warn':'bad');
  $('uptxt').textContent=`24 h: ${S.uptime['24h']??'–'}% · 7 days: ${S.uptime['7d']??'–'}% · 30 days: ${S.uptime['30d']??'–'}%`;
  $('strip').innerHTML=S.uptime.hours.map(v=>`<i style="background:${v==null?'var(--line)':v>=.99?'var(--ok)':v>=.5?'var(--warn)':'var(--bad)'}"></i>`).join('');
}
// Probation: 7 days (60,480 blocks) at weight 0 signing >= 98 %, then 25 % and 50 % for a day each.
function probText(p,fin){
  if(p.stage===0){const el=Math.max(0,(fin||0)-p.since),pct=el?Math.min(100,100*p.seen/el).toFixed(1):'-',left=Math.max(0,60480-el);
    return `probation: weight 0, signed ${pct}% of ${el} blocks (98% needed), ~${(left*10/86400).toFixed(1)} days left`}
  const left=Math.max(0,(p.stage===1?2:1)*8640-Math.max(0,(fin||0)-p.stage_from));
  return `ramping up: ${p.stage===1?'25':'50'}% of its weight, full weight in ~${(left*10/86400).toFixed(1)} days`}
const T3=n=>n==null?'–':Number(n).toLocaleString('en-US',{maximumFractionDigits:3});
async function loadRewards(){
  let d; try{d=await fetch('/api/rewards').then(r=>r.json())}catch(e){$('rwnote').textContent='dashboard unreachable';return}
  const S2=d.server, note=$('rwnote');
  if(!d.joined){$('rwcards').innerHTML='';
    note.innerHTML=d.installed?`This node has not joined yet. On the server run:<pre class="mono">sudo tcc-reward link 0xYOUR_PAYOUT_WALLET</pre>then open the link it prints on the device where that wallet is, and sign. Your payout wallet must belong to a KYC-verified TCC account, or have at least 10,000 TCC delegated. Not verified yet? Link anyway: your uptime counts towards priority KYC.`
      :'The reward tool is not installed. Update the node: <code>sudo bash install-node.sh --upgrade</code>';return}
  if(!S2){$('rwcards').innerHTML='';note.innerHTML=`<span class="warn">${esc(d.server_error)}</span>`+(d.server_error&&d.server_error.startsWith('not registered')?'<br>Run <code>sudo tcc-reward link 0xYOUR_PAYOUT_WALLET</code> again.':'');return}
  const st=S2.status, stCls={active:'ok',waitlist:'warn',candidate:'warn',registered:'warn',rejected:'bad'}[st]||'';
  const stTxt={active:'Active',waitlist:'Waitlist',candidate:'Candidate',registered:'Not linked yet',rejected:'Rejected'}[st]||esc(st);
  const pr=st==='candidate'?(S2.kyc_priority?'reached':Math.min(120,S2.streak_hours)+' of 120 h'):null;
  $('rwcards').innerHTML=
    card('Status',stTxt,esc(S2.reason||(st==='active'?'earning':'')),stCls)+
    card('Online',S2.online?'Yes':'No',S2.online?'streak '+S2.streak_hours+' h':'no heartbeat in the last 15 min',S2.online?'ok':'bad')+
    card('Rate now',T3(S2.rate_now)+' TCC/h',S2.program.started?'per fully online hour':'program starts 1 Jan 2027 UTC')+
    card('Earned today',T3(S2.earned_today)+' TCC','UTC day')+
    card('Earned total',T3(S2.earned_total)+' TCC','paid '+T3(S2.paid_total)+' TCC',S2.paid_total>0?'ok':'')+
    (pr?card('KYC priority',pr==='reached'?'Reached':pr,pr==='reached'?'email help.tcc.network@gmail.com':'5 days online in a row',pr==='reached'?'ok':''):'');
  const L=d.last, last=L?`Last heartbeat ${new Date(L.t*1000).toLocaleString()}: ${L.counted?'<span class="ok">counted</span>':'<span class="warn">not counted - '+esc(L.reason||'')+'</span>'}`:'No heartbeat sent yet (the tcc-reward service sends one every 5 minutes).';
  let msg='';
  if(st==='registered')msg='<b>Finish linking:</b> run <code>sudo tcc-reward link '+esc(S2.payout)+'</code> again and sign the link it prints with that wallet within 24 hours.<br>';
  if(st==='candidate')msg=S2.kyc_priority?'<b>You reached 5 days online in a row.</b> Email <b>help.tcc.network@gmail.com</b> with your payout wallet to get your KYC reviewed first (KYC is done in the TCC Network app).<br>'
    :'Your wallet is not KYC-verified and has less than 10,000 TCC delegated, so it does not earn yet. Keep the node online: after 5 days in a row you can ask for priority KYC (done in the TCC Network app).<br>';
  if(st==='waitlist')msg='All 500 places are taken; you are on the waitlist and join automatically when a place frees up.<br>';
  note.innerHTML=msg+'Payout wallet <span class="mono">'+esc(S2.payout)+'</span><br>'+last;
}
let VE='';
const hms=s=>{s=Math.max(0,Math.round(s));return String(Math.floor(s/3600)).padStart(2,'0')+':'+String(Math.floor(s%3600/60)).padStart(2,'0')+':'+String(s%60).padStart(2,'0')};
async function loadMining(){
  let d; try{d=await fetch('/api/mining').then(r=>r.json())}catch(e){$('mnbox').textContent='dashboard unreachable';return}
  const box=$('mnbox');
  if(!d.signed_in){
    box.innerHTML=(d.last&&!d.last.ok?`<p class="warn">${esc(d.last.msg)}</p>`:'')+(VE?
      `<label>6-digit code from your authenticator app</label><input id="mncode" inputmode="numeric" autocomplete="one-time-code" maxlength="8"><button class="p" id="mngo2">Confirm</button> <span id="mnmsg" class="s"></span>`:
      `<label>TCC account name</label><input id="mnuser" autocomplete="username"><label>Password</label><input id="mnpwd" type="password" autocomplete="current-password"><button class="p" id="mngo">Sign in and start auto-mint</button> <span id="mnmsg" class="s"></span>`);
    if(VE){$('mngo2').onclick=async()=>{const r=await post('/api/mining/2fa',{ve:VE,code:$('mncode').value});$('mnmsg').innerHTML=`<span class="${r.ok?'ok':'bad'}">${esc(r.message)}</span>`;if(r.ok){VE='';setTimeout(loadMining,1500)}}}
    else $('mngo').onclick=async()=>{$('mnmsg').textContent='signing in…';const r=await post('/api/mining/login',{user:$('mnuser').value,pwd:$('mnpwd').value});$('mnpwd').value='';
      if(r.ve){VE=r.ve;return loadMining()}$('mnmsg').innerHTML=`<span class="${r.ok?'ok':'bad'}">${esc(r.message)}</span>`;if(r.ok)setTimeout(loadMining,1500)};
    $('mnhist').innerHTML='';return}
  const now=Date.now()/1000, left=d.due?d.due-now:null;
  let state=!d.on?'<span class="warn">Auto-mint is off</span>':d.waiting?'<span class="warn">Waiting: '+esc(d.waiting)+'</span>':!d.node_ok?'<span class="warn">Waiting for the node to be healthy</span>':
    left!=null&&left>0?'<span class="ok">Mining</span> - next MINT in <b id="mnleft">'+hms(left)+'</b>':'<span class="ok">Minting now…</span>';
  box.innerHTML=`<div class="k">Account</div><div class="v">${esc(d.user)}</div><p>${state}</p>`+
    (d.last_mint?`<p class="s">Last mint by this dashboard: ${new Date(d.last_mint*1000).toLocaleString()}</p>`:'')+
    `<button class="g" id="mntog">${d.on?'Turn auto-mint off':'Turn auto-mint on'}</button><button class="g" id="mnout">Sign out</button>`;
  $('mntog').onclick=async()=>{await post('/api/mining/toggle',{on:!d.on});setTimeout(loadMining,1200)};
  $('mnout').onclick=async()=>{if(!confirm('Sign out and stop auto-mint? The token is deleted from this server.'))return;await post('/api/mining/logout');loadMining()};
  $('mnhist').innerHTML=(d.history||[]).map(h=>`<tr><td class="s">${new Date(h.t*1000).toLocaleString()}</td><td class="${h.ok?'':'bad'}">${esc(h.msg)}</td></tr>`).join('')||'<tr><td class="s">nothing yet</td></tr>';
}
setInterval(()=>{const e=$('mnleft');if(e&&!$('t-mining').classList.contains('hide')){const p=e.textContent.split(':').map(Number),s=p[0]*3600+p[1]*60+p[2]-1;if(s<=0)loadMining();else e.textContent=hms(s)}},1000);
setInterval(()=>{if(!$('t-mining').classList.contains('hide')&&!document.activeElement.matches('input'))loadMining()},30000);
async function loadApp(){
  const d=await fetch('/api/application').then(r=>r.json()), a=d.app||{};
  for(const k of ['owner','payout','name','ip','contact'])if(a[k]!=null&&!$(k).value)$(k).value=a[k];
  if(a.commission_bps!=null)$('commission').value=a.commission_bps/100;
  if(!$('ip').value)fetch('/api/ip').then(r=>r.json()).then(x=>{if(!$('ip').value)$('ip').value=x.ip||''});
  const p=d.packet, txt=JSON.stringify(p,null,2);
  $('pk').innerHTML=p.consensus_pubkey?`This node's consensus <b>public</b> key (safe to share): <div class="mono" style="max-height:70px;overflow:auto;margin-top:4px">${esc(p.consensus_pubkey)}</div>Staking address chosen for you: <span class="mono">${esc(p.staking_address||'save first')}</span>`:'The node is not answering yet - the key appears once it runs.';
  $('dl').onclick=()=>{const u=URL.createObjectURL(new Blob([txt],{type:'application/json'}));const l=document.createElement('a');l.href=u;l.download='tcc-validator-application-'+(p.node_name||'node')+'.json';l.click()};
  $('copy').onclick=()=>navigator.clipboard.writeText(txt).then(()=>$('copy').textContent='Copied');
  $('mail').href='mailto:'+d.support+'?subject='+encodeURIComponent('Validator application: '+(p.node_name||''))+'&body='+encodeURIComponent(
    `Node name: ${p.node_name}\nPublic IP: ${p.public_ip?p.public_ip+':42600':'none (behind NAT)'}\nOwner: ${p.owner_address}\nPayout: ${p.payout_address}\nStaking address: ${p.staking_address}\nCommission: ${(p.commission_bps||0)/100}%\nUptime 7 days: ${p.uptime_7d_percent}% (${p.days_recorded} days recorded)\nContact: ${p.contact}\n\nThe full application, with the consensus public key, is attached as a .json file.`);
  $('signlink').innerHTML=p.sign_link?`<a href="${esc(p.sign_link)}" target="_blank" rel="noopener">${esc(p.sign_link)}</a>`:'save the application first';
  $('copylink').onclick=()=>p.sign_link&&navigator.clipboard.writeText(p.sign_link).then(()=>$('copylink').textContent='Copied');
  $('stake').innerHTML=S.staking_address?`This node acts for stake <span class="mono">${esc(S.staking_address)}</span>.`:'Not set yet - the node runs as a follower.';
}
$('save').onclick=async()=>{const b={};for(const k of ['owner','payout','name','ip','contact','commission'])b[k]=$(k).value;
  const r=await post('/api/application',b);$('saveMsg').innerHTML=r.errors&&r.errors.length?'<span class="bad">'+r.errors.map(esc).join('<br>')+'</span>':'<span class="ok">Saved</span>';loadApp()};
$('act').onclick=async()=>{if(!confirm('Point this node at your registered stake and restart it once?'))return;const r=await post('/api/activate');$('actMsg').innerHTML=`<span class="${r.ok?'ok':'bad'}">${esc(r.message)}</span>`};
refresh();setInterval(refresh,10000);
{const b=document.querySelector('nav button[data-t="'+location.hash.slice(1)+'"]');if(b)b.click();}
</script></body></html>"""


if __name__ == "__main__":
    threading.Thread(target=uptime_loop, daemon=True).start()
    threading.Thread(target=mining_loop, daemon=True).start()
    threading.Thread(target=vp_loop, daemon=True).start()
    srv = http.server.ThreadingHTTPServer(LISTEN, H)
    print("tcc-dashboard on http://%s:%d" % LISTEN, flush=True)
    srv.serve_forever()
TCC_DASHBOARD_EOF
  chmod 755 /usr/local/bin/tcc-dashboard
  mkdir -p "$PREFIX/dashboard"; chown tcc:tcc "$PREFIX/dashboard"; chmod 700 "$PREFIX/dashboard"
  printf '%s\n' \
    '[Unit]' \
    'Description=TCC node dashboard (127.0.0.1:8090)' \
    "After=network-online.target $SVC.service" \
    '' \
    '[Service]' \
    'User=tcc' 'Group=tcc' \
    'ExecStart=/usr/bin/env python3 /usr/local/bin/tcc-dashboard' \
    'Restart=always' 'RestartSec=5' \
    'NoNewPrivileges=yes' 'ProtectSystem=strict' "ReadWritePaths=$PREFIX" 'ProtectHome=yes' \
    'PrivateTmp=yes' 'PrivateDevices=yes' 'ProtectKernelTunables=yes' 'ProtectControlGroups=yes' \
    'RestrictSUIDSGID=yes' 'MemoryMax=200M' \
    '' \
    '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/tcc-dashboard.service
  # The dashboard cannot restart the node itself: it drops a request file and this
  # root-owned path unit does exactly one thing with it.
  printf '%s\n' \
    '[Unit]' 'Description=Restart tcc-node when the dashboard asks (after setting staking_address)' '' \
    '[Path]' "PathExists=$PREFIX/dashboard/restart-request" '' \
    '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/tcc-node-restart.path
  printf '%s\n' \
    '[Unit]' 'Description=Restart tcc-node on dashboard request' '' \
    '[Service]' 'Type=oneshot' \
    "ExecStart=/bin/rm -f $PREFIX/dashboard/restart-request" \
    "ExecStart=/bin/systemctl restart $SVC" > /etc/systemd/system/tcc-node-restart.service
  # tcc-reward : node rewards 2027 (uptime bonus). Idle until the owner runs
  #              `sudo tcc-reward link 0xPAYOUT`; then a signed heartbeat every 5 minutes.
  #              Its own key in /var/lib/tcc-reward — never the node's key_seed.
  cat > /usr/local/bin/tcc-reward <<'TCC_REWARD_EOF'
#!/usr/bin/env python3
"""tcc-reward — TCC node rewards 2027 (uptime bonus) on this node.

  sudo tcc-reward link 0xYOUR_PAYOUT_WALLET   # join: prints a code + a link to sign with your wallet
  tcc-reward status                          # your streak, rate and earnings
  sudo tcc-reward validator on|off           # validator program consent (asked once at link)
  (service) tcc-reward run                   # heartbeat every 5 minutes, started by systemd

What it does: keeps its own reward key in /var/lib/tcc-reward (NOT the node's consensus key),
and every 5 minutes sends a signed heartbeat with this node's height and the hash of a
recent block the server picked at random. It reads only the node's local RPC; it never
reads or sends key_seed, wallet keys or anything else from this machine.
"""
import base64, json, os, re, subprocess, sys, time, urllib.request

API = os.environ.get("TCC_REWARD_API", "https://pitoall.com/run-a-node/api/rewards")
LINK_PAGE = "https://network3.pitoall.com/wallet/node-reward.html"
DIR = os.environ.get("TCC_REWARD_DIR", "/var/lib/tcc-reward")
CONF = os.environ.get("TCC_NODE_CONF", "/opt/tcc/node.toml")
NS = "tcc-node-reward"
KEY = f"{DIR}/key"
STATE = f"{DIR}/state.json"
EVERY = 300
# Community validator program consent, shared with the dashboard (same user, tcc).
VP_FILE = os.environ.get("TCC_VP_FILE", os.environ.get("TCC_DASH_DIR", "/opt/tcc/dashboard") + "/validator-program.json")
VP_RESEND = 6 * 3600
VP_TEXT = """TCC community validator program (testnet 91338)
  When this node has been online 7 days in a row and your account is KYC-verified, TCC can
  register it as a TESTNET validator, with TCC's own 1,000 TCC test stake. Nothing to sign,
  nothing to pay: the dashboard points the node at that stake by itself (one restart).
  A validator votes on blocks. If it goes offline it is paused (jailed); 3 pauses in 7 days
  or 3 days offline and TCC withdraws the stake - your node just becomes a follower again.
  Rewards go to your payout wallet. Stable validators are first in line for MAINNET later
  (with their own stake). Change any time:  sudo tcc-reward validator on|off"""

# Heartbeats must leave from the same IP our peers see on p2p, and p2p to our public peers is IPv4.
# On dual-stack hosts HTTPS would otherwise prefer IPv6 and the IPs would not match.
import socket as _socket
_orig_gai = _socket.getaddrinfo
def _v4_first(host, *a, **k):
    res = _orig_gai(host, *a, **k)
    v4 = [r for r in res if r[0] == _socket.AF_INET]
    return v4 or res
_socket.getaddrinfo = _v4_first


def load():
    try:
        return json.load(open(STATE))
    except (OSError, ValueError):
        return {}


def save(st):
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, STATE)


def rpc_addr():
    try:
        for line in open(CONF):
            m = re.match(r'\s*rpc\s*=\s*"([^"]+)"', line)
            if m:
                return m.group(1)
    except OSError:
        pass
    return "127.0.0.1:43600"


def line_rpc(cmd):
    import socket
    host, port = rpc_addr().rsplit(":", 1)
    with socket.create_connection((host, int(port)), 4) as s:
        s.sendall((cmd + "\n").encode()); s.settimeout(4)
        buf = b""
        while len(buf) < 64000:
            chunk = s.recv(8192)
            if not chunk:
                break
            buf += chunk
            if buf.endswith(b"\n"):
                break
        return buf.decode("ascii", "replace").strip()


def ensure_key():
    os.makedirs(DIR, exist_ok=True)
    if not os.path.exists(KEY):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "tcc-node-reward", "-f", KEY], check=True)
    return " ".join(open(KEY + ".pub").read().split()[:2])


def sign(msg):
    p = subprocess.run(["ssh-keygen", "-Y", "sign", "-f", KEY, "-n", NS], input=msg.encode(),
                       capture_output=True, check=True)
    return base64.b64encode(p.stdout).decode()


def post(path, body):
    req = urllib.request.Request(API + path, data=json.dumps(body).encode(),
                                 headers={"content-type": "application/json", "user-agent": "tcc-reward/1"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.load(e)
        except ValueError:
            return e.code, {"error": str(e)}


def get(path):
    req = urllib.request.Request(API + path, headers={"user-agent": "tcc-reward/1"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.load(e)
        except ValueError:
            return e.code, {"error": str(e)}


def vp_load():
    try:
        return json.load(open(VP_FILE))
    except (OSError, ValueError):
        return {}


def vp_set(on):
    os.makedirs(os.path.dirname(VP_FILE), exist_ok=True)
    d = vp_load(); d.update({"optin": bool(on), "at": int(time.time())})
    tmp = VP_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f)
    os.replace(tmp, VP_FILE)
    if os.geteuid() == 0:
        subprocess.run(["chown", "tcc:tcc", VP_FILE], check=False)


def consensus_pubkey():
    r = line_rpc("pubkey").split()
    pk = r[r.index("pubkey") + 1] if "pubkey" in r and r.index("pubkey") + 1 < len(r) else (r[0] if len(r) == 1 else "")
    return pk.lower() if re.fullmatch(r"[0-9a-fA-F]{3904}", pk or "") else None


def vp_sync(st, force=False):
    """Send the consent (and this node's consensus PUBLIC key) when it changed, else every 6 h."""
    d = vp_load()
    if "optin" not in d:
        return
    cpk = consensus_pubkey()
    if not cpk:
        return
    import hashlib
    h = hashlib.sha256(bytes.fromhex(cpk)).hexdigest()
    optin = "1" if d["optin"] else "0"
    last = st.get("vp") or {}
    if not force and last.get("optin") == optin and last.get("cpk") == h and last.get("ok") \
            and time.time() - last.get("t", 0) < VP_RESEND:
        return
    ts = str(int(time.time()))
    code, r = post("/validator/optin", {"pk": " ".join(open(KEY + ".pub").read().split()[:2]), "ts": ts,
                                        "optin": optin, "cpk": cpk, "sig": sign(f"{NS} vp-optin {ts} {optin} {h}")})
    st["vp"] = {"t": int(ts), "optin": optin, "cpk": h, "ok": code == 200, "error": None if code == 200 else r.get("error")}
    save(st)


def cmd_validator(arg):
    if arg not in ("on", "off"):
        sys.exit("usage: sudo tcc-reward validator on|off")
    vp_set(arg == "on")
    st = load()
    if os.path.exists(KEY) and st.get("payout"):
        try:
            vp_sync(st, force=True)
        except Exception as e:
            print(f"saved; the server will be told on the next heartbeat ({e})")
    _fix_owner()
    print("Validator program: " + ("ON - TCC may promote this node when it qualifies." if arg == "on"
                                   else "OFF - this node stays a follower (a program stake, if any, is withdrawn)."))


def ask_vp_consent():
    """Asked once, at link. Non-interactive installs keep the default (off) - change later."""
    if "optin" in vp_load():
        return
    flag = os.environ.get("TCC_VALIDATOR_OPTIN", "").lower()
    if flag in ("1", "yes", "on", "0", "no", "off"):
        vp_set(flag in ("1", "yes", "on")); return
    if not sys.stdin.isatty():
        return
    print("\n" + VP_TEXT + "\n")
    a = input("Join the validator program? [Y/n] ").strip().lower()
    vp_set(a in ("", "y", "yes"))
    print("Validator program: " + ("ON" if a in ("", "y", "yes") else "OFF") + "  (sudo tcc-reward validator on|off)")


def cmd_link(payout):
    payout = payout.strip().lower()
    if not re.fullmatch(r"0x[0-9a-f]{64}", payout):
        sys.exit("payout must be a 0x… TCC wallet address (64 hex characters)")
    pk = ensure_key()
    ts = str(int(time.time()))
    code, r = post("/register", {"pk": pk, "payout": payout, "ts": ts, "sig": sign(f"{NS} register {payout} {ts}")})
    if code != 200:
        sys.exit(f"registration failed: {r.get('error', r)}")
    st = load(); st["payout"] = payout; save(st)
    ask_vp_consent()
    _fix_owner()
    if r.get("status") in ("active", "waitlist", "candidate"):
        print(f"This node is already linked ({r['status']}) with this wallet.")
        return
    print(f"""
Node registered. Now prove the payout wallet is yours (within 24 hours):

  1. Open on the device where your TCC wallet is:
     {LINK_PAGE}?code={r['code']}
  2. Sign with the wallet {payout}

Your code: {r['code']}
Eligible: a KYC-verified TCC account, or at least 10,000 TCC delegated from this wallet.
Not verified yet? Link anyway: your uptime is counted, and after 5 days online in a row you can
email help.tcc.network@gmail.com with your payout wallet for priority KYC (KYC is done in the
TCC Network app). Run the node for the long term on a stable connection and power supply; if your
internet or electricity is unreliable, rent a small VPS instead.
Rewards count from 1 January 2027 (UTC). Check progress with:  tcc-reward status
""")


def cmd_status():
    try:
        pk = " ".join(open(KEY + ".pub").read().split()[:2])
    except OSError:
        sys.exit("not joined yet: sudo tcc-reward link 0xYOUR_PAYOUT_WALLET")
    from urllib.parse import quote
    code, r = get("/status?pk=" + quote(pk))
    if code != 200:
        sys.exit(f"status: {r.get('error', r)}")
    print(f"status       {r['status']}" + (f" — {r['reason']}" if r.get("reason") else ""))
    print(f"payout       {r['payout']}  ({r.get('basis') or '-'})")
    print(f"online       {'yes' if r['online'] else 'NO'} · streak {r['streak_hours']} h · rate {r['rate_now']:.3f} TCC/h")
    if r["status"] == "candidate":
        h = r["streak_hours"]
        print("kyc priority " + ("YES - email help.tcc.network@gmail.com with your payout wallet to get your KYC reviewed first"
                                 if r.get("kyc_priority") else f"after 5 days online in a row ({h} of 120 h so far; going offline over 15 min restarts the count)"))
    print(f"earned       today {r['earned_today']:.3f} · total {r['earned_total']:.3f} · paid {r['paid_total']:.3f} TCC")
    if not r["program"]["started"]:
        print("program      starts 2027-01-01 00:00 UTC (heartbeats before that only keep you connected)")
    d = vp_load(); vs = load().get("vp") or {}
    print("validator    " + ("program ON" if d.get("optin") else "program OFF" if "optin" in d else "not asked yet")
          + ("" if not vs else " · server " + ("ok" if vs.get("ok") else "error: " + str(vs.get("error"))))
          + "  (sudo tcc-reward validator on|off)")
    last = load().get("last")
    if last:
        print(f"last beat    {time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(last['t']))} — "
              f"{'counted' if last.get('counted') else 'NOT counted: ' + str(last.get('reason'))}")


def beat(st):
    fin = line_rpc("finality").split()            # finalized N head M
    height = fin[1] if len(fin) >= 2 and fin[0] == "finalized" else "0"
    ans = ""
    h = st.get("chal", 0)
    if h:
        p = line_rpc(f"blockhash {h}").split()
        ans = p[3] if len(p) >= 4 and p[0] == "height" else "none"
    ts = str(int(time.time()))
    code, r = post("/heartbeat", {"pk": " ".join(open(KEY + ".pub").read().split()[:2]), "ts": ts,
                                  "height": height, "answer": ans, "sig": sign(f"{NS} hb {ts} {height} {ans}")})
    st["chal"] = (r.get("next") or {}).get("h", 0)
    st["last"] = {"t": int(ts), "code": code, "counted": r.get("counted"), "reason": r.get("reason") or r.get("error")}
    save(st)


def cmd_run():
    while True:
        st = load()
        if os.path.exists(KEY) and st.get("payout"):
            try:
                beat(st)
                try:
                    vp_sync(load())
                except Exception as e:
                    print("vp_sync:", e, flush=True)
            except Exception as e:
                st["last"] = {"t": int(time.time()), "counted": False, "reason": f"local error: {e}"}
                save(st)
        time.sleep(EVERY)


def _fix_owner():
    """link runs as root; the service runs as tcc."""
    if os.geteuid() == 0:
        subprocess.run(["chown", "-R", "tcc:tcc", DIR], check=False)


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["link"] and len(a) == 2:
        if os.geteuid() != 0:
            sys.exit("run with sudo: sudo tcc-reward link 0xYOUR_PAYOUT_WALLET")
        cmd_link(a[1])
    elif a[:1] == ["status"]:
        cmd_status()
    elif a[:1] == ["validator"] and len(a) == 2:
        if os.geteuid() != 0:
            sys.exit("run with sudo: sudo tcc-reward validator on|off")
        cmd_validator(a[1])
    elif a[:1] == ["run"]:
        cmd_run()
    else:
        print(__doc__.split("\n\n")[0])
TCC_REWARD_EOF
  chmod 755 /usr/local/bin/tcc-reward
  mkdir -p /var/lib/tcc-reward; chown tcc:tcc /var/lib/tcc-reward; chmod 700 /var/lib/tcc-reward
  printf '%s\n' \
    '[Unit]' \
    'Description=TCC node rewards 2027 heartbeat (idle until tcc-reward link)' \
    "After=network-online.target $SVC.service" \
    '' \
    '[Service]' \
    'User=tcc' 'Group=tcc' \
    'ExecStart=/usr/bin/env python3 /usr/local/bin/tcc-reward run' \
    'Restart=always' 'RestartSec=30' \
    'NoNewPrivileges=yes' 'ProtectSystem=strict' 'ReadWritePaths=/var/lib/tcc-reward' 'ProtectHome=yes' \
    'PrivateTmp=yes' 'PrivateDevices=yes' 'ProtectKernelTunables=yes' 'ProtectControlGroups=yes' \
    'RestrictSUIDSGID=yes' 'MemoryMax=100M' \
    '' \
    '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/tcc-reward.service
  # ── auto-repair (tcc-nodeguard) + auto-update ───────────────────────────
  # The same guard that watches TCC's own nodes, every 2 minutes, acting only on THIS node:
  # starts a failed unit, restarts a node that is stuck / far behind / deaf for ~6-10 min,
  # removes a memory cap, and re-syncs a node whose finalized block is not the chain's
  # (checked against rpc2 AND rpc3 and the snapshot_peer; at most once a day). Rate-limited
  # (1 restart an hour, 3 a day, then it stops and says so) and never touches keys or stake.
  # A validator is restarted only while every other validator is voting.
  # nc talks to the node's line RPC; lsof proves nothing holds an old database open before the
  # guard sweeps one away (without it the sweep is skipped, never guessed).
  for t in nc:netcat-openbsd lsof:lsof python3:python3; do
    command -v "${t%%:*}" >/dev/null 2>&1 || apt-get install -y -qq "${t##*:}" >/dev/null 2>&1 || true
  done
  cat > /usr/local/bin/tcc-nodeguard <<'TCC_GUARD_EOF'
#!/bin/bash
# Per-host node guard: watches ONE node on its own machine every 2 minutes and repairs
# what can be repaired safely, without a human. Every decision is appended to
# $STATE.events (the dashboard shows it) and to journald (tag tcc-nodeguard).
#
# Why local: a repairer with SSH into every host would be one credential that reaches
# every validator. This one acts only on its own node; it learns about the rest of the
# chain from the public RPC, which needs no credential at all.
#
# Repairs — each rate-limited, all refused while $STATE.hold exists (operator
# maintenance), and logged as WOULD instead of done while $STATE.dryrun exists:
#   - unit FAILED (systemd gave up)                        -> start it
#   - follower/archive enabled but not running ~10 min     -> start it
#   - p2p listener gone                                    -> restart
#   - RPC silent ~6 min while the process runs             -> restart
#   - stuck, or >20 blocks behind the chain for ~6 min     -> restart
#   - a memory cap on the unit                             -> remove it, live and in the files
#   - FORKED: its finalized block differs from the chain's -> wipe the database and let
#     the node fast-sync from its snapshot_peer (validators and followers only)
#   - HELD AT BOOT because its state does not match its block -> the same repair
#
# Forked (2026-09-17): node1 finalized val4's round-2 block at 447,385 while the chain
# finalized node4's round-3 block. A node never un-finalizes, so it can never follow
# again; every restart just stalls again, and the watchdog kills it every 15 minutes.
# Detected when rpc2 and rpc3 agree on a hash for this node's finalized height and it
# differs from the node's own, on two checks running. The repair is the node's own
# auto-state-sync done at once: the snapshot_peer is first checked to be on the chain,
# the database is deleted (a forked database has nothing to keep), and the node lands
# on the peer's snapshot, walking the header chain from its checkpoint. The last-sign
# guard (`<data_dir>.lastsign`, beside the database) is kept, so it cannot re-sign
# anything it signed before. At most once a day; nothing else is done to the node for
# 30 minutes after it.
#
# This guard replaces tcc-p2p-guard, which restarted a validator whenever its p2p port
# was closed — including while it was still booting — without checking the quorum.
#
# Validators: restarted only while the chain is advancing and every OTHER validator is
# voting, so a restart can never cost the quorum. A validator that was STOPPED (not
# crashed) is never started: it may be mid-maintenance or moved to another host, and
# two copies of one validator double-sign. Restart churn is what got two validators
# permanently slashed on 2026-09-08, hence also: at most one restart an hour and three
# a day per node, after which the guard stops acting and raises an alarm.
#
# Archives are never re-synced from a snapshot (that would cut a hole in the history
# they exist to keep): a stuck archive gets a restart to re-dial its peers only when
# its next block is available somewhere, otherwise an alarm naming the missing block.
# A `frozen` archive holds old history on purpose and does not follow the chain: it is
# kept running and listening, and never called stuck.
#
# It never touches keys, stake, or rollback, and deletes a database only when forked.
set -u
UNIT="$1"; RPC_PORT="$2"; P2P_PORT="$3"; SCOPE="${4:-system}"; ROLE="${5:-follower}"; STAKING="${6:-}"
STATE="${TCC_GUARD_STATE:-/var/tmp/tcc-nodeguard}.$UNIT"
EVENTS="$STATE.events"          # rolling window the dashboard reads
HISTORY="$STATE.history"        # every decision ever, never trimmed away
STALL_CHECKS=5          # height unchanged for ~10 min while the chain moves -> stuck
BEHIND_ALARM=20         # blocks behind the chain ...
BEHIND_CHECKS=3         # ... for ~6 min -> behind
DOWN_START_CHECKS=5     # enabled but not running for ~10 min -> start it
RPC_DEAD_CHECKS=3       # RPC silent for ~6 min while the process runs -> restart
VOTE_LAG=20             # a validator this far behind the tip is not voting
VOTE_SETTLE=45          # before restarting a validator, every other one must cast a NEWER vote within this
RESTART_MIN_GAP=3600    # at most one restart/start an hour ...
RESTART_DAY_MAX=3       # ... and three a day, then hands off + alarm
ARCHIVE_RESTART_GAP=21600
BOOT_GRACE=300          # a young process is still opening its database
ALARM_REPEAT=3600       # an unresolved alarm is re-logged once an hour, not every tick
RSS_SHARE_PCT=40        # a node holding more than this share of the host's RAM is restarted
HOST_LOW_MB=1500        # host below this much available RAM ...
HOG_MIN_MB=2048         # ... restarts its largest TCC node if that holds at least this much
FORK_CHECKS=2           # public sources disagree with this node's finalized block this often -> forked
STALE_MIN_AGE=1209600   # a leftover database younger than 14 days may be a live recovery
STALE_SWEEP_GAP=86400   # and the sweep looks at most once a day
RESYNC_GAP=86400        # at most one wipe-and-resync a day
RESYNC_GRACE=1800       # after one, leave the node alone while it fast-syncs
HOST_IO_STALL=20        # /proc/pressure/io "full avg60" >= this % ...
HOST_MEM_STALL=10       # ... or memory "full avg60" >= this %: the whole host is stalled, see host_stalled
WEEKLY=604800           # one week: the period of the scheduled restart below
WEEKLY_SALT=tcc         # spreads the slots apart; see weekly_slot before changing it
WEEKLY_MIN_AGE=518400   # up 6 days before its slot counts, so a restart is never repeated
WEEKLY_WINDOW=3600      # the slot is an hour wide; the guard ticks every 2 min inside it
WEEKLY_MAX_AGE=1036800  # up 12 days means its slot was MISSED (guard down, held, busy)

# Each node's own hour of the week, derived from its unit name. A RANDOM delay would
# still let two validators collide by chance; a fixed spread cannot. With this salt the
# three validators land about two days apart and the two pairs that share a host are
# hours apart — run `TCC_GUARD_PRINT_SLOT=1` on each unit and check that again before
# renaming one. The week is anchored to the epoch, so day 0 is Thursday UTC.
weekly_slot(){ echo $(( $(printf '%s' "$UNIT$WEEKLY_SALT" | cksum | cut -d' ' -f1) % WEEKLY )); }
if [ "${TCC_GUARD_PRINT_SLOT:-0}" = 1 ]; then
  SL=$(weekly_slot)
  set -- Thu Fri Sat Sun Mon Tue Wed
  eval "D=\${$(( SL / 86400 + 1 ))}"
  printf '%s weekly restart slot: %s %02d:%02d UTC (+%ss into the week)\n' \
    "$UNIT" "$D" $(( (SL % 86400) / 3600 )) $(( (SL % 3600) / 60 )) "$SL"
  exit 0
fi

# ── probes and actions (TCC_GUARD_TEST=1 replaces every one of them) ─────────────
if [ "${TCC_GUARD_TEST:-0}" = 1 ]; then
  now(){ echo "${T_NOW:-1000000}"; }
  unit_state(){ echo "${T_UNIT_STATE:-active}"; }
  unit_enabled(){ echo "${T_ENABLED:-enabled}"; }
  proc_age(){ echo "${T_AGE:-9999}"; }
  boot_hold(){ echo "${T_HOLD:-}"; }
  node_status(){ echo "${T_STATUS:-}"; }
  heartbeat_fin(){ echo "${T_HB:-}"; }
  public_tip(){ echo "${T_TIP:-}"; }
  public_votes(){ printf '%b' "${T_VOTES:-}"; }
  # second read after the settle pause; unset = every validator advanced by 6 blocks
  public_votes_later(){ if [ -n "${T_VOTES2+x}" ]; then printf '%b' "$T_VOTES2"; else public_votes | awk '{$2 += 6; print}'; fi; }
  public_has_block(){ [ "${T_HAS_BLOCK:-0}" = 1 ]; }
  holds_early_history(){ [ "${T_EARLY:-0}" = 1 ]; }
  listening(){ echo "${T_LISTEN:-1}"; }
  mem_caps(){ echo "${T_CAPS:-max max}"; }
  free_mb(){ echo "${T_FREE:-99999}"; }
  rss_mb(){ echo "${T_RSS:-500}"; }
  host_total_mb(){ echo "${T_TOTAL:-24000}"; }
  biggest_other_mb(){ echo "${T_OTHER:-0}"; }
  psi_full60(){ if [ "$1" = io ]; then echo "${T_PSI_IO:-0.00}"; else echo "${T_PSI_MEM:-0.00}"; fi; }
  do_restart(){ echo restart >> "$STATE.did"; }
  do_start(){ echo start >> "$STATE.did"; }
  do_uncap(){ echo uncap >> "$STATE.did"; }
  own_hash(){ echo "${T_OWN_HASH:-}"; }
  pub_hash(){ if [ "$1" = rpc2 ]; then echo "${T_PUB2_HASH:-}"; else echo "${T_PUB3_HASH:-}"; fi; }
  peer_hash(){ echo "${T_PEER_HASH:-}"; }
  peer_fin(){ echo "${T_PEER_FIN:-}"; }
  snapshot_peer(){ echo "${T_SNAPPEER-127.0.0.1:1}"; }
  # Stubbed so the stale sweep — the only thing here that deletes a directory — can be
  # tested against real fixtures instead of only by hand.
  config_value(){ echo "${T_DATA_DIR:-}"; }
  do_resync(){ echo resync >> "$STATE.did"; }
  syslog(){ :; }
else
  now(){ date +%s; }
  sctl(){ if [ "$SCOPE" = user ]; then systemctl --user "$@"; else systemctl "$@"; fi; }
  jctl(){ if [ "$SCOPE" = user ]; then journalctl --user "$@"; else journalctl "$@"; fi; }
  mainpid(){ sctl show "$UNIT" -p MainPID --value 2>/dev/null | tail -1; }
  unit_state(){ sctl is-active "$UNIT" 2>/dev/null | tail -1; }
  unit_enabled(){ sctl is-enabled "$UNIT" 2>/dev/null | tail -1; }
  proc_age(){ ps -o etimes= -p "$(mainpid)" 2>/dev/null | tr -d ' '; }
  # BOOT HOLD is printed during boot, so only the process's first 15 minutes are read.
  # Reading its whole life took 7.7 s of CPU on tcc-vps for a node up 6 days (a 4 GB
  # journal), every 2 minutes, per node — 0.05 s bounded (measured 2026-10-19). With
  # no age to go on, it falls back to the full read rather than miss a held node.
  boot_hold(){
    local age start; age=$(proc_age)
    if [ -n "$age" ]; then
      start=$(( $(now) - age ))
      jctl _PID="$(mainpid)" --since "@$start" --until "@$((start + 900))" --no-pager -o cat 2>/dev/null | grep -m1 "BOOT HOLD"
    else
      jctl _PID="$(mainpid)" --no-pager -o cat 2>/dev/null | grep -m1 "BOOT HOLD"
    fi
  }
  node_status(){ printf 'status\n' | timeout 8 nc 127.0.0.1 "$RPC_PORT" 2>/dev/null | head -1; }
  # Does this node still hold the beginning of the chain? A pruned node answers
  # "err no block at 1"; a full archive answers with the block. Measured, not declared.
  holds_early_history(){ printf 'block 1\n' | timeout 8 nc 127.0.0.1 "$RPC_PORT" 2>/dev/null | head -1 | grep -q '^block 1 '; }
  heartbeat_fin(){ jctl -u "$UNIT" --since "-4min" --no-pager -o cat 2>/dev/null | grep -oE 'finalized=[0-9]+' | tail -1 | cut -d= -f2; }
  # Public RPC names live under this domain. 2026-11-30: tcc-coin.com is on registrar hold, so every
  # cross-check failed ("public RPC does not answer") and blocked all safe automatic actions.
  RPC_DOMAIN="${TCC_GUARD_RPC_DOMAIN:-pitoall.com}"
  prpc(){  # $1 method, $2 params -> the JSON answer from rpc2, else rpc3
    local ep r
    for ep in rpc2 rpc3; do
      r=$(curl -s -m 10 -A Mozilla/5.0 -X POST "https://$ep.$RPC_DOMAIN" -H 'content-type: application/json' \
          -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":${2:-[]}}" 2>/dev/null)
      case "$r" in *'"result"'*) echo "$r"; return 0 ;; esac
    done
    return 1
  }
  public_tip(){ prpc tcc_getChainTip | grep -oE '"finalized_height": *[0-9]+' | grep -oE '[0-9]+$'; }
  public_votes_later(){ sleep "$VOTE_SETTLE"; public_votes; }
  public_votes(){ prpc tcc_listValidators | python3 -c 'import json,sys
try:
    for v in json.load(sys.stdin)["result"]:
        # vote_weight = capped consensus weight, consensus_total = their sum (wei, exact)
        w = v.get("vote_weight"); t = v.get("consensus_total")
        print(v["staking_address"].replace("0x", "")[:12], v.get("last_vote_height") or 0,
              *([int(w), int(t)] if w is not None and t is not None else []))
except Exception:
    pass' 2>/dev/null; }
  public_has_block(){ prpc tcc_getBlockByHeight "[$1]" | python3 -c 'import json,sys
sys.exit(0 if (json.load(sys.stdin).get("result") or {}).get("height") else 1)' 2>/dev/null; }
  listening(){ ss -tln 2>/dev/null | grep -cE "[:.]$P2P_PORT\b"; }
  mem_caps(){
    local cg; cg=$(cut -d: -f3 "/proc/$(mainpid)/cgroup" 2>/dev/null | head -1)
    echo "$(cat "/sys/fs/cgroup$cg/memory.high" 2>/dev/null || echo max) $(cat "/sys/fs/cgroup$cg/memory.max" 2>/dev/null || echo max)"
  }
  free_mb(){ free -m | awk '/^Mem:/{print $7}'; }
  rss_mb(){ awk '/VmRSS/{print int($2/1024)}' "/proc/$(mainpid)/status" 2>/dev/null; }
  host_total_mb(){ free -m | awk '/^Mem:/{print $2}'; }
  # Share of the last 60 s in which EVERY non-idle task on the host waited for $1 (io | memory).
  psi_full60(){ awk '/^full/{for(i=1;i<=NF;i++) if($i ~ /^avg60=/){sub(/avg60=/,"",$i); print $i}}' "/proc/pressure/$1" 2>/dev/null; }
  biggest_other_mb(){  # the largest OTHER TCC node process on this host
    local me; me=$(mainpid)
    ps -C tcc-node4 -o pid=,rss= 2>/dev/null | awk -v me="$me" '$1 != me && $2 > m { m = $2 } END { print int(m / 1024) }'
  }
  do_restart(){ sctl restart "$UNIT"; }
  do_start(){ sctl reset-failed "$UNIT" 2>/dev/null; sctl start "$UNIT"; }
  do_uncap(){  # live first (no restart), then out of every unit file that sets it
    sctl set-property --runtime "$UNIT" MemoryHigh=infinity MemoryMax=infinity || return 1
    local f changed=0
    for f in $(sctl show "$UNIT" -p FragmentPath -p DropInPaths --value 2>/dev/null); do
      case "$f" in /run/*) continue ;; esac
      [ -f "$f" ] && grep -qE '^Memory(High|Max)=' "$f" || continue
      cp -p "$f" "$f.bak-guard-$(date +%Y%m%d%H%M)" && sed -i -E '/^Memory(High|Max)=/d' "$f" && changed=1
    done
    [ "$changed" = 1 ] && sctl daemon-reload
    return 0
  }
  syslog(){ logger -t tcc-nodeguard -- "$UNIT $*"; }
  own_hash(){ printf 'blockhash %s\n' "$1" | timeout 8 nc 127.0.0.1 "$RPC_PORT" 2>/dev/null | awk '$1 == "height" {print $4}'; }
  pub_hash(){  # $1 rpc2|rpc3 — each asked on its own: the two must AGREE
    curl -s -m 10 -A Mozilla/5.0 -X POST "https://$1.$RPC_DOMAIN" -H 'content-type: application/json' \
      -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tcc_getBlockByHeight\",\"params\":[$2]}" 2>/dev/null \
      | grep -oE '"hash": *"[0-9a-f]{64}"' | grep -oE '[0-9a-f]{64}'
  }
  node_config(){ sctl show "$UNIT" -p ExecStart --value 2>/dev/null | grep -oE -- '--config [^ ;]+' | head -1 | cut -d' ' -f2; }
  config_value(){ grep -E "^$1 *=" "$(node_config)" 2>/dev/null | head -1 | sed -E 's/^[^=]*= *"?([^"#]*)"?.*/\1/' | tr -d ' '; }
  snapshot_peer(){ config_value snapshot_peer; }
  peer_hash(){  # $1 height — asked of the snapshot_peer the node will land on
    local p; p=$(snapshot_peer)
    printf 'blockhash %s\n' "$1" | timeout 8 nc "${p%:*}" "${p##*:}" 2>/dev/null | awk '$1 == "height" {print $4}'
  }
  peer_fin(){  # the snapshot_peer's own finalized height
    local p; p=$(snapshot_peer)
    printf 'finality\n' | timeout 8 nc "${p%:*}" "${p##*:}" 2>/dev/null | grep -oE 'finalized [0-9]+' | grep -oE '[0-9]+'
  }
  do_resync(){
    local dd; dd=$(config_value data_dir)
    # Refuse anything that does not look exactly like this node's database.
    case "$dd" in /*/*) ;; *) echo "data_dir '$dd' is not an absolute path" >&2; return 1 ;; esac
    [ -f "$dd/CURRENT" ] || { echo "$dd is not a node database" >&2; return 1; }
    sctl stop "$UNIT" || return 1
    local i; for i in $(seq 1 60); do [ "$(unit_state)" = active ] || break; sleep 1; done
    [ "$(unit_state)" = active ] && return 1
    rm -rf -- "$dd" || return 1
    sctl start "$UNIT"
  }
fi


# ── databases left behind by past incidents ──────────────────────────────────────
#
# Recoveries leave the old database beside the new one: `data.fork-<ts>`,
# `data.stuck-<date>`, `data.corrupt-<ts>`, and hand-made ones like `data.old`. On
# 2026-10-01 there were 25 GB of them across two hosts, from an incident closed five
# weeks earlier, and one host was at 88%.
#
# This is the most dangerous thing in this script, so every rule below fails CLOSED:
#
#   1. An ALLOWLIST of name shapes, never a denylist. A denylist eats the next name
#      nobody has thought of yet — including one an operator makes by hand mid-recovery.
#      Leaving garbage behind is the safe outcome; deleting the wrong directory is not.
#   2. A `KEEP` file inside wins over every other rule. Evidence is protected by a
#      marker a human can place, NOT by hoping a glob misses it:
#      `data.fork-361813-20260916-202450` (the node1 fork evidence) matches the same
#      `data.fork-*` shape as the garbage, and a name-shaped rule would have eaten it.
#   3. 14 days old, by mtime. Something made an hour ago is someone's work in progress.
#   4. It must BE a database (`CURRENT` present). Anything else is left alone and said
#      out loud, rather than deleted because it sat in the right place.
#   5. Never the live `data_dir`, which is read from the config — never guessed, and
#      never derived from the directory's name.
#   6. Nothing may hold a file open in it.
#   7. Not on a tick where the guard is reporting a problem, and not while held. This
#      one is a courtesy, not the protection: a node can look fine on the first ticks
#      of a developing incident. What actually protects work in progress is rule 3 —
#      anything made during an incident is days away from being 14 days old.
#
# `data.lastsign*` and `data.lastfrontier` are safe by construction — no allowlisted
# shape matches them — and wiping `data.lastsign` is what cost two validators
# permanently on 2026-09-08, so that is not left to one layer alone.
stale_ok(){  # $1 basename — is this a shape a past incident actually produced?
  case "$1" in
    data.fork-*|data.loop-*|data.stuck-*|data.corrupt-*|data.btest-*) return 0 ;;
    data.bak-*|data.forkbak|data.old|data.x|data.fb*)                 return 0 ;;
    *) return 1 ;;
  esac
}

stale_sweep(){
  command -v lsof >/dev/null 2>&1 || { event OK "stale sweep skipped: no lsof to prove nothing has these open"; return 0; }
  local live root base path real real_live age out mb kept=0 freed=0
  live=$(config_value data_dir)
  case "$live" in /*/*) ;; *) return 0 ;; esac          # no usable data_dir, do nothing
  root=$(dirname "$live")
  # The live database by CANONICAL path, not by the string in the config: a trailing
  # slash, a doubled slash or a symlink makes a plain `=` comparison false for the very
  # directory the node is using, and then only `lsof` stands between the sweep and it —
  # which is nothing at all in the seconds after the unit stops.
  real_live=$(cd "$live" 2>/dev/null && pwd -P) || real_live=""
  for path in "$root"/data.*; do
    [ -d "$path" ] || continue
    [ -L "$path" ] && continue                          # never follow or remove a link
    base=$(basename "$path")
    stale_ok "$base" || continue
    real=$(cd "$path" 2>/dev/null && pwd -P) || continue
    [ -n "$real_live" ] && [ "$real" = "$real_live" ] && continue
    [ "$path" = "$live" ] && continue
    if [ -e "$path/KEEP" ] || [ -e "$path/.keep" ]; then
      kept=$((kept + 1)); continue                      # a human said keep; silent, it is not news
    fi
    # An age that cannot be read counts as TOO YOUNG. Falling back to 0 made the
    # directory infinitely old and swept it — a failure that deleted rather than kept.
    age=$(stat -c %Y "$path" 2>/dev/null || stat -f %m "$path" 2>/dev/null) || age=""
    case "$age" in ''|*[!0-9]*) event OK "left $base alone: could not read how old it is"; continue ;; esac
    [ $(( $(now) - age )) -ge "$STALE_MIN_AGE" ] || continue
    if [ ! -f "$path/CURRENT" ]; then
      event OK "left $base alone: it is not a node database, so the guard does not know what it is"
      continue
    fi
    # One lsof call with stderr FOLDED IN, so its own failure cannot read as "nothing
    # has this open": any output at all — an open handle or an error message — leaves
    # the directory where it is. Empty output is the only thing that means empty.
    out=$(lsof +D "$path" 2>&1)
    if [ -n "$out" ]; then
      event OK "left $base alone: lsof is not silent about it ($(printf '%s' "$out" | head -1 | cut -c1-60))"
      continue
    fi
    mb=$(du -sm "$path" 2>/dev/null | cut -f1)
    if [ -n "${TCC_GUARD_STALE_DRYRUN:-}" ]; then
      event OK "would remove $base (${mb:-?} MB, $(( ($(now) - age) / 86400 )) days old)"
    elif rm -rf -- "$path"; then
      freed=$((freed + ${mb:-0}))
      event ACTION "removed $base — a leftover database, ${mb:-?} MB, $(( ($(now) - age) / 86400 )) days old"
    else
      event ALARM "could not remove $base"
    fi
  done
  [ "$kept" -gt 0 ] && [ "$freed" -gt 0 ] && event OK "kept $kept marked directory(ies)"
  return 0
}

# ── events and alarms ────────────────────────────────────────────────────────────
event(){  # $1 level (ACTION / ALARM / OK), $2 message
  echo "$(now) $1 $2" >> "$EVENTS"
  # The full record: the rolling window above is trimmed, this one is the operator's
  # history of what was ever done to this node (bounded only far out, ~2 MB).
  echo "$(date '+%F %T') $1 $2" >> "$HISTORY"
  if [ "$(wc -l < "$HISTORY")" -gt 20000 ]; then tail -n 10000 "$HISTORY" > "$HISTORY.tmp" && mv "$HISTORY.tmp" "$HISTORY"; fi
  syslog "$1 $2"
  if [ "$(wc -l < "$EVENTS")" -gt 400 ]; then tail -n 200 "$EVENTS" > "$EVENTS.tmp" && mv "$EVENTS.tmp" "$EVENTS"; fi
}
ACTIVE=" "
raise(){  # $1 kind, $2 message — logged when new, then once an hour while it lasts
  local f="$STATE.alarm.$1" last
  ACTIVE="$ACTIVE$1 "
  last=$(cat "$f" 2>/dev/null); last=${last:-0}   # an empty file (older guard) counts as never logged
  if [ $(( $(now) - last )) -ge "$ALARM_REPEAT" ]; then event ALARM "$2"; now > "$f"; fi
}
cleared(){
  case "$1" in
    down)    echo "running again" ;;
    rpc)     echo "RPC answering again" ;;
    stuck)   echo "height moving again" ;;
    behind)  echo "caught up with the chain" ;;
    p2p)     echo "p2p listener back" ;;
    cap)     echo "no memory cap any more" ;;
    mem)     echo "memory back to normal" ;;
    hostmem) echo "host memory recovered" ;;
    hold)    echo "boot hold cleared" ;;
    forked)  echo "back on the chain" ;;
    *)       echo "$1 cleared" ;;
  esac
}
resolve_rest(){  # anything raised or acted on earlier and absent from this run is fixed
  local f kind
  for f in "$STATE".alarm.*; do
    [ -e "$f" ] || continue
    kind="${f##*.alarm.}"
    case "$ACTIVE" in *" $kind "*) continue ;; esac
    event OK "$(cleared "$kind")"
    rm -f "$f"
  done
}

# Is the whole HOST stalled (not just this node)? Prints why and succeeds when it is.
# 2026-12-14: a daily restic backup pushed ~5 GB into swap; for ~20 min every task on
# tcc-vps waited on the disk, node2 and node4 went quiet, and this guard restarted both
# INTO the stall. Killed mid-write, each came back with a state that did not match its
# block (BOOT HOLD) and needed a full re-sync; left alone they would have resumed when
# the disk freed up. A restart cannot fix a stalled host, so: wait, and say why.
host_stalled(){
  local io mem
  io=$(psi_full60 io); mem=$(psi_full60 memory)
  io=${io:-0}; mem=${mem:-0}
  if awk -v a="$io" -v b="$mem" -v x="$HOST_IO_STALL" -v y="$HOST_MEM_STALL" 'BEGIN{exit !(a+0 >= x || b+0 >= y)}'; then
    echo "the whole host is stalled (I/O full ${io}%, memory full ${mem}% over 60 s)"; return 0
  fi
  return 1
}

act(){  # $1 kind, $2 action (restart | start | uncap), $3 reason
  local kind="$1" action="$2" why="$3" t last recent gap
  t=$(now)
  if [ "$action" = uncap ]; then
    last=$(cat "$STATE.uncapped" 2>/dev/null); last=${last:-0}
    if [ $((t - last)) -lt 3600 ]; then raise "$kind" "$why — removal already attempted within the hour and the cap is still there"; return 1; fi
  elif [ "$action" = resync ]; then
    last=$(cat "$STATE.resynced" 2>/dev/null); last=${last:-0}
    if [ $((t - last)) -lt "$RESYNC_GAP" ]; then raise "$kind" "$why — already wiped and re-synced $(( (t - last) / 3600 )) h ago and it is forked again; needs a human"; return 1; fi
  else
    gap=$RESTART_MIN_GAP; [ "$ROLE" = archive ] && gap=$ARCHIVE_RESTART_GAP
    last=$(tail -n 1 "$STATE.restarts" 2>/dev/null); last=${last:-0}
    recent=$(awk -v c=$((t - 86400)) '$1 >= c' "$STATE.restarts" 2>/dev/null | wc -l | tr -d ' ')
    if [ $((t - last)) -lt "$gap" ]; then
      raise "$kind" "$why — acted $(( (t - last) / 60 )) min ago and that did not fix it; waiting before trying again"; return 1
    fi
    if [ "${recent:-0}" -ge "$RESTART_DAY_MAX" ]; then
      raise "$kind" "$why — $recent automatic restarts in 24 h did not fix it; stopped acting, needs a human"; return 1
    fi
  fi
  # Never restart or wipe INTO a host-wide stall (see host_stalled). Memory restarts are
  # the exception: freeing a hog's RAM is what ends that kind of stall.
  if [ "$kind" != mem ] && { [ "$action" = restart ] || [ "$action" = resync ]; } && STALLED=$(host_stalled); then
    raise "$kind" "$why — NOT ${action}ing: $STALLED; a ${action} now would kill it mid-write, waiting for the host to recover"; return 1
  fi
  if [ -e "$STATE.dryrun" ]; then raise "$kind" "WOULD $action: $why (dry-run)"; return 0; fi
  event ACTION "$action: $why"
  if "do_$action"; then
    if [ "$action" = uncap ]; then echo "$t" > "$STATE.uncapped"; elif [ "$action" = resync ]; then echo "$t" > "$STATE.resynced"; echo 0 > "$STATE.forkn"; else echo "$t" >> "$STATE.restarts"; tail -n 20 "$STATE.restarts" > "$STATE.restarts.tmp" && mv "$STATE.restarts.tmp" "$STATE.restarts"; fi
    # Mark it open: the next clean run reports it fixed, and the first check after the
    # boot grace that still finds it broken says so at once (0 = nothing logged yet).
    ACTIVE="$ACTIVE$kind "; echo 0 > "$STATE.alarm.$kind"
  else
    raise "$kind" "$action FAILED: $why"
  fi
}

# Why this node must never be wiped — empty when wiping it is allowed.
#
# The declared role is a word somebody typed into a unit file once, and for the one
# decision here that cannot be undone that is not enough: obs130 ran for months as
# `follower` while holding every block since genesis, one of only two full copies of
# this chain's history (found 2026-09-25). So ask the NODE as well. A pruned node
# answers "err no block at 1"; an archive answers with the block.
never_wipe(){
  case "$ROLE" in
    archive|frozen) echo "it is declared $ROLE"; return 0 ;;
  esac
  if holds_early_history; then
    echo "it still holds block 1, so it is a full archive whatever its unit file says"
    return 0
  fi
  return 1
}

peer_is_current(){  # never wipe onto a peer that is itself stale or unreachable
  local pf; pf=$(peer_fin)
  [ -n "$pf" ] || return 1
  [ -n "$TIP" ] || return 0            # no public tip to compare against: the peer answering is all we have
  [ $((TIP - pf)) -le "$BEHIND_ALARM" ]
}

# Would the chain keep its quorum without this validator? Reads lines "addr last_vote
# [vote_weight consensus_total]" (no weight = 1 each, total = their sum). Counts the
# weight of the OTHER validators that vote within VOTE_LAG of the tip — and, when a
# second read is given, voted on something newer in it — and wants that weight to be
# at least 2/3 of the total (the engine's own test: signed*3 >= total*2). Exact integer
# arithmetic: weights are ~1e23 wei and three equal stakes sit at exactly 2/3.
# Zero-weight validators (probation) count for nothing either way.
quorum_without_me(){  # $1 first read, $2 second read or "-" for none, $3 tip. Prints the reason when not.
  Q_FIRST="$1" Q_LATER="$2" Q_TIP="$3" Q_SELF="${STAKING:0:12}" Q_LAG="$VOTE_LAG" Q_SETTLE="$VOTE_SETTLE" python3 -c '
import os, sys
def parse(s):
    out = {}
    for line in s.splitlines():
        p = line.split()
        if len(p) >= 2:
            out[p[0]] = (int(p[1]), int(p[2]) if len(p) > 2 else 1, int(p[3]) if len(p) > 3 else None)
    return out
e = os.environ
first, later = parse(e["Q_FIRST"]), (None if e["Q_LATER"] == "-" else parse(e["Q_LATER"]))
tip, me, lag = int(e["Q_TIP"]), e["Q_SELF"], int(e["Q_LAG"])
totals = [t for _, _, t in first.values() if t is not None]
total = totals[0] if totals else sum(w for _, w, _ in first.values())
if total <= 0:
    print("no validator weight visible on the public RPC"); sys.exit(1)
ok, silent, stalled = 0, [], []
for a, (lv, w, _) in first.items():
    if a == me or w == 0:
        continue
    if tip - lv > lag:
        silent.append(a)
    elif later is not None and not (a in later and later[a][0] > lv):
        stalled.append(a)
    else:
        ok += w
if ok * 3 >= total * 2:
    sys.exit(0)
pct = ok * 10000 // total / 100
why = []
if silent:  why.append("not voting: " + " ".join(silent))
if stalled: why.append("cast no new vote in %ss (maybe restarting right now): %s" % (e["Q_SETTLE"], " ".join(stalled)))
if not why: why.append("this validator holds too much of the weight")
print("without this validator only %.2f%% of the vote weight would be voting, the quorum needs 2/3 — %s" % (pct, "; ".join(why)))
sys.exit(1)'
}

validator_safe(){  # $1 tip, $2 previous tip, $3 "quick" = skip the settle re-read. Prints why not and fails when a restart could cost the quorum.
  local tip="$1" prev="$2" first
  if [ -z "$tip" ]; then echo "the public RPC does not answer, so the rest of the set cannot be checked"; return 1; fi
  if [ -z "$prev" ] || [ "$tip" -le "$prev" ]; then echo "the chain is not seen advancing — a consensus problem is not fixed by restarting validators"; return 1; fi
  first=$(public_votes)
  quorum_without_me "$first" - "$tip" || return 1
  # "Last vote within VOTE_LAG" is still true for ~200 s after another validator went
  # down — e.g. its own guard restarted it a minute ago. So ask again after a pause:
  # only validators that voted on something NEWER since the first read count. Healthy
  # ones were seen idle up to ~30 s (a QC needs only 2/3 of the signatures), hence 45 s.
  # Weight, not head count: a dark validator with little weight must not block every
  # operator restart, and one with enough weight must (1/12 review).
  [ "${3:-}" = quick ] && return 0   # pre-check only; the restart itself re-checks in full
  quorum_without_me "$first" "$(public_votes_later)" "$tip"
}

# ── the check ─────────────────────────────────────────────────────────────────────
[ -e "$STATE.hold" ] && exit 0   # operator maintenance: hands off entirely
RESYNCED=$(cat "$STATE.resynced" 2>/dev/null); RESYNCED=${RESYNCED:-0}
[ $(( $(now) - RESYNCED )) -lt "$RESYNC_GRACE" ] && exit 0   # fast-syncing after a wipe

ST=$(unit_state)
case "$ST" in
  active) echo 0 > "$STATE.down" ;;
  failed) act down start "unit FAILED — systemd gave up restarting it"; exit 0 ;;
  *)
    [ "$(unit_enabled)" = enabled ] || exit 0   # disabled on purpose: not ours to start
    N=$(( $(cat "$STATE.down" 2>/dev/null || echo 0) + 1 )); echo "$N" > "$STATE.down"
    if [ "$N" -ge "$DOWN_START_CHECKS" ]; then
      if [ "$ROLE" = validator ]; then
        raise down "validator stopped ($ST) for ~$((N * 2)) min — not starting it automatically: it may be under maintenance or moved, and two copies of one validator double-sign"
      else
        act down start "not running ($ST) for ~$((N * 2)) min although it is enabled"
      fi
    fi
    exit 0 ;;
esac

AGE=$(proc_age)
if [ -z "$AGE" ] || [ "$AGE" -lt "$BOOT_GRACE" ]; then exit 0; fi

# The chain's own view, read before anything is decided: the held-at-boot branch below
# needs it too (a validator is never re-synced while the rest of the set is not voting).
TIP=$(public_tip)
PREVTIP=$(cat "$STATE.tip" 2>/dev/null || echo "")
[ -n "$TIP" ] && echo "$TIP" > "$STATE.tip"

HOLD=$(boot_hold)
if [ -n "$HOLD" ]; then
  # A node that held because its STATE does not match the block it is on is repairable,
  # and the repair is the one the guard already knows: wipe and fast-sync from the
  # snapshot_peer. val4 sat held this way on 2026-09-18 until an operator did exactly
  # that by hand. Any OTHER hold reason is still left for a human.
  case "$HOLD" in
    *"does not match the block"*)
      WHY_HOLD="held at boot: its state does not match the block it is on ($(echo "$HOLD" | grep -oE 'height [0-9]+' | head -1))"
      if NOWIPE=$(never_wipe); then
        raise hold "$WHY_HOLD — never wiped: $NOWIPE, and its history would go; needs a human"
      elif [ -z "$(snapshot_peer)" ]; then
        raise hold "$WHY_HOLD — no snapshot_peer configured to re-sync from; needs a human"
      elif ! peer_is_current; then
        raise hold "$WHY_HOLD — its snapshot_peer $(snapshot_peer) is not near the chain tip; not re-syncing from it"
      elif [ "$ROLE" = validator ] && [ -z "$STAKING" ]; then
        raise hold "$WHY_HOLD — this validator's staking address is not configured for the quorum check"
      elif [ "$ROLE" = validator ] && ! WHY=$(validator_safe "$TIP" "$PREVTIP"); then
        raise hold "$WHY_HOLD — not re-syncing a validator now: $WHY"
      else
        act hold resync "$WHY_HOLD — wiping its database and fast-syncing from $(snapshot_peer)"
      fi ;;
    *) raise hold "held at boot, left alone on purpose: $(echo "$HOLD" | cut -c1-160)" ;;
  esac
  exit 0
fi

STATUS=$(node_status)
H=$(echo "$STATUS" | grep -oE 'finalized [0-9]+' | grep -oE '[0-9]+')
OWN_BEHIND=$(echo "$STATUS" | grep -oE 'behind [0-9]+' | grep -oE '[0-9]+')
# While a node replays a long backlog its line-RPC can stay unanswered for many minutes
# (seen on archive2, 2026-09-15). Its heartbeat in the journal still says how far it has
# got: a height that keeps rising there is a busy node, not a dead one.
if [ -z "$H" ]; then
  HB=$(heartbeat_fin); PHB=$(cat "$STATE.hb" 2>/dev/null)
  [ -n "$HB" ] && echo "$HB" > "$STATE.hb"
  if [ -n "$HB" ] && [ -n "$PHB" ] && [ "$HB" -gt "$PHB" ]; then H=$HB; fi
fi
# The node's own `behind` cannot say it is lost: obs2 rejected every block for a week
# and reported `behind 0`, because a rejected block never counts as seen. The public
# tip is the outside reference; during a chain-wide halt it stops too, so this stays quiet.
LAG=${OWN_BEHIND:-0}
if [ -n "$H" ] && [ -n "$TIP" ] && [ "$TIP" -gt "$H" ] && [ $((TIP - H)) -gt "$LAG" ]; then LAG=$((TIP - H)); fi
LISTEN=$(listening)

# Forked? Asked only once the chain is past this node's finalized height, so both
# public sources have finalized it too.
FORKED=0; CANON=""
if [ -n "$H" ] && [ -n "$TIP" ] && [ "$TIP" -ge $((H + 2)) ] && [ "$ROLE" != frozen ]; then
  OWN=$(own_hash "$H"); P2=$(pub_hash rpc2 "$H"); P3=$(pub_hash rpc3 "$H")
  FK=$(cat "$STATE.forkn" 2>/dev/null); FK=${FK:-0}
  if [ -n "$OWN" ] && [ -n "$P2" ] && [ "$P2" = "$P3" ] && [ "$OWN" != "$P2" ]; then FK=$((FK + 1)); else FK=0; fi
  echo "$FK" > "$STATE.forkn"
  [ "$FK" -ge "$FORK_CHECKS" ] && { FORKED=1; CANON=$P2; }
fi
SUSPECT=0; [ "${FK:-0}" -ge 1 ] && SUSPECT=1

read -r MHIGH MMAX <<< "$(mem_caps)"
if [ "${MHIGH:-max}" != max ] || [ "${MMAX:-max}" != max ]; then
  act cap uncap "memory cap on the unit (memory.high=$MHIGH, memory.max=$MMAX) — nodes must never be capped"
fi

KIND=""; PROBLEM=""
if [ "${LISTEN:-0}" -eq 0 ]; then KIND=p2p; PROBLEM="p2p listener on :$P2P_PORT is gone — the process runs but cannot talk to its peers"; fi
if [ -z "$H" ]; then
  R=$(( $(cat "$STATE.rpcdead" 2>/dev/null || echo 0) + 1 )); echo "$R" > "$STATE.rpcdead"
  if [ -z "$KIND" ] && [ "$R" -ge "$RPC_DEAD_CHECKS" ]; then KIND=rpc; PROBLEM="RPC on :$RPC_PORT silent for $R checks while the process runs"; fi
else
  echo 0 > "$STATE.rpcdead"
  PREV=$(cat "$STATE.h" 2>/dev/null || echo "")
  STALL=$(cat "$STATE.stall" 2>/dev/null || echo 0)
  NB=$(cat "$STATE.behindn" 2>/dev/null || echo 0)
  PREVLAG=$(cat "$STATE.lag" 2>/dev/null)
  if [ "$H" = "$PREV" ]; then STALL=$((STALL + 1)); else STALL=0; fi
  # Behind AND not closing the gap. A node replaying a backlog is behind and working;
  # restarting it throws the work away (on 2026-08-28 exactly that loop cost the chain).
  if [ "$LAG" -gt "$BEHIND_ALARM" ] && { [ -z "$PREVLAG" ] || [ "$LAG" -ge "$PREVLAG" ]; }; then NB=$((NB + 1)); else NB=0; fi
  echo "$H" > "$STATE.h"; echo "$STALL" > "$STATE.stall"; echo "$NB" > "$STATE.behindn"; echo "$LAG" > "$STATE.lag"
  # A frozen archive keeps old history on purpose and is not meant to follow the chain:
  # keep it running, never call it stuck.
  if [ -z "$KIND" ] && [ "$ROLE" != frozen ]; then
    if [ "$STALL" -ge "$STALL_CHECKS" ] && [ "$LAG" -gt 0 ]; then KIND=stuck; PROBLEM="stuck at $H for $STALL checks while the chain is $LAG blocks ahead"
    elif [ "$NB" -ge "$BEHIND_CHECKS" ]; then KIND=behind; PROBLEM="$LAG blocks behind the chain (at $H) and not closing the gap for $NB checks"
    fi
  fi
fi

# Memory. On 2026-09-15 the nodes serving an archive's catch-up grew to 6-9 GB and
# the kernel OOM-killed validator node4 and node2 on tcc-vps (a restart brought each
# back to ~0.5 GB). A controlled restart is better than an OOM kill in the middle of a
# write, so: a node holding a large share of its host is restarted; so is the largest
# TCC node when the host itself is running out. A small node on a crowded host is
# left alone — restarting it frees nothing.
FREE=$(free_mb); RSS=$(rss_mb); TOTAL=$(host_total_mb); OTHER=$(biggest_other_mb)
if [ -z "$KIND" ] && [ -n "$RSS" ] && [ -n "$TOTAL" ]; then
  if [ "$RSS" -gt $((TOTAL * RSS_SHARE_PCT / 100)) ]; then
    KIND=mem; PROBLEM="using ${RSS} MB — more than ${RSS_SHARE_PCT}% of the host's ${TOTAL} MB"
  elif [ "${FREE:-99999}" -lt "$HOST_LOW_MB" ] && [ "$RSS" -ge "$HOG_MIN_MB" ] && [ "$RSS" -ge "${OTHER:-0}" ]; then
    KIND=mem; PROBLEM="host down to ${FREE} MB available and this node is its largest TCC process (${RSS} MB) — restarting before the kernel OOM-kills it"
  fi
fi

# Scheduled weekly restart. NOTHING IS WRONG when this fires: a process up for weeks
# holds RAM and connection state that only a fresh one clears, and the cheap moment to
# do that is while the node is healthy and the chain has quorum to spare — not at 3 a.m.
# when the memory rule finally trips. So it happens only on a node that is answering,
# in sync, not forked, on a chain that is visibly advancing, and for a validator only
# when the other two are voting; otherwise this tick is skipped in silence and the next
# one inside the hour tries again. It costs one restart from the day's budget.
if [ -z "$KIND" ] && [ "$ROLE" != frozen ] && [ "$FORKED" = 0 ] && [ "$SUSPECT" = 0 ] \
   && [ -n "$H" ] && [ "$LAG" -le "$BEHIND_ALARM" ]; then
  AGE=$(proc_age); AGE=${AGE:-0}
  SLOT=$(weekly_slot); INTO=$(( ( $(now) - SLOT + WEEKLY ) % WEEKLY ))
  DUE=0
  [ "$AGE" -ge "$WEEKLY_MIN_AGE" ] && [ "$INTO" -lt "$WEEKLY_WINDOW" ] && DUE=1
  [ "$AGE" -ge "$WEEKLY_MAX_AGE" ] && DUE=1
  if [ "$DUE" = 1 ] && [ -n "$TIP" ] && [ -n "$PREVTIP" ] && [ "$TIP" -gt "$PREVTIP" ] \
     && { [ "$ROLE" != validator ] || { [ -n "$STAKING" ] && validator_safe "$TIP" "$PREVTIP" quick >/dev/null; }; }; then
    KIND=weekly
    PROBLEM="scheduled weekly restart — nothing is wrong: up $(( AGE / 86400 )) days, in sync at $H, and this node's slot in the week is now"
  fi
fi

if [ "$FORKED" = 1 ]; then
  PROBLEM="finalized block $H here is ${OWN:0:12}, the chain's is ${CANON:0:12} (rpc2 and rpc3 agree) — this node finalized a branch the chain left; no restart can fix that"
  if NOWIPE=$(never_wipe); then
    raise forked "$PROBLEM — never wiped: $NOWIPE, and its history would go; rebuild it with rebuild-obs2.sh / backfill-history.sh"
  elif [ -z "$(snapshot_peer)" ]; then
    raise forked "$PROBLEM — no snapshot_peer configured to re-sync from; needs a human"
  elif [ "$(peer_hash "$H")" != "$CANON" ]; then
    raise forked "$PROBLEM — its snapshot_peer $(snapshot_peer) does not show the chain's block $H either; not re-syncing from it"
  elif [ "$ROLE" = validator ] && [ -z "$STAKING" ]; then
    raise forked "$PROBLEM — this validator's staking address is not configured for the quorum check"
  elif [ "$ROLE" = validator ] && ! WHY=$(validator_safe "$TIP" "$PREVTIP"); then
    raise forked "$PROBLEM — not re-syncing a validator now: $WHY"
  else
    act forked resync "$PROBLEM — wiping its database and fast-syncing from $(snapshot_peer)"
  fi
  KIND=""   # nothing else applies to a forked node
elif [ "$SUSPECT" = 1 ]; then
  # Looks forked once, not yet confirmed. A forked node also looks stuck and behind, and
  # restarting it for that only churns; wait one check for the verdict.
  case "$KIND" in stuck|behind) KIND="" ;; esac
  ACTIVE="${ACTIVE}forked "
fi

if [ -n "$KIND" ]; then
  case "$ROLE" in
    validator)
      if [ -z "$STAKING" ]; then
        raise "$KIND" "$PROBLEM — not restarting: this validator's staking address is not configured for the quorum check"
      elif WHY=$(validator_safe "$TIP" "$PREVTIP"); then
        act "$KIND" restart "$PROBLEM"
      else
        raise "$KIND" "$PROBLEM — not restarting a validator now: $WHY"
      fi ;;
    archive)
      if [ "$KIND" = stuck ] || [ "$KIND" = behind ]; then
        NEXT=$((H + 1))
        if public_has_block "$NEXT"; then
          act "$KIND" restart "$PROBLEM — block $NEXT is available, restarting to re-fetch it"
        else
          raise "$KIND" "$PROBLEM — block $NEXT was not found through the public RPC and no peer has supplied it: it may be missing, or this node holds a block the chain later left. A restart cannot fix either, and an archive is never re-synced from a snapshot — needs a human"
        fi
      else
        act "$KIND" restart "$PROBLEM"
      fi ;;
    *) act "$KIND" restart "$PROBLEM" ;;
  esac
fi

if [ "${FREE:-99999}" -lt 1024 ] && [ "$KIND" != mem ]; then
  raise hostmem "host has only ${FREE} MB available — a node OOM is close (this node, ${RSS:-?} MB, is not the one to restart)"
fi

# Not while the guard is reporting a problem or holding off: whoever is looking at the
# incident may want what is lying around. The age gate is what makes that safe, though
# — this check alone would still sweep on the first quiet tick of a slow failure.
if [ -z "$KIND" ] && [ -z "${HOLD:-}" ] && [ ! -e "$STATE.hold" ]; then
  SWEPT=$(cat "$STATE.swept" 2>/dev/null || echo 0)
  if [ $(( $(now) - SWEPT )) -ge "$STALE_SWEEP_GAP" ]; then
    echo "$(now)" > "$STATE.swept"
    stale_sweep
  fi
fi

resolve_rest
exit 0
TCC_GUARD_EOF
  cat > /usr/local/bin/tcc-nodeguard-run <<'TCC_GUARDRUN_EOF'
#!/bin/bash
# tcc-nodeguard-run — started every 2 minutes by tcc-nodeguard.timer (installed by install-node.sh).
# Reads node.toml on every tick, so a follower that becomes a validator (the dashboard writes
# staking_address) is guarded as a validator from the next tick on: no restart that could cost
# the quorum, never started again after an operator stopped it.
# Turn the guard off:  sudo systemctl disable --now tcc-nodeguard.timer
# Pause it (maintenance): sudo touch /var/tmp/tcc-nodeguard.tcc-node.hold  (rm to resume)
set -u
CFG="${TCC_PREFIX:-/opt/tcc}/node.toml"
[ -r "$CFG" ] || { echo "no $CFG"; exit 0; }
val(){ sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$CFG" | head -1; }
RPC=$(val rpc); P2P=$(val listen)
ST=$(val staking_address | tr 'A-F' 'a-f'); ST=${ST#0x}
case "$ST" in *[!0-9a-f]*|'') ROLE=follower; ST="" ;; *) ROLE=validator; ST=${ST:0:12} ;; esac
exec /usr/local/bin/tcc-nodeguard "${TCC_SVC:-tcc-node}" "${RPC##*:}" "${P2P##*:}" system "$ROLE" $ST
TCC_GUARDRUN_EOF
  cat > /usr/local/bin/tcc-autoupdate <<'TCC_AUTOUPDATE_EOF'
#!/bin/bash
# tcc-autoupdate — installs a newer node binary from the latest TCC release, once a day at a
# random time (tcc-autoupdate.timer, installed by install-node.sh).
#
# It installs ONLY a tcc-node4 that carries a valid signature from the TCC release key baked in
# below — the same check install-node.sh does. It never downloads or runs a script, never touches
# node.toml, keys or data, and rolls back to the previous binary if the new one does not stay up.
# Dashboard and tools are not updated here: run `sudo bash install-node.sh --upgrade` for those.
#
# Turn it off:  sudo touch /opt/tcc/no-auto-update     (rm the file to turn it back on)
# Run it now:   sudo systemctl start tcc-autoupdate ; journalctl -u tcc-autoupdate -n 30
set -u
PREFIX="${TCC_PREFIX:-/opt/tcc}"
SVC="${TCC_SVC:-tcc-node}"
REPO="tccnetwork/node-releases"
SIGNER='tcc-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBj7uWF/FGm3ER/zqnyj7/4aiyOTiH49xA5HGF6SsP1q'
BASE="${TCC_RELEASE_BASE:-https://github.com/$REPO/releases/latest/download}"
HOLD="/var/tmp/tcc-nodeguard.$SVC.hold"   # pauses the guard while we swap the binary

if [ -e "$PREFIX/no-auto-update" ]; then echo "auto-update is off ($PREFIX/no-auto-update exists)"; exit 0; fi
[ -x "$PREFIX/tcc-node4" ] || { echo "no node at $PREFIX"; exit 0; }
# A node that was stopped on purpose stays stopped and is not touched.
systemctl is-enabled --quiet "$SVC" || { echo "$SVC is not enabled — not updating"; exit 0; }

TMP=$(mktemp -d)
# Whatever happens, lift the guard hold if (and only if) this run created it.
trap 'rm -rf "$TMP"; if [ -L "$HOLD.autoupdate" ]; then rm -f "$HOLD" "$HOLD.autoupdate"; fi' EXIT
for f in tcc-node4.sha256 tcc-node4 tcc-node4.sig; do
  curl -fsSL -m 600 "$BASE/$f" -o "$TMP/$f" || { echo "download of $f failed — will try again tomorrow"; exit 0; }
  # Same binary as ours: nothing to do, and no need to fetch the rest.
  if [ "$f" = tcc-node4.sha256 ] && [ "$(cut -c1-64 "$TMP/$f")" = "$(sha256sum "$PREFIX/tcc-node4" | cut -c1-64)" ]; then
    echo "already on the latest release"; exit 0
  fi
done
( cd "$TMP" && sha256sum -c tcc-node4.sha256 >/dev/null 2>&1 ) || { echo "checksum mismatch — not installing"; exit 1; }
echo "$SIGNER" > "$TMP/allowed_signers"
ssh-keygen -Y verify -f "$TMP/allowed_signers" -I tcc-release -n tcc-release -s "$TMP/tcc-node4.sig" < "$TMP/tcc-node4" >/dev/null 2>&1 \
  || { echo "SIGNATURE INVALID — not installing"; logger -t tcc-autoupdate "refused an unsigned tcc-node4"; exit 1; }
chmod 755 "$TMP/tcc-node4"
# A binary that already failed here once is not tried again (no daily stop/rollback loop).
REFUSED="$PREFIX/autoupdate.refused"
if [ -f "$REFUSED" ] && [ "$(cat "$REFUSED")" = "$(cut -c1-64 "$TMP/tcc-node4.sha256")" ]; then
  echo "this release did not stay up here before — skipped (rm $REFUSED to retry)"; exit 0
fi

# No downgrades: every binary this node has ever run is listed, and none of them is installed
# again. Someone who takes over the GitHub account cannot forge the signature, but they could
# re-publish an OLDER signed binary with a known bug; this refuses that. (A human can still
# install any signed release on purpose with install-node.sh.)
HIST="$PREFIX/autoupdate.history"
sha256sum "$PREFIX/tcc-node4" | cut -c1-64 >> "$HIST"; sort -u -o "$HIST" "$HIST"
if grep -qx "$(cut -c1-64 "$TMP/tcc-node4.sha256")" "$HIST"; then
  echo "the latest release is a binary this node already ran before — refusing to go back"
  logger -t tcc-autoupdate "refused a downgrade to $(cut -c1-12 "$TMP/tcc-node4.sha256")"; exit 0
fi
NEW=$(cut -c1-12 "$TMP/tcc-node4.sha256"); OLD=$(sha256sum "$PREFIX/tcc-node4" | cut -c1-12)
echo "updating tcc-node4 $OLD -> $NEW"
logger -t tcc-autoupdate "updating tcc-node4 $OLD -> $NEW"
# Only create the hold if none exists, and only remove our own (an operator's hold stays).
[ -e "$HOLD" ] || { touch "$HOLD" && ln -sf "$HOLD" "$HOLD.autoupdate"; }
BAK="$PREFIX/tcc-node4.prev"
cp -p "$PREFIX/tcc-node4" "$BAK"
systemctl stop "$SVC"
install -m755 "$TMP/tcc-node4" "$PREFIX/tcc-node4"
chown tcc:tcc "$PREFIX/tcc-node4" 2>/dev/null || true
systemctl start "$SVC"
# Stay up for 2 minutes, i.e. survive past the systemd watchdog's first window.
OK=1
for i in $(seq 1 12); do sleep 10; systemctl is-active --quiet "$SVC" || { OK=0; break; }; done
if [ "$OK" = 1 ] && [ "$(systemctl show "$SVC" -p NRestarts --value 2>/dev/null)" = 0 ]; then
  echo "done: $SVC is running $NEW (previous kept at $BAK)"
  logger -t tcc-autoupdate "done: running $NEW"
else
  echo "the new binary did not stay up — rolling back to $OLD"
  logger -t tcc-autoupdate "rolled back to $OLD: $NEW did not stay up"
  systemctl stop "$SVC"; install -m755 "$BAK" "$PREFIX/tcc-node4"; chown tcc:tcc "$PREFIX/tcc-node4" 2>/dev/null || true
  systemctl start "$SVC"
  cut -c1-64 "$TMP/tcc-node4.sha256" > "$REFUSED"
  exit 1
fi
exit 0
TCC_AUTOUPDATE_EOF
  chmod 755 /usr/local/bin/tcc-nodeguard /usr/local/bin/tcc-nodeguard-run /usr/local/bin/tcc-autoupdate
  printf '%s\n' \
    '[Unit]' 'Description=TCC node auto-repair (one check of tcc-node)' "After=$SVC.service" '' \
    '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/bin/tcc-nodeguard-run' 'TimeoutStartSec=900' \
    > /etc/systemd/system/tcc-nodeguard.service
  printf '%s\n' \
    '[Unit]' 'Description=TCC node auto-repair every 2 minutes' '' \
    '[Timer]' 'OnBootSec=3min' 'OnUnitInactiveSec=2min' 'AccuracySec=15s' '' \
    '[Install]' 'WantedBy=timers.target' > /etc/systemd/system/tcc-nodeguard.timer
  printf '%s\n' \
    '[Unit]' 'Description=TCC node auto-update (signed releases only)' 'After=network-online.target' '' \
    '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/bin/tcc-autoupdate' 'TimeoutStartSec=1800' \
    > /etc/systemd/system/tcc-autoupdate.service
  # Once a day at a random time, so the network's nodes never all update in the same hour.
  printf '%s\n' \
    '[Unit]' 'Description=TCC node auto-update, daily at a random time' '' \
    '[Timer]' 'OnCalendar=daily' 'RandomizedDelaySec=20h' 'Persistent=true' '' \
    '[Install]' 'WantedBy=timers.target' > /etc/systemd/system/tcc-autoupdate.timer
  systemctl daemon-reload
  systemctl enable --now tcc-node-restart.path >/dev/null 2>&1 || true
  systemctl enable --now tcc-nodeguard.timer >/dev/null 2>&1 || true
  systemctl enable --now tcc-autoupdate.timer >/dev/null 2>&1 || true
  systemctl enable tcc-dashboard >/dev/null 2>&1 || true
  systemctl restart tcc-dashboard || true
  systemctl enable tcc-reward >/dev/null 2>&1 || true
  systemctl restart tcc-reward || true
}

# A node.toml from an older installer keeps its old [checkpoint]; fast-sync then has to walk
# ~200,000 headers through the rate-limited gate, and people gave up halfway (25/12).
# Move it forward to this release's checkpoint. Safe on a synced node too: the node only
# compares the hash once it holds that block, and on the real chain it matches.
CKPT_MOVED=0
refresh_checkpoint() {
  local f="$PREFIX/node.toml" cur
  [ -f "$f" ] || return 0
  if grep -qE '109\.123\.234\.223:43601|46\.250\.231\.130:43604' "$f"; then
    sed -i.bak-upgrade -E 's/109\.123\.234\.223:43601|46\.250\.231\.130:43604/109.123.234.223:43700/' "$f"
    say "snapshot_peer" "moved to the public gate 109.123.234.223:43700"; CKPT_MOVED=1
  fi
  cur=$(awk '/^\[checkpoint\]/{s=1;next} /^\[/{s=0} s && $1=="height"{gsub(/[^0-9]/,"",$3); print $3; exit}' "$f")
  case "$cur" in ''|*[!0-9]*) return 0 ;; esac
  [ "$cur" -lt "$CKPT_HEIGHT" ] || return 0
  cp -p "$f" "$f.bak-ckpt-$cur"
  awk -v h="$CKPT_HEIGHT" -v b="$CKPT_HASH" '/^\[checkpoint\]/{s=1;print;next} /^\[/{s=0}
    s && $1=="height"{print "height     = " h; next} s && $1=="block_hash"{print "block_hash = \"" b "\""; next} {print}' "$f" > "$f.ckpt-new"
  cat "$f.ckpt-new" > "$f"; rm -f "$f.ckpt-new"
  say "checkpoint" "moved $cur -> $CKPT_HEIGHT (no long header walk)"; CKPT_MOVED=1
}

if [ "$MODE" = upgrade ]; then
  [ -x "$PREFIX/tcc-node4" ] || die "no node at $PREFIX — run without --upgrade first"
  install_tools
  say "tools" "tcc-node-status, dashboard on 127.0.0.1:8090"
  refresh_checkpoint
  if cmp -s "$TMP/tcc-node4" "$PREFIX/tcc-node4"; then
    echo "  already on this release — binary unchanged"
    if [ "$CKPT_MOVED" = 1 ]; then systemctl restart $SVC; say "service" "restarted with the updated config"; fi
    exit 0
  fi
  echo
  echo "== upgrade =="
  BAK="$PREFIX/tcc-node4.prev"
  cp -p "$PREFIX/tcc-node4" "$BAK"
  # Old configs pointed fast-sync at a port that is no longer public and listed a peer
  # that moved. Fix those two lines only; everything else (key, data dir) is untouched.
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
    refresh_checkpoint
  fi
  install -m644 "$TMP/tcc-node.service" /etc/systemd/system/$SVC.service
  systemctl daemon-reload
  systemctl enable --now $SVC
  # re-running over a node that is already up: restart so a refreshed config takes effect
  if [ "$CKPT_MOVED" = 1 ]; then systemctl restart $SVC; fi
  say "service" "$(systemctl is-active $SVC)"
  install_tools
  say "dashboard" "$(systemctl is-active tcc-dashboard 2>/dev/null) on 127.0.0.1:8090"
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
echo "  Node rewards 2027: up to 24 TCC a day for keeping this node online."
echo "    sudo tcc-reward link 0xYOUR_PAYOUT_WALLET     (then: tcc-reward status)"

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
echo "  · DASHBOARD (status, rules, become a validator):"
if [ "$IS_WSL" = 1 ]; then
  echo "      open http://localhost:8090 in your Windows browser"
else
  echo "      on your own computer run:  ssh -L 8090:127.0.0.1:8090 ${SUDO_USER:-root}@$(curl -s -m 5 https://api.ipify.org 2>/dev/null || echo '<server-ip>')"
  echo "      keep that window open and browse http://localhost:8090   (never open port 8090 to the internet)"
fi
echo "  · quick check in the terminal:  sudo tcc-node-status   (or --watch)"
echo "  · open port 42600/tcp inbound — peers must be able to dial you back"
echo "  · leave the RPC on 127.0.0.1; it has no authentication"
echo "  · upgrade later with:  sudo bash install-node.sh --upgrade"
echo "  · run as a follower for a week before considering validation"
echo "  · guide: https://github.com/$REPO/blob/main/GUIDE.md"
