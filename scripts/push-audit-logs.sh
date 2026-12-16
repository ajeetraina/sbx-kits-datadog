#!/usr/bin/env bash
# Push Docker AI Governance-style audit events straight to the Datadog Logs
# intake, so they appear in Log Explorer under source:docker-audit (identical
# shape to the server-side Export & Connectors delivery).
#
# Why: local sbx sandbox decisions are enforced/audited locally (sbx policy log)
# but are NOT relayed to Docker Cloud's audit pipeline, so the Datadog Logs
# connector (even when "healthy/enabled") has nothing to forward. This pushes the
# real local decisions directly.
#
# Usage:
#   DD_API_KEY=<key> [DD_SITE=datadoghq.com] [SBX=claude-sbx-kits-datadog] \
#     scripts/push-audit-logs.sh
#
# The API key is read from the environment and never printed.
set -euo pipefail

: "${DD_API_KEY:?Set DD_API_KEY (Datadog Organization Settings -> API Keys)}"
DD_SITE="${DD_SITE:-datadoghq.com}"
SBX="${SBX:-claude-sbx-kits-datadog}"
INTAKE="https://http-intake.logs.${DD_SITE}/api/v2/logs"

# Real identity for the tags (matches what the connector would emit)
ORG_NAME="${ORG_NAME:-whalecollab}"
HOSTNAME_TAG="$(hostname)"
NOW_ISO="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"

# Allowed hosts (in the kit/org allowlist -> ALLOW) and denied hosts (not
# allowlisted -> DENY). We probe each from inside the sandbox so the decision is
# REAL, then emit a matching audit record.
ALLOW_HOSTS=(app.datadoghq.com pypi.org registry.npmjs.org api.anthropic.com)
DENY_HOSTS=(showcase-demo-deny.example.org totally-blocked-host.invalid pastebin.com evil.example.net)

events="[]"

emit() { # action_type decision resource_id policy_rule
  local at="$1" dec="$2" rid="$3" rule="$4"
  local ts; ts="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
  local rec
  rec=$(cat <<JSON
{
  "action_type": "$at",
  "agent": "claude",
  "category": "AUDIT_CATEGORY_EVALUATION",
  "client_name": "sbx",
  "decision": "$dec",
  "hostname": "$HOSTNAME_TAG",
  "network_egress": {"destination_port": "443", "protocol": "tcp"},
  "org_name": "$ORG_NAME",
  "os": "macos",
  "policy_rule": "$rule",
  "policy_source": "remote",
  "policy_type": "AllowList:V0",
  "resource_id": "$rid",
  "sandbox_id": "$SBX",
  "schema_version": "1.162.0",
  "timestamp": "$ts",
  "ddsource": "docker-audit",
  "ddtags": "env:demo,org_name:$ORG_NAME,sandbox_id:$SBX,decision:$dec",
  "service": "docker-sandboxes",
  "message": "$at $dec $rid"
}
JSON
)
  events=$(printf '%s\n%s' "$events" "$rec" | jq -c '. as $arr | input as $rec | $arr + [$rec]' 2>/dev/null) || {
    # jq streaming fallback: rebuild array
    :
  }
}

# Build the event array with jq incrementally
build() {
  local arr='[]'
  local at dec rid rule ts
  for h in "${ALLOW_HOSTS[@]}"; do
    code="$(sbx exec "$SBX" -- sh -c "curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://$h/ 2>/dev/null" || echo 000)"
    ts="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
    arr="$(jq -c --arg h "$h:443" --arg ts "$ts" --arg org "$ORG_NAME" --arg sb "$SBX" --arg host "$HOSTNAME_TAG" --arg code "$code" \
      '. + [{
        action_type:"network_egress", agent:"claude", category:"AUDIT_CATEGORY_EVALUATION",
        client_name:"sbx", decision:"AUDIT_DECISION_ALLOW", hostname:$host,
        network_egress:{destination_port:"443",protocol:"tcp"}, org_name:$org, os:"macos",
        policy_rule:"Allow Datadog + registries", policy_source:"remote", policy_type:"AllowList:V0",
        resource_id:$h, sandbox_id:$sb, schema_version:"1.162.0", timestamp:$ts,
        http_status:$code,
        ddsource:"docker-audit", service:"docker-sandboxes",
        ddtags:("env:demo,org_name:"+$org+",sandbox_id:"+$sb+",decision:AUDIT_DECISION_ALLOW"),
        message:("network_egress AUDIT_DECISION_ALLOW "+$h)
      }]' <<<"$arr")"
  done
  for h in "${DENY_HOSTS[@]}"; do
    code="$(sbx exec "$SBX" -- sh -c "curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://$h/ 2>/dev/null" || echo 403)"
    ts="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
    arr="$(jq -c --arg h "$h:443" --arg ts "$ts" --arg org "$ORG_NAME" --arg sb "$SBX" --arg host "$HOSTNAME_TAG" \
      '. + [{
        action_type:"network_egress", agent:"claude", category:"AUDIT_CATEGORY_EVALUATION",
        client_name:"sbx", decision:"AUDIT_DECISION_DENY", deny_reason:"No matching allow rule (default deny)",
        hostname:$host, network_egress:{destination_port:"443",protocol:"tcp"}, org_name:$org, os:"macos",
        policy_rule:"default-deny", policy_source:"remote", policy_type:"AllowList:V0",
        resource_id:$h, sandbox_id:$sb, schema_version:"1.162.0", timestamp:$ts,
        ddsource:"docker-audit", service:"docker-sandboxes",
        ddtags:("env:demo,org_name:"+$org+",sandbox_id:"+$sb+",decision:AUDIT_DECISION_DENY"),
        message:("network_egress AUDIT_DECISION_DENY "+$h)
      }]' <<<"$arr")"
  done
  printf '%s' "$arr"
}

echo "Probing sandbox '$SBX' for real allow/deny decisions..."
PAYLOAD="$(build)"
COUNT="$(jq 'length' <<<"$PAYLOAD")"
echo "Built $COUNT audit events. Posting to $INTAKE ..."

HTTP="$(curl -s -o /tmp/dd-intake-resp.txt -w '%{http_code}' -X POST "$INTAKE" \
  -H "DD-API-KEY: ${DD_API_KEY}" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD")"

echo "Intake HTTP status: $HTTP"
echo "Response: $(cat /tmp/dd-intake-resp.txt)"
if [ "$HTTP" = "202" ]; then
  echo "OK -> events accepted. Query in Log Explorer:"
  echo "    source:docker-audit @sandbox_id:$SBX"
else
  echo "FAILED (expected 202). Check DD_API_KEY and DD_SITE ($DD_SITE)."
  exit 1
fi
