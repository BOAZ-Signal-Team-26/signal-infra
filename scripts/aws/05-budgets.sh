#!/usr/bin/env bash
# 6절 6(뒷부분): AWS Budgets 동작. 실제 비용이 월 상한(예산 monthly-50usd)의 100%에 닿으면 승인 없이 EC2와 RDS를 중지한다
#
# 값(11월 8일 결정, storage-design.md 3.10)
# - 기존 예산 monthly-50usd(PM이 만듦)에 붙인다. 실제 비용(ACTUAL) 100%, 자동 승인. 동작 정의 하나에 하위 유형이 하나라
#   동작을 2개 둔다: RUN_SSM_DOCUMENTS/STOP_EC2_INSTANCES(signal-airflow), RUN_SSM_DOCUMENTS/STOP_RDS_INSTANCES(signal-db)
# - 실행 역할 signal-budgets-stop-ec2: budgets.amazonaws.com이 맡음(같은 계정의 예산만, aws:SourceAccount·aws:SourceArn 조건)
#   AWS 관리형 정책 AWSBudgetsActions_RolePolicyForResourceAdministrationWithSSM을 붙인다. 12월 8일 확인한 내용:
#   EC2·RDS 시작·중지·조회는 SSM을 거친 호출(aws:CalledVia ssm.amazonaws.com)일 때만, ssm:StartAutomationExecution은
#   AWS-Start/StopEC2Instance·AWS-Start/StopRdsInstance 문서에만 허용한다. 범위가 좁아 그대로 쓴다(rds:StopDBInstance 포함)
#   역할 이름은 EC2만 멈추던 때 정했지만, 바꾸면 역할을 새로 만들어야 해서 그대로 둔다
# - 알림 수신자 PM·데이터 엔지니어링·인프라. 메일 주소는 저장소에 넣지 않고 BUDGET_EMAILS로 받는다
# - S3는 건드리지 않는다. RDS는 멈춰도 데이터와 자동 백업이 남는다. 멈춘 RDS는 7일 뒤 AWS가 자동으로 다시 켠다
#   (storage-design.md 3.10에 대응 절차)
# - 예산은 크레딧 차감 전 금액으로 집계해야 한다(storage-design.md 3.10). 크레딧을 포함해 집계(CostTypes.IncludeCredit=true,
#   기본값)하면 크레딧이 남아 있는 동안 실제 비용이 0달러 근처라 이 동작이 실행되지 않으므로, 그렇게 설정된 예산이면 멈춘다
#
# 사용: BUDGET_EMAILS="<메일> <메일>" scripts/aws/05-budgets.sh   (03·04 뒤. 다시 실행하면 인스턴스 ID·수신자를 맞춤.
#   EC2를 교체한 뒤에는 반드시 다시 실행한다. 동작이 옛 인스턴스 ID를 가리키기 때문이다)
# 시험(6절 12): BUDGET_THRESHOLD=1 로 실행해 중지되는지 본 뒤, 동작을 STANDBY로 되돌리고(README) 기본값(100)으로 다시 실행한다

source "$(dirname "$0")/lib.sh"
require aws jq

ROLE=signal-budgets-stop-ec2
BUDGET=monthly-50usd
THRESHOLD="${BUDGET_THRESHOLD:-100}"
DB_ID=signal-db

# 하위 유형(STOP_EC2_INSTANCES·STOP_RDS_INSTANCES)마다 동작 하나. 있으면 대상·임계값·수신자를 맞추고 없으면 만든다
ensure_action() {
  local subtype=$1 target=$2 role_arn=$3 subscribers=$4 account definition threshold existing
  account=$(account_id)
  definition=$(jq -n -c --arg st "$subtype" --arg region "$AWS_REGION" --arg id "$target" \
    '{SsmActionDefinition: {ActionSubType: $st, Region: $region, InstanceIds: [$id]}}')
  threshold="ActionThresholdValue=$THRESHOLD,ActionThresholdType=PERCENTAGE"
  existing=$(aws budgets describe-budget-actions-for-budget --account-id "$account" --budget-name "$BUDGET" \
    --query "Actions[?ActionType=='RUN_SSM_DOCUMENTS' && Definition.SsmActionDefinition.ActionSubType=='$subtype'].ActionId | [0]" \
    --output text | none_to_empty)
  if [[ -z "$existing" ]]; then
    aws budgets create-budget-action --account-id "$account" --budget-name "$BUDGET" \
      --notification-type ACTUAL --action-type RUN_SSM_DOCUMENTS \
      --action-threshold "$threshold" --definition "$definition" \
      --execution-role-arn "$role_arn" --approval-model AUTOMATIC \
      --subscribers "$subscribers" >/dev/null
    log "예산 동작 만듦: $BUDGET 실제 비용 $THRESHOLD% → $subtype $target(자동 승인)"
  else
    aws budgets update-budget-action --account-id "$account" --budget-name "$BUDGET" \
      --action-id "$existing" --notification-type ACTUAL \
      --action-threshold "$threshold" --definition "$definition" \
      --execution-role-arn "$role_arn" --approval-model AUTOMATIC \
      --subscribers "$subscribers" >/dev/null
    log "예산 동작 갱신: $existing ($THRESHOLD%, $subtype $target)"
  fi
}

ensure_role() {
  local trust
  trust=$(render "$POLICY_DIR/budgets-trust.json" "ACCOUNT_ID=$(account_id)")
  if role_exists "$ROLE"; then
    aws iam update-assume-role-policy --role-name "$ROLE" --policy-document "$trust"
    log "역할 있음: $ROLE (신뢰 정책 갱신)"
  else
    # shellcheck disable=SC2046
    aws iam create-role --role-name "$ROLE" --assume-role-policy-document "$trust" \
      --description "AWS Budgets action: stop signal EC2 and RDS" --tags $(tags_kv "$ROLE") >/dev/null
    log "역할 만듦: $ROLE"
  fi
  aws iam attach-role-policy --role-name "$ROLE" \
    --policy-arn arn:aws:iam::aws:policy/AWSBudgetsActions_RolePolicyForResourceAdministrationWithSSM
}

main() {
  local account instance role_arn subscribers include_credit
  [[ -n "${BUDGET_EMAILS:-}" ]] || die "BUDGET_EMAILS(동작 알림 받을 메일, 공백으로 구분)가 필요하다"
  account=$(account_id)
  include_credit=$(aws budgets describe-budget --account-id "$account" --budget-name "$BUDGET" \
    --query Budget.CostTypes.IncludeCredit --output text) ||
    die "예산 ${BUDGET}이 없다(PM이 만든 예산 이름을 확인한다)"
  [[ "$include_credit" == False ]] ||
    die "예산 ${BUDGET}이 크레딧을 포함해 집계한다(IncludeCredit=$include_credit). 크레딧이 남아 있는 동안 EC2·RDS 중지가 실행되지 않는다. 예산의 크레딧 포함을 끈 뒤 다시 실행한다(README 5번)"
  instance=$(instance_id)
  [[ -n "$instance" && "$instance" != *[[:space:]]* ]] || die "signal-airflow 인스턴스가 하나가 아니다: '$instance'"
  aws rds describe-db-instances --db-instance-identifier "$DB_ID" >/dev/null 2>&1 ||
    die "RDS ${DB_ID}가 없다. 03-rds.sh를 먼저 실행한다"
  ensure_role
  role_arn="arn:aws:iam::$account:role/$ROLE"
  local -a emails
  read -ra emails <<<"$BUDGET_EMAILS"
  subscribers=$(printf '%s\n' "${emails[@]}" | jq -R '{SubscriptionType: "EMAIL", Address: .}' | jq -s -c .)
  ensure_action STOP_EC2_INSTANCES "$instance" "$role_arn" "$subscribers"
  ensure_action STOP_RDS_INSTANCES "$DB_ID" "$role_arn" "$subscribers"
  log "05 완료"
}

main "$@"
