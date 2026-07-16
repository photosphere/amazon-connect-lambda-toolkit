#!/usr/bin/env bash
#
# Idempotent deployment of the chat Lambdas using the AWS CLI.
# Re-running this script updates existing resources instead of failing.
#
# Deploys two functions that share one DynamoDB table and IAM role:
#   - writer: stores the latest CUSTOMER message per session (process_message_function.py)
#   - reader: fetches the stored CUSTOMER message by contactId (get_message_function.py)
#
# Requirements: awscli v2, zip, and configured AWS credentials.
#
# Usage:
#   ./deploy.sh
#
# The script interactively prompts for the AWS region and the Amazon Connect
# instance ARN. Values can be pre-supplied via environment variables to skip
# the prompts (useful for CI):
#   AWS_REGION             AWS region to deploy into
#   CONNECT_INSTANCE_ARN   arn:aws:connect:<region>:<account>:instance/<id>
#
# Optional environment overrides:
#   WRITER_NAME      (default: ChatLatestMessageProcessor)
#   READER_NAME      (default: ChatMessageReader)
#   TABLE_NAME       (default: ChatSessionLatestMessage)
#   ROLE_NAME        (default: ChatLatestMessageProcessorRole)
#   TTL_DAYS         (default: 30)
#   RUNTIME          (default: python3.12)

set -euo pipefail

WRITER_NAME="${WRITER_NAME:-ChatLatestMessageProcessor}"
READER_NAME="${READER_NAME:-ChatMessageReader}"
TABLE_NAME="${TABLE_NAME:-ChatSessionLatestMessage}"
ROLE_NAME="${ROLE_NAME:-ChatLatestMessageProcessorRole}"
TTL_DAYS="${TTL_DAYS:-30}"
RUNTIME="${RUNTIME:-python3.12}"

########################################
# 0. Interactive inputs (region + Connect instance ARN)
########################################

# AWS region: prompt with a sensible default, unless provided via env.
if [ -z "${AWS_REGION:-}" ]; then
  DEFAULT_REGION="$(aws configure get region 2>/dev/null || echo us-east-1)"
  read -r -p "AWS region [$DEFAULT_REGION]: " INPUT_REGION
  AWS_REGION="${INPUT_REGION:-$DEFAULT_REGION}"
fi

# Amazon Connect instance ARN: required. Prompt until a valid-looking ARN is given.
if [ -z "${CONNECT_INSTANCE_ARN:-}" ]; then
  read -r -p "Amazon Connect instance ARN: " CONNECT_INSTANCE_ARN
fi
while [[ "$CONNECT_INSTANCE_ARN" != arn:aws:connect:*:*:instance/* ]]; do
  echo "  Expected format: arn:aws:connect:<region>:<account>:instance/<instance-id>"
  read -r -p "Amazon Connect instance ARN: " CONNECT_INSTANCE_ARN
done

# The Connect APIs take the bare instance id (the part after 'instance/').
CONNECT_INSTANCE_ID="${CONNECT_INSTANCE_ARN##*/}"

echo "----------------------------------------"
echo "Region:        $AWS_REGION"
echo "Writer:        $WRITER_NAME  (process_message_function.py)"
echo "Reader:        $READER_NAME  (get_message_function.py)"
echo "Table:         $TABLE_NAME"
echo "Role:          $ROLE_NAME"
echo "Connect ARN:   $CONNECT_INSTANCE_ARN"
echo "----------------------------------------"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE_NAME}"

########################################
# 1. DynamoDB table (create if missing)
########################################
if aws dynamodb describe-table --table-name "$TABLE_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
  echo "Table '$TABLE_NAME' already exists."
else
  echo "Creating table '$TABLE_NAME'..."
  aws dynamodb create-table \
    --table-name "$TABLE_NAME" \
    --attribute-definitions AttributeName=contactId,AttributeType=S \
    --key-schema AttributeName=contactId,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST \
    --region "$AWS_REGION" >/dev/null
  echo "Waiting for table to become active..."
  aws dynamodb wait table-exists --table-name "$TABLE_NAME" --region "$AWS_REGION"
fi

# Enable TTL (idempotent: skip if already enabled on the right attribute).
TTL_STATUS="$(aws dynamodb describe-time-to-live \
  --table-name "$TABLE_NAME" --region "$AWS_REGION" \
  --query 'TimeToLiveDescription.TimeToLiveStatus' --output text 2>/dev/null || echo NONE)"
if [ "$TTL_STATUS" = "ENABLED" ] || [ "$TTL_STATUS" = "ENABLING" ]; then
  echo "TTL already enabled."
else
  echo "Enabling TTL on attribute 'expiresAt'..."
  aws dynamodb update-time-to-live \
    --table-name "$TABLE_NAME" \
    --time-to-live-specification "Enabled=true,AttributeName=expiresAt" \
    --region "$AWS_REGION" >/dev/null
fi

########################################
# 2. IAM role (create if missing)
########################################
if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  echo "Role '$ROLE_NAME' already exists."
else
  echo "Creating role '$ROLE_NAME'..."
  aws iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document '{
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Principal": {"Service": "lambda.amazonaws.com"},
        "Action": "sts:AssumeRole"
      }]
    }' >/dev/null

  echo "Attaching basic execution policy..."
  aws iam attach-role-policy \
    --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole >/dev/null

  echo "Waiting for role to propagate..."
  sleep 10
fi

# Inline policy granting access to the specific table (idempotent: put-role-policy overwrites).
echo "Applying DynamoDB access policy..."
aws iam put-role-policy \
  --role-name "$ROLE_NAME" \
  --policy-name "ChatTableAccess" \
  --policy-document "{
    \"Version\": \"2012-10-17\",
    \"Statement\": [{
      \"Effect\": \"Allow\",
      \"Action\": [
        \"dynamodb:PutItem\",
        \"dynamodb:GetItem\",
        \"dynamodb:UpdateItem\",
        \"dynamodb:DeleteItem\",
        \"dynamodb:Query\"
      ],
      \"Resource\": \"arn:aws:dynamodb:${AWS_REGION}:${ACCOUNT_ID}:table/${TABLE_NAME}\"
    }]
  }" >/dev/null

########################################
# 3. Deploy a Lambda function (create or update)
#    Args: <function_name> <source_file.py>
########################################
deploy_function() {
  local function_name="$1"
  local source_file="$2"
  local handler="${source_file%.py}.handler"
  local zip_file="${source_file%.py}.zip"

  echo "----------------------------------------"
  echo "Packaging $source_file -> $zip_file"
  rm -f "$zip_file"
  zip -q "$zip_file" "$source_file"

  if aws lambda get-function --function-name "$function_name" --region "$AWS_REGION" >/dev/null 2>&1; then
    echo "Updating existing function '$function_name' code..."
    aws lambda update-function-code \
      --function-name "$function_name" \
      --zip-file "fileb://$zip_file" \
      --region "$AWS_REGION" >/dev/null

    aws lambda wait function-updated \
      --function-name "$function_name" --region "$AWS_REGION"

    echo "Updating function '$function_name' configuration..."
    aws lambda update-function-configuration \
      --function-name "$function_name" \
      --runtime "$RUNTIME" \
      --handler "$handler" \
      --role "$ROLE_ARN" \
      --timeout 30 \
      --memory-size 128 \
      --environment "Variables={TABLE_NAME=$TABLE_NAME,TTL_DAYS=$TTL_DAYS}" \
      --region "$AWS_REGION" >/dev/null
  else
    echo "Creating function '$function_name'..."
    aws lambda create-function \
      --function-name "$function_name" \
      --runtime "$RUNTIME" \
      --handler "$handler" \
      --role "$ROLE_ARN" \
      --timeout 30 \
      --memory-size 128 \
      --zip-file "fileb://$zip_file" \
      --environment "Variables={TABLE_NAME=$TABLE_NAME,TTL_DAYS=$TTL_DAYS}" \
      --region "$AWS_REGION" >/dev/null
  fi

  aws lambda wait function-active-v2 \
    --function-name "$function_name" --region "$AWS_REGION"

  rm -f "$zip_file"
  echo "Deployed: arn:aws:lambda:${AWS_REGION}:${ACCOUNT_ID}:function:${function_name}"
}

########################################
# 4a. Make a Lambda usable in the "Invoke AWS Lambda function" flow block.
#     Args: <function_name>
########################################
associate_lambda() {
  local function_name="$1"
  local function_arn="arn:aws:lambda:${AWS_REGION}:${ACCOUNT_ID}:function:${function_name}"

  # Idempotent: skip if the function is already associated with the instance.
  if aws connect list-lambda-functions \
      --instance-id "$CONNECT_INSTANCE_ID" \
      --region "$AWS_REGION" \
      --query 'LambdaFunctions' --output text 2>/dev/null | grep -q "$function_arn"; then
    echo "Function '$function_name' already available in the Invoke Lambda block."
  else
    echo "Associating '$function_name' for the Invoke Lambda block..."
    # This also grants the Connect instance permission to invoke the Lambda.
    aws connect associate-lambda-function \
      --instance-id "$CONNECT_INSTANCE_ID" \
      --function-arn "$function_arn" \
      --region "$AWS_REGION" >/dev/null
    echo "Associated: $function_arn"
  fi
}

########################################
# 4b. Register a Lambda as a MESSAGE_PROCESSOR integration so it can be
#     selected in the "Set recording, analytics and processing behavior"
#     block's message processor. associate-lambda-function is NOT enough for
#     that block; it requires a MESSAGE_PROCESSOR integration association.
#     Args: <function_name>
########################################
register_message_processor() {
  local function_name="$1"
  local function_arn="arn:aws:lambda:${AWS_REGION}:${ACCOUNT_ID}:function:${function_name}"

  # Idempotent: skip if an integration for this ARN already exists.
  if aws connect list-integration-associations \
      --instance-id "$CONNECT_INSTANCE_ID" \
      --integration-type MESSAGE_PROCESSOR \
      --region "$AWS_REGION" \
      --query 'IntegrationAssociationSummaryList[].IntegrationArn' \
      --output text 2>/dev/null | grep -q "$function_arn"; then
    echo "Function '$function_name' already registered as a message processor."
  else
    echo "Registering '$function_name' as a MESSAGE_PROCESSOR integration..."
    aws connect create-integration-association \
      --instance-id "$CONNECT_INSTANCE_ID" \
      --integration-type MESSAGE_PROCESSOR \
      --integration-arn "$function_arn" \
      --region "$AWS_REGION" >/dev/null

    # The message processor block invokes the Lambda directly, so grant Connect
    # permission to invoke it (integration association does not add this).
    aws lambda add-permission \
      --function-name "$function_name" \
      --statement-id "AmazonConnectMessageProcessor" \
      --action "lambda:InvokeFunction" \
      --principal "connect.amazonaws.com" \
      --source-arn "$CONNECT_INSTANCE_ARN" \
      --region "$AWS_REGION" >/dev/null 2>&1 || true

    echo "Registered message processor: $function_arn"
  fi
}

########################################
# 5. Deploy both functions and wire them into the Connect instance
########################################
deploy_function "$WRITER_NAME" "process_message_function.py"
deploy_function "$READER_NAME" "get_message_function.py"

echo "----------------------------------------"
# Writer processes each chat message -> message processor block.
register_message_processor "$WRITER_NAME"
# Reader is called from the flow to fetch the stored message -> Invoke Lambda block.
associate_lambda "$READER_NAME"

echo "----------------------------------------"
echo "Deployment complete."
echo "  '$WRITER_NAME' -> Set recording, analytics and processing behavior (message processor)"
echo "  '$READER_NAME' -> Invoke AWS Lambda function block (\$.External.LastMessageContent)"
