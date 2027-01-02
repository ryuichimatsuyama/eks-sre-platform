# HCP Terraformが、キーを保存せずにAWSへ入るための入口。
#
# terraform/ はdestroyするので、そこに置くと、実行中に自分の権限を消してしまう。
# ここは一度だけ適用し、destroyしない。実行は手元で行い、状態だけをHCP Terraformに置く
terraform {
  required_version = ">= 1.5.7"

  cloud {
    organization = "ryuichi-sre"

    workspaces {
      name = "bootstrap"
    }
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.28"
    }
  }
}

provider "aws" {
  region = "ap-northeast-1"
}

locals {
  hostname     = "app.terraform.io"
  audience     = "aws.workload.identity"
  organization = "ryuichi-sre"
  project      = "Default Project"
  workspace    = "eks-platform"
}

resource "aws_iam_openid_connect_provider" "hcp_terraform" {
  url            = "https://${local.hostname}"
  client_id_list = [local.audience]
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.hcp_terraform.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.hostname}:aud"
      values   = [local.audience]
    }

    # このワークスペースの実行だけに限る。末尾はplanとapplyの区別
    condition {
      test     = "StringLike"
      variable = "${local.hostname}:sub"
      values   = ["organization:${local.organization}:project:${local.project}:workspace:${local.workspace}:run_phase:*"]
    }
  }
}

# terraform/variables.tf の hcp_terraform_role_name と同じ名前にする
resource "aws_iam_role" "hcp_terraform" {
  name               = "hcp-terraform-eks-platform"
  description        = "Assumed by the HCP Terraform workspace ${local.workspace}"
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

# VPC、EKS、IAMロールまで作って消すので、手元のユーザーと同じ管理者の権限が要る
resource "aws_iam_role_policy_attachment" "hcp_terraform" {
  role       = aws_iam_role.hcp_terraform.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

output "role_arn" {
  description = "ワークスペースの環境変数TFC_AWS_RUN_ROLE_ARNに入れる値"
  value       = aws_iam_role.hcp_terraform.arn
}
