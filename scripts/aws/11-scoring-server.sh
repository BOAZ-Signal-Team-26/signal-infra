#!/usr/bin/env bash
# 새 투자설명서 채점 서버(signal-pipeline serving/new_doc_api.py)의 AWS 자원: 역할, 보안 그룹, EC2, CloudFront
#
# 값(12월 27일 결정, storage-design.md 3.11)
# - EC2 signal-scoring: t4g.medium(4GB), Amazon Linux 2023 arm64, 공개 서브넷 2a, gp3 20GB 암호화, IMDSv2 필수·홉 제한 1,
#   SSH 키 없음, CPU 크레딧 standard. 공인 IP는 밖으로 나가는 통신(Bedrock·GitHub·SSM)에만 쓰고 고정하지 않는다
# - 역할 signal-scoring-ec2: SSM 접속, 700선 파일 읽기, SSM 파라미터 2개(Bedrock 키, 화면 비밀번호)만. 나머지 파라미터는 거부
# - 보안 그룹 signal-scoring-sg: 8000번을 CloudFront가 이 VPC에 만드는 보안 그룹에서만 받는다. 인터넷에서 직접 받지 않는다
# - CloudFront signal-scoring: HTTPS 주소(*.cloudfront.net). VPC 오리진으로 AWS 내부 네트워크를 거쳐 서버에 연결한다. 캐시 없음.
#   캐시 정책 CachingDisabled, 요청 정책 AllViewerExceptHostHeader(Authorization 헤더 전달)는 AWS 관리형이라 ID가 고정이다
# - 예산 동작(05)은 이 서버를 멈추지 않는다
#
# 사용: scripts/aws/11-scoring-server.sh   (01 뒤. 다시 실행해도 됨. CloudFront 준비에 15분 넘게 걸릴 수 있음)

source "$(dirname "$0")/lib.sh"
require aws jq

NAME=signal-scoring
ROLE=signal-scoring-ec2
SG=signal-scoring-sg
PORT=8000
INSTANCE_TYPE="${INSTANCE_TYPE:-t4g.medium}"
AMI_PARAM=/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64

ensure_role() {
  if role_exists "$ROLE"; then
    log "역할 있음: $ROLE"
  else
    # shellcheck disable=SC2046
    aws iam create-role --role-name "$ROLE" \
      --assume-role-policy-document "file://$POLICY_DIR/ec2-trust.json" \
      --description "signal scoring server instance role" --tags $(tags_kv "$ROLE") >/dev/null
    log "역할 만듦: $ROLE"
  fi
  aws iam attach-role-policy --role-name "$ROLE" \
    --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
  aws iam put-role-policy --role-name "$ROLE" --policy-name signal-scoring-ec2-access \
    --policy-document "$(render "$POLICY_DIR/scoring-ec2-access.json" "BUCKET=$(bucket_name)" \
      "REGION=$AWS_REGION" "ACCOUNT_ID=$(account_id)")"
  if ! aws iam get-instance-profile --instance-profile-name "$ROLE" >/dev/null 2>&1; then
    # shellcheck disable=SC2046
    aws iam create-instance-profile --instance-profile-name "$ROLE" --tags $(tags_kv "$ROLE") >/dev/null
    aws iam wait instance-profile-exists --instance-profile-name "$ROLE"
  fi
  if [[ -z "$(aws iam get-instance-profile --instance-profile-name "$ROLE" \
    --query 'InstanceProfile.Roles[].RoleName' --output text | none_to_empty)" ]]; then
    aws iam add-role-to-instance-profile --instance-profile-name "$ROLE" --role-name "$ROLE"
  fi
}

ensure_sg() {
  local id vpc
  id=$(sg_id "$SG")
  if [[ -z "$id" ]]; then
    vpc=$(vpc_id)
    [[ -n "$vpc" ]] || die "signal-vpc가 없다. 01-network.sh를 먼저 실행한다"
    id=$(aws ec2 create-security-group --group-name "$SG" --vpc-id "$vpc" \
      --description "signal scoring server: inbound only from CloudFront VPC origin" \
      --tag-specifications "$(tag_spec security-group "$SG")" --query GroupId --output text)
    log "보안 그룹 만듦: $SG $id"
  fi
  printf '%s' "$id"
}

scoring_instance_id() {
  # shellcheck disable=SC2046
  aws ec2 describe-instances --filters $(ec2_filter_name "$NAME") \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text | none_to_empty
}

ensure_instance() {
  local sg=$1 id subnet ami root token attempt
  id=$(scoring_instance_id)
  if [[ -n "$id" ]]; then
    [[ "$id" != *[[:space:]]* ]] || die "$NAME 인스턴스가 여러 개다: $id"
    log "인스턴스 있음: $NAME $id"
    printf '%s' "$id"
    return
  fi
  subnet=$(subnet_id signal-public-2a)
  [[ -n "$subnet" ]] || die "공개 서브넷이 없다. 01-network.sh를 먼저 실행한다"
  ami=$(aws ssm get-parameter --name "$AMI_PARAM" --query Parameter.Value --output text)
  root=$(aws ec2 describe-images --image-ids "$ami" --query 'Images[0].RootDeviceName' --output text)
  # 같은 토큰으로 재시도하면 이미 만든 인스턴스를 돌려준다. 새 인스턴스 프로필은 몇 초 뒤에야 쓸 수 있다
  token="$NAME-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  for attempt in 1 2 3 4 5 6; do
    if id=$(aws ec2 run-instances --client-token "$token" --image-id "$ami" --instance-type "$INSTANCE_TYPE" \
      --network-interfaces "DeviceIndex=0,SubnetId=$subnet,Groups=$sg,AssociatePublicIpAddress=true,DeleteOnTermination=true" \
      --iam-instance-profile "Name=$ROLE" \
      --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled \
      --block-device-mappings "DeviceName=$root,Ebs={VolumeSize=20,VolumeType=gp3,DeleteOnTermination=true,Encrypted=true}" \
      --credit-specification CpuCredits=standard \
      --tag-specifications "$(tag_spec instance "$NAME")" "$(tag_spec volume "$NAME-root")" \
      --count 1 --query 'Instances[0].InstanceId' --output text); then
      break
    fi
    [[ $attempt -lt 6 ]] || die "run-instances가 계속 실패한다"
    log "10초 뒤 다시 시도($attempt/6)"
    sleep 10
  done
  aws ec2 wait instance-running --instance-ids "$id"
  log "인스턴스 만듦: $NAME $id"
  printf '%s' "$id"
}

vpc_origin_id() {
  aws cloudfront list-vpc-origins \
    --query "VpcOriginList.Items[?Name=='$NAME'].Id | [0]" --output text | none_to_empty
}

ensure_vpc_origin() {
  local instance=$1 id arn status
  arn="arn:aws:ec2:$AWS_REGION:$(account_id):instance/$instance"
  id=$(vpc_origin_id)
  if [[ -z "$id" ]]; then
    id=$(aws cloudfront create-vpc-origin --vpc-origin-endpoint-config \
      "$(jq -n --arg name "$NAME" --arg arn "$arn" --argjson port "$PORT" \
        '{Name: $name, Arn: $arn, HTTPPort: $port, HTTPSPort: 443, OriginProtocolPolicy: "http-only"}')" \
      --tags "Items=[{Key=Project,Value=$PROJECT},{Key=Name,Value=$NAME}]" \
      --query VpcOrigin.Id --output text)
    log "VPC 오리진 만듦: $id"
  fi
  [[ "$(aws cloudfront get-vpc-origin --id "$id" \
    --query VpcOrigin.VpcOriginEndpointConfig.Arn --output text)" == "$arn" ]] ||
    die "VPC 오리진이 다른 인스턴스를 가리킨다. 인스턴스를 교체했으면 README의 삭제 순서대로 CloudFront 자원을 지운다"
  for _ in $(seq 1 80); do
    status=$(aws cloudfront get-vpc-origin --id "$id" --query VpcOrigin.Status --output text)
    [[ "$status" == Deployed ]] && break
    [[ "$status" == Deploying ]] || die "VPC 오리진 상태가 ${status}이다. README의 삭제 순서대로 지운 뒤 다시 실행한다"
    log "VPC 오리진 준비 중: $status"
    sleep 15
  done
  [[ "$status" == Deployed ]] || die "VPC 오리진이 20분 안에 준비되지 않았다($status). 다시 실행하면 이어서 진행한다"
  printf '%s' "$id"
}

# CloudFront가 VPC 오리진과 함께 만드는 보안 그룹에서 오는 접속만 받는다
ensure_ingress() {
  local sg=$1 source rules
  source=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$(vpc_id)" \
    "Name=group-name,Values=CloudFront-VPCOrigins-Service-SG*" \
    --query 'SecurityGroups[].GroupId' --output text | none_to_empty)
  [[ "$source" == sg-* && "$source" != *[[:space:]]* ]] ||
    die "CloudFront가 만드는 보안 그룹(CloudFront-VPCOrigins-Service-SG)이 1개가 아니다: ${source:-없음}"
  # 보안 그룹 참조뿐 아니라 손으로 추가한 IP 규칙도 함께 본다
  rules=$(aws ec2 describe-security-groups --group-ids "$sg" --output json | jq -r \
    '[.SecurityGroups[0].IpPermissions[] | (.UserIdGroupPairs[]?.GroupId, .IpRanges[]?.CidrIp, .Ipv6Ranges[]?.CidrIpv6, .PrefixListIds[]?.PrefixListId)] | join(" ")')
  if [[ "$rules" != "$source" ]]; then
    [[ -z "$rules" ]] || die "${SG}에 예상하지 않은 인바운드 규칙이 있다: $rules"
    aws ec2 authorize-security-group-ingress --group-id "$sg" \
      --protocol tcp --port "$PORT" --source-group "$source" >/dev/null
    log "$SG: ${PORT}번을 CloudFront 보안 그룹에서만 받게 함"
  fi
}

ensure_distribution() {
  local instance=$1 origin=$2 domain dns
  domain=$(aws cloudfront list-distributions \
    --query "DistributionList.Items[?Comment=='$NAME'].DomainName | [0]" --output text | none_to_empty)
  if [[ -z "$domain" ]]; then
    dns=$(aws ec2 describe-instances --instance-ids "$instance" \
      --query 'Reservations[0].Instances[0].PrivateDnsName' --output text)
    # shellcheck disable=SC2016 # $c, $p는 jq 변수
    domain=$(aws cloudfront create-distribution-with-tags --distribution-config-with-tags \
      "$(render "$POLICY_DIR/scoring-distribution.json" "PRIVATE_DNS=$dns" "VPC_ORIGIN_ID=$origin" |
        jq --arg p "$PROJECT" --arg n "$NAME" \
          '{DistributionConfig: ., Tags: {Items: [{Key: "Project", Value: $p}, {Key: "Name", Value: $n}]}}')" \
      --query Distribution.DomainName --output text)
    log "CloudFront 배포 만듦"
  fi
  printf '%s' "$domain"
}

main() {
  local sg instance origin domain
  ssm_param_exists /signal/llm/bedrock_api_key || die "SSM /signal/llm/bedrock_api_key가 없다"
  "$SCRIPT_DIR/00-put-secret.sh" /signal/scoring/api_password --generate password
  ensure_role
  sg=$(ensure_sg)
  instance=$(ensure_instance "$sg")
  origin=$(ensure_vpc_origin "$instance")
  ensure_ingress "$sg"
  domain=$(ensure_distribution "$instance" "$origin")
  log "11 완료: 인스턴스 $instance, 주소 https://$domain"
  log "다음: 서버 안에서 12-scoring-setup.sh를 실행한다(README 「채점 서버」)"
}

main "$@"
