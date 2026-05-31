# AWS CloudFormation Nested Stack — Web Server on EC2

A beginner-friendly walkthrough of deploying a highly available web server on AWS using CloudFormation nested stacks. By the end of this exercise you will have a working Application Load Balancer serving traffic to EC2 instances running Apache HTTPD — all provisioned with a single command.

---

## What you will build

```
Internet
    │
    ▼
Application Load Balancer (public subnets, 2 AZs)
    │
    ▼
Auto Scaling Group — 2 × EC2 (private subnets, 2 AZs)
    │
    ▼
S3 Gateway Endpoint (package downloads, no NAT Gateway needed)
```

All of this lives inside a custom VPC with public and private subnets across two Availability Zones.

---

## Prerequisites

- AWS CLI installed and configured (`aws configure`)
- An AWS account with permissions to create VPC, EC2, IAM, and CloudFormation resources
- Bash shell (macOS / Linux / WSL on Windows)
- Region: `ap-south-1` (Mumbai) — change `REGION` in `deploy.sh` if needed

---

## File structure

```
.
├── root-stack.yaml     # Parent stack — orchestrates all child stacks
├── vpc-stack.yaml      # Child 1 — VPC, subnets, route tables, security groups
├── alb-stack.yaml      # Child 2 — Application Load Balancer, Target Group, Listener
├── asg-stack.yaml      # Child 3 — Launch Template, Auto Scaling Group, IAM role
└── deploy.sh           # Deployment script — uploads templates to S3, runs cfn deploy
```

---

## Core concepts before you start

### What is a CloudFormation stack?

CloudFormation lets you describe your entire AWS infrastructure in a YAML file. Instead of clicking through the console, you write what you want and AWS creates it. If something goes wrong, AWS rolls it back automatically.

### What is a nested stack?

A nested stack is a stack launched from inside another stack. Instead of one giant YAML file, you split your infrastructure into logical child stacks (VPC, ALB, ASG) and a root stack that connects them all. The root stack passes outputs from one child as inputs to another.

```
root-stack.yaml
    ├── vpc-stack.yaml   (deployed first — no dependencies)
    ├── alb-stack.yaml   (deployed after VPC — needs VPC outputs)
    └── asg-stack.yaml   (deployed last — needs VPC + ALB outputs)
```

### Why must child templates be in S3?

When CloudFormation deploys a nested stack, it reads the child template from a URL — local file paths are not supported for nested stacks. The deploy script handles this automatically by uploading child templates to S3 before deployment.

---

## Architecture explained

### VPC layout

```
VPC: 10.0.0.0/16
├── Public Subnet 1 (10.0.1.0/24) — AZ a  ← ALB node lives here
├── Public Subnet 2 (10.0.2.0/24) — AZ b  ← ALB node lives here
├── Private Subnet 1 (10.0.3.0/24) — AZ a ← EC2 instances live here
└── Private Subnet 2 (10.0.4.0/24) — AZ b ← EC2 instances live here
```

Public subnets have a route to the Internet Gateway so the ALB can receive traffic from the internet. Private subnets have no route to the internet — EC2 instances are only reachable via the ALB.

### Security groups

Two security groups enforce a strict traffic chain:

- **Load Balancer SG** — allows inbound HTTP (port 80) from anywhere on the internet (`0.0.0.0/0`)
- **Web Server SG** — allows inbound HTTP (port 80) only from the Load Balancer SG

This means your EC2 instances are completely unreachable directly from the internet. Traffic must flow through the ALB.

### Auto Scaling Group

The ASG manages how many EC2 instances run at any given time. It is configured with:

- `MinSize: 0` — allows scaling to zero (hibernate mode)
- `MaxSize: 3` — allows a temporary extra instance during rolling updates
- `DesiredCapacity: 2` — normal running state

The ASG uses a **Launch Template** which defines the AMI, instance type, IAM role, security group, and the UserData bootstrap script. Changing the AMI or UserData in the Launch Template creates a new version — existing instances are not replaced until the ASG cycles them out via a rolling update.

### The welcome message

The welcome message is written by the **UserData** script in the Launch Template. UserData is a bash script that runs once when an EC2 instance first boots:

```bash
#!/bin/bash
dnf install -y httpd
systemctl enable httpd
systemctl start httpd
echo "Welcome to CloudFormation" > /var/www/html/index.html
```

This installs Apache HTTPD, starts it, and writes the message to the default web root. When the ALB health check hits `GET /` on port 80, it receives this page and marks the instance healthy.

### SSM Session Manager

EC2 instances have no SSH key pair and no public IP. Access is via AWS Systems Manager Session Manager. The IAM role attached to each instance includes the `AmazonSSMManagedInstanceCore` managed policy which enables this. To connect:

```bash
aws ssm start-session --target <instance-id> --region ap-south-1
```

---

## How parameter passing works

The root stack is the only stack you interact with directly. It reads outputs from each child stack and passes them as parameters to the next child — no `ImportValue` or cross-stack exports are needed.

```
root-stack
    │
    ├── deploys vpc-stack
    │       └── outputs: VPCId, PublicSubnets, PrivateSubnets, LoadBalancerSGId, WebServerSGId
    │
    ├── deploys alb-stack
    │       ├── inputs:  VPCId, PublicSubnets, LoadBalancerSGId  ← from vpc-stack outputs
    │       └── outputs: LoadBalancerDNS, TargetGroupArn
    │
    └── deploys asg-stack
            └── inputs:  PrivateSubnets, WebServerSGId  ← from vpc-stack outputs
                         TargetGroupArn               ← from alb-stack outputs
                         Hibernate                    ← from root-stack parameter
```

---

## Deploy

### Normal deployment (2 EC2 instances running)

```bash
chmod +x deploy.sh
./deploy.sh
```

### Hibernate mode (scale EC2 to zero, ALB still running)

```bash
./deploy.sh true
```

Use hibernate when you want to pause the exercise and avoid EC2 charges. The ALB stays up and returns 503 (no healthy targets) until you redeploy with `false`.

### What the deploy script does

1. Creates an S3 bucket (`my-cfn-templates-myvpc`) if it does not exist and blocks all public access
2. Uploads `vpc-stack.yaml`, `alb-stack.yaml`, and `asg-stack.yaml` to `s3://bucket/nested/`
3. Runs `aws cloudformation deploy` with the root stack locally
4. CloudFormation reads the child stacks from S3 and deploys them in dependency order
5. Prints the ALB DNS name when complete

### Access your web server

After deployment completes, wait approximately 3 minutes for EC2 instances to pass health checks, then open the ALB DNS name in your browser:

```
http://<alb-dns-name>
```

You should see: `Welcome to CloudFormation`

---

## Updating the welcome message

Edit the `echo` line in `asg-stack.yaml`:

```yaml
UserData:
  Fn::Base64: !Sub |
    #!/bin/bash
    dnf install -y httpd
    systemctl enable httpd
    systemctl start httpd
    echo "Hello from version 2" > /var/www/html/index.html
```

Then redeploy:

```bash
./deploy.sh
```

CloudFormation creates a new Launch Template version. The ASG rolling update replaces instances one at a time — keeping at least one old instance serving traffic while the new one boots. During the rollout you may briefly see both messages depending on which instance the ALB picks. Once all instances are replaced only the new message appears.

---

## Hibernate and wake up

### Hibernate (stop EC2, keep ALB)

```bash
./deploy.sh true
```

EC2 instances scale to zero. ALB stays running. Approximate saving: EC2 instance costs (~$0.02/hr for 2× t3.micro).

### Wake up

```bash
./deploy.sh false
```

ASG scales back to 2 instances. Wait ~3 minutes for health checks to pass.

---

## Tear down (delete everything)

```bash
# Delete the CloudFormation stack
aws cloudformation delete-stack \
  --stack-name MyVPC-root-stack \
  --region ap-south-1

# Wait for deletion to complete
aws cloudformation wait stack-delete-complete \
  --stack-name MyVPC-root-stack \
  --region ap-south-1

# Empty and delete the S3 bucket
aws s3 rm s3://my-cfn-templates-myvpc --recursive
aws s3api delete-bucket --bucket my-cfn-templates-myvpc --region ap-south-1
```

> **Important:** You must empty the S3 bucket before deleting it. CloudFormation will not delete a non-empty bucket automatically.

---

## Cost estimate

| Resource | State | Approx cost |
|---|---|---|
| ALB | Always running | ~$5.76/mo base |
| 2× t3.micro EC2 | Running | ~$14.40/mo |
| 2× t3.micro EC2 | Hibernated | $0 |
| S3 bucket (templates) | Always | < $0.01/mo |
| NAT Gateway | Not used | $0 (saved ~$32/mo) |
| Elastic IPs (ALB-managed) | Always | $0 (service-managed) |

**Total (active): ~$20/mo. Total (hibernated): ~$5.76/mo.**

---

## Why we need a VPC Gateway Endpoint for S3

### The problem

EC2 instances live in private subnets with no route to the internet — this is intentional. There is no NAT Gateway. However, when an EC2 instance first boots, the UserData script runs `dnf install httpd`. The `dnf` package manager needs to download the Apache HTTPD package.

Amazon Linux 2023 hosts all its package repositories on S3:

```bash
# /etc/yum.repos.d/amazonlinux.repo
mirrorlist=https://al2023-repos-ap-south-1-xxxx.s3.ap-south-1.amazonaws.com/...
```

Without any route to reach S3, `dnf install` hangs, Apache never installs, the health check fails, and the ALB returns **502 Bad Gateway**.

### What a Gateway Endpoint is

A VPC Gateway Endpoint is a route table entry that redirects traffic destined for S3 (or DynamoDB) through AWS's private backbone instead of the public internet. It is:

- **Free** — no hourly charge, no data transfer charge
- **Automatic** — once added to the route table, all traffic to S3 IPs is redirected transparently
- **Invisible to the application** — `dnf` makes a normal HTTPS call; it does not know an endpoint exists

### How it works

The endpoint injects a route into your private route table:

```
Destination              Target
10.0.0.0/16          →   local
pl-xxxxxx (S3 IPs)   →   vpce-xxxxxxxx   ← added by Gateway Endpoint
```

`pl-xxxxxx` is an AWS-managed prefix list — a dynamic list of all S3 IP ranges in your region. When EC2 sends a packet to an S3 IP, the route table matches the prefix list entry and redirects it to the Gateway Endpoint. The packet travels entirely within AWS infrastructure and never touches the public internet.

### Why not just add a NAT Gateway?

A NAT Gateway would also solve the problem — it gives private instances a path to the internet so `dnf` can reach S3. But it costs approximately **$32/month** (hourly charge plus data processing). The S3 Gateway Endpoint achieves the same result for `dnf` at zero cost, while keeping the architecture more secure since EC2 instances still cannot reach any arbitrary internet destination.

### What the endpoint does NOT do

The S3 Gateway Endpoint only covers S3 (and optionally DynamoDB). It does not give EC2 general internet access. Your instances still cannot reach GitHub, PyPI, npm, or any other external service. For those you would need a NAT Gateway or a VPC Interface Endpoint for each specific AWS service.

### In CloudFormation

```yaml
S3VpcEndpoint:
  Type: AWS::EC2::VPCEndpoint
  Properties:
    VpcId: !Ref VPC
    ServiceName: !Sub "com.amazonaws.${AWS::Region}.s3"
    VpcEndpointType: Gateway
    RouteTableIds:
      - !Ref PrivateRouteTable
```

This single resource, added under `Resources` in `vpc-stack.yaml`, is all that is needed to make `dnf install` work in a private subnet without a NAT Gateway.

---

## Troubleshooting

**502 Bad Gateway from the ALB**
EC2 instances are unhealthy. Most likely cause: UserData script failed (Apache not running). Check that the S3 Gateway Endpoint is in place, then terminate the instances so the ASG replaces them with fresh ones.

**Deploy script fails at Step 3**
Check that your IAM user has `cloudformation:*`, `ec2:*`, `elasticloadbalancing:*`, `autoscaling:*`, `iam:*`, and `s3:*` permissions.

**Instances not replaced after updating UserData**
UserData only runs on first boot. Terminate existing instances manually — the ASG will launch new ones with the updated script.

**SSM Session Manager connection fails**
Confirm the instance profile is attached and the instance is in a running state. SSM agent comes pre-installed on Amazon Linux 2023.
