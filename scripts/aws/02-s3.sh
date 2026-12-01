#!/usr/bin/env bash
# 6절 4: S3 데이터 버킷(버전 관리, 공개 차단, 기본 암호화, 수명 주기, 버킷 정책)
#
# 값(11월 8일 결정)
# - 버킷 이름 signal-data-{계정 ID}. 11월 11일부터 데이터가 쌓인 기존 버킷을 그대로 쓴다(12월 1일 PM 결정).
#   계정 ID는 실행 때 STS로 읽고 저장소에는 적지 않는다
# - 공개 차단 4개 켬, 버전 관리 켬, SSE-S3
# - 수명 주기: policies/bucket-lifecycle.json (storage-design.md 3.2·3.7)
# - 버킷 정책: policies/bucket-policy.json
#   - 기본 적용(2문장): HTTPS 강제(DenyInsecureTransport), raw/·runs/·assets/ 삭제 거부(DenyDeleteImmutablePrefixes)
#   - 선택 적용(기본 0, 전환 후 1로 켬):
#     - ENFORCE_CONDITIONAL_WRITE=1: raw/·runs/·assets/에 If-None-Match 없는 쓰기 거부(20-upload-raw-root.py 전환 뒤 적용)
#     - ENFORCE_EVAL_READ_DENY=1: eval/ 읽기는 EVAL_ROLE(기본 signal-eval)만 허용(역할 생성 뒤 적용)
#
# 사용: scripts/aws/02-s3.sh   (다시 실행해도 됨. 수명 주기와 버킷 정책은 매번 파일 내용으로 덮어씀)
# 확인: 이 단계 뒤 RAW_ROOT=s3://$(버킷 이름)/ 이다. RAW_ROOT는 EC2 환경 설정(/etc/sysconfig/airflow)에만 둔다

source "$(dirname "$0")/lib.sh"
require aws jq

EVAL_ROLE="${EVAL_ROLE:-signal-eval}"
ENFORCE_CONDITIONAL_WRITE="${ENFORCE_CONDITIONAL_WRITE:-0}"
ENFORCE_EVAL_READ_DENY="${ENFORCE_EVAL_READ_DENY:-0}"

main() {
  [[ "$ENFORCE_CONDITIONAL_WRITE" == "0" || "$ENFORCE_CONDITIONAL_WRITE" == "1" ]] ||
    die "ENFORCE_CONDITIONAL_WRITE는 0 또는 1이어야 한다(지금 $ENFORCE_CONDITIONAL_WRITE)"
  [[ "$ENFORCE_EVAL_READ_DENY" == "0" || "$ENFORCE_EVAL_READ_DENY" == "1" ]] ||
    die "ENFORCE_EVAL_READ_DENY는 0 또는 1이어야 한다(지금 $ENFORCE_EVAL_READ_DENY)"

  local bucket policy stmt_count
  bucket=$(bucket_name)
  if aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
    log "버킷 있음: $bucket"
  else
    aws s3api create-bucket --bucket "$bucket" \
      --create-bucket-configuration "LocationConstraint=$AWS_REGION" >/dev/null
    aws s3api wait bucket-exists --bucket "$bucket"
    log "버킷 만듦: $bucket"
  fi

  aws s3api put-public-access-block --bucket "$bucket" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-versioning --bucket "$bucket" --versioning-configuration Status=Enabled
  aws s3api put-bucket-encryption --bucket "$bucket" --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
  aws s3api put-bucket-tagging --bucket "$bucket" \
    --tagging "TagSet=[{Key=Project,Value=$PROJECT},{Key=Name,Value=signal-data}]"
  aws s3api put-bucket-lifecycle-configuration --bucket "$bucket" \
    --lifecycle-configuration "file://$POLICY_DIR/bucket-lifecycle.json" >/dev/null

  policy=$(render "$POLICY_DIR/bucket-policy.json" "BUCKET=$bucket" \
    "ACCOUNT_ID=$(account_id)" "EVAL_ROLE=$EVAL_ROLE")
  if [[ "$ENFORCE_CONDITIONAL_WRITE" != "1" ]]; then
    policy=$(jq 'del(.Statement[] | select(.Sid == "DenyPutWithoutIfNoneMatch"))' <<<"$policy")
  fi
  if [[ "$ENFORCE_EVAL_READ_DENY" == "1" ]]; then
    # eval/ 읽기 거부는 EVAL_ROLE만 예외로 둔다. 역할이 없으면 누구도 eval/을 못 읽으므로 중단한다
    role_exists "$EVAL_ROLE" || die "IAM 역할 $EVAL_ROLE 없음. 역할을 먼저 만든 뒤 다시 실행"
  else
    policy=$(jq 'del(.Statement[] | select(.Sid == "DenyEvalReadExceptEvalRole"))' <<<"$policy")
  fi
  stmt_count=$(jq '.Statement | length' <<<"$policy")
  aws s3api put-bucket-policy --bucket "$bucket" --policy "$policy"
  log "버킷 설정 적용: 공개 차단, 버전 관리, SSE-S3, 태그, 수명 주기, 버킷 정책(${stmt_count}문장, conditional_write=$ENFORCE_CONDITIONAL_WRITE, eval_read_deny=$ENFORCE_EVAL_READ_DENY)"
  log "02 완료: RAW_ROOT=s3://$bucket/ (EC2 환경 설정에만 적는다)"
}

main "$@"
