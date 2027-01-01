################################################################################
# 注文・決済・配送の記録 (DynamoDB)
################################################################################

# 二重決済の防止と、止まった注文の再開に使う。書き込みは3つのゾーンに複製されてから完了するため、
# 1つのゾーンや1台の故障では失われない。カートはElastiCacheに残す (elasticache.tf)

resource "aws_dynamodb_table" "orders" {
  name         = "${local.name}-orders"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "queue_name"
    type = "S"
  }

  attribute {
    name = "next_at"
    type = "N"
  }

  # 未完了の注文と、確認メールを送れていない注文だけが載る
  global_secondary_index {
    name            = "queue"
    projection_type = "KEYS_ONLY"

    key_schema {
      attribute_name = "queue_name"
      key_type       = "HASH"
    }

    key_schema {
      attribute_name = "next_at"
      key_type       = "RANGE"
    }

    on_demand_throughput {
      max_read_request_units  = 1000
      max_write_request_units = 1000
    }
  }

  # 費用の上限。不具合で書き続けても、1時間あたり約3ドルで止まる。1秒に約50件の注文まで足りる見込み
  on_demand_throughput {
    max_read_request_units  = 1000
    max_write_request_units = 1000
  }

  ttl {
    attribute_name = "expires_at"
    enabled        = true
  }

  # 誤って消したり書き換えたりしても、35日前までの好きな時点に戻せる
  point_in_time_recovery {
    enabled = true
  }

  tags = local.tags
}

# DynamoDBへの通信を、NAT Gatewayを通さずに送る。この種類のエンドポイントは無料
resource "aws_vpc_endpoint" "dynamodb" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.dynamodb"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = merge(local.tags, { Name = "${local.name}-dynamodb" })
}

data "aws_region" "current" {}

locals {
  # サービスごとに、自分の記録だけを読み書きできるようにする
  orders_table_prefixes = {
    checkoutservice = ["order#*", "user#*"]
    paymentservice  = ["payment#*"]
    shippingservice = ["shipment#*"]
  }
}

data "aws_iam_policy_document" "orders_table_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "orders_table" {
  for_each = local.orders_table_prefixes

  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem"]
    resources = [aws_dynamodb_table.orders.arn]

    condition {
      test     = "ForAllValues:StringLike"
      variable = "dynamodb:LeadingKeys"
      values   = each.value
    }
  }

  dynamic "statement" {
    for_each = each.key == "checkoutservice" ? [1] : []

    content {
      actions   = ["dynamodb:Query"]
      resources = ["${aws_dynamodb_table.orders.arn}/index/queue"]
    }
  }
}

resource "aws_iam_role" "orders_table" {
  for_each = local.orders_table_prefixes

  name               = "${local.name}-${each.key}-orders"
  assume_role_policy = data.aws_iam_policy_document.orders_table_assume.json

  tags = local.tags
}

resource "aws_iam_role_policy" "orders_table" {
  for_each = local.orders_table_prefixes

  name   = "orders-table"
  role   = aws_iam_role.orders_table[each.key].id
  policy = data.aws_iam_policy_document.orders_table[each.key].json
}

# EKS Auto Modeには、Pod Identityの仕組みが最初から入っている
resource "aws_eks_pod_identity_association" "orders_table" {
  for_each = local.orders_table_prefixes

  cluster_name    = module.eks.cluster_name
  namespace       = kubernetes_namespace_v1.app.metadata[0].name
  service_account = each.key
  role_arn        = aws_iam_role.orders_table[each.key].arn

  tags = local.tags
}
