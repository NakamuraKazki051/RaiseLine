# Spring Boot を Fargate（サーバーの管理が要らないコンテナの実行環境）で動かす
# イメージは自分では作らない。公開の Java のイメージに、S3 に置いた app.jar を起動のたびに入れて動かす

locals {
  app_origin = "https://${aws_cloudfront_distribution.app.domain_name}"

  # Parameter Store から、起動時にコンテナの環境変数へ入れる値
  app_secrets = merge(
    {
      DB_PASSWORD       = aws_ssm_parameter.db_password.arn
      JWT_SECRET        = aws_ssm_parameter.jwt_secret.arn
      APP_ORIGIN_SECRET = aws_ssm_parameter.origin_secret.arn
    },
    # 確認メールを送る Gmail。Terraform の外で作る（state に入れないため。README を参照）
    # 無いものを指定するとタスクが起動しないので、登録してあるときだけ入れる（up.ps1 が調べる）
    var.mail_configured ? {
      MAIL_USERNAME = "${local.parameter_prefix}/mail/username"
      MAIL_PASSWORD = "${local.parameter_prefix}/mail/password"
    } : {}
  )
  parameter_prefix = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project}"

  log_options = {
    awslogs-region        = var.region
    awslogs-group         = aws_cloudwatch_log_group.app.name
    awslogs-stream-prefix = "app"
    # ログを送れないときも、アプリを止めない
    mode = "non-blocking"
  }
}

# 自分の CloudFront を通ったことの証明。アプリがこの値を確かめる（OriginSecretFilter）
# 環境を作り直すたびに変わる。CloudFront の設定に必要なので state に残る
resource "random_password" "origin_secret" {
  length  = 40
  special = false
}

# ログインの JWT に署名する鍵。環境を作り直すたびに変わる（そのときは全員がログインし直す）
resource "random_password" "jwt_secret" {
  length  = 64
  special = false
}

resource "aws_ssm_parameter" "origin_secret" {
  name  = "/${var.project}/app/origin-secret"
  type  = "SecureString"
  value = random_password.origin_secret.result
}

resource "aws_ssm_parameter" "jwt_secret" {
  name  = "/${var.project}/app/jwt-secret"
  type  = "SecureString"
  value = random_password.jwt_secret.result
}

resource "aws_ecs_cluster" "app" {
  name = var.project

  # 有料の詳しい監視は使わない（CPU とメモリの使用率は無料で取れる）
  setting {
    name  = "containerInsights"
    value = "disabled"
  }
}

resource "aws_ecs_task_definition" "app" {
  family                   = "${var.project}-app"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  # ARM は x86 より2割安い
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "ARM64"
  }

  volume {
    name = "jar"
  }

  container_definitions = jsonencode([
    {
      # 先に動いて app.jar を取ってくる。終わったら app が起動する
      name        = "fetch-jar"
      image       = "public.ecr.aws/aws-cli/aws-cli:2.37.10"
      essential   = false
      command     = ["s3", "cp", "--only-show-errors", "s3://${aws_s3_bucket.artifacts.bucket}/app.jar", "/jar/app.jar"]
      environment = [{ name = "AWS_REGION", value = var.region }]
      mountPoints = [{ sourceVolume = "jar", containerPath = "/jar", readOnly = false }]
      logConfiguration = {
        logDriver = "awslogs"
        options   = local.log_options
      }
    },
    {
      name      = "app"
      image     = "public.ecr.aws/docker/library/eclipse-temurin:25-jre"
      essential = true
      command   = ["java", "-Xmx512m", "-Xss512k", "-XX:MaxMetaspaceSize=192m", "-jar", "/jar/app.jar"]
      dependsOn = [{ containerName = "fetch-jar", condition = "SUCCESS" }]
      environment = [for name, value in {
        AWS_REGION  = var.region
        TZ          = "Asia/Tokyo"
        DB_URL      = "jdbc:mysql://${aws_db_instance.db.address}:3306/${aws_db_instance.db.db_name}"
        DB_USERNAME = aws_db_instance.db.username
        # 投稿の画像は S3 に置く（バケットは storage/ の Terraform で作ってある）
        IMAGES_S3_BUCKET = data.aws_s3_bucket.images.bucket
        # ブラウザとは https でつなぐので、ログインの Cookie を https でしか送らないようにする
        SESSION_COOKIE_SECURE = "true"
        # アプリには http で届くので、ブラウザの Origin（https）が別のサイトに見える。同じサイトだと教える
        APP_CORS_ALLOWED_ORIGINS = local.app_origin
        # 確認メールのリンクの先
        APP_PUBLIC_URL = local.app_origin
        # API 仕様書（Swagger UI）はローカルだけで使う
        API_DOCS_ENABLED = "false"
        # 1つの IP から1時間に登録できる回数
        REGISTER_PER_HOUR = "5"
        # 管理者（通報を見て対応する人）のユーザー名。terraform.tfvars の admin_usernames
        ADMIN_USERNAMES = var.admin_usernames
        # ログは1行1件の JSON で出す（項目は docs/monitoring.md）
        LOGGING_STRUCTURED_FORMAT_CONSOLE = "logstash"
      } : { name = name, value = value }]
      secrets      = [for name, arn in local.app_secrets : { name = name, valueFrom = arn }]
      portMappings = [{ containerPort = 8080, protocol = "tcp" }]
      mountPoints  = [{ sourceVolume = "jar", containerPath = "/jar", readOnly = true }]
      logConfiguration = {
        logDriver = "awslogs"
        options   = local.log_options
      }
    },
  ])
}

resource "aws_ecs_service" "app" {
  name            = "${var.project}-app"
  cluster         = aws_ecs_cluster.app.id
  task_definition = aws_ecs_task_definition.app.arn
  launch_type     = "FARGATE"

  # 作った直後は app.jar がまだ無いので0個。deploy.ps1 が S3 に置いてから1個にする。
  # つながり（WebSocket）や回数制限をアプリのメモリに持つので、2個以上にはしない
  desired_count = 0

  # デプロイでは、新しいタスクが動いてから古いものを止める
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  health_check_grace_period_seconds  = 240

  # 起動に失敗し続けたら、繰り返すのをやめる
  deployment_circuit_breaker {
    enable   = true
    rollback = false
  }

  network_configuration {
    subnets          = data.aws_subnets.default.ids
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "app"
    container_port   = 8080
  }

  lifecycle {
    ignore_changes = [desired_count]
  }

  depends_on = [aws_lb_listener.http, aws_iam_role_policy.execution, aws_iam_role_policy.task]
}

data "aws_iam_policy_document" "assume_ecs_tasks" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# ECS がタスクを起動するときに使うロール。このアプリの秘密の値を読み、ログを送るだけ
resource "aws_iam_role" "execution" {
  name               = "${var.project}-ecs-execution"
  assume_role_policy = data.aws_iam_policy_document.assume_ecs_tasks.json
}

resource "aws_iam_role_policy" "execution" {
  name = "start-task"
  role = aws_iam_role.execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameters"
        Resource = ["${local.parameter_prefix}/db/*", "${local.parameter_prefix}/app/*", "${local.parameter_prefix}/mail/*"]
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.app.arn}:*"
      },
    ]
  })
}

# アプリ自身が使うロール。app.jar を読むことと、画像のバケットの post-images/ の中だけの読み書き・削除
resource "aws_iam_role" "task" {
  name               = "${var.project}-ecs-task"
  assume_role_policy = data.aws_iam_policy_document.assume_ecs_tasks.json
}

# 投稿の画像（F-14）のバケット。storage/ の別の Terraform で作ってある（down.ps1 で消さないため）
data "aws_s3_bucket" "images" {
  bucket = "${var.project}-images-${data.aws_caller_identity.current.account_id}"
}

resource "aws_iam_role_policy" "task" {
  name = "app"
  role = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.artifacts.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${data.aws_s3_bucket.images.arn}/post-images/*"
      },
      {
        # 無い画像を読んだとき、「権限が無い(403)」ではなく「無い(404)」と返してもらうために要る
        Effect    = "Allow"
        Action    = "s3:ListBucket"
        Resource  = data.aws_s3_bucket.images.arn
        Condition = { StringLike = { "s3:prefix" = "post-images/*" } }
      },
    ]
  })
}
