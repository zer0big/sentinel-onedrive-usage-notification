#!/usr/bin/env bash
set -euo pipefail

echo "--> [0/6] Setting up environment variables..."

# --- 환경 변수 설정 ---
SUBSCRIPTION_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
LOC="koreacentral"

RG="RG-Sentinel-Demo"
WS="LAW-Sentinel-Demo"
DCE="dce-onedrive-logs"
DCR="dcr-onedrive-usage"
AUTOMATION_ACCOUNT="auto-onedrive-monitor"

CUSTOM_TABLE_NAME="OneDriveUsageLogs_CL"
STREAM="Custom-${CUSTOM_TABLE_NAME}"

# --- API 버전 변수 ---
TABLE_API_VERSION="2022-10-01"
DCR_API_VERSION="2023-03-11"
INGEST_API_VERSION="2023-01-01" # 안정적인 Ingestion API 버전

echo "--> [1/6] Ensuring prerequisite resources exist..."

# --- 필수 도구 확인 ---
for c in az jq curl; do
  command -v "$c" >/dev/null || { echo "❌ ERROR: Command '$c' not found. Please install it."; exit 1; }
done

# --- 필수 리소스 생성 보장 ---
az group create --name "$RG" --location "$LOC" --output none
az monitor log-analytics workspace create -g "$RG" -n "$WS" -l "$LOC" --output none || true
az monitor data-collection endpoint create -g "$RG" -n "$DCE" -l "$LOC" --public-network-access Enabled --output none || true

# --- 리소스 ID 조회 ---
WS_RES_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query id -o tsv)
DCE_ID=$(az monitor data-collection endpoint show -g "$RG" -n "$DCE" --query id -o tsv)
[[ -n "$WS_RES_ID" ]] || { echo "❌ ERROR: Failed to get resource ID for Log Analytics Workspace '$WS'"; exit 1; }
[[ -n "$DCE_ID"   ]] || { echo "❌ ERROR: Failed to get resource ID for Data Collection Endpoint '$DCE'"; exit 1; }
echo "    - Using Workspace: $WS"
echo "    - Using DCE: $DCE"

echo "--> [2/6] Creating Custom Log Table: $CUSTOM_TABLE_NAME..."

# --- 커스텀 테이블 생성 ---
TABLE_ID="${WS_RES_ID}/tables/${CUSTOM_TABLE_NAME}"
az rest --method PUT \
  --url "https://management.azure.com${TABLE_ID}?api-version=${TABLE_API_VERSION}" \
  --body '{
    "properties": {
      "schema": {
        "name": "'"${CUSTOM_TABLE_NAME}"'",
        "columns": [
          {"name":"TimeGenerated","type":"DateTime"},
          {"name":"UserPrincipalName","type":"String"},
          {"name":"DisplayName","type":"String"},
          {"name":"UserId","type":"String"},
          {"name":"UsedBytes","type":"Long"},
          {"name":"TotalBytes","type":"Long"},
          {"name":"UsedGB","type":"Real"},
          {"name":"TotalGB","type":"Real"},
          {"name":"UsagePercent","type":"Real"}
        ]
      },
      "plan": "Analytics",
      "retentionInDays": 30
    }
  }' --output none

echo "--> [3/6] Creating Data Collection Rule (DCR): $DCR..."

# --- 데이터 수집 규칙(DCR) 생성 ---
DCR_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RG}/providers/Microsoft.Insights/dataCollectionRules/${DCR}"
az rest --method PUT \
  --url "https://management.azure.com${DCR_ID}?api-version=${DCR_API_VERSION}" \
  --body '{
    "location": "'"${LOC}"'",
    "properties": {
      "dataCollectionEndpointId": "'"${DCE_ID}"'",
      "destinations": {
        "logAnalytics": [
          { "name": "dest-la", "workspaceResourceId": "'"${WS_RES_ID}"'" }
        ]
      },
      "dataFlows": [
        { "streams": ["'"${STREAM}"'"], "destinations": ["dest-la"] }
      ],
      "streamDeclarations": {
        "'"${STREAM}"'": {
          "columns": [
            {"name":"TimeGenerated","type":"datetime"},
            {"name":"UserPrincipalName","type":"string"},
            {"name":"DisplayName","type":"string"},
            {"name":"UserId","type":"string"},
            {"name":"UsedBytes","type":"long"},
            {"name":"TotalBytes","type":"long"},
            {"name":"UsedGB","type":"real"},
            {"name":"TotalGB","type":"real"},
            {"name":"UsagePercent","type":"real"}
          ]
        }
      }
    }
  }' --output none

# --- DCR 프로비저닝 대기 ---
for i in {1..24}; do
  PS=$(az rest --method GET --url "https://management.azure.com${DCR_ID}?api-version=${DCR_API_VERSION}" --query "properties.provisioningState" -o tsv)
  [[ "$PS" == "Succeeded" ]] && break || sleep 5
done
[[ "$PS" == "Succeeded" ]] || { echo "❌ ERROR: DCR provisioning didn't reach Succeeded (current=$PS)"; exit 1; }
DCR_IMMUTABLEID=$(az rest --method GET --url "https://management.azure.com${DCR_ID}?api-version=${DCR_API_VERSION}" --query "properties.immutableId" -o tsv)

echo "--> [4/6] Assigning RBAC permissions..."

# --- RBAC 권한 할당 ---
ME_OID=$(az ad signed-in-user show --query id -o tsv)
az role assignment create --assignee-object-id "$ME_OID" --assignee-principal-type User --role "Monitoring Metrics Publisher" --scope "$DCR_ID" --output none || echo "    - WARN: Role assignment for user failed, maybe it already exists."
MI_PRINCIPAL_ID=$(az automation account show -g "$RG" -n "$AUTOMATION_ACCOUNT" --query identity.principalId -o tsv 2>/dev/null || true)
if [[ -n "${MI_PRINCIPAL_ID}" ]]; then
  az role assignment create --assignee-object-id "$MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "Monitoring Metrics Publisher" --scope "$DCR_ID" --output none || echo "    - WARN: Role assignment for Automation Account MI failed, maybe it already exists."
fi

echo "--> [5/6] Running manual ingestion test..."

# --- 데이터 전송 테스트 ---
DCE_INGEST_URI=$(az monitor data-collection endpoint show -g "$RG" -n "$DCE" --query "logsIngestion.endpoint" -o tsv)
MON_TOKEN=$(az account get-access-token --resource https://monitor.azure.com --query accessToken -o tsv)
PAYLOAD_FILE=$(mktemp)

# [수정된 부분] "records" 객체를 제거하고 순수 JSON 배열 형식으로 변경
cat > "$PAYLOAD_FILE" <<JSON
[{
  "TimeGenerated":"$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "UserPrincipalName":"probe@example.com",
  "DisplayName":"Probe User",
  "UserId":"00000000-0000-0000-0000-000000000000",
  "UsedBytes":1048576,
  "TotalBytes":1073741824,
  "UsedGB":1.0,
  "TotalGB":1024.0,
  "UsagePercent":0.1
}]
JSON

INGEST_URL="${DCE_INGEST_URI%/}/dataCollectionRules/${DCR_IMMUTABLEID}/streams/${STREAM}?api-version=${INGEST_API_VERSION}"
HTTP_CODE=$(curl -sS -o /dev/null -w "%{http_code}" -X POST \
  "$INGEST_URL" \
  -H "Authorization: Bearer $MON_TOKEN" \
  -H "Content-Type: application/json" \
  --data @"$PAYLOAD_FILE")

echo "    - Ingestion test HTTP Status: $HTTP_CODE (expected 204)"
rm -f "$PAYLOAD_FILE"
[[ "$HTTP_CODE" -eq 204 ]] || { echo "❌ ERROR: Ingestion failed"; exit 1; }

echo "--> [6/6] Verifying data in Log Analytics Workspace... (may take up to ~1–2 min)"
sleep 60

# --- KQL 쿼리로 최종 확인 ---
WS_CUSTOMER_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query customerId -o tsv)
echo "    - Querying for probe data..."
az monitor log-analytics query -w "$WS_CUSTOMER_ID" \
  --analytics-query "
    ${CUSTOM_TABLE_NAME}
    | where TimeGenerated > ago(5m)
    | where UserPrincipalName == 'probe@example.com'
    | top 1 by TimeGenerated desc
  " -o table || echo "    - WARN: Query failed. Data may still be indexing."

echo "✅ Done."
