# CloudFront と Fargate の間に置くロードバランサー（ALB）。タスクが入れ替わって IP が変わっても、届け先を追いかける
# 非公開（internal）なので、インターネットからは直接開けない。CloudFront は VPC オリジンで、AWS の中の通信でつなぐ

resource "aws_security_group" "alb" {
  name        = "${var.project}-alb"
  description = "Internal ALB. 80 from CloudFront only."
  vpc_id      = data.aws_vpc.default.id
}

# AWS が管理している CloudFront の送信元 IP の一覧
data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

resource "aws_vpc_security_group_ingress_rule" "alb_from_cloudfront" {
  security_group_id = aws_security_group.alb.id
  description       = "http from CloudFront"
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront.id
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_app" {
  security_group_id            = aws_security_group.alb.id
  description                  = "http to app tasks"
  referenced_security_group_id = aws_security_group.app.id
  from_port                    = 8080
  to_port                      = 8080
  ip_protocol                  = "tcp"
}

resource "aws_lb" "app" {
  name               = "${var.project}-alb"
  internal           = true
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = data.aws_subnets.default.ids

  # WebSocket は画面が25秒ごとに ping を送るので、それより長ければ切れない
  idle_timeout = 120

  # X-Forwarded-For に ALB が CloudFront の IP を足さないようにする。
  # アプリ（ClientIp）は「最後の1つ」を、CloudFront が足した利用者の IP として読む
  xff_header_processing_mode = "preserve"
}

resource "aws_lb_target_group" "app" {
  name        = "${var.project}-app"
  port        = 8080
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = data.aws_vpc.default.id

  # 止めるタスクへの通信を待つ時間。既定の300秒だとデプロイが長くなる
  deregistration_delay = 15

  # 秘密のヘッダー（OriginSecretFilter）が無いので、アプリが動いていれば 403 を返す
  health_check {
    path                = "/api/auth/me"
    matcher             = "403"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 4
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}
