################################################################################
# EKS Module
################################################################################

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name                   = local.name
  kubernetes_version     = var.kubernetes_version
  endpoint_public_access = var.endpoint_public_access

  access_entries = {
    for key, principal in local.cluster_admins : key => {
      principal_arn = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:${principal}"

      policy_associations = {
        admin = {
          policy_arn   = "arn:${data.aws_partition.current.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }

  compute_config = var.compute_config

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  tags = local.tags
  depends_on = [
    cloudflare_zero_trust_tunnel_cloudflared.eks
  ]
}

# 管理者権限は、付けてからクラスタに行き渡るまで少しかかる。待たずに作り始めると、
# namespaceなどの作成が「forbidden」で失敗する
resource "time_sleep" "eks_access" {
  create_duration = "30s"

  depends_on = [module.eks]
}

################################################################################
# Supporting Resources
################################################################################

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = local.name
  cidr = var.cidr

  azs             = local.azs
  private_subnets = [for k, v in local.azs : cidrsubnet(var.cidr, 4, k)]
  public_subnets  = [for k, v in local.azs : cidrsubnet(var.cidr, 8, k + 48)]
  intra_subnets   = [for k, v in local.azs : cidrsubnet(var.cidr, 8, k + 52)]

  enable_nat_gateway = var.enable_nat_gateway
  single_nat_gateway = var.single_nat_gateway

  public_subnet_tags = var.public_subnet_tags

  private_subnet_tags = var.private_subnet_tags

  tags = local.tags
}

# Install ArgoCD using Helm
resource "helm_release" "argocd" {
  name       = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = "9.5.15"
  namespace        = "argocd"
  create_namespace = true
  values = [
    yamlencode({
      server = {
        resources = {
          requests = {
            cpu    = "100m"
            memory = "128Mi"
          }
          limits = {
            cpu    = "500m"
            memory = "512Mi"
          }
        }
      }

      repoServer = {
        resources = {
          requests = {
            cpu    = "200m"
            memory = "256Mi"
          }
          limits = {
            cpu    = "500m"
            memory = "512Mi"
          }
        }
        livenessProbe = {
          initialDelaySeconds = 10
          periodSeconds       = 10
          timeoutSeconds      = 5
          failureThreshold    = 5
        }
        readinessProbe = {
          initialDelaySeconds = 10
          periodSeconds       = 10
          timeoutSeconds      = 5
          failureThreshold    = 3
        }
      }

      controller = {
        resources = {
          requests = {
            cpu    = "250m"
            memory = "512Mi"
          }
          limits = {
            cpu    = "1"
            memory = "1Gi"
          }
        }
      }

      applicationSet = {
        resources = {
          requests = {
            cpu    = "100m"
            memory = "128Mi"
          }
          limits = {
            cpu    = "300m"
            memory = "256Mi"
          }
        }
      }

      redis = {
        resources = {
          requests = {
            cpu    = "50m"
            memory = "64Mi"
          }
          limits = {
            cpu    = "200m"
            memory = "256Mi"
          }
        }
      }

      dex = {
        resources = {
          requests = {
            cpu    = "20m"
            memory = "64Mi"
          }
          limits = {
            cpu    = "200m"
            memory = "256Mi"
          }
        }
      }

      notifications = {
        resources = {
          requests = {
            cpu    = "20m"
            memory = "64Mi"
          }
          limits = {
            cpu    = "200m"
            memory = "256Mi"
          }
        }
      }
    })
  ]

  depends_on = [time_sleep.eks_access]
}

resource "argocd_application" "app_of_apps" {
  # destroy時に、Argo CDが作ったリソースの片付けが終わるまで待つ
  cascade = true
  wait    = true

  timeouts {
    create = "10m"
    update = "10m"
    delete = "15m"
  }

  metadata {
    name      = "app-of-apps"
    namespace = "argocd"
    labels = {
      "app.kubernetes.io/part-of" = "bootstrap"
    }
  }

  spec {
    project = "default"

    source {
      repo_url        = "https://github.com/ryuichimatsuyama/eks-sre-platform.git"
      target_revision = "datadog"
      path            = "./argocd/app-of-apps"
    }

    destination {
      server    = "https://kubernetes.default.svc"
      namespace = "argocd"
    }

    sync_policy {
      automated {
        prune     = true
        self_heal = true
      }
    }
  }

  depends_on = [
    helm_release.argocd,
    module.eks,
    module.vpc, # 片付けが終わる前に、NAT Gatewayを消さない
    kubernetes_namespace_v1.monitoring,
    kubernetes_secret_v1.datadog,
    kubernetes_secret_v1.argo_rollouts_datadog,
    kubernetes_secret_v1.falco_slack,
    kubernetes_secret_v1.orders_redis,
    # 認証情報はPodの作成時に渡される。後から権限を付けても、動いているPodには届かない
    aws_eks_pod_identity_association.orders_table,
    aws_iam_role_policy.orders_table,
    aws_vpc_endpoint.dynamodb,
    kubernetes_secret_v1.cloudflared # 先に消すと、Argo CDがnamespaceを作り直してdestroyが止まる
  ]
}

resource "pagerduty_escalation_policy" "sre" {
  name      = var.escalation_policy_name
  num_loops = var.escalation_num_loops

  rule {
    escalation_delay_in_minutes = var.escalation_delay_minutes

    target {
      type = "user_reference"
      id   = data.pagerduty_user.me.id
    }
  }
}

resource "pagerduty_service" "sre_portfolio" {
  name                    = var.service_name
  escalation_policy       = pagerduty_escalation_policy.sre.id
  acknowledgement_timeout = var.acknowledgement_timeout
  auto_resolve_timeout     = var.auto_resolve_timeout
}

resource "pagerduty_service_integration" "alertmanager" {
  name    = var.integration_name
  service = pagerduty_service.sre_portfolio.id
  type    = var.integration_type
}

resource "pagerduty_service_integration" "datadog" {
  name    = data.pagerduty_vendor.datadog.name
  service = pagerduty_service.sre_portfolio.id
  vendor  = data.pagerduty_vendor.datadog.id
}

# Datadogの通知先 @pagerduty-<service_name> を登録する。
# PagerDutyのサービスを作り直してキーが変わっても、同じapplyで更新される
resource "datadog_integration_pagerduty_service_object" "online_boutique" {
  service_name = var.datadog_pagerduty_service_name
  service_key  = pagerduty_service_integration.datadog.integration_key
}

resource "kubernetes_secret_v1" "alertmanager" {
  for_each = local.alertmanager_secrets

  metadata {
    name      = each.value.name
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  data = each.value.data

  type = "Opaque"
}

resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name = var.monitoring_namespace
  }

  depends_on = [time_sleep.eks_access]
}

resource "kubernetes_namespace_v1" "datadog" {
  metadata {
    name = "datadog"
  }

  depends_on = [time_sleep.eks_access]
}

resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = var.app_namespace
  }

  # Istioのlabelなどは、Argo CDがHelm chartから付与する
  lifecycle {
    ignore_changes = [metadata[0].labels, metadata[0].annotations]
  }

  depends_on = [time_sleep.eks_access]
}

# Datadog Agentと、アプリ側のOpenTelemetry Collectorの両方が参照する
resource "kubernetes_secret_v1" "datadog" {
  for_each = toset([
    kubernetes_namespace_v1.datadog.metadata[0].name,
    kubernetes_namespace_v1.app.metadata[0].name,
  ])

  metadata {
    name      = "datadog-secret"
    namespace = each.value
  }

  data = {
    "api-key" = var.datadog_api_key
  }

  type = "Opaque"
}

resource "kubernetes_namespace_v1" "argo_rollouts" {
  metadata {
    name = "argo-rollouts"
  }

  depends_on = [time_sleep.eks_access]
}

# Canary分析(AnalysisTemplate)がDatadogへ問い合わせるための認証情報
resource "kubernetes_secret_v1" "argo_rollouts_datadog" {
  metadata {
    name      = "datadog"
    namespace = kubernetes_namespace_v1.argo_rollouts.metadata[0].name
  }

  data = {
    "address" = "https://api.ap1.datadoghq.com"
    "api-key" = var.datadog_api_key
    "app-key" = var.datadog_app_key
  }

  type = "Opaque"
}

resource "kubernetes_namespace_v1" "falco" {
  metadata {
    name = "falco"
  }

  depends_on = [time_sleep.eks_access]
}

# Falcoの検知をSlackに送るFalcosidekickが、環境変数として読む
resource "kubernetes_secret_v1" "falco_slack" {
  metadata {
    name      = "falco-slack"
    namespace = kubernetes_namespace_v1.falco.metadata[0].name
  }

  data = {
    "SLACK_WEBHOOKURL" = var.slack_webhook_url
  }

  type = "Opaque"
}

resource "random_bytes" "tunnel_secret" {
  length = 32
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "eks" {
  account_id = var.cloudflare_account_id

  name       = var.tunnel_name
  config_src = "local"

  tunnel_secret = random_bytes.tunnel_secret.base64
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "eks" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.eks.id

  config = {
    ingress = [
      {
        hostname = local.fqdn
        service: "http://frontend.microservices-demo.svc.cluster.local:80"
      },
      {
        service = "http_status:404"
      }
    ]
  }
}

resource "cloudflare_dns_record" "shop" {
  zone_id = local.zone_id

  name = local.fqdn

  type = "CNAME"

  content = "${cloudflare_zero_trust_tunnel_cloudflared.eks.id}.cfargotunnel.com"

  proxied = true

  ttl = 1
}

resource "kubernetes_namespace_v1" "cloudflare" {
  metadata {
    name = var.cloudflared_namespace
  }

  depends_on = [time_sleep.eks_access]
}

resource "kubernetes_secret_v1" "cloudflared" {
  metadata {
    name      = "cloudflared-token"
    namespace = kubernetes_namespace_v1.cloudflare.metadata[0].name
  }

  data = {
    "credentials.json" = jsonencode({
      AccountTag   = var.cloudflare_account_id
      TunnelID     = cloudflare_zero_trust_tunnel_cloudflared.eks.id
      TunnelSecret = random_bytes.tunnel_secret.base64
    })
  }

  type = "Opaque"
}

resource "aws_iam_openid_connect_provider" "github_actions" {
  url = local.github_oidc_url

  client_id_list = [
    "sts.amazonaws.com"
  ]

  thumbprint_list = [
    data.tls_certificate.github_actions.certificates[0].sha1_fingerprint
  ]
}

resource "aws_iam_role" "github_actions_pr_validation" {
  name = var.github_actions_role_name

  assume_role_policy = data.aws_iam_policy_document.github_actions_pr_validation.json

  tags = {
    ManagedBy = "Terraform"
    Purpose   = "GitHubActionsPRValidation"
  }
}

resource "aws_eks_access_entry" "github_actions_pr_validation" {
  cluster_name = module.eks.cluster_name

  principal_arn = aws_iam_role.github_actions_pr_validation.arn

  type = "STANDARD"

  kubernetes_groups = [
    var.kubernetes_group_name
  ]
}

resource "github_actions_variable" "aws_role_arn" {
  repository    = var.github_repository
  variable_name = "AWS_GITHUB_ACTIONS_ROLE_ARN"
  value         = aws_iam_role.github_actions_pr_validation.arn
}

resource "github_actions_variable" "eks_cluster_name" {
  repository    = var.github_repository
  variable_name = "EKS_CLUSTER_NAME"
  value         = module.eks.cluster_name
}

resource "github_actions_variable" "aws_region" {
  repository    = var.github_repository
  variable_name = "AWS_REGION"
  value         = var.region
}

resource "aws_iam_role_policy" "github_actions_pr_validation_eks" {
  name = "eks-describe-cluster"
  role = aws_iam_role.github_actions_pr_validation.id

  policy = data.aws_iam_policy_document.github_actions_pr_validation_eks.json
}

resource "github_repository_ruleset" "main" {
  name        = "main-protection"
  repository  = var.github_repository
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    pull_request {
      required_approving_review_count = 0
    }

    required_status_checks {
      strict_required_status_checks_policy = false

      required_check {
        context        = "CI Required"
        integration_id = 15368
      }

      required_check {
        context        = "E2E - Purchase Flow"
        integration_id = 15368
      }

      required_check {
        context        = "helm-chart-ci"
        integration_id = 15368
      }
    }
  }
}
