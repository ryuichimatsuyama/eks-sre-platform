################################################################################
# 注文と決済の記録 (ElastiCache)
################################################################################

# checkoutserviceとpaymentserviceが、二重決済の防止と止まった注文の再開に使う。
# 1台が故障しても、もう1台が引き継ぐ。複製は非同期なので、故障の直前の書き込みは失いうる

resource "aws_elasticache_subnet_group" "orders" {
  name       = "${local.name}-orders"
  subnet_ids = module.vpc.private_subnets

  tags = local.tags
}

resource "aws_elasticache_parameter_group" "orders" {
  name   = "${local.name}-orders"
  family = "valkey8"

  # 既定では、メモリが足りなくなると期限付きの記録から消える。消さずに書き込みを断る
  parameter {
    name  = "maxmemory-policy"
    value = "noeviction"
  }

  tags = local.tags
}

resource "aws_security_group" "orders_redis" {
  name        = "${local.name}-orders-redis"
  description = "ElastiCache for orders and payments"
  vpc_id      = module.vpc.vpc_id

  tags = merge(local.tags, { Name = "${local.name}-orders-redis" })
}

# EKS Auto Modeのノードは、クラスタのセキュリティグループを使う
resource "aws_vpc_security_group_ingress_rule" "orders_redis" {
  security_group_id            = aws_security_group.orders_redis.id
  referenced_security_group_id = module.eks.cluster_primary_security_group_id
  description                  = "From EKS nodes"
  ip_protocol                  = "tcp"
  from_port                    = 6379
  to_port                      = 6379

  tags = local.tags
}

resource "random_password" "orders_redis" {
  length  = 32
  special = false # URLに埋め込むため
}

resource "aws_elasticache_replication_group" "orders" {
  replication_group_id = "${local.name}-orders"
  description          = "Idempotency records of orders and payments"

  engine               = "valkey"
  engine_version       = "8.1"
  node_type            = "cache.t4g.micro"
  port                 = 6379
  parameter_group_name = aws_elasticache_parameter_group.orders.name

  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true

  subnet_group_name  = aws_elasticache_subnet_group.orders.name
  security_group_ids = [aws_security_group.orders_redis.id]

  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  auth_token                 = random_password.orders_redis.result

  apply_immediately = true

  tags = local.tags
}

resource "kubernetes_secret_v1" "orders_redis" {
  metadata {
    name      = "orders-redis"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }

  data = {
    url = "rediss://:${random_password.orders_redis.result}@${aws_elasticache_replication_group.orders.primary_endpoint_address}:6379"
  }

  type = "Opaque"
}
