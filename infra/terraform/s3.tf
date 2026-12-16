# deploy.ps1 がビルドしたファイルを置く場所。どちらもインターネットには公開しない
# 中身はビルドし直せるものだけなので、down.ps1 で環境ごと消してよい（force_destroy）
locals {
  buckets = {
    # app.jar。タスクが起動のたびに取りに行く
    artifacts = "${var.project}-artifacts-${data.aws_caller_identity.current.account_id}"
    # 画面（frontend/dist）。CloudFront だけが読む
    web = "${var.project}-web-${data.aws_caller_identity.current.account_id}"
  }
}

resource "aws_s3_bucket" "artifacts" {
  bucket        = local.buckets.artifacts
  force_destroy = true
}

resource "aws_s3_bucket" "web" {
  bucket        = local.buckets.web
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "deploy" {
  for_each = { artifacts = aws_s3_bucket.artifacts.id, web = aws_s3_bucket.web.id }

  bucket                  = each.value
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "deploy" {
  for_each = { artifacts = aws_s3_bucket.artifacts.id, web = aws_s3_bucket.web.id }

  bucket = each.value

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# 画面のバケットは、自分の CloudFront からだけ読める
resource "aws_s3_bucket_policy" "web" {
  bucket = aws_s3_bucket.web.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowCloudFront"
      Effect    = "Allow"
      Principal = { Service = "cloudfront.amazonaws.com" }
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.web.arn}/*"
      Condition = { StringEquals = { "AWS:SourceArn" = aws_cloudfront_distribution.app.arn } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.deploy]
}
