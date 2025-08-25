#!/usr/bin/env bash
set -euo pipefail
[ -n "${BASH_VERSION:-}" ] || { echo "❌ Use BASH (not PowerShell)"; exit 1; }

# ===== 고정/환경 =====
SUBSCRIPTION_ID=$(az account show --query id -o tsv)
RG="RG-Sentinel-Demo"
WS="LAW-Sentinel-Demo"
DCE="dce-onedrive-logs"
DCR="dcr-onedrive-usage"
TABLE="OneDriveUsageLogs_CL"          
STREAM="Custom-${TABLE}"

# API 버전 (koreacentral 에서 검증된 세트)
TABLES_API="2022-10-01"
DCE_API="2023-03-11"
DCR_API="2023-03-11"
INGEST_API="2023-01-01"

# ===== 런북에 적어둔 상수(현재 런북 코드의 값과 일치하도록 꼭 수정!) =====
RUNBOOK_DCE_URI="https://dce-onedrive-logs-su3p.koreacentral-1.ingest.monitor.azure.com"
RUNBOOK_DCR_IMMUTABLEID="dcr-7761e4d74dc245469a332804fa0bed99"
RUNBOOK_STREAM="Custom-OneDriveUsageLogs_CL"     # ← 현재 런북 코드가 V1 테이블을 쓰고 있으면 이 값 유지
# 만약 스크립트에서 만든 V2 테이블을 런북에 쓰려면:  RUNBOOK_STREAM="$STREAM"

 # ===== 리소스 실제 값 조회 =====
WS_RES_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query id -o tsv)
DCE_ID="/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG/providers/Microsoft.Insights/dataCollectionEndpoints/$DCE"
DCR_ID="/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG/providers/Microsoft.Insights/dataCollectionRules/$DCR"

REAL_DCE_URI=$(az rest -m GET -u "https://management.azure.com${DCE_ID}?api-version=${DCE_API}" \
  --query "properties.logsIngestion.endpoint" -o tsv)
REAL_DCR_IMMUTABLEID=$(az rest -m GET -u "https://management.azure.com${DCR_ID}?api-version=${DCR_API}" \
  --query "properties.immutableId" -o tsv)
REAL_STREAMS=$(az rest -m GET -u "https://management.azure.com${DCR_ID}?api-version=${DCR_API}" \
  --query "keys(properties.streamDeclarations)" -o tsv)

# ===== 출력 =====
echo "== EXPECT (Runbook) =="
printf "DCE_URI=%s\nDCR_IMMUTABLEID=%s\nSTREAM=%s\n\n" "$RUNBOOK_DCE_URI" "$RUNBOOK_DCR_IMMUTABLEID" "$RUNBOOK_STREAM"

echo "== ACTUAL (Azure) =="
printf "DCE_URI=%s\nDCR_IMMUTABLEID=%s\nSTREAMS_IN_DCR=%s\n\n" "$REAL_DCE_URI" "$REAL_DCR_IMMUTABLEID" "$REAL_STREAMS"

# ===== 불일치 검사 =====
err=0
[[ "$RUNBOOK_DCE_URI" == "$REAL_DCE_URI" ]] || { echo "❌ DCE URI mismatch"; err=1; }
[[ "$RUNBOOK_DCR_IMMUTABLEID" == "$REAL_DCR_IMMUTABLEID" ]] || { echo "❌ DCR immutableId mismatch"; err=1; }
echo "$REAL_STREAMS" | grep -qx "$RUNBOOK_STREAM" || { echo "❌ STREAM not declared in DCR: $RUNBOOK_STREAM"; err=1; }

# 테이블 존재 체크 (런북 스트림이 가리키는 테이블명 유추: Custom-<Table> 규칙)
TABLE_FROM_STREAM="${RUNBOOK_STREAM#Custom-}"
az rest -m GET -u "https://management.azure.com${WS_RES_ID}/tables/${TABLE_FROM_STREAM}?api-version=${TABLES_API}" \
  --query name -o tsv >/dev/null || { echo "❌ Table not found: ${TABLE_FROM_STREAM}"; err=1; }

# DCR 상태 체크
PS=$(az rest -m GET -u "https://management.azure.com${DCR_ID}?api-version=${DCR_API}" \
  --query "properties.provisioningState" -o tsv)
[[ "$PS" == "Succeeded" ]] || { echo "❌ DCR provisioningState=$PS"; err=1; }

# RBAC (런북 MI -> Monitoring Metrics Publisher on DCR)
AUTOMATION_ACCOUNT="auto-onedrive-monitor"
MI_PRINCIPAL_ID=$(az automation account show -g "$RG" -n "$AUTOMATION_ACCOUNT" \
  --query identity.principalId -o tsv 2>/dev/null || true)
if [[ -n "${MI_PRINCIPAL_ID}" ]]; then
  HAS_PUB=$(az role assignment list --assignee "$MI_PRINCIPAL_ID" --scope "$DCR_ID" \
    --query "[?roleDefinitionName=='Monitoring Metrics Publisher'] | length(@)" -o tsv)
  [[ "$HAS_PUB" -ge 1 ]] || { echo "❌ RBAC missing: assign Monitoring Metrics Publisher to MI on $DCR_ID"; err=1; }
else
  echo "⚠️  Automation account MI not found (skip RBAC check)"
fi

# 결과
if [[ $err -eq 0 ]]; then
  echo "✅ Preflight OK — 런북 실행해도 됩니다."
else
  echo "❌ Fix the above mismatches, then re-run preflight."
  exit 1
fi

# (선택) 인제스트 API 사전 테스트
MON_TOKEN=$(az account get-access-token --resource https://monitor.azure.com --query accessToken -o tsv)
TMP=$(mktemp)
cat > "$TMP" <<JSON
[{
  "TimeGenerated":"$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "UserPrincipalName":"probe@example.com",
  "DisplayName":"Probe User",
  "UserId":"00000000-0000-0000-0000-000000000000",
  "UsedBytes":1048576, "TotalBytes":1073741824, "UsedGB":1.0, "TotalGB":1024.0, "UsagePercent":0.1
}]
JSON
HTTP_CODE=$(curl -sS -o /dev/null -w "%{http_code}" -X POST \
  "${REAL_DCE_URI%/}/dataCollectionRules/${REAL_DCR_IMMUTABLEID}/streams/${RUNBOOK_STREAM}?api-version=${INGEST_API}" \
  -H "Authorization: Bearer $MON_TOKEN" -H "Content-Type: application/json" --data @"$TMP" || true)
rm -f "$TMP"
echo "Ingestion probe HTTP=$HTTP_CODE (expect 204)"

