#!/usr/bin/env bash
# 채점 서버 설치. EC2 signal-scoring 안에서 root로 실행한다(Session Manager 셸).
#
# 하는 일: 패키지, 사용자 signal-scoring, signal-pipeline 설치(uv.lock 그대로, api 묶음), 700선 파일 받기, systemd 서비스 시작
# - 비밀값(Bedrock 키, 화면 비밀번호)은 서비스가 시작할 때 SSM에서 읽는다. 파일로 남기지 않는다
# - PrivateTmp: 서비스가 멈추면 올린 PDF의 임시 파일도 지워진다
# - OOMPolicy=continue: 메모리가 모자라 채점 프로세스가 종료돼도 서버는 계속 실행된다(systemd 기본값은 서비스 전체 중지)
# - 하루 LLM 비용 상한 1달러, 2027년 1월 18~23일은 하루 상한 없음(12월 27일 PM 결정)
#
# 사용: sudo bash 12-scoring-setup.sh --pipeline-ref <signal-pipeline 태그 또는 브랜치> --bucket <데이터 버킷>
# 다시 실행하면 지정한 버전으로 갱신하고 서비스를 다시 시작한다(채점 중인 문서와 결과는 사라짐)

set -euo pipefail
shopt -s inherit_errexit

UV_VERSION=0.11.2
PIPELINE_REPO=https://github.com/BOAZ-Signal-Team-26/signal-pipeline.git
BASE=/opt/signal
APP=$BASE/signal-pipeline
DICT=$BASE/dictionaries
STATE=/var/lib/signal-scoring
SVC=signal-scoring
PORT=8000
DAILY_USD=1
NO_LIMIT_DAYS=2027-01-18/2027-01-23
export AWS_DEFAULT_REGION="${AWS_REGION:-ap-northeast-2}"

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
die() {
  log "중단: $*"
  exit 1
}

PIPELINE_REF="" BUCKET=""
while (($#)); do
  case $1 in
  --pipeline-ref) PIPELINE_REF=${2:-} ;;
  --bucket) BUCKET=${2:-} ;;
  *) die "모르는 인자: $1" ;;
  esac
  shift 2 || die "값이 빠진 인자가 있다"
done
[[ -n "$PIPELINE_REF" && -n "$BUCKET" ]] || die "--pipeline-ref와 --bucket이 필요하다"
[[ $EUID -eq 0 ]] || die "root로 실행한다(sudo bash ...)"

log "1. 패키지와 사용자"
dnf -y -q install python3.12 python3.12-pip git awscli-2
id "$SVC" >/dev/null 2>&1 || useradd --system --home-dir "$STATE" --shell /sbin/nologin "$SVC"
install -d -m 0755 "$BASE" "$DICT"

log "2. signal-pipeline $PIPELINE_REF 설치"
[[ -x $BASE/uv/bin/pip ]] || python3.12 -m venv --clear $BASE/uv
$BASE/uv/bin/pip install -q "uv==$UV_VERSION"
[[ -d $APP/.git ]] || git clone --quiet "$PIPELINE_REPO" "$APP"
git -C "$APP" fetch --quiet --tags origin
# 브랜치면 원격의 최신 커밋, 아니면 태그
target=$(git -C "$APP" rev-parse --verify --quiet "refs/remotes/origin/$PIPELINE_REF^{commit}" ||
  git -C "$APP" rev-parse --verify --quiet "refs/tags/$PIPELINE_REF^{commit}") || die "없는 버전: $PIPELINE_REF"
git -C "$APP" -c advice.detachedHead=false checkout --quiet "$target"
(cd "$APP" && UV_PYTHON=/usr/bin/python3.12 UV_PYTHON_DOWNLOADS=never \
  $BASE/uv/bin/uv sync --locked --no-dev --group api --quiet)

log "3. 700선 파일(내용은 서버가 시작할 때 sha256으로 확인)"
aws s3 cp --only-show-errors "s3://$BUCKET/assets/dictionaries/700선_단어목록__v2024-10__f016314f3020.csv" "$DICT/terms.csv"
aws s3 cp --only-show-errors "s3://$BUCKET/assets/dictionaries/kiwi_등록단어_700선__v2024-10__884ded8884c6.txt" "$DICT/kiwi_dict.txt"
chmod 0644 "$DICT"/*

log "4. 서비스"
cat >$BASE/run-scoring <<EOF
#!/bin/bash
# 비밀값을 SSM에서 읽어 환경 변수로만 넘기고 서버를 실행한다
set -euo pipefail
get() { aws ssm get-parameter --name "\$1" --with-decryption --query Parameter.Value --output text; }
SIGNAL_API_PASSWORD=\$(get /signal/scoring/api_password)
AWS_BEARER_TOKEN_BEDROCK=\$(get /signal/llm/bedrock_api_key)
export SIGNAL_API_PASSWORD AWS_BEARER_TOKEN_BEDROCK
exec $APP/.venv/bin/python -m signal_pipeline.serving.new_doc_api --host 0.0.0.0 --port $PORT
EOF
chmod 0755 $BASE/run-scoring
cat >/etc/systemd/system/$SVC.service <<EOF
[Unit]
Description=signal new prospectus scoring API
After=network-online.target
Wants=network-online.target

[Service]
User=$SVC
StateDirectory=$SVC
Environment=HOME=$STATE
Environment=AWS_DEFAULT_REGION=$AWS_DEFAULT_REGION
Environment=PYTHONDONTWRITEBYTECODE=1
Environment=SIGNAL_API_TERMS=$DICT/terms.csv
Environment=SIGNAL_API_KIWI_DICT=$DICT/kiwi_dict.txt
Environment=SIGNAL_API_STATE_DIR=$STATE
Environment=SIGNAL_API_DAILY_USD=$DAILY_USD
Environment=SIGNAL_API_NO_LIMIT_DAYS=$NO_LIMIT_DAYS
ExecStart=$BASE/run-scoring
Restart=on-failure
RestartSec=10
OOMPolicy=continue
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --quiet $SVC
systemctl restart $SVC

for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; then
    log "12 완료: $PIPELINE_REF($(git -C "$APP" rev-parse --short HEAD)) 실행 중"
    exit 0
  fi
  sleep 2
done
journalctl -u $SVC --no-pager -n 30 >&2
die "서버가 60초 안에 응답하지 않는다"
