#!/usr/bin/env bash
# n8n approval-safety tests. Needs: docker compose stack from this repo running, curl, jq.
# All credentials below are throwaway values for a local lab. Do NOT reuse them anywhere.
set -uo pipefail
cd "$(dirname "$0")"
B=${N8N_URL:-http://127.0.0.1:5678}
MP=${MAILPIT_URL:-http://127.0.0.1:8025}
OWNER_EMAIL=owner@example.test
OWNER_PASS=Lab-Only-Pass-123
OUT=results/run-$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"; JAR=$(mktemp); trap 'rm -f "$JAR"' EXIT
LOG="$OUT/log.txt"; TABLE="$OUT/results.tsv"
log(){ echo "$*" | tee -a "$LOG"; }
row(){ printf '%s\t%s\t%s\t%s\t%s\n' "$@" | tee -a "$TABLE"; }

BROWSER_UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
TEAMS_UA='Mozilla/5.0 (Windows NT 6.1; WOW64) SkypeUriPreview Preview/0.5'
BOT_UA='Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)'

# ---------- setup ----------
log "# wait for n8n"; for i in $(seq 1 90); do curl -s "$B/rest/settings" | grep -q '"data"' && break; sleep 2; done
curl -s -c "$JAR" -X POST "$B/rest/owner/setup" -H 'content-type: application/json' \
  -d "{\"email\":\"$OWNER_EMAIL\",\"firstName\":\"Lab\",\"lastName\":\"Owner\",\"password\":\"$OWNER_PASS\"}" >/dev/null
curl -s -c "$JAR" -b "$JAR" -X POST "$B/rest/login" -H 'content-type: application/json' \
  -d "{\"emailOrLdapLoginId\":\"$OWNER_EMAIL\",\"password\":\"$OWNER_PASS\"}" >/dev/null
SCOPES=$(curl -s -b "$JAR" "$B/rest/api-keys/scopes" | jq -c .data)
KEY=$(curl -s -b "$JAR" -X POST "$B/rest/api-keys" -H 'content-type: application/json' \
  -d "{\"label\":\"lab-$(date +%s)\",\"scopes\":$SCOPES,\"expiresAt\":null}" | jq -r .data.rawApiKey)
[ -n "$KEY" ] && [ "$KEY" != null ] || { echo "could not create API key"; exit 1; }
VER=$(curl -s -b "$JAR" "$B/rest/settings" | jq -r '.data.versionCli // empty')
log "n8n version: ${VER:-unknown}   date: $(date -u +%F)"
api(){ local m=$1 p=$2; shift 2; curl -s -X "$m" "$B/api/v1$p" -H "X-N8N-API-KEY: $KEY" -H 'content-type: application/json' "$@"; }
CRED=$(api POST /credentials -d '{"name":"mailpit (local)","type":"smtp","data":{"user":"","password":"","host":"mailpit","port":1025,"secure":false,"disableStartTls":true}}' | jq -r .id)
import(){ local f=$1 id; id=$(sed "s/__SMTP_CRED_ID__/$CRED/" "$f" | api POST /workflows --data @- | jq -r .id); api POST "/workflows/$id/activate" >/dev/null; echo "$id"; }
WA1=$(import workflows/A1-send-and-wait-approval.json)
WA2=$(import workflows/A2-wait-webhook-get.json)
WB1=$(import workflows/B1-mitigated-post-only.json)
WB2=$(import workflows/B2-confirm-page.json)
sleep 3 # production webhooks register asynchronously

# ---------- helpers ----------
start_run(){ # $1 webhook path, $2 workflow id -> sets X (execution id) and MAIL (captured email JSON)
  local before; before=$(api GET "/executions?workflowId=$2&limit=1" | jq -r '.data[0].id // 0')
  curl -s -X DELETE "$MP/api/v1/messages" >/dev/null
  curl -s "$B/webhook/$1" >/dev/null
  X=""; local mid=""
  for i in $(seq 1 30); do
    X=$(api GET "/executions?workflowId=$2&status=waiting&limit=1" | jq -r --argjson b "$before" '.data[0] | select(. != null and (.id|tonumber) > $b) | .id')
    mid=$(curl -s "$MP/api/v1/messages" | jq -r '.messages[0].ID // empty')
    [ -n "$X" ] && [ -n "$mid" ] && break; sleep 0.5
  done
  MAIL=$(curl -s "$MP/api/v1/message/$mid")
}
links(){ echo "$MAIL" | jq -r '(.HTML // "") + " " + (.Text // "")' | tr -d '\r' | grep -oE 'http://localhost:5678/webhook[^"<> ]+' | sed 's/&amp;/\&/g' | sort -u; }
state(){ # $1 exec id -> "status decision"
  sleep 1.5
  local e; e=$(api GET "/executions/$1?includeData=true")
  echo "$(echo "$e" | jq -r .status) $(echo "$e" | jq -r '.data.resultData.runData.Decision[0].data.main[0][0].json.decision // "-"')"
}
verdict(){ # $1 expected (waiting|resumed) $2 status
  local got=waiting; [ "$2" != waiting ] && got=resumed
  [ "$got" = "$1" ] && echo PASS || echo "FAIL(expected $1)"
}
probe(){ # $1 label $2 url -> runs one scanner-like request, prints http code
  case $1 in
    HEAD)            curl -s -o /dev/null -w '%{http_code}' -I -L "$2" -A "$BROWSER_UA";;
    GET-no-UA)       curl -s -o /dev/null -w '%{http_code}' -L "$2" -H 'User-Agent:';;
    GET-curl-UA)     curl -s -o /dev/null -w '%{http_code}' -L "$2";;
    GET-bot-UA)      curl -s -o /dev/null -w '%{http_code}' -L "$2" -A "$BOT_UA";;
    GET-teams-UA)    curl -s -o /dev/null -w '%{http_code}' -L "$2" -A "$TEAMS_UA";;
    GET-browser-UA)  curl -s -o /dev/null -w '%{http_code}' -L "$2" -A "$BROWSER_UA";;
  esac
}
PROBES="HEAD GET-no-UA GET-curl-UA GET-bot-UA GET-teams-UA GET-browser-UA"
printf 'test\tprobe\thttp\texecution_after\tverdict\n' > "$TABLE"
log ""; log "## Experiment A: does a link scanner (no human click) resume a paused approval?"
log "Expected for a SAFE design: execution stays 'waiting' after every probe."

# A1: built-in Send and Wait (approval). One fresh run per probe, probe hits the APPROVE link only.
for p in $PROBES; do
  start_run a1-start "$WA1"; L=$(links | grep 'approved=true' | head -1)
  code=$(probe "$p" "$L"); s=$(state "$X")
  row "A1 send-and-wait" "$p" "$code" "$s" "$(verdict waiting "${s%% *}")"
done
# A2: Wait node, resume On Webhook Call (GET), $execution.resumeUrl in the mail
for p in $PROBES; do
  start_run a2-start "$WA2"; L=$(links | head -1)
  code=$(probe "$p" "$L"); s=$(state "$X")
  row "A2 wait GET" "$p" "$code" "$s" "$(verdict waiting "${s%% *}")"
done
# B: mitigation. Mail links to a confirm page; the Wait node only accepts POST.
start_run b1-start "$WB1"; L=$(links | head -1)
RESUME=$(curl -s "$L" -A "$BROWSER_UA" | grep -oE 'action="[^"]+"' | sed 's/^action="//;s/"$//;s/&amp;/\&/g')
for p in $PROBES; do
  code=$(probe "$p" "$L"); s=$(state "$X")
  row "B confirm page link" "$p" "$code" "$s" "$(verdict waiting "${s%% *}")"
done
for p in HEAD GET-browser-UA; do # defence in depth: even the raw resume URL ignores GET/HEAD
  code=$(probe "$p" "$RESUME"); s=$(state "$X")
  row "B raw resume URL" "$p" "$code" "$s" "$(verdict waiting "${s%% *}")"
done
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$RESUME" -A "$BROWSER_UA" --data 'decision=approve'); s=$(state "$X")
row "B human clicks Approve" "POST form" "$code" "$s" "$(verdict resumed "${s%% *}")"
echo "$MAIL" | jq -r .Text > "$OUT/sample-mitigated-mail.txt"

# ---------- Experiment V: which actions change versionId ----------
log ""; log "## Experiment V: which actions change workflow versionId"
VT="$OUT/versionid.tsv"; printf 'step\tversionId\tactiveVersionId\tchanged_vs_previous\n' > "$VT"
WV=$(api POST /workflows --data @workflows/V-versionid-probe.json | jq -r .id)
PREV=""
snap(){ local w; w=$(api GET "/workflows/$WV"); local v a; v=$(echo "$w" | jq -r .versionId); a=$(echo "$w" | jq -r '.activeVersionId // "-"')
  local ch=-; [ -n "$PREV" ] && { [ "$v" = "$PREV" ] && ch=no || ch=YES; }
  printf '%s\t%s\t%s\t%s\n' "$1" "$v" "$a" "$ch" | tee -a "$VT"; PREV=$v; }
body(){ api GET "/workflows/$WV" | jq '{name,nodes,connections,settings}'; }
snap "1 created via public API"
snap "2 read again (GET)"
body | api PUT "/workflows/$WV" --data @- >/dev/null;                                   snap "3 PUT identical body (no change)"
body | jq '.nodes[1].parameters.assignments.assignments[0].value="changed by agent"' | api PUT "/workflows/$WV" --data @- >/dev/null; snap "4 PUT real change (agent edit)"
body | jq '.name="V versionId probe (renamed)"' | api PUT "/workflows/$WV" --data @- >/dev/null; snap "5 PUT rename only"
api POST "/workflows/$WV/activate" >/dev/null;                                          snap "6 activate (publish)"
sleep 3; curl -s "$B/webhook/v-start" >/dev/null; sleep 2;                              snap "7 production run"
EID=$(api GET "/executions?workflowId=$WV&limit=1" | jq -r '.data[0].id')
EV=$(curl -s -b "$JAR" "$B/rest/executions/$EID" | jq -r '.data.workflowVersionId // "-"')
log "   execution $EID of step 7 recorded workflowVersionId=$EV"
body | jq '.nodes[1].parameters.assignments.assignments[0].value="edited while active"' | api PUT "/workflows/$WV" --data @- >/dev/null; snap "8 PUT real change while active"
body | jq '.nodes[1].parameters.assignments.assignments[0].value="draft only"' | api PUT "/workflows/$WV?publishIfActive=false" --data @- >/dev/null; snap "8b PUT real change while active, publishIfActive=false"
sleep 2; curl -s "$B/webhook/v-start" >/dev/null; sleep 2;                              snap "8c production run after draft-only edit"
EID=$(api GET "/executions?workflowId=$WV&limit=1" | jq -r '.data[0].id')
EV=$(curl -s -b "$JAR" "$B/rest/executions/$EID" | jq -r '.data.workflowVersionId // "-"')
OUTV=$(api GET "/executions/$EID?includeData=true" | jq -r '.data.resultData.runData.Decision[0].data.main[0][0].json.decision')
log "   execution $EID of step 8c recorded workflowVersionId=$EV and output decision='$OUTV'"
api POST "/workflows/$WV/deactivate" >/dev/null;                                        snap "9 deactivate"
# internal endpoint the editor uses (cookie session): PATCH /rest/workflows/:id
W=$(curl -s -b "$JAR" "$B/rest/workflows/$WV" | jq .data)
echo "$W" | jq '{versionId,name,nodes,connections,settings}' | curl -s -b "$JAR" -X PATCH "$B/rest/workflows/$WV" -H 'content-type: application/json' --data @- > "$OUT/patch-noop.json"; snap "10 editor PATCH, no change"
W=$(curl -s -b "$JAR" "$B/rest/workflows/$WV" | jq .data)
echo "$W" | jq '{versionId,name,nodes,connections,settings} | .nodes[1].parameters.assignments.assignments[0].value="editor edit"' | curl -s -b "$JAR" -X PATCH "$B/rest/workflows/$WV" -H 'content-type: application/json' --data @- > "$OUT/patch-change.json"; snap "11 editor PATCH, real change"
echo "$W" | jq '{versionId,name,nodes,connections,settings} | .nodes[1].parameters.assignments.assignments[0].value="stale save"' | curl -s -b "$JAR" -X PATCH "$B/rest/workflows/$WV" -H 'content-type: application/json' --data @- > "$OUT/patch-stale.json"
log "   editor PATCH with a STALE versionId -> $(jq -r '.code // .message // "accepted"' "$OUT/patch-stale.json" | head -c 200)"
snap "12 after stale PATCH attempt"

log ""; log "## Summary"; cat "$TABLE" | column -t -s $'\t' | tee -a "$LOG" >/dev/null
column -t -s $'\t' "$VT" >> "$LOG"
log "PASS lines: $(grep -c PASS "$TABLE")   FAIL lines: $(grep -c FAIL "$TABLE")"
log "raw results in $OUT/"
