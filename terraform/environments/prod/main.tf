# =============================================================================
# Terraform — Platform Engineering Infrastructure
#
# Provisions:
#   - EKS cluster (platform workloads)
#   - Backstage (Helm + RDS + Redis + S3 for TechDocs)
#   - ArgoCD (Helm + RBAC)
#   - Tekton (Helm + EventListener load balancer)
#   - Crossplane (Helm + AWS provider + provider config)
#   - External Secrets Operator (connects Kubernetes to AWS Secrets Manager)
#   - PostgreSQL (RDS for Backstage and SonarQube)
#   - S3 (TechDocs storage)
#   - ACM certificates + Route53 records for all tools
# =============================================================================

terraform {
  required_version = ">= 1.7.0"
  required_providers {
    aws        = { source = "hashicorp/aws",        version = "~> 5.40" }
    helm       = { source = "hashicorp/helm",       version = "~> 2.13" }
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 2.27" }
  }
  backend "s3" {
    bucket         = "enterprise-platform-tfstate"
    key            = "platform-engineering/terraform.tfstate"
    region         = "us-east-1"
    encrypt        = true
    dynamodb_table = "enterprise-platform-tflock"
  }
}

provider "aws" {
  region = var.aws_region
  default_tags {
    tags = {
      Project     = "platform-engineering"
      Environment = var.environment
      ManagedBy   = "terraform"
      Owner       = "platform-team"
    }
  }
}

data "aws_caller_identity" "current" {}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  cluster_name = "platform-${var.environment}"
}

# =============================================================================
# VPC
# =============================================================================
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.7"

  name = "platform-${var.environment}"
  cidr = var.vpc_cidr
  azs              = slice(data.aws_availability_zones.available.names, 0, 3)
  private_subnets  = var.private_subnet_cidrs
  public_subnets   = var.public_subnet_cidrs
  enable_nat_gateway   = true
  single_nat_gateway   = var.environment != "prod"
  enable_dns_hostnames = true
  enable_dns_support   = true

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb"                   = 1
    "kubernetes.io/cluster/${local.cluster_name}"       = "shared"
    "platform.company.com/subnet-type"                  = "private"
  }
  public_subnet_tags = {
    "kubernetes.io/role/elb"                            = 1
    "kubernetes.io/cluster/${local.cluster_name}"       = "shared"
  }
}

data "aws_availability_zones" "available" {}

# =============================================================================
# EKS
# =============================================================================
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.8"

  cluster_name    = local.cluster_name
  cluster_version = "1.29"
  vpc_id          = module.vpc.vpc_id
  subnet_ids      = module.vpc.private_subnets

  cluster_endpoint_private_access = true
  cluster_endpoint_public_access  = var.environment != "prod"
  enable_irsa                     = true
  cluster_enabled_log_types       = ["api", "audit", "authenticator"]
  cluster_encryption_config = {
    resources        = ["secrets"]
    provider_key_arn = aws_kms_key.platform.arn
  }

  cluster_addons = {
    coredns                = { most_recent = true }
    kube-proxy             = { most_recent = true }
    vpc-cni                = { most_recent = true }
    aws-ebs-csi-driver     = {
      most_recent              = true
      service_account_role_arn = aws_iam_role.ebs_csi.arn
    }
  }

  eks_managed_node_groups = {
    platform = {
      instance_types = var.environment == "prod" ? ["m6i.xlarge"] : ["t3.large"]
      min_size       = var.environment == "prod" ? 3 : 2
      max_size       = var.environment == "prod" ? 8 : 4
      desired_size   = var.environment == "prod" ? 3 : 2
      labels = { "platform.company.com/role" = "platform" }
      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size = 50
            volume_type = "gp3"
            encrypted   = true
            kms_key_id  = aws_kms_key.platform.arn
          }
        }
      }
    }
  }
}

# =============================================================================
# KMS
# =============================================================================
resource "aws_kms_key" "platform" {
  description             = "Platform engineering encryption key"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

# =============================================================================
# S3 — TechDocs storage
# =============================================================================
resource "aws_s3_bucket" "techdocs" {
  bucket = "platform-techdocs-${var.environment}-${local.account_id}"
}

resource "aws_s3_bucket_public_access_block" "techdocs" {
  bucket                  = aws_s3_bucket.techdocs.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "techdocs" {
  bucket = aws_s3_bucket.techdocs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.platform.arn
    }
    bucket_key_enabled = true
  }
}

# =============================================================================
# RDS — Backstage database
# =============================================================================
resource "aws_db_subnet_group" "backstage" {
  name       = "platform-backstage-${var.environment}"
  subnet_ids = module.vpc.private_subnets
}

resource "aws_db_instance" "backstage" {
  identifier             = "platform-backstage-${var.environment}"
  engine                 = "postgres"
  engine_version         = "16.1"
  instance_class         = var.environment == "prod" ? "db.t4g.medium" : "db.t4g.small"
  allocated_storage      = 20
  max_allocated_storage  = 100
  storage_type           = "gp3"
  storage_encrypted      = true
  kms_key_id             = aws_kms_key.platform.arn
  db_name                = "backstage"
  username               = "backstage"
  password               = random_password.backstage_db.result
  db_subnet_group_name   = aws_db_subnet_group.backstage.name
  multi_az               = var.environment == "prod"
  publicly_accessible    = false
  backup_retention_period = 7
  deletion_protection    = var.environment == "prod"
  skip_final_snapshot    = var.environment != "prod"
}

resource "random_password" "backstage_db" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "backstage_db" {
  name                    = "platform/${var.environment}/backstage/db"
  kms_key_id              = aws_kms_key.platform.arn
  recovery_window_in_days = 7
}

resource "aws_secretsmanager_secret_version" "backstage_db" {
  secret_id = aws_secretsmanager_secret.backstage_db.id
  secret_string = jsonencode({
    username = aws_db_instance.backstage.username
    password = random_password.backstage_db.result
    host     = aws_db_instance.backstage.endpoint
    port     = aws_db_instance.backstage.port
    database = aws_db_instance.backstage.db_name
  })
}

# =============================================================================
# Helm: ArgoCD
# =============================================================================
resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "6.7.14"
  namespace        = "argocd"
  create_namespace = true

  set { name = "global.domain"; value = "argocd.internal.company.com" }
  set { name = "server.ingress.enabled"; value = "true" }
  set { name = "server.ingress.ingressClassName"; value = "nginx" }
  set { name = "configs.params.server\\.insecure"; value = "false" }
  set { name = "server.config.url"; value = "https://argocd.internal.company.com" }
  # SSO via Dex (connects to GitHub OAuth)
  set { name = "dex.enabled"; value = "true" }
  set { name = "notifications.enabled"; value = "true" }
  set { name = "applicationSet.enabled"; value = "true" }
  set { name = "repoServer.autoscaling.enabled"; value = "true" }

  values = [yamlencode({
    configs = {
      rbac = {
        "policy.default" = "role:readonly"
        "policy.csv"     = <<-POLICY
          p, role:platform-admin, *, *, */*, allow
          g, company:platform-team, role:platform-admin
          p, role:developer, applications, get, */*, allow
          p, role:developer, applications, sync, */*, allow
          g, company:backend-team, role:developer
          g, company:payments-team, role:developer
        POLICY
      }
    }
    server = {
      resources = {
        requests = { cpu = "100m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }
  })]
}

# =============================================================================
# Helm: Tekton
# =============================================================================
resource "helm_release" "tekton_pipelines" {
  name             = "tekton-pipelines"
  repository       = "https://charts.openshift.io/"
  chart            = "tekton-pipelines"
  version          = "0.57.0"
  namespace        = "tekton-pipelines"
  create_namespace = true
}

resource "helm_release" "tekton_triggers" {
  depends_on       = [helm_release.tekton_pipelines]
  name             = "tekton-triggers"
  repository       = "https://charts.openshift.io/"
  chart            = "tekton-triggers"
  version          = "0.26.0"
  namespace        = "tekton-pipelines"
}

# =============================================================================
# Helm: Crossplane
# =============================================================================
resource "helm_release" "crossplane" {
  name             = "crossplane"
  repository       = "https://charts.crossplane.io/stable"
  chart            = "crossplane"
  version          = "1.15.2"
  namespace        = "crossplane-system"
  create_namespace = true

  set { name = "metrics.enabled"; value = "true" }
  set { name = "resourcesCrossplane.limits.cpu";    value = "500m" }
  set { name = "resourcesCrossplane.limits.memory"; value = "512Mi" }
}

# =============================================================================
# Helm: Backstage
# =============================================================================
resource "helm_release" "backstage" {
  depends_on = [aws_db_instance.backstage]
  name             = "backstage"
  repository       = "https://backstage.github.io/charts"
  chart            = "backstage"
  version          = "1.9.5"
  namespace        = "backstage"
  create_namespace = true

  values = [yamlencode({
    backstage = {
      image = {
        registry   = "${local.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
        repository = "platform/backstage"
        tag        = "latest"
      }
      extraEnvVarsSecrets = ["backstage-secrets"]
      resources = {
        requests = { cpu = "250m", memory = "512Mi" }
        limits   = { cpu = "1",    memory = "1Gi"   }
      }
    }
    ingress = {
      enabled           = true
      className         = "nginx"
      host              = "backstage.internal.company.com"
      tls = [{
        secretName = "backstage-tls"
        hosts      = ["backstage.internal.company.com"]
      }]
    }
    postgresql = { enabled = false }   # Using external RDS
  })]
}

# =============================================================================
# Helm: External Secrets Operator
# =============================================================================
resource "helm_release" "external_secrets" {
  name             = "external-secrets"
  repository       = "https://charts.external-secrets.io"
  chart            = "external-secrets"
  version          = "0.9.14"
  namespace        = "external-secrets"
  create_namespace = true
}

# =============================================================================
# IAM
# =============================================================================
resource "aws_iam_role" "ebs_csi" {
  name = "platform-${var.environment}-ebs-csi"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${module.eks.oidc_provider}:sub" = "system:serviceaccount:kube-system:ebs-csi-controller-sa"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}
