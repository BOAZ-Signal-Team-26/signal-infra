#!/usr/bin/env bash
# 대시보드 전용 IAM 사용자 signal-dashboard-reader(storage-design.md 3.8·3.9, 이슈 #47)
#
# 대시보드는 Streamlit Community Cloud에서 돌아 AWS 역할을 맡을 수 없다. 그래서 이 사용자의 접근 키를 앱 비밀값에 넣는다
# - 인라인 정책 signal-dashboard-reader-exports: 데이터 버킷 exports/* 의 s3:GetObject 하나만 허용
#   s3:ListBucket은 주지 않는다. 대시보드는 exports/official.json과 거기 적힌 파일만 읽는다(signal-pipeline PR #108 리뷰)
# - 접근 키는 이 스크립트가 만들지 않는다. 관리자가 만들어 Streamlit 비밀값에만 넣는다(SSM·저장소·채팅에 남기지 않음).
#   90일 교체 절차는 README 「대시보드 접근 키」
# - 그룹 signal-team에 넣지 않는다. 콘솔 비밀번호를 만들지 않는다
#
# 사용: scripts/aws/08-dashboard-reader.sh   (02 뒤. 다시 실행해도 됨. 정책 내용이 다르면 덮어씀)

source "$(dirname "$0")/lib.sh"
require aws jq

USER_NAME=signal-dashboard-reader
POLICY=signal-dashboard-reader-exports

main() {
  local doc extra
  if aws iam get-user --user-name "$USER_NAME" >/dev/null 2>&1; then
    log "사용자 있음: $USER_NAME"
  else
    # shellcheck disable=SC2046
    aws iam create-user --user-name "$USER_NAME" --tags $(tags_kv "$USER_NAME") >/dev/null
    log "사용자 만듦: $USER_NAME"
  fi
  doc=$(render "$POLICY_DIR/dashboard-reader.json" "BUCKET=$(bucket_name)")
  aws iam put-user-policy --user-name "$USER_NAME" --policy-name "$POLICY" --policy-document "$doc"
  log "인라인 정책 적용: $POLICY (exports/* GetObject만)"
  # 다른 정책이 붙어 있으면 권한이 넓어지므로 멈춘다
  extra=$(aws iam list-user-policies --user-name "$USER_NAME" --query "PolicyNames[?@!='$POLICY']" --output text | none_to_empty)
  [[ -z "$extra" ]] || die "$USER_NAME 에 다른 인라인 정책이 있다: $extra"
  extra=$(aws iam list-attached-user-policies --user-name "$USER_NAME" --query 'AttachedPolicies[].PolicyName' --output text | none_to_empty)
  [[ -z "$extra" ]] || die "$USER_NAME 에 관리형 정책이 붙어 있다: $extra"
  extra=$(aws iam list-groups-for-user --user-name "$USER_NAME" --query 'Groups[].GroupName' --output text | none_to_empty)
  [[ -z "$extra" ]] || die "$USER_NAME 이 그룹에 들어 있다: $extra"
  log "08 완료. 접근 키는 README 「대시보드 접근 키」대로 만든다"
}

main "$@"
