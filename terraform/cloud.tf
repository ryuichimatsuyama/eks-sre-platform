# 実行と状態の保管は、HCP Terraformで行う。planの確認、applyとdestroyの承認も、その画面で行う
terraform {
  cloud {
    organization = "ryuichi-sre"

    workspaces {
      name = "eks-platform"
    }
  }
}
