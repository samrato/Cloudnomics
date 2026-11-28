#!/usr/bin/env bash
# CLOUDNOMICS - Comprehensive AWS Emulator Compatibility & Lifecycle Audit
# All AWS calls are pinned to the local emulator endpoint.
# Lifecycle tests only delete resources successfully created by this run.

set -uo pipefail

ENDPOINT="https://127.0.0.1:9297"
EMU_DIR="$HOME/.aws/emulator/9297"
# Reports are saved in the same folder as this script (no new folders created).
# Override with: AUDIT_DIR=/some/path ./lifecycle-test.sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUDIT_DIR="${AUDIT_DIR:-$SCRIPT_DIR}"
ACCOUNT_ID="000000000000"
REGION="us-east-1"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
RUN_ID="$(date +%s)-$RANDOM"
REPORT="$AUDIT_DIR/comprehensive-audit-${TIMESTAMP}.txt"
CSV="$AUDIT_DIR/comprehensive-audit-${TIMESTAMP}.csv"
JSON="$AUDIT_DIR/comprehensive-audit-${TIMESTAMP}.json"
WORK_DIR="$(mktemp -d)"

# Unique resource names (no underscores: S3 bucket names forbid them).
SUFFIX="${TIMESTAMP//_/-}-$RANDOM"
TABLE="cn-audit-${SUFFIX}"
BUCKET="cn-audit-${SUFFIX}"
QUEUE="cn-audit-${SUFFIX}"
TOPIC="cn-audit-${SUFFIX}"
SECRET="cloudnomics/audit/${SUFFIX}"
REPO="cloudnomics-audit-${SUFFIX}"
ALARM="cn-audit-${SUFFIX}"
FUNCTION="cn-audit-${SUFFIX}"
ROLE="cn-audit-lambda-${SUFFIX}"
RULE="cn-audit-${SUFFIX}"

PASS=0; PARTIAL=0; NOT_IMPLEMENTED=0; UNSUPPORTED=0; ERROR=0; CLEANUP_FAILED=0; TOTAL=0
TABLE_CREATED=0; BUCKET_CREATED=0; QUEUE_URL=""; TOPIC_ARN=""; SECRET_CREATED=0
REPO_CREATED=0; ALARM_CREATED=0; FUNCTION_CREATED=0; ROLE_CREATED=0; RULE_CREATED=0
CLEANED=0

export AWS_SHARED_CREDENTIALS_FILE="$EMU_DIR/emulator_credentials"
export AWS_CONFIG_FILE="$EMU_DIR/config"
export AWS_CA_BUNDLE="$EMU_DIR/ca.pem"
export AWS_EC2_METADATA_DISABLED=true
export AWS_DISABLE_HOST_PREFIX_INJECTION=true
export AWS_REGION="$REGION"
export AWS_DEFAULT_REGION="$REGION"
export AWS_PAGER=""
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE

mkdir -p "$AUDIT_DIR"
: > "$REPORT"
echo '"service","category","status","detail"' > "$CSV"

log() { printf '%s\n' "$*" | tee -a "$REPORT"; }

# Store one machine-readable result row. CSV values are quoted safely.
record() {
  local service="$1" category="$2" status="$3" detail="$4"
  TOTAL=$((TOTAL + 1))
  case "$status" in
    PASS) PASS=$((PASS + 1));;
    PARTIAL) PARTIAL=$((PARTIAL + 1));;
    NOT_IMPLEMENTED) NOT_IMPLEMENTED=$((NOT_IMPLEMENTED + 1));;
    UNSUPPORTED) UNSUPPORTED=$((UNSUPPORTED + 1));;
    CLEANUP_FAILED) CLEANUP_FAILED=$((CLEANUP_FAILED + 1));;
    *) ERROR=$((ERROR + 1));;
  esac
  printf '"%s","%s","%s","%s"\n' "$service" "$category" "$status" "${detail//\"/\"\"}" >> "$CSV"
  log "[$status] $service - $detail"
}

# Use `timeout` when available (not present by default on macOS).
if command -v timeout >/dev/null 2>&1; then
  aws_call() { timeout 45s aws --no-cli-pager --endpoint-url="$ENDPOINT" "$@"; }
elif command -v gtimeout >/dev/null 2>&1; then
  aws_call() { gtimeout 45s aws --no-cli-pager --endpoint-url="$ENDPOINT" "$@"; }
else
  aws_call() { aws --no-cli-pager --endpoint-url="$ENDPOINT" "$@"; }
fi

classify_error() {
  local output="$1"
  if grep -Eqi 'NotImplemented|Not Implemented|not implemented|(HTTP|status|code)[^0-9]{0,4}501' <<<"$output"; then echo NOT_IMPLEMENTED
  elif grep -Eqi 'UnknownOperation|Unknown service|Invalid choice|InvalidAction|UnsupportedOperation' <<<"$output"; then echo UNSUPPORTED
  else echo ERROR; fi
}

probe() {
  local service="$1"; shift
  local output code status
  output=$(aws_call "$@" 2>&1); code=$?
  if [ "$code" -eq 0 ]; then status=PASS; else status=$(classify_error "$output"); fi
  record "$service" DISCOVERY "$status" "read-only API probe (exit=$code): $(head -c 180 <<<"$output" | tr '\n' ' ')"
  {
    echo; echo "### DISCOVERY: $service [$status]"; echo "$output"
  } >> "$REPORT"
}

lifecycle_result() {
  local service="$1" status="$2" detail="$3"
  record "$service" LIFECYCLE "$status" "$detail"
}

# Delete one resource; record a failure row if it does not succeed.
try_del() { # service label cmd...
  local svc="$1" label="$2" out; shift 2
  if out=$(aws_call "$@" 2>&1); then
    log "[PASS] $label deleted"
  else
    record "$svc" CLEANUP CLEANUP_FAILED "$label deletion failed: $(head -c 140 <<<"$out" | tr '\n' ' ')"
  fi
}

cleanup() {
  [ "$CLEANED" -eq 1 ] && return 0
  CLEANED=1
  log ""; log "CLEANUP"
  [ "$RULE_CREATED" -eq 1 ]     && try_del EventBridge "rule" events delete-rule --name "$RULE"
  [ "$FUNCTION_CREATED" -eq 1 ] && try_del Lambda "function" lambda delete-function --function-name "$FUNCTION"
  [ "$ROLE_CREATED" -eq 1 ]     && try_del IAM "role" iam delete-role --role-name "$ROLE"
  [ "$ALARM_CREATED" -eq 1 ]    && try_del CloudWatch "alarm" cloudwatch delete-alarms --alarm-names "$ALARM"
  [ "$REPO_CREATED" -eq 1 ]     && try_del ECR "repository" ecr delete-repository --repository-name "$REPO" --force
  [ "$SECRET_CREATED" -eq 1 ]   && try_del SecretsManager "secret" secretsmanager delete-secret --secret-id "$SECRET" --force-delete-without-recovery
  [ -n "$TOPIC_ARN" ]           && try_del SNS "topic" sns delete-topic --topic-arn "$TOPIC_ARN"
  [ -n "$QUEUE_URL" ]           && try_del SQS "queue" sqs delete-queue --queue-url "$QUEUE_URL"
  if [ "$BUCKET_CREATED" -eq 1 ]; then
    aws_call s3api delete-object --bucket "$BUCKET" --key audit-payload.txt >/dev/null 2>&1
    try_del S3 "bucket" s3api delete-bucket --bucket "$BUCKET"
  fi
  [ "$TABLE_CREATED" -eq 1 ]    && try_del DynamoDB "table" dynamodb delete-table --table-name "$TABLE"
  rm -rf "$WORK_DIR"
  return 0
}
# Safety net: runs cleanup even on Ctrl-C or an unexpected exit.
trap cleanup EXIT

log "CLOUDNOMICS emulator audit  run=$RUN_ID  endpoint=$ENDPOINT"
log "================ LIFECYCLE TESTS ================"

# ---------------- DynamoDB ----------------
out=$(aws_call dynamodb create-table --table-name "$TABLE" --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH --billing-mode PAY_PER_REQUEST 2>&1); rc=$?
if [ $rc -eq 0 ]; then
  TABLE_CREATED=1; lifecycle_result DynamoDB PASS 'create table'
  # A new table can be briefly unavailable (CREATING). Retry before calling it a failure.
  for attempt in 1 2 3 4 5 6; do
    out=$(aws_call dynamodb put-item --table-name "$TABLE" --item '{"id":{"S":"test-1"},"state":{"S":"OPEN"}}' 2>&1); rc=$?
    [ $rc -eq 0 ] && break
    grep -q 'ResourceNotFoundException' <<<"$out" || break
    sleep 2
  done
  if [ $rc -eq 0 ]; then
    val=$(aws_call dynamodb get-item --table-name "$TABLE" --key '{"id":{"S":"test-1"}}' --query 'Item.state.S' --output text 2>/dev/null)
    if [ "$val" = OPEN ]; then lifecycle_result DynamoDB PASS 'put/get item verified'; else lifecycle_result DynamoDB ERROR "get-item verification failed: $val"; fi
  else lifecycle_result DynamoDB "$(classify_error "$out")" "put-item failed: $(head -c 160 <<<"$out")"; fi
else lifecycle_result DynamoDB "$(classify_error "$out")" "create-table failed: $(head -c 160 <<<"$out")"; fi

# ---------------- S3 ----------------
printf 'CLOUDNOMICS payload %s\n' "$RUN_ID" > "$WORK_DIR/payload.txt"
out=$(aws_call s3api create-bucket --bucket "$BUCKET" 2>&1); rc=$?
if [ $rc -eq 0 ]; then
  BUCKET_CREATED=1; lifecycle_result S3 PASS 'create bucket'
  out=$(aws_call s3api put-object --bucket "$BUCKET" --key audit-payload.txt --body "$WORK_DIR/payload.txt" 2>&1); rc=$?
  if [ $rc -eq 0 ] && aws_call s3api get-object --bucket "$BUCKET" --key audit-payload.txt "$WORK_DIR/download.txt" >/dev/null 2>&1 && cmp -s "$WORK_DIR/payload.txt" "$WORK_DIR/download.txt"; then
    lifecycle_result S3 PASS 'upload/download payload verified'
  else
    lifecycle_result S3 ERROR 'object upload/download verification failed'
  fi
else lifecycle_result S3 "$(classify_error "$out")" "create-bucket failed: $(head -c 160 <<<"$out")"; fi

# ---------------- SQS ----------------
out=$(aws_call sqs create-queue --queue-name "$QUEUE" --query QueueUrl --output text 2>&1); rc=$?
if [ $rc -eq 0 ]; then
  QUEUE_URL=$(head -1 <<<"$out")
  if [ -n "$QUEUE_URL" ] && [ "$QUEUE_URL" != "None" ]; then
    lifecycle_result SQS PASS 'create queue'
    send=$(aws_call sqs send-message --queue-url "$QUEUE_URL" --message-body "cloudnomics-$RUN_ID" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then
      recv=$(aws_call sqs receive-message --queue-url "$QUEUE_URL" --wait-time-seconds 1 --max-number-of-messages 1 --output json 2>&1)
      if grep -q "cloudnomics-$RUN_ID" <<<"$recv"; then lifecycle_result SQS PASS 'send/receive message verified'; else lifecycle_result SQS PARTIAL 'send succeeded; receive verification did not find message'; fi
    else lifecycle_result SQS "$(classify_error "$send")" 'send-message failed'; fi
  else QUEUE_URL=""; lifecycle_result SQS PARTIAL 'create-queue returned no parsable QueueUrl'; fi
else lifecycle_result SQS "$(classify_error "$out")" "create-queue failed: $(head -c 160 <<<"$out")"; fi

# ---------------- SNS ----------------
out=$(aws_call sns create-topic --name "$TOPIC" --query TopicArn --output text 2>&1); rc=$?
if [ $rc -eq 0 ]; then
  TOPIC_ARN=$(head -1 <<<"$out")
  if [ -n "$TOPIC_ARN" ] && [ "$TOPIC_ARN" != "None" ]; then
    lifecycle_result SNS PASS 'create topic'
    pub=$(aws_call sns publish --topic-arn "$TOPIC_ARN" --message "cloudnomics-$RUN_ID" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then lifecycle_result SNS PASS 'publish message accepted'; else lifecycle_result SNS "$(classify_error "$pub")" 'publish failed'; fi
  else TOPIC_ARN=""; lifecycle_result SNS PARTIAL 'create-topic returned no parsable TopicArn'; fi
else lifecycle_result SNS "$(classify_error "$out")" "create-topic failed: $(head -c 160 <<<"$out")"; fi

# ---------------- Secrets Manager ----------------
out=$(aws_call secretsmanager create-secret --name "$SECRET" --secret-string "cloudnomics-$RUN_ID" 2>&1); rc=$?
if [ $rc -eq 0 ]; then
  SECRET_CREATED=1; lifecycle_result SecretsManager PASS 'create secret'
  val=$(aws_call secretsmanager get-secret-value --secret-id "$SECRET" --query SecretString --output text 2>/dev/null)
  if [ "$val" = "cloudnomics-$RUN_ID" ]; then lifecycle_result SecretsManager PASS 'retrieve secret verified'; else lifecycle_result SecretsManager ERROR 'secret retrieval mismatch'; fi
else lifecycle_result SecretsManager "$(classify_error "$out")" "create-secret failed: $(head -c 160 <<<"$out")"; fi

# ---------------- ECR ----------------
out=$(aws_call ecr create-repository --repository-name "$REPO" 2>&1); rc=$?
if [ $rc -eq 0 ]; then
  REPO_CREATED=1; lifecycle_result ECR PASS 'create repository'
  if aws_call ecr describe-repositories --repository-names "$REPO" >/dev/null 2>&1; then lifecycle_result ECR PASS 'describe repository'; else lifecycle_result ECR PARTIAL 'repository created but describe failed'; fi
else lifecycle_result ECR "$(classify_error "$out")" "create-repository failed: $(head -c 160 <<<"$out")"; fi

# ---------------- CloudWatch metric + alarm ----------------
out=$(aws_call cloudwatch put-metric-data --namespace CLOUDNOMICS/Audit --metric-name LifecycleProbe --value 1 --unit Count 2>&1); rc=$?
if [ $rc -eq 0 ]; then lifecycle_result CloudWatch PASS 'publish custom metric'; else lifecycle_result CloudWatch "$(classify_error "$out")" 'put-metric-data failed'; fi
out=$(aws_call cloudwatch put-metric-alarm --alarm-name "$ALARM" --namespace CLOUDNOMICS/Audit --metric-name LifecycleProbe --statistic Sum --period 60 --evaluation-periods 1 --threshold 0 --comparison-operator GreaterThanThreshold 2>&1); rc=$?
if [ $rc -eq 0 ]; then ALARM_CREATED=1; lifecycle_result CloudWatch PASS 'create metric alarm'; else lifecycle_result CloudWatch "$(classify_error "$out")" "put-metric-alarm failed: $(head -c 160 <<<"$out")"; fi

# ---------------- Lambda (IAM role + deploy + invoke) ----------------
if command -v python3 >/dev/null 2>&1 && command -v zip >/dev/null 2>&1; then
  cat > "$WORK_DIR/lambda_function.py" <<'PY'
import json
def handler(event, context):
    return {'statusCode': 200, 'body': json.dumps({'ok': True, 'service': 'CLOUDNOMICS', 'echo': event.get('probe')})}
PY
  (cd "$WORK_DIR" && zip -q function.zip lambda_function.py)
  TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
  out=$(aws_call iam create-role --role-name "$ROLE" --assume-role-policy-document "$TRUST" --query Role.Arn --output text 2>&1); rc=$?
  if [ $rc -eq 0 ]; then
    ROLE_CREATED=1
    ARN=$(head -1 <<<"$out")
    out=$(aws_call lambda create-function --function-name "$FUNCTION" --runtime python3.12 --handler lambda_function.handler --role "$ARN" --zip-file "fileb://$WORK_DIR/function.zip" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then
      FUNCTION_CREATED=1; lifecycle_result Lambda PASS 'create function'
      sleep 2
      invoke=$(aws_call lambda invoke --function-name "$FUNCTION" --cli-binary-format raw-in-base64-out --payload '{"probe":"lifecycle"}' "$WORK_DIR/lambda-response.json" 2>&1); rc=$?
      if [ $rc -eq 0 ] && grep -Eq '"statusCode": ?200' "$WORK_DIR/lambda-response.json" && grep -q 'CLOUDNOMICS' "$WORK_DIR/lambda-response.json"; then
        lifecycle_result Lambda PASS 'invoke and response verified'
      else
        lifecycle_result Lambda PARTIAL "function created; invoke verification failed: $(head -c 140 <<<"$invoke" | tr '\n' ' ')"
      fi
    else lifecycle_result Lambda "$(classify_error "$out")" "create-function failed: $(head -c 160 <<<"$out")"; fi
  else lifecycle_result Lambda "$(classify_error "$out")" "execution-role creation failed: $(head -c 160 <<<"$out")"; fi
else lifecycle_result Lambda UNSUPPORTED 'python3 and zip are required to build the test package'; fi

# ---------------- EventBridge ----------------
out=$(aws_call events put-rule --name "$RULE" --event-pattern '{"source":["cloudnomics.audit"]}' --state ENABLED 2>&1); rc=$?
if [ $rc -eq 0 ]; then
  RULE_CREATED=1; lifecycle_result EventBridge PASS 'create event rule'
  if aws_call events describe-rule --name "$RULE" >/dev/null 2>&1; then lifecycle_result EventBridge PASS 'describe event rule'; else lifecycle_result EventBridge PARTIAL 'rule created but describe failed'; fi
else lifecycle_result EventBridge "$(classify_error "$out")" "put-rule failed: $(head -c 160 <<<"$out")"; fi

# ---------------- DISCOVERY PROBES ----------------
log ''; log '================ READ-ONLY DISCOVERY PROBES ================'

# Date range for Cost Explorer (GNU date first, BSD/macOS fallback).
CE_END="$(date +%F)"
CE_START="$(date -d '7 days ago' +%F 2>/dev/null || date -v-7d +%F)"

probe CloudFormation cloudformation list-stacks
probe SystemsManager ssm describe-parameters
probe AWSConfig configservice describe-configuration-recorders
probe CodePipeline codepipeline list-pipelines
probe CodeBuild codebuild list-projects
probe CodeDeploy deploy list-applications
probe ECS ecs list-clusters
probe EKS eks list-clusters
probe EC2 ec2 describe-vpcs
probe ALB elbv2 describe-load-balancers
probe Route53 route53 list-hosted-zones
probe CloudFront cloudfront list-distributions
probe IAM iam list-roles
probe KMS kms list-keys
probe GuardDuty guardduty list-detectors
probe XRay xray get-groups
probe CloudTrail cloudtrail describe-trails
probe StepFunctions stepfunctions list-state-machines
probe RDS rds describe-db-instances
probe Budgets budgets describe-budgets --account-id "$ACCOUNT_ID"
probe CostExplorer ce get-cost-and-usage --time-period "Start=$CE_START,End=$CE_END" --granularity DAILY --metrics UnblendedCost
probe Bedrock bedrock list-foundation-models
probe APIGatewayV2 apigatewayv2 get-apis

log ''; log 'Audit phases complete. Cleanup will now run.'

# ---------------- CLEANUP, THEN SUMMARY ----------------
cleanup

# Cleanup may have added rows, so totals are read after it finishes.
log ''
log '================ SUMMARY ================'
log "Total checks:     $TOTAL"
log "PASS:             $PASS"
log "PARTIAL:          $PARTIAL"
log "NOT_IMPLEMENTED:  $NOT_IMPLEMENTED"
log "UNSUPPORTED:      $UNSUPPORTED"
log "ERROR:            $ERROR"
log "CLEANUP_FAILED:   $CLEANUP_FAILED"

printf '{\n  "run_id": "%s",\n  "timestamp": "%s",\n  "endpoint": "%s",\n  "total": %d,\n  "pass": %d,\n  "partial": %d,\n  "not_implemented": %d,\n  "unsupported": %d,\n  "error": %d,\n  "cleanup_failed": %d,\n  "report": "%s",\n  "csv": "%s"\n}\n' \
  "$RUN_ID" "$TIMESTAMP" "$ENDPOINT" "$TOTAL" "$PASS" "$PARTIAL" "$NOT_IMPLEMENTED" "$UNSUPPORTED" "$ERROR" "$CLEANUP_FAILED" "$REPORT" "$CSV" > "$JSON"

log ''
log "Report: $REPORT"
log "CSV:    $CSV"
log "JSON:   $JSON"

# Non-zero exit if cleanup left anything behind.
[ "$CLEANUP_FAILED" -eq 0 ]