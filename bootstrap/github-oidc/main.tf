####################################################################
# One-time bootstrap: GitHub Actions OIDC trust into this AWS account
#
# Apply this manually, once, with your own AWS credentials:
#   cd bootstrap/github-oidc
#   terraform init
#   terraform apply -var="github_org=<your-org>" -var="github_repo=<your-repo>"
#
# This is deliberately NOT part of the main Project/ Terraform state and
# is never applied by CI: the workflow needs the role this creates to
# exist before it can authenticate to AWS at all.
####################################################################

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~>6.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

locals {
  sub_prefix        = coalesce(var.github_sub_prefix, "repo:${var.github_org}/${var.github_repo}")
  cluster_role_arns = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.prefix}-*"
}

# GitHub's OIDC provider thumbprints (root CA fingerprints). AWS validates
# the token signature via TLS, so these values rarely change and are the
# ones GitHub/AWS have published for actions.githubusercontent.com.
resource "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"

  client_id_list = [
    "sts.amazonaws.com",
  ]

  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1",
    "1c58a3a8518e8759bf075b76b750d4f2df264fcd",
  ]
}

resource "aws_iam_role" "github_actions" {
  name = "github-actions-${var.github_repo}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Federated = aws_iam_openid_connect_provider.github.arn
        }
        Action = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          }
          StringLike = {
            "token.actions.githubusercontent.com:sub" = concat(
              [
                "${local.sub_prefix}:ref:refs/heads/main",
                "${local.sub_prefix}:pull_request",
              ],
              flatten([
                for e in var.environments : [
                  "${local.sub_prefix}:environment:${e}",
                  "${local.sub_prefix}:environment:${e}-destroy",
                ]
              ])
            )
          }
        }
      }
    ]
  })
}

# Scoped to what the capitec_eks / capitec_s3 modules actually provision,
# plus access to the three per-environment state buckets. Not AdministratorAccess.
resource "aws_iam_role_policy" "github_actions" {
  name = "terraform-apply"
  role = aws_iam_role.github_actions.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "NetworkingAndCompute"
        Effect = "Allow"
        Action = [
          "ec2:*",
        ]
        Resource = "*"
      },
      {
        Sid    = "EKS"
        Effect = "Allow"
        Action = [
          "eks:*",
        ]
        Resource = "*"
      },
      {
        # No PutRolePolicy: with CreateRole and PassRole it would let CI grant
        # itself administrator access.
        Sid    = "IAMForClusterAndNodeRoles"
        Effect = "Allow"
        Action = [
          "iam:CreateRole",
          "iam:DeleteRole",
          "iam:GetRole",
          "iam:ListRolePolicies",
          "iam:ListAttachedRolePolicies",
          "iam:ListInstanceProfilesForRole",
          "iam:GetRolePolicy",
          "iam:TagRole",
          "iam:UntagRole",
        ]
        Resource = local.cluster_role_arns
      },
      {
        Sid      = "AttachOnlyEKSManagedPolicies"
        Effect   = "Allow"
        Action   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
        Resource = local.cluster_role_arns
        Condition = {
          ArnEquals = {
            "iam:PolicyARN" = [
              "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy",
              "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
              "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
              "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
            ]
          }
        }
      },
      {
        Sid      = "PassRolesToEKSAndEC2"
        Effect   = "Allow"
        Action   = "iam:PassRole"
        Resource = local.cluster_role_arns
        Condition = {
          StringEquals = {
            "iam:PassedToService" = ["eks.amazonaws.com", "ec2.amazonaws.com"]
          }
        }
      },
      {
        Sid      = "EKSServiceLinkedRoles"
        Effect   = "Allow"
        Action   = ["iam:GetRole", "iam:CreateServiceLinkedRole"]
        Resource = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aws-service-role/*eks*"
      },
      {
        # Needed by the aws_iam_session_context lookup in the EKS module.
        Sid      = "ReadOwnRole"
        Effect   = "Allow"
        Action   = "iam:GetRole"
        Resource = aws_iam_role.github_actions.arn
      },
      {
        Sid    = "StateBackend"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:DeleteObject",
          "s3:ListBucket",
        ]
        Resource = flatten([
          for e in var.environments : [
            "arn:aws:s3:::${var.prefix}-s3-${e}",
            "arn:aws:s3:::${var.prefix}-s3-${e}/*",
          ]
        ])
      }
    ]
  })
}
