variable "region" {
  description = "作成先のリージョン"
  type        = string
  default     = "ap-northeast-1"
}

variable "project" {
  description = "リソース名とタグに付ける名前"
  type        = string
  default     = "sns-app"
}

variable "task_cpu" {
  description = "アプリのタスクの CPU（1024 で 1 vCPU）。上げると料金も上がる"
  type        = number
  default     = 512
}

variable "task_memory" {
  description = "アプリのタスクのメモリ（MB）"
  type        = number
  default     = 1024
}

variable "db_instance_class" {
  description = "RDSのインスタンスクラス。無料枠の対象（db.t4g.micro / db.t3.micro）から選ぶ"
  type        = string
  default     = "db.t4g.micro"
}

variable "db_snapshot_identifier" {
  description = "RDSをこのスナップショットから復元して作る（up.ps1 が最新のものを自動で指定する）。null なら空のDBを作る"
  type        = string
  default     = null
}

variable "db_password_version" {
  description = "DBのパスワードを作り直したいときに1つ増やす（apply すると新しいパスワードに変わる）"
  type        = number
  default     = 1
}

variable "admin_usernames" {
  description = "管理者（通報を見て対応する人）のユーザー名。カンマ区切り。空なら誰もいない（terraform.tfvars で指定する）"
  type        = string
  default     = ""
}

variable "mail_configured" {
  description = "確認メールを送る Gmail を Parameter Store に登録してあるか（up.ps1 が調べて指定する）"
  type        = bool
  default     = true
}
