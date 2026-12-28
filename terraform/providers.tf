provider "aws" {
  region = var.region
}

# Configure kubernetes provider
provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name]
  }
}

# Configure the Helm provider
provider "helm" {
  kubernetes {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name]
    }
  }
}

# Wait for ArgoCD to be ready, then configure the provider
provider "argocd" {
  port_forward_with_namespace = "argocd"
  username                    = "admin"
  password                    = data.kubernetes_secret.argocd_initial_admin.data["password"]

  kubernetes {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name]
    }
  }
}

provider "pagerduty" {}

provider "cloudflare" {}

provider "datadog" {
  api_url = "https://api.ap1.datadoghq.com"
  api_key = var.datadog_api_key
  app_key = var.datadog_app_key
}

provider "github" {
  owner = var.github_owner
}
