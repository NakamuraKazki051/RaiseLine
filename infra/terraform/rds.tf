# RDS（MySQL）。無料枠の範囲：db.t4g.micro / シングルAZ / ストレージ20GB
# インターネットからは接続できず、アプリ（Fargate のタスク）からだけ 3306番で接続できる
# テーブルはアプリの起動時に Flyway が作る（backend/src/main/resources/db/migration）

resource "aws_db_subnet_group" "db" {
  name       = "${var.project}-db"
  subnet_ids = data.aws_subnets.default.ids
}

resource "aws_security_group" "db" {
  name        = "${var.project}-db"
  description = "MySQL from the app tasks only"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_app" {
  security_group_id            = aws_security_group.db.id
  description                  = "MySQL from app tasks"
  referenced_security_group_id = aws_security_group.app.id
  from_port                    = 3306
  to_port                      = 3306
  ip_protocol                  = "tcp"
}

# パスワードは apply の間だけ作られ、state にもGitにも残らない（ephemeral + write-only）
ephemeral "random_password" "db" {
  length  = 32
  special = false
}

# タスクの起動時に ECS が読むための保管場所。Parameter Store の標準パラメータは無料
# （Secrets Manager は1つあたり月0.4ドルかかるので使わない）
resource "aws_ssm_parameter" "db_password" {
  name             = "/${var.project}/db/password"
  type             = "SecureString"
  value_wo         = ephemeral.random_password.db.result
  value_wo_version = var.db_password_version
}

resource "aws_db_instance" "db" {
  identifier     = "${var.project}-db"
  engine         = "mysql"
  engine_version = "8.4"
  instance_class = var.db_instance_class

  allocated_storage = 20
  storage_type      = "gp2"
  storage_encrypted = true

  db_name             = "snsapp"
  username            = "snsapp"
  password_wo         = ephemeral.random_password.db.result
  password_wo_version = var.db_password_version

  db_subnet_group_name   = aws_db_subnet_group.db.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = false

  # 自動バックアップは1日分だけ（無料枠のバックアップ容量 20GB に収める）
  backup_retention_period = 1

  # 有料になりうる監視機能は使わない
  performance_insights_enabled = false
  monitoring_interval          = 0

  auto_minor_version_upgrade = true
  apply_immediately          = true

  # 使うときだけ作る運用のため、消す前のスナップショットは down.ps1 が取り、up.ps1 がそこから復元する
  # （terraform destroy を直接実行すると、スナップショットを取らずにDBごと消える）
  snapshot_identifier = var.db_snapshot_identifier
  skip_final_snapshot = true
  deletion_protection = false

  lifecycle {
    # 作ったあとに復元元の指定が変わっても、DBを作り直さない
    ignore_changes = [snapshot_identifier]
  }
}
