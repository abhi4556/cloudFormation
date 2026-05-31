#!/bin/bash
# deploy.sh
# Usage:
#   ./deploy.sh          → deploy with Hibernate=false (normal)
#   ./deploy.sh true     → deploy with Hibernate=true  (scale to 0)

set -e  # exit immediately if any command fails

# ── Config ────────────────────────────────────────────
VPC_NAME="MyVPC"
REGION="ap-south-1"
HIBERNATE="${1:-false}"
BUCKET="my-cfn-templates-${VPC_NAME,,}"   # lowercase bucket name
PREFIX="nested"                            # folder inside bucket

echo "================================================"
echo "  VPC_NAME  : ${VPC_NAME}"
echo "  REGION    : ${REGION}"
echo "  HIBERNATE : ${HIBERNATE}"
echo "  BUCKET    : s3://${BUCKET}/${PREFIX}/"
echo "================================================"

# ────────────────────────────────────────────────────
# STEP 1: Create S3 bucket if it doesnt exist
# Child templates MUST be in S3 for nested stacks
# Local file paths are NOT supported for child stacks
# ────────────────────────────────────────────────────
echo ""
echo "[Step 1] Creating S3 bucket if not exists..."

# Check if bucket exists first
if aws s3api head-bucket --bucket "${BUCKET}" --region "${REGION}" 2>/dev/null; then
  echo "  Bucket already exists: s3://${BUCKET}"
else
  echo "  Creating bucket: s3://${BUCKET}"
  aws s3api create-bucket \
    --bucket "${BUCKET}" \
    --region "${REGION}" \
    --create-bucket-configuration LocationConstraint="${REGION}"

  # Block all public access - templates should be private
  # CloudFormation service itself has access via IAM
  aws s3api put-public-access-block \
    --bucket "${BUCKET}" \
    --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

  echo "  Bucket created and public access blocked"
fi

# ────────────────────────────────────────────────────
# STEP 2: Upload child templates to S3
# IMPORTANT: root-stack.yaml stays LOCAL (you run it directly)
# ONLY child stacks go to S3:
#   vpc-stack.yaml  → s3://bucket/nested/vpc-stack.yaml
#   alb-stack.yaml  → s3://bucket/nested/alb-stack.yaml
#   asg-stack.yaml  → s3://bucket/nested/asg-stack.yaml
# ────────────────────────────────────────────────────
echo ""
echo "[Step 2] Uploading child templates to S3..."

aws s3 cp vpc-stack.yaml "s3://${BUCKET}/${PREFIX}/vpc-stack.yaml" --region "${REGION}"
echo "  Uploaded: vpc-stack.yaml → s3://${BUCKET}/${PREFIX}/vpc-stack.yaml"

aws s3 cp alb-stack.yaml "s3://${BUCKET}/${PREFIX}/alb-stack.yaml" --region "${REGION}"
echo "  Uploaded: alb-stack.yaml → s3://${BUCKET}/${PREFIX}/alb-stack.yaml"

aws s3 cp asg-stack.yaml "s3://${BUCKET}/${PREFIX}/asg-stack.yaml" --region "${REGION}"
echo "  Uploaded: asg-stack.yaml → s3://${BUCKET}/${PREFIX}/asg-stack.yaml"

echo "  All child templates uploaded"

# Verify uploads
echo ""
echo "  Files in S3:"
aws s3 ls "s3://${BUCKET}/${PREFIX}/" --region "${REGION}"

# ────────────────────────────────────────────────────
# STEP 3: Deploy ROOT stack (stays local)
# CloudFormation reads child stacks FROM S3
# root-stack passes TemplatesBucket + TemplatesPrefix
# so it knows WHERE to find child templates in S3
# ────────────────────────────────────────────────────
echo ""
echo "[Step 3] Deploying root stack..."
echo "  CloudFormation will:"
echo "  1. Read root-stack.yaml locally"
echo "  2. Read child stacks from S3"
echo "  3. Deploy VpcStack first"
echo "  4. Deploy AlbStack after VpcStack"
echo "  5. Deploy AsgStack after AlbStack"
echo ""

aws cloudformation deploy \
  --stack-name "${VPC_NAME}-root-stack" \
  --template-file root-stack.yaml \
  --parameter-overrides \
      VpcName="${VPC_NAME}" \
      Hibernate="${HIBERNATE}" \
      TemplatesBucket="${BUCKET}" \
      TemplatesPrefix="${PREFIX}" \
  --capabilities CAPABILITY_IAM \
  --region "${REGION}" --disable-rollback

# ────────────────────────────────────────────────────
# STEP 4: Print outputs
# ────────────────────────────────────────────────────
echo ""
echo "================================================"
echo "  DEPLOY COMPLETE"
echo "================================================"

# Fetch root stack outputs
ALB_DNS=$(aws cloudformation describe-stacks \
  --stack-name "${VPC_NAME}-root-stack" \
  --region "${REGION}" \
  --query "Stacks[0].Outputs[?OutputKey=='AlbDNS'].OutputValue" \
  --output text)

HIBERNATE_STATUS=$(aws cloudformation describe-stacks \
  --stack-name "${VPC_NAME}-root-stack" \
  --region "${REGION}" \
  --query "Stacks[0].Outputs[?OutputKey=='HibernateStatus'].OutputValue" \
  --output text)

echo "  Status  : ${HIBERNATE_STATUS}"

if [ "${HIBERNATE}" == "true" ]; then
  echo "  EC2     : Scaled to 0 (hibernated)"
  echo "  ALB     : Still running (returns 503 - no targets)"
  echo "  NAT GW  : Not deployed (removed from template)"
  echo "  Saving  : ~$32/mo NAT GW + EC2 instance costs"
else
  echo "  ALB DNS : http://${ALB_DNS}"
  echo "  Wait ~3 mins for EC2 instances to pass health checks"
fi

echo "================================================"
