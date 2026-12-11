#!/usr/bin/env bash
set -euo pipefail
base="https://management.azure.com/subscriptions/$SUBSCRIPTION/resourceGroups/$GROUP/providers"
account="$base/Microsoft.Automation/automationAccounts/$ACCOUNT"
mkdir -p /tmp/guard
printf '%s' "$CONFIG_BASE64" | base64 --decode > /tmp/guard/config.json
jq -e '.WarningPercent > 0 and .WarningPercent < .EscalationPercent and .EscalationPercent < .StopPercent and .StopPercent < .DeletePercent and .DeletePercent <= 100 and (.ScopeResourceGroup == "" or .ScopeResourceGroup != .ControllerResourceGroup)' /tmp/guard/config.json > /dev/null
printf '%s' "$RUNBOOK_BASE64" | base64 --decode > /tmp/guard/runbook.ps1

# Role propagation is eventually consistent.
ready=false
for attempt in $(seq 1 40); do
  if az rest --method get --url "$account?api-version=2023-11-01" --output none 2>/dev/null; then ready=true; break; fi
  sleep 15
done
if [ "$ready" != true ]; then echo "Bootstrap RBAC did not propagate" >&2; exit 1; fi
stateStore=$(jq -r '.StorageAccount' /tmp/guard/config.json)
network=$(az rest --method get --url "$base/Microsoft.Storage/storageAccounts/$stateStore?api-version=2023-05-01" --query properties.publicNetworkAccess --output tsv)
if [ "$network" != Enabled ]; then
  echo "STATE_NETWORK_BLOCKED: installed state storage is private-only; this cloud worker is NOT operational. Do not weaken inherited settings. Private worker/network architecture is not included." >&2
  exit 1
fi
az rest --method put --url "$account/runbooks/SpendingGuard?api-version=2023-11-01" \
  --body "{\"location\":\"$LOCATION\",\"properties\":{\"runbookType\":\"PowerShell\",\"logProgress\":false,\"logVerbose\":false,\"description\":\"Versioned module-free spending guard\"}}" --output none
az rest --method put --url "$account/runbooks/SpendingGuard/draft/content?api-version=2023-11-01" \
  --headers Content-Type=text/powershell --body @/tmp/guard/runbook.ps1 --output none
az rest --method post --url "$account/runbooks/SpendingGuard/publish?api-version=2023-11-01" --output none
published=false
for attempt in $(seq 1 40); do
  state=$(az rest --method get --url "$account/runbooks/SpendingGuard?api-version=2023-11-01" --query properties.state --output tsv)
  if [ "$state" = Published ]; then published=true; break; fi
  sleep 5
done
if [ "$published" != true ]; then echo "Runbook publication timed out" >&2; exit 1; fi

existingSchedules=$(az rest --method get --url "$account/schedules?api-version=2023-11-01" --query 'value[].name' --output tsv)
if ! printf '%s\n' "$existingSchedules" | grep -Fxq HourlyGuard; then
  jq -n --arg start "$SCHEDULE_START" '{properties:{startTime:$start,frequency:"Hour",interval:1,timeZone:"UTC",isEnabled:true}}' > /tmp/guard/schedule.json
  az rest --method put --url "$account/schedules/HourlyGuard?api-version=2023-11-01" --body @/tmp/guard/schedule.json --output none
elif [ "$(az rest --method get --url "$account/schedules/HourlyGuard?api-version=2023-11-01" --query properties.isEnabled --output tsv)" != true ]; then
  echo "Existing HourlyGuard schedule is disabled; enable deliberately before declaring the guard operational" >&2
  exit 1
fi
existingJobs=$(az rest --method get --url "$account/jobSchedules?api-version=2023-11-01" --query 'value[].name' --output tsv)
if ! printf '%s\n' "$existingJobs" | grep -Fxq "$JOB_SCHEDULE"; then
  az rest --method put --url "$account/jobSchedules/$JOB_SCHEDULE?api-version=2023-11-01" \
    --body '{"properties":{"schedule":{"name":"HourlyGuard"},"runbook":{"name":"SpendingGuard"},"parameters":{}}}' --output none
fi
printf '{"ready":true}' > "$AZ_SCRIPTS_OUTPUT_PATH"
rm -f /tmp/guard/runbook.ps1 /tmp/guard/schedule.json /tmp/guard/config.json
