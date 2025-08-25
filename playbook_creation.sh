#!/usr/bin/env bash
# 기존에 생성된 Logic App(Playbook)에 권한을 부여하고 자동화 규칙을 생성 후, 데이터까지 검증하는 스크립트

# --- 오류 발생 시 즉시 중단 ---
set -euo pipefail

# ==============================================================================
# 섹션 1: 환경 변수 설정
# ==============================================================================
echo "--> [1/4] Setting up environment variables..."

# --- Azure 기본 정보 (자동 감지) ---
SUBSCRIPTION_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)

# --- 핵심 리소스 이름 ---
RG="RG-Sentinel-Demo"
WS="LAW-Sentinel-Demo"
PLAYBOOK_RG="RG-Sentinel-Demo"
PLAYBOOK_NAME="la-sentinel-incident-mailer" # 포털에서 생성하고 수정한 플레이북 이름

# ==============================================================================
# 섹션 2: 기존 플레이북에 권한 부여
# ==============================================================================
echo "--> [2/4] Assigning permissions to the existing Playbook..."

PLAYBOOK_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${PLAYBOOK_RG}/providers/Microsoft.Logic/workflows/${PLAYBOOK_NAME}"

# --- 2.1 Logic App -> Sentinel 권한 부여 ---
echo "    - Assigning 'Microsoft Sentinel Responder' role to Logic App..."
MI_PRINCIPAL_ID=$(az logic workflow show -n "$PLAYBOOK_NAME" -g "$PLAYBOOK_RG" --query "identity.principalId" -o tsv)

az role assignment create \
  --assignee-object-id "$MI_PRINCIPAL_ID" \
  --assignee-principal-type "ServicePrincipal" \
  --role "Microsoft Sentinel Responder" \
  --scope "/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG" \
  || echo "    - WARN: Role assignment for Logic App MI failed, maybe it already exists."

# --- 2.2 Sentinel -> Logic App 권한 부여 ---
echo "    - Granting Sentinel permission to trigger the Logic App..."
SENTINEL_SP_OID=$(az ad sp list --display-name "Azure Security Insights" --query "[0].id" -o tsv)
if [ -z "$SENTINEL_SP_OID" ] || [ "$SENTINEL_SP_OID" == "null" ]; then
    echo "❌ ERROR: Could not find 'Azure Security Insights' Service Principal."
    exit 1
fi

az role assignment create \
  --assignee-object-id "$SENTINEL_SP_OID" \
  --assignee-principal-type "ServicePrincipal" \
  --role "Logic App Operator" \
  --scope "$PLAYBOOK_ID" \
  || echo "    - WARN: Role assignment for Sentinel SP failed, maybe it already exists."
  
# --- 2.3 Logic App -> Log Analytics 권한 부여 (플레이북 KQL 실행용) ---
echo "    - Assigning 'Log Analytics Reader' role to Logic App..."
WS_RES_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query id -o tsv)
az role assignment create \
  --assignee-object-id "$MI_PRINCIPAL_ID" \
  --assignee-principal-type "ServicePrincipal" \
  --role "Log Analytics Reader" \
  --scope "$WS_RES_ID" \
  || echo "    - WARN: Role assignment for Log Analytics failed, maybe it already exists."

# ==============================================================================
# 섹션 3: 자동화 규칙 생성
# ==============================================================================
echo "--> [3/4] Creating the Automation Rule..."

SENTINEL_API="2024-03-01"
AUTO_RULE_ID=$(uuidgen | tr '[:upper:]' '[:lower:]')
AUTO_RULE_URL="https://management.azure.com/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RG}/providers/Microsoft.OperationalInsights/workspaces/${WS}/providers/Microsoft.SecurityInsights/automationRules/${AUTO_RULE_ID}?api-version=${SENTINEL_API}"

az rest --method PUT --url "$AUTO_RULE_URL" --headers "Content-Type=application/json" --body @- <<JSON
{
  "properties": {
    "displayName": "Run Incident Mailer Playbook",
    "order": 1,
    "triggeringLogic": { "isEnabled": true, "triggersOn": "Incidents", "triggersWhen": "Created" },
    "actions": [
      {
        "order": 1,
        "actionType": "RunPlaybook",
        "actionConfiguration": { "tenantId": "${TENANT_ID}", "logicAppResourceId": "${PLAYBOOK_ID}" }
      }
    ],
    "isEnabled": true
  }
}
JSON

echo "✅ Automation Rule created and linked to the Playbook successfully!"

# ==============================================================================
# 섹션 4: KQL 쿼리 검증
# ==============================================================================
echo "--> [4/4] Verifying data with KQL query..."
WS_ID=$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query customerId -o tsv)

# --- 임계치 0.0으로 모든 데이터 조회 (검증용) ---
echo "    - Querying for all recent data (threshold = 0.0)..."
az monitor log-analytics query -w "$WS_ID" \
  --analytics-query "
    let threshold = 0.0;
    OneDriveUsageLogs_CL
    | where TimeGenerated > ago(1d)
    | where UsagePercent >= threshold
    | summarize arg_max(TimeGenerated, *) by UserId
  " -o table \
  || echo "    - WARN: Query failed. Data may still be indexing or not available."

echo ""
echo "--- Script Finished ---"
echo "Next Step: Go to the Azure Portal, open the '$PLAYBOOK_NAME' Logic App, and define the workflow in the 'Logic App Designer'."
