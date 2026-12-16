output "app_url" {
  description = "ブラウザで開くURL（CloudFront の https）"
  value       = "https://${aws_cloudfront_distribution.app.domain_name}/"
}

output "db_endpoint" {
  description = "RDSの接続先。アプリのタスクからだけ接続できる"
  value       = aws_db_instance.db.address
}

output "artifacts_bucket" {
  description = "app.jar を置くS3バケット（deploy.ps1 が使う）"
  value       = aws_s3_bucket.artifacts.bucket
}

output "web_bucket" {
  description = "画面のファイルを置くS3バケット（deploy.ps1 が使う）"
  value       = aws_s3_bucket.web.bucket
}

output "cluster" {
  description = "ECS のクラスター（deploy.ps1 が使う）"
  value       = aws_ecs_cluster.app.name
}

output "service" {
  description = "ECS のサービス（deploy.ps1 が使う）"
  value       = aws_ecs_service.app.name
}

output "distribution_id" {
  description = "CloudFront の ID（deploy.ps1 がキャッシュを消すのに使う）"
  value       = aws_cloudfront_distribution.app.id
}
