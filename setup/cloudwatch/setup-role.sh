#!/bin/sh
#
# Sets up the IAM roles the platform's Amazon CloudWatch integration needs, in the AWS
# account this runs in, as one CloudFormation stack (monitor-cloudwatch-role.yaml).
#
# Run it once per AWS account, in AWS CloudShell:
#
#   curl -fsSL https://raw.githubusercontent.com/cipherops-io/rtifact-alert-rules/main/setup/cloudwatch/setup-role.sh \
#     | sh -s -- <platform_role_arn> <external_id> [name_prefix]
#
# Arguments:
#   platform_role_arn  The platform's IAM role ARN, given at onboarding.
#   external_id        The External ID, given at onboarding.
#   name_prefix        Optional, default "monitor". Every alarm and EventBridge item the
#                      platform creates is named <name_prefix>-..., for example tcpl-obs
#                      gives tcpl-obs-rds-cpu-above-90. The role allows only those names.
#
# At the end it prints what to enter in the platform's Amazon CloudWatch connection.
# The roles work in every Region, so run it once per account. For many accounts, deploy
# the same template as the StackSet monitor-cloudwatch instead (see the setup guide).
# Running it again is safe.

set -eu

# The script itself arrives on stdin, so nothing may wait on a pager or prompt.
export AWS_PAGER=""

TEMPLATE_URL="https://raw.githubusercontent.com/cipherops-io/rtifact-alert-rules/main/setup/cloudwatch/monitor-cloudwatch-role.yaml"
STACK_NAME="monitor-cloudwatch"
ROLE_NAME="MonitorCloudWatchRole"
INVOKE_ROLE_NAME="MonitorEventBridgeInvokeRole"
DEFAULT_NAME_PREFIX="monitor"


# ===========================================================================
# Main flow
# ===========================================================================

main() {
  read_arguments "$@"       # 1. Check the values given.
  find_account_and_region   # 2. Find where this runs.
  check_existing_setup      # 3. Decide: create, update, or keep what is there.
  deploy_stack              # 4. Create or update the stack.
  print_done                # 5. Show what to enter in the platform.
}


# ===========================================================================
# Step 1: check the values given
# ===========================================================================

read_arguments() {
  if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "Usage:   sh setup-role.sh <platform_role_arn> <external_id> [name_prefix]"
    echo "Example: sh setup-role.sh arn:aws:iam::111122223333:role/platform-role 65f0a1b2c3d4e5f6a7b8c9d0 tcpl-obs"
    echo "The platform gives you the first two values at onboarding."
    echo "name_prefix is optional (default $DEFAULT_NAME_PREFIX)."
    exit 1
  fi

  PLATFORM_ROLE_ARN="$1"
  EXTERNAL_ID="$2"
  # Empty when not given: a new stack then uses the default, an existing one keeps its own.
  NAME_PREFIX="${3:-}"
  NAME_PREFIX="${NAME_PREFIX%-}"

  case "$PLATFORM_ROLE_ARN" in
    arn:aws*:iam::[0-9]*:role/?*) ;;
    *) fail "\"$PLATFORM_ROLE_ARN\" is not an IAM role ARN." \
            "Use the platform role ARN the platform gave you," \
            "for example arn:aws:iam::111122223333:role/platform-role." ;;
  esac

  if [ "${#EXTERNAL_ID}" -lt 2 ] || [ "${#EXTERNAL_ID}" -gt 1224 ] ||
    ! printf '%s\n' "$EXTERNAL_ID" | grep -Eq '^[A-Za-z0-9_+=,.@:/-]+$'; then
    fail "\"$EXTERNAL_ID\" is not a valid External ID." \
         "Use the External ID the platform gave you."
  fi

  if [ -n "$NAME_PREFIX" ] &&
    ! printf '%s\n' "$NAME_PREFIX" | grep -Eq '^[a-z][a-z0-9-]{0,18}[a-z0-9]$'; then
    fail "\"$NAME_PREFIX\" is not a valid name prefix." \
         "Use 2-20 lowercase letters, digits or hyphens, starting with a letter," \
         "for example tcpl-obs."
  fi
}


# ===========================================================================
# Step 2: find where this runs
# ===========================================================================

find_account_and_region() {
  REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
  if [ -z "$REGION" ]; then
    REGION="$(aws configure get region 2>/dev/null || true)"
  fi
  [ -n "$REGION" ] ||
    fail "Could not tell which AWS Region this runs in. Open CloudShell from the AWS Console."

  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" ||
    fail "The AWS CLI is not signed in. Run this in AWS CloudShell."
}


# ===========================================================================
# Step 3: decide whether to create, update, or keep what is there
# ===========================================================================

check_existing_setup() {
  STATUS="$(stack_value 'Stacks[0].StackStatus' 2>/dev/null || true)"

  case "$STATUS" in
    "") ;;
    ROLLBACK_COMPLETE)
      # A first attempt that failed leaves an empty stack that cannot be updated.
      echo "Removing stack $STACK_NAME left by an earlier failed attempt..."
      aws cloudformation delete-stack --region "$REGION" --stack-name "$STACK_NAME"
      aws cloudformation wait stack-delete-complete --region "$REGION" --stack-name "$STACK_NAME"
      STATUS="" ;;
    *_IN_PROGRESS)
      fail "Stack $STACK_NAME is busy ($STATUS). Wait until it finishes, then run this again." ;;
    *_FAILED)
      fail "Stack $STACK_NAME is in state $STATUS." \
           "Fix or delete it in the CloudFormation console, then run this again." ;;
  esac

  if [ -n "$STATUS" ]; then
    prepare_stack_update            # 3a. This script ran here before.
  elif role_exists "$ROLE_NAME"; then
    check_roles_made_elsewhere      # 3b. The role was made another way. Ends the script.
  else
    prepare_new_stack               # 3c. Nothing yet.
  fi
}

# 3a. A stack from an earlier run: it is updated. It keeps its name prefix and its choice
# about MonitorEventBridgeInvokeRole; the External ID becomes the one given now.
prepare_stack_update() {
  OLD_EXTERNAL_ID="$(stack_parameter ExternalId)"
  if [ "$OLD_EXTERNAL_ID" != "$EXTERNAL_ID" ]; then
    echo "The role's External ID changes from $OLD_EXTERNAL_ID to $EXTERNAL_ID."
  fi

  CREATE_INVOKE_ROLE="$(stack_parameter CreateInvokeRole)"

  # Stacks from before the name prefix existed have none: they use the default.
  OLD_NAME_PREFIX="$(stack_parameter NamePrefix)"
  case "$OLD_NAME_PREFIX" in
    "" | None) OLD_NAME_PREFIX="$DEFAULT_NAME_PREFIX" ;;
  esac
  NAME_PREFIX="${NAME_PREFIX:-$OLD_NAME_PREFIX}"

  # The platform's alarms are named <old prefix>-*. Under a new prefix it could neither see
  # nor delete them, and they would keep running and costing money.
  if [ "$NAME_PREFIX" != "$OLD_NAME_PREFIX" ]; then
    fail "This account is set up with the name prefix \"$OLD_NAME_PREFIX\"." \
         "To change it to \"$NAME_PREFIX\":" \
         "remove this account's connections in the platform (that deletes the alarms it created)," \
         "delete the stack (aws cloudformation delete-stack --region $REGION --stack-name $STACK_NAME)," \
         "then run this again. To keep it, leave the name prefix out."
  fi

  echo "Updating stack $STACK_NAME in $REGION (account $ACCOUNT_ID)..."
}

# 3b. MonitorCloudWatchRole exists, but no stack of this script in this Region made it: a
# StackSet did, this script in another Region, or someone by hand. IAM is global, so the
# role already serves every Region if it trusts the platform and allows the name prefix.
# Nothing is changed.
check_roles_made_elsewhere() {
  TRUST="$(aws iam get-role --role-name "$ROLE_NAME" \
    --query Role.AssumeRolePolicyDocument --output json)"

  if ! contains "$TRUST" "\"$PLATFORM_ROLE_ARN\"" || ! contains "$TRUST" "\"$EXTERNAL_ID\""; then
    fail "IAM role $ROLE_NAME already exists in account $ACCOUNT_ID, but its trust policy" \
         "does not allow $PLATFORM_ROLE_ARN with External ID $EXTERNAL_ID." \
         "If a stack in another Region created it, run this command in that Region." \
         "If a StackSet created it, update the StackSet's parameters." \
         "If it was created by hand, delete it and run this again."
  fi

  contains "$TRUST" '"sts:TagSession"' ||
    fail "IAM role $ROLE_NAME in account $ACCOUNT_ID was created by an older setup," \
         "whose trust policy lacks sts:TagSession, which the platform needs." \
         "Run this command again in the Region where you ran it before, to update it." \
         "If a StackSet created it, update the StackSet with the latest template."

  NAME_PREFIX="${NAME_PREFIX:-$DEFAULT_NAME_PREFIX}"

  role_allows_prefix "$ROLE_NAME" "alarm:" ||
    fail "IAM role $ROLE_NAME in account $ACCOUNT_ID was not created by this script" \
         "and does not allow names starting with \"$NAME_PREFIX-\"." \
         "Run this with the name prefix it was set up with, or delete the role and run this again."

  if role_exists "$INVOKE_ROLE_NAME"; then
    role_allows_prefix "$INVOKE_ROLE_NAME" "api-destination/" ||
      fail "IAM role $INVOKE_ROLE_NAME in account $ACCOUNT_ID does not allow names starting" \
           "with \"$NAME_PREFIX-\", so alarm events would not be delivered." \
           "Run this with the name prefix it was set up with, or delete the role and run this again."
  fi

  echo "$ROLE_NAME already exists in account $ACCOUNT_ID and trusts the platform; nothing to change."
  print_done
  exit 0
}

# 3c. Nothing yet: a new stack creates both roles. MonitorEventBridgeInvokeRole is kept if
# it already exists, for example from an earlier setup.
prepare_new_stack() {
  NAME_PREFIX="${NAME_PREFIX:-$DEFAULT_NAME_PREFIX}"
  CREATE_INVOKE_ROLE=true

  if role_exists "$INVOKE_ROLE_NAME"; then
    # It delivers alarm events only to API destinations named <prefix>-*, so it must allow
    # this prefix, or deliveries fail without any error in the platform.
    role_allows_prefix "$INVOKE_ROLE_NAME" "api-destination/" ||
      fail "IAM role $INVOKE_ROLE_NAME already exists in this account but does not allow" \
           "names starting with \"$NAME_PREFIX-\"." \
           "Run this with the name prefix it was set up with, or delete the role and run this again."
    CREATE_INVOKE_ROLE=false
    echo "$INVOKE_ROLE_NAME already exists in this account; keeping it."
  fi

  echo "Creating stack $STACK_NAME in $REGION (account $ACCOUNT_ID)..."
}


# ===========================================================================
# Step 4: create or update the stack
# ===========================================================================

deploy_stack() {
  TEMPLATE_FILE="${TMPDIR:-/tmp}/monitor-cloudwatch-$$.yaml"
  trap 'rm -f "$TEMPLATE_FILE"' EXIT

  curl -fsSL "$TEMPLATE_URL" -o "$TEMPLATE_FILE" ||
    fail "Could not download the CloudFormation template from $TEMPLATE_URL."

  if ! aws cloudformation deploy \
      --region "$REGION" \
      --stack-name "$STACK_NAME" \
      --template-file "$TEMPLATE_FILE" \
      --capabilities CAPABILITY_NAMED_IAM \
      --no-fail-on-empty-changeset \
      --parameter-overrides \
        "PlatformRoleArn=$PLATFORM_ROLE_ARN" \
        "ExternalId=$EXTERNAL_ID" \
        "NamePrefix=$NAME_PREFIX" \
        "RoleRegion=$REGION" \
        "CreateInvokeRole=$CREATE_INVOKE_ROLE"; then
    echo "" >&2
    echo "Why it failed:" >&2
    aws cloudformation describe-stack-events --region "$REGION" --stack-name "$STACK_NAME" \
      --query "StackEvents[?contains(ResourceStatus, 'FAILED')].[LogicalResourceId, ResourceStatusReason]" \
      --output text 2>/dev/null | head -5 >&2 || true
    fail "The stack was not deployed. Fix the cause above, then run the same command again."
  fi
}


# ===========================================================================
# Step 5: show what to enter in the platform
# ===========================================================================

print_done() {
  PREFIX_NOTE=""
  if [ "$NAME_PREFIX" = "$DEFAULT_NAME_PREFIX" ]; then
    PREFIX_NOTE=" (the default: you may leave it empty)"
  fi

  cat <<EOF

==================================================================
 Done. In the platform, create an Amazon CloudWatch connection
 with the method "Assume Role (single account)" and enter:

   AWS Account ID:  $ACCOUNT_ID
   AWS Region:      a Region with resources to monitor, e.g. $REGION
   Name prefix:     $NAME_PREFIX$PREFIX_NOTE

 The role works in every Region: add one connection for each
 Region of this account that you want to monitor.
==================================================================
EOF

  PLATFORM_ACCOUNT_ID="$(echo "$PLATFORM_ROLE_ARN" | cut -d: -f5)"
  if [ "$PLATFORM_ACCOUNT_ID" != "$ACCOUNT_ID" ]; then
    cat <<EOF

 The platform runs in another AWS account ($PLATFORM_ACCOUNT_ID). Its role
 must be allowed to assume $ROLE_NAME in this account (setup guide:
 "If the platform runs in another AWS account").
EOF
  fi
}


# ===========================================================================
# Helpers
# ===========================================================================

# Prints an error and stops. The arguments are joined with spaces.
fail() {
  echo "" >&2
  echo "ERROR: $*" >&2
  exit 1
}

# contains TEXT PART: whether TEXT contains PART.
contains() {
  case "$1" in
    *"$2"*) return 0 ;;
  esac
  return 1
}

# role_exists ROLE: whether the IAM role exists in this account.
role_exists() {
  aws iam get-role --role-name "$1" >/dev/null 2>&1
}

# role_allows_prefix ROLE TYPE: whether one of ROLE's inline policies allows names starting
# with NAME_PREFIX. TYPE "alarm:" looks for alarm:<prefix>-*, and TYPE "api-destination/"
# for api-destination/<prefix>-*.
role_allows_prefix() {
  POLICY_NAMES="$(aws iam list-role-policies --role-name "$1" \
    --query PolicyNames --output text 2>/dev/null || true)"

  for POLICY_NAME in $POLICY_NAMES; do
    POLICY="$(aws iam get-role-policy --role-name "$1" --policy-name "$POLICY_NAME" \
      --output json 2>/dev/null || true)"
    contains "$POLICY" "$2$NAME_PREFIX-*\"" && return 0
  done
  return 1
}

# stack_value QUERY: one value of the stack, such as its status.
stack_value() {
  aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK_NAME" \
    --query "$1" --output text
}

# stack_parameter NAME: the value the stack was deployed with for parameter NAME.
stack_parameter() {
  stack_value "Stacks[0].Parameters[?ParameterKey=='$1'].ParameterValue"
}


# Runs only once the whole script has arrived, so a cut-off download does nothing.
main "$@"
