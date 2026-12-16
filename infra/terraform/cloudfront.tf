# 入り口。ブラウザとの間を HTTPS にし、画面は S3 から、/api/* は Fargate のアプリから返す
# 証明書は CloudFront の標準のもの（xxxx.cloudfront.net）なので、独自ドメインは要らない
# 画面と API が同じオリジンなので、ログインの Cookie がそのまま使える

# AWS が用意している設定。ID は AWS の全アカウントで共通
locals {
  cache_policy_caching_optimized  = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  cache_policy_caching_disabled   = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"
  origin_request_policy_all       = "216adef6-5c7f-47e4-b989-5492eafa07d3"
  response_headers_policy_default = "67f7725c-6f97-4210-82d7-5512b31e9d03"
}

resource "aws_cloudfront_origin_access_control" "web" {
  name                              = "${var.project}-web"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# 非公開の ALB に、インターネットを通らずにつなぐ（VPC オリジン。追加料金なし）
resource "aws_cloudfront_vpc_origin" "app" {
  vpc_origin_endpoint_config {
    name                   = "${var.project}-alb"
    arn                    = aws_lb.app.arn
    http_port              = 80
    https_port             = 443
    origin_protocol_policy = "http-only"

    origin_ssl_protocols {
      items    = ["TLSv1.2"]
      quantity = 1
    }
  }

  depends_on = [aws_lb_listener.http]
}

# /@ユーザー名 や /posts/1 を直接開いたときも index.html を返す。どの画面を出すかは React Router が決める
resource "aws_cloudfront_function" "spa" {
  name    = "${var.project}-spa"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = <<-JS
    function handler(event) {
      var request = event.request;
      // 拡張子があるもの（/assets/index-xxxx.js など）は、そのまま S3 から返す
      if (!/\.[A-Za-z0-9]+$/.test(request.uri)) {
        request.uri = '/index.html';
      }
      return request;
    }
  JS
}

resource "aws_cloudfront_distribution" "app" {
  enabled             = true
  comment             = var.project
  is_ipv6_enabled     = false
  default_root_object = "index.html"
  # 日本のエッジを含む中で、いちばん範囲の狭いクラス
  price_class = "PriceClass_200"

  origin {
    origin_id                = "web"
    domain_name              = aws_s3_bucket.web.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.web.id
  }

  origin {
    origin_id   = "app"
    domain_name = aws_lb.app.dns_name

    custom_header {
      name  = "X-Origin-Verify"
      value = random_password.origin_secret.result
    }

    vpc_origin_config {
      vpc_origin_id = aws_cloudfront_vpc_origin.app.id
    }
  }

  # 画面。どれだけキャッシュしてよいかは、deploy.ps1 がファイルごとに付ける（Cache-Control）
  default_cache_behavior {
    target_origin_id           = "web"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = local.cache_policy_caching_optimized
    response_headers_policy_id = local.response_headers_policy_default

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.spa.arn
    }
  }

  # API と WebSocket（/api/ws）。人によって中身が変わるのでキャッシュしない。Cookie もヘッダーもそのまま渡す
  ordered_cache_behavior {
    path_pattern               = "/api/*"
    target_origin_id           = "app"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods             = ["GET", "HEAD"]
    cache_policy_id            = local.cache_policy_caching_disabled
    origin_request_policy_id   = local.origin_request_policy_all
    response_headers_policy_id = local.response_headers_policy_default
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}
