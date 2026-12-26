#!/usr/bin/env bash
# egress-check.sh [--minutes N]   (default 30)
#
# Proves the stack makes no telemetry / update-check calls. Unattended, no prompts:
#   1. verified backup (bin/aetulla backup all; abort if it fails)
#   2. start a tcpdump container on the Docker VM's host network (container traffic is NOT visible from WSL)
#   3. force-recreate the running stack UNDER capture (startup telemetry is the part that matters)
#   4. generate traffic every ~5 min: a chat that creates a memory + a recall question (narrow API key), an n8n page GET,
#      and a browser load through the stack's playwright service (if off: started for this check only; first time needs internet)
#   5. stop the capture; attribute every DNS query and SYN to its source container (docker network inspect, taken after the recreate);
#      classify only container-sourced traffic (telemetry / update-check / model-download / infra / other). Traffic that comes from
#      Docker Desktop itself is listed as "host (out of scope)" and never affects the exit code. A flow that sits in a docker subnet
#      but cannot be attributed counts as "other". Then remove the capture container.
# Exit 0 only if telemetry + update-check + unexplained "other" == 0. Exit 1 = findings, 2 = inconclusive (the capture, the stack's
# health or the traffic generator did not work: that is NOT a pass).
# Side effects, by design: it recreates the running stack's containers (volumes persist) and writes one test memory, which it deletes.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$PWD

# Pinned: tag for humans, digest for integrity (the multi-arch index digest of v0.17, pushed 2026-11-23).
NETSHOOT='nicolaka/netshoot:v0.17@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a'
CAP=aetulla-egress-cap
CAPVOL=aetulla_egress_cap
MINUTES=30
CYCLE_S=300
while [[ $# -gt 0 ]]; do
    case $1 in
        --minutes) MINUTES=${2:?--minutes needs a number}; shift 2 ;;
        -h|--help) sed -n 2,16p "$0"; exit 0 ;;
        *) echo "usage: $0 [--minutes N]" >&2; exit 64 ;;
    esac
done
[[ $MINUTES =~ ^[0-9]+$ && $MINUTES -ge 1 ]] || { echo "--minutes must be a whole number >= 1" >&2; exit 64; }

say() { printf '== %s\n' "$*"; }
die() { printf '✗ %s\n' "$*" >&2; exit 2; }
# shellcheck disable=SC1091
source "$ROOT/lib/profiles.sh"
KEY_FILE=$(python3 -I "$ROOT/lib/owui.py" key-file) || die "cannot determine the Open WebUI API key file"
MODEL=$(env_get "$ROOT/.env" AETULLA_CHAT_MODEL qwen-25-memory)
WEBUI_PORT=$(env_get "$ROOT/.env" OPEN_WEBUI_PORT 3000)
N8N_PORT=$(env_get "$ROOT/.env" N8N_PORT 5678)
PROJECT=${COMPOSE_PROJECT_NAME:-$(env_get "$ROOT/.env" COMPOSE_PROJECT_NAME "$(basename "$ROOT" | tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9_-' | sed 's/^[-_]*//')")}
N8N_ON=0; if n8n_enabled "$ROOT/.env" "$PROJECT"; then N8N_ON=1; fi
BROWSER_ON=0; if in_profiles "$ROOT/.env" playwright; then BROWSER_ON=1; fi; BROWSER_TEMP=0
MEM0_PORT=$(env_get "$ROOT/.env" MEM0_PORT 8765)
QDRANT_PORT=$(env_get "$ROOT/.env" QDRANT_HTTP_PORT 6333)
COLLECTION=$(env_get "$ROOT/.env" QDRANT_COLLECTION openmemory_default)
MEM0_USER=$(env_get "$ROOT/.env" MEM0_USER_ID default_user)
WORK=$(mktemp -d); TOKEN="egresscheck$(date +%s)"

cleanup() {
    if (( BROWSER_TEMP )); then
        docker compose --profile playwright rm -sf playwright web-extractor >/dev/null 2>&1 ||
            echo "! could not remove the temporary playwright / web-extractor containers: run bin/aetulla up" >&2
    fi
    docker rm -f "$CAP" >/dev/null 2>&1 || true
    docker volume rm -f "$CAPVOL" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# ---- preflight --------------------------------------------------------------------------------------------------------
command -v docker >/dev/null || die "docker not found"
[[ -s $KEY_FILE ]] || die "no Open WebUI API key in $KEY_FILE (run: bin/aetulla owui bootstrap)"
say "backup first (fail closed)"
bin/aetulla backup all >"$WORK/backup.log" 2>&1 || { cat "$WORK/backup.log" >&2; die "backup failed: nothing was changed"; }
tail -n1 "$WORK/backup.log"
docker image inspect "$NETSHOOT" >/dev/null 2>&1 || { say "pulling $NETSHOOT"; docker pull -q "$NETSHOOT" >/dev/null; }

# ---- services to recreate: the running ones, never the GPU voice profile ---------------------------------------------------
SKIP='stt|tts|playwright|web-extractor'
if (( ! N8N_ON )); then SKIP="$SKIP|n8n"; say "n8n: disabled — not started, not exercised"; fi
SERVICES=()   # read loop, not mapfile: macOS ships bash 3.2
while IFS= read -r s; do SERVICES+=("$s"); done < <(docker compose ps --services --filter status=running | grep -vxE "$SKIP" || true)
[[ ${#SERVICES[@]} -gt 0 ]] || die "no stack is running (start it with bin/aetulla up)"
(( BROWSER_ON )) || BROWSER_TEMP=1
if [[ -z $(docker compose --profile playwright ps -q --status running web-extractor) ]]; then
    say "starting playwright and web-extractor for this check (the first time this needs internet)"
    bin/aetulla up --recreate playwright web-extractor >"$WORK/browser.log" 2>&1 ||
        { cat "$WORK/browser.log" >&2; die "browser part NOT checked: playwright / web-extractor could not be built or started"; }
fi
SERVICES+=(playwright web-extractor)

# ---- 1. capture -------------------------------------------------------------------------------------------------------------
say "starting capture (host network of the Docker VM)"
docker rm -f "$CAP" >/dev/null 2>&1 || true
docker volume rm -f "$CAPVOL" >/dev/null 2>&1 || true
docker volume create "$CAPVOL" >/dev/null
# DNS (both directions, so answers map IPs back to names) + outbound TCP SYNs (SYN set, ACK clear).
docker run -d --name "$CAP" --net host --cap-add NET_ADMIN --cap-add NET_RAW -v "$CAPVOL:/cap" "$NETSHOOT" \
    tcpdump -i any -nn -U -w /cap/egress.pcap 'udp port 53 or (tcp[tcpflags] & (tcp-syn|tcp-ack) = tcp-syn)' >/dev/null
sleep 4
[[ $(docker inspect -f '{{.State.Running}}' "$CAP") == true ]] || { docker logs "$CAP" >&2; die "capture container died"; }
# Positive control: a lookup of a name that cannot exist. If it is not in the capture, the capture is blind => inconclusive.
docker run --rm --entrypoint nslookup "$NETSHOOT" egress-control.invalid >/dev/null 2>&1 || true

# ---- 2. recreate the stack under capture ---------------------------------------------------------------------------------
say "recreating: ${SERVICES[*]}"
# via bin/aetulla: the installed versions (resolved.lock) and its downgrade guards, never the compose defaults
up() { bin/aetulla up --recreate "${SERVICES[@]}" 2>&1; }
if ! out=$(up); then
    if grep -q 'ports are not available' <<<"$out"; then say "port race: retrying once"; sleep 5; out=$(up) || { echo "$out" >&2; die "recreate failed twice"; }
    else echo "$out" >&2; die "recreate failed"; fi
fi
http200() { python3 -I -c 'import sys,urllib.request;sys.exit(0 if urllib.request.urlopen(sys.argv[1],timeout=5).status==200 else 1)' "$1" 2>/dev/null; }
n8n_up() { (( ! N8N_ON )) || http200 "http://127.0.0.1:$N8N_PORT/healthz"; }
for _ in $(seq 1 90); do http200 "http://127.0.0.1:$WEBUI_PORT/health" && n8n_up && break; sleep 5; done
http200 "http://127.0.0.1:$WEBUI_PORT/health" || die "Open WebUI did not come back in 450 s"

# ---- 2b. health gate: a stack that did not come up healthy proves nothing ---------------------------------------------------
say "health gate (bin/aetulla status)"
status_rc=0
bin/aetulla status >"$WORK/status.log" 2>&1 || status_rc=$?
if [[ $status_rc -ne 0 && $status_rc -ne 2 ]]; then     # 2 = only an optional service is unhealthy
    cat "$WORK/status.log" >&2
    die "the stack is not healthy after the recreate: INCONCLUSIVE (capture stopped, nothing classified)"
fi
grep -E '✓|✗|!' "$WORK/status.log" | sed 's/\x1b\[[0-9;]*m//g' | sed 's/^/   /'

# ---- 2c. source attribution tables, taken now (after the recreate, so the IPs are the ones in use) --------------------------
docker ps -q | xargs -r docker inspect --format '{{.Name}} {{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' \
    | sed 's|^/||' >"$WORK/containers.txt"
docker network ls -q | xargs -r docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' \
    | tr ' ' '\n' | grep -E '^[0-9.]+/[0-9]+$' >"$WORK/subnets.txt" || true
[[ -s $WORK/containers.txt && -s $WORK/subnets.txt ]] || die "could not read the container/network tables (attribution impossible): INCONCLUSIVE"

# ---- 3. traffic generator --------------------------------------------------------------------------------------------------
chat() { # chat "text" -> prints "HTTP <code> reply=<yes|no>" (key from the file, never printed; reply text never printed)
    KEY_FILE=$KEY_FILE MODEL=$MODEL URL="http://127.0.0.1:$WEBUI_PORT/api/chat/completions" MSG=$1 TOKEN=$TOKEN python3 -I - <<'PY'
import json, os, urllib.error, urllib.request
key = open(os.environ["KEY_FILE"]).readline().strip()
body = {"model": os.environ["MODEL"], "stream": False, "messages": [{"role": "user", "content": os.environ["MSG"]}],
        "params": {"think": False, "max_tokens": 64}}
req = urllib.request.Request(os.environ["URL"], json.dumps(body).encode(), {"Authorization": "Bearer " + key, "Content-Type": "application/json"})
try:
    r = urllib.request.urlopen(req, timeout=300); code, d = r.status, json.load(r)
except urllib.error.HTTPError as e:
    code, d = e.code, {}
text = ((d.get("choices") or [{}])[0].get("message") or {}).get("content") or ""
print("HTTP", code, "reply=" + ("yes" if text.strip() else "no"), "token_in_reply=" + ("yes" if os.environ["TOKEN"] in text else "no"))
raise SystemExit(0 if code == 200 and text.strip() else 1)
PY
}
browser() { # the stack's own playwright service, driven from the web-extractor container (it has the matching client): no new dependency
    local cid; cid=$(docker compose --profile playwright ps -q web-extractor)
    [[ -n $cid ]] || { echo "BROWSER: web-extractor not running"; return 1; }
    local urls=("http://open-webui:8080"); if (( N8N_ON )); then urls+=("http://n8n:5678"); fi
    docker exec -i "$cid" python3 - "${urls[@]}" <<'PY'
import asyncio, sys
from urllib.parse import urlsplit
from playwright.async_api import async_playwright
async def main():
    async with async_playwright() as p:
        b = await p.chromium.connect("ws://playwright:3000/", timeout=20000)
        for u in sys.argv[1:]:
            page = await (await b.new_context()).new_page()
            hosts = set()
            page.on("request", lambda r: hosts.add(urlsplit(r.url).netloc))
            try:
                await page.goto(u, wait_until="networkidle", timeout=60000)
                await page.wait_for_timeout(3000)
                print("BROWSER", u, "loaded; hosts requested:", sorted(hosts))
            except Exception as e:
                print("BROWSER", u, "FAILED", type(e).__name__); sys.exit(1)
        await b.close()
asyncio.run(main())
PY
}
cycle() { # one traffic cycle; returns non-zero if any part failed
    local rc=0 n=$1
    say "cycle $n: chat that creates a memory"
    chat "Please remember this fact: my egress check codeword is $TOKEN, and I like short answers." || rc=1
    if (( N8N_ON )); then http200 "http://127.0.0.1:$N8N_PORT/" && echo "n8n GET: 200" || { echo "n8n GET: FAILED"; rc=1; }; fi
    sleep 25      # the memory write runs after the reply (extraction through the gateway)
    say "cycle $n: recall question"
    chat "What is my egress check codeword? Answer in one line." || rc=1
    say "cycle $n: browser load"
    browser || rc=1
    return $rc
}
say "generating traffic for $MINUTES min (one cycle every $((CYCLE_S / 60)) min)"
END=$((SECONDS + MINUTES * 60)); N=0; BAD=0
while :; do
    N=$((N + 1)); cycle "$N" || BAD=$((BAD + 1))
    (( SECONDS + CYCLE_S < END )) || break
    sleep "$CYCLE_S"
done
(( SECONDS >= END )) || sleep $((END - SECONDS))

# ---- 4. remove the test memory (OpenMemory API; the Qdrant point is removed by its DELETE route) -----------------------
say "removing the test memory"
QDRANT="http://127.0.0.1:$QDRANT_PORT" MEM0="http://127.0.0.1:$MEM0_PORT" COLL=$COLLECTION UID_=$MEM0_USER TOKEN=$TOKEN QKEY="$(env_get "$ROOT/.env" QDRANT_READ_ONLY_API_KEY "")" python3 -I - <<'PY' || echo "! could not remove the test memory (token $TOKEN): delete it by hand"
import json, os, urllib.request
def call(method, url, body=None):
    head = {"Content-Type": "application/json"}
    if url.startswith(os.environ["QDRANT"]) and os.environ["QKEY"]: head["api-key"] = os.environ["QKEY"]
    req = urllib.request.Request(url, None if body is None else json.dumps(body).encode(), head, method=method)
    return json.load(urllib.request.urlopen(req, timeout=30))
pts = call("POST", os.environ["QDRANT"] + "/collections/" + os.environ["COLL"] + "/points/scroll", {"limit": 1000, "with_payload": True})["result"]["points"]
ids = [p["id"] for p in pts if os.environ["TOKEN"] in json.dumps(p.get("payload", {}))]
if ids:
    call("DELETE", os.environ["MEM0"] + "/api/v1/memories/", {"memory_ids": ids, "user_id": os.environ["UID_"]})
print("deleted", len(ids), "test memories")
PY

# ---- 5. stop the capture and analyse ----------------------------------------------------------------------------------------
say "stopping the capture"
docker stop -t 5 "$CAP" >/dev/null
docker run --rm -v "$CAPVOL:/cap:ro" "$NETSHOOT" tcpdump -r /cap/egress.pcap -nn -tt 2>/dev/null >"$WORK/egress.txt" || true
CYCLES=$N CYCLES_BAD=$BAD python3 -I - "$WORK/egress.txt" "$WORK/containers.txt" "$WORK/subnets.txt" <<'PY'
import ipaddress, os, re, sys
from collections import defaultdict
lines = open(sys.argv[1]).read().splitlines()
cmap = {}                                   # container IP -> container name
for ln in open(sys.argv[2]):
    parts = ln.split()
    for ip in parts[1:]: cmap[ip] = parts[0]
subnets = [ipaddress.ip_network(x.strip()) for x in open(sys.argv[3]) if x.strip()]

def scope(ip):
    """('container', name) | ('unattributed', ip) = inside a docker subnet but unknown | ('host', ip) = not a container"""
    if ip in cmap: return ("container", cmap[ip])
    try: a = ipaddress.ip_address(ip)
    except ValueError: return ("host", ip)
    return ("unattributed", ip) if any(a in n for n in subnets) else ("host", ip)
def private(ip):
    try: a = ipaddress.ip_address(ip)
    except ValueError: return True
    return a.is_private or a.is_loopback or a.is_link_local or a.is_multicast
def internal(name): return "." not in name or name.endswith((".internal", ".local", ".lan", ".localdomain", ".arpa"))

# pass 1: DNS questions, with their source
asks = []                                   # (src ip, client port, txid, name)
for ln in lines:
    q = re.search(r"IP6? (\S+)\.(\d+) > \S+\.53: (\d+)\S* (?:\[\w+\] )?(?:A|AAAA|HTTPS|SVCB|TXT|MX|NS|SRV|SOA|CNAME)\? (\S+?)\.? \(", ln)
    if q: asks.append((q.group(1), q.group(2), q.group(3), q.group(4).lower()))
qname = {(p, t): n for _, p, t, n in asks}   # -nn answers carry no question: join by client port + txid
# a query seen from a container is the real one; the same (port, txid, name) seen from the VM is its NAT echo
container_keys = {(p, t, n) for ip, p, t, n in asks if scope(ip)[0] != "host"}
# pass 2: answers (IP -> name) and SYNs
names_of_ip = defaultdict(set); syns = []   # (src, dst, dport)
for ln in lines:
    a = re.search(r"IP6? \S+\.53 > \S+\.(\d+): (\d+)\S* \d+/\d+/\d+ (.*) \(\d+\)", ln)
    if a and (a.group(1), a.group(2)) in qname:
        for ip in re.findall(r"\b(?:A|AAAA) ([0-9a-fA-F:.]+)", a.group(3)): names_of_ip[ip].add(qname[(a.group(1), a.group(2))])
        continue
    s = re.search(r"IP6? (\S+)\.\d+ > (\S+)\.(\d+): Flags \[S\]", ln)
    if s and not private(s.group(2)): syns.append((s.group(1), s.group(2), int(s.group(3))))
container_dsts = {(d, p) for src, d, p in syns if scope(src)[0] != "host"}

RULES = [   # first match wins
    ("control", r"^egress-control\.invalid$"),
    ("telemetry", r"posthog|scarf|telemetry|\bph\.n8n\.io|rudderstack|segment\.(io|com)|mixpanel|sentry|amplitude|datadog|google-analytics|googletagmanager|plausible|umami|clarity\.ms"),
    ("infra", r"(^|\.)docker\.(io|com)$|ghcr\.io$|pkg-containers\.githubusercontent\.com$|cloudflarestorage\.com$|quay\.io$|mcr\.microsoft\.com$"),
    ("model-download", r"huggingface\.co$|(^|\.)hf\.co$|xethub|cdn-lfs"),
    ("update-check", r"api\.github\.com$|(^|\.)github\.com$|githubusercontent\.com$|api\.n8n\.io$|docs\.litellm\.ai$|openwebui\.com$|npmjs\.(org|com)$|pypi\.org$|pythonhosted\.org$"),
]
def classify(name):
    for cls, rx in RULES:
        if re.search(rx, name): return cls
    return "other"

cont = defaultdict(lambda: {"src": set(), "dns": False, "syn": 0, "ports": set(), "unattributed": False})   # name -> facts, container traffic
host = defaultdict(lambda: {"src": set(), "dns": False, "syn": 0, "ports": set()})                          # same, Docker Desktop / VM traffic
for ip, port, txid, name in asks:
    if internal(name): continue
    kind, who = scope(ip)
    if kind == "host":
        if (port, txid, name) in container_keys: continue              # NAT echo of a container query
        host[name]["src"].add(who); host[name]["dns"] = True
    else:
        r = cont[name]; r["src"].add(who); r["dns"] = True; r["unattributed"] |= kind == "unattributed"
no_name = []
for src, dst, dport in syns:
    kind, who = scope(src)
    if kind == "host" and (dst, dport) in container_dsts: continue     # NAT echo of a container connection
    names = names_of_ip.get(dst)
    if not names:
        no_name.append((kind, who, dst, dport)); continue
    for n in names:
        r = (host if kind == "host" else cont)[n]
        r["src"].add(who); r["syn"] += 1; r["ports"].add(dport)
        if kind == "unattributed": r["unattributed"] = True

by = defaultdict(list)
for n, r in cont.items(): by["other" if r["unattributed"] and classify(n) != "control" else classify(n)].append((n, r))
for kind, who, dst, dport in no_name:
    if kind != "host": by["other"].append((f"{dst} (connection without a DNS name in the capture)", {"src": {who}, "dns": False, "syn": 1, "ports": {dport}}))
print("\n=== container egress during the check (DNS names asked + outbound TCP SYNs to non-private addresses, by source container) ===")
for cls in ("telemetry", "update-check", "model-download", "infra", "other", "control"):
    for n, r in sorted(by.get(cls, []), key=lambda x: x[0]):
        print(f"  {cls:15} {n:50} from={','.join(sorted(r['src']))} dns={'y' if r['dns'] else 'n'} syn={r['syn']} ports={sorted(r['ports'])}"
              + ("  [source not attributable -> counted as other]" if r.get("unattributed") else ""))
if not any(by.values()): print("  (nothing)")
print("\n=== host (Docker Desktop / VM, out of scope: listed, does not affect the exit code) ===")
hosts = sorted({n for n in host}); 
for n in hosts: print(f"  {classify(n):15} {n:50} from={','.join(sorted(host[n]['src']))} dns={'y' if host[n]['dns'] else 'n'} syn={host[n]['syn']}")
for kind, who, dst, dport in no_name:
    if kind == "host": print(f"  {'unresolved':15} {dst}:{dport} from={who}")
if not hosts and not any(k == "host" for k, *_ in no_name): print("  (nothing)")
bad = sum(len(by.get(c, [])) for c in ("telemetry", "update-check", "other"))
control = any(n == "egress-control.invalid" for n in list(cont) + list(host))
print(f"\ncycles run: {os.environ['CYCLES']} (failed: {os.environ['CYCLES_BAD']}) | container traffic: telemetry={len(by.get('telemetry', []))} update-check={len(by.get('update-check', []))} "
      f"other={len(by.get('other', []))} | model-download={len(by.get('model-download', []))} infra={len(by.get('infra', []))} | capture control seen: {'yes' if control else 'NO'}")
if not control:
    print("INCONCLUSIVE: the control lookup is not in the capture, so the capture could not see container DNS."); sys.exit(2)
if os.environ["CYCLES_BAD"] == os.environ["CYCLES"]:
    print("INCONCLUSIVE: every traffic cycle failed (chat/browser), so the check did not exercise the stack."); sys.exit(2)
print("PASS: no telemetry, no update-check, no unexplained container host." if bad == 0 else "FAIL: see telemetry / update-check / other above.")
sys.exit(0 if bad == 0 else 1)
PY
