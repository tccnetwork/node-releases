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
CKPT_HEIGHT=1290000
CKPT_HASH="7927c518c7b957de3013ae17ec0aa47f342e46ff9ebd337a8f30780972dc71a3"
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
    return True, "staking_address set. The node is restarting; in about a minute the Status tab shows the key check."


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
<nav><button data-t="status" class="on">Status</button><button data-t="rewards">Rewards</button><button data-t="mining">Mining</button><button data-t="rules">Rules</button><button data-t="validator">Become a validator</button></nav>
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
  <div class="note"><b>Node rewards 2027:</b> 0.5 TCC for each fully online hour, rising to 1 TCC/h after 7 days in a row, up to 24 TCC a day. Offline for more than 15 minutes starts the streak again. Paid automatically once a day (shortly after 00:30 UTC, for the previous day) straight to your payout wallet - <b>nothing to claim</b>. Runs 1 January - 31 December 2027 (UTC).</div>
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
   <li>Run as a follower for at least a week with good uptime (the Status tab records it).</li>
   <li>Fill in <i>Become a validator</i> and send the application to TCC.</li>
   <li>When approved, open the signing link from step 3 and sign with your <b>owner wallet</b> (this sets the payout wallet on chain).</li>
   <li>Press <i>Point this node at my stake</i>; the dashboard checks the key matches.</li>
  </ol><p class="s">Full guide: <a href="https://github.com/tccnetwork/node-releases/blob/main/GUIDE.md" target="_blank" rel="noopener">GUIDE.md</a></p></div>
</section>

<section id="t-validator" class="hide">
  <div class="note">Becoming a validator is by application while the network grows: a validator that goes offline can stop the chain for everyone, so TCC admits new validators one at a time. Nothing here needs a private key.</div>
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
</section>
</main>
<script>
const $=id=>document.getElementById(id), esc=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const fmt=n=>n==null?'–':Number(n).toLocaleString('en-US');
document.querySelectorAll('nav button').forEach(b=>b.onclick=()=>{document.querySelectorAll('nav button').forEach(x=>x.classList.toggle('on',x===b));
  ['status','rewards','mining','rules','validator'].forEach(t=>$('t-'+t).classList.toggle('hide',t!==b.dataset.t)); if(b.dataset.t==='validator')loadApp(); if(b.dataset.t==='rewards')loadRewards(); if(b.dataset.t==='mining')loadMining();});
const post=(u,b)=>fetch(u,{method:'POST',headers:{'Content-Type':'application/json','X-TCC-Dashboard':'1'},body:JSON.stringify(b||{})}).then(r=>r.json());
function card(k,v,s,cls){return `<div class="card"><div class="k">${k}</div><div class="v ${cls||''}">${v}</div><div class="s">${s||''}</div></div>`}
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
        return s.recv(4096).decode("ascii", "replace").strip()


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
  systemctl daemon-reload
  systemctl enable --now tcc-node-restart.path >/dev/null 2>&1 || true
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
