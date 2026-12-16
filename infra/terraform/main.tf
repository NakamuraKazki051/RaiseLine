# EC2（自分で管理するサーバー）を使わない構成
#   ブラウザ ─HTTPS→ CloudFront ┬ 画面        → S3（web.tf）
#                               └ /api/*      → ALB（非公開、alb.tf）→ Fargate の Spring Boot（ecs.tf）→ RDS（rds.tf）
#
# 料金を抑えるための方針
# - 無料プランのクレジットで動かす。使うときだけ up.ps1 で作り、終わったら down.ps1 で消す
# - VPC は最初からあるデフォルトVPCを使い、NATゲートウェイ（1時間 0.06ドルほど）は作らない。
#   代わりにタスクへパブリックIPを付けて外（イメージの取得、S3、Gmail）へ出る。入ってくる通信は ALB からだけ許す

data "aws_caller_identity" "current" {}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# アプリ（Fargate のタスク）のセキュリティグループ
resource "aws_security_group" "app" {
  name        = "${var.project}-app"
  description = "App tasks. 8080 from the ALB only."
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "app_from_alb" {
  security_group_id            = aws_security_group.app.id
  description                  = "http from ALB"
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = 8080
  to_port                      = 8080
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "app_all" {
  security_group_id = aws_security_group.app.id
  description       = "Outbound for container images, S3, SSM, RDS and Gmail"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
