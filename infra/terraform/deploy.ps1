#Requires -Version 7
# 画面と API をビルドして、AWS にデプロイする。
# 流れ: ローカルでビルド → app.jar と画面を S3 に置く → Fargate のタスクを新しいものに入れ替える
# 使い方:  ./deploy.ps1             （ビルドしてデプロイ）
#          ./deploy.ps1 -SkipBuild  （ビルド済みのものをそのまま使う）
param([switch]$SkipBuild)

$ErrorActionPreference = 'Stop'
$tf = "$env:USERPROFILE\tools\terraform\terraform.exe"
$region = 'ap-northeast-1'
Set-Location $PSScriptRoot
# 失敗したときに表示するログを文字化けさせない
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$env:AWS_CLI_OUTPUT_ENCODING = 'utf-8'
$repo = (Resolve-Path "$PSScriptRoot\..\..").Path

aws sts get-caller-identity --output text *> $null
if ($LASTEXITCODE -ne 0) { throw 'AWSにログインしていません。aws login を実行してから、もう一度実行してください。' }

$artifacts = & $tf output -raw artifacts_bucket 2>$null
$web = & $tf output -raw web_bucket 2>$null
$cluster = & $tf output -raw cluster 2>$null
$service = & $tf output -raw service 2>$null
$url = & $tf output -raw app_url 2>$null
if (-not $artifacts -or -not $web -or -not $service -or -not $url) { throw '環境がありません。先に ./up.ps1 を実行してください。' }

# 1. ビルド。Java 25 / Maven はこのPCの ~/tools にあるもの。テストは PR のときに流すので、ここでは省く
$jar = "$repo\backend\target\sns-api-0.1.0.jar"
$dist = "$repo\frontend\dist"
if (-not $SkipBuild) {
    Write-Host 'ビルドしています（2〜3分）'
    Push-Location "$repo\frontend"
    try {
        npm run build --silent
        if ($LASTEXITCODE -ne 0) { throw '画面のビルドに失敗しました。' }
    } finally {
        Pop-Location
    }
    $env:JAVA_HOME = "$env:USERPROFILE\tools\jdk-25.0.4.1+1"
    $env:MAVEN_OPTS = '-Xmx384m -XX:+UseSerialGC'
    & "$env:USERPROFILE\tools\apache-maven-3.9.16\bin\mvn.cmd" -q -o -f "$repo\backend\pom.xml" package -DskipTests
    if ($LASTEXITCODE -ne 0) { throw 'ビルドに失敗しました。' }
}
if (-not (Test-Path $jar)) { throw "jar がありません: $jar" }
if (-not (Test-Path "$dist\index.html")) { throw "画面のビルド結果がありません: $dist" }

# 2. API。app.jar を置いて、タスクを入れ替える（新しいタスクが動いてから、古いタスクが止まる）
Write-Host 'API を入れ替えています（起動に3〜5分）'
aws s3 cp $jar "s3://$artifacts/app.jar" --region $region --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'app.jar のアップロードに失敗しました。' }
$deployment = aws ecs update-service --region $region --cluster $cluster --service $service --desired-count 1 --force-new-deployment `
    --query "service.deployments[?status=='PRIMARY'].id | [0]" --output text
if ($LASTEXITCODE -ne 0) { throw 'デプロイを始められませんでした。' }

$state = ''
for ($i = 0; $i -lt 90; $i++) {
    Start-Sleep 10
    $state = aws ecs describe-services --region $region --cluster $cluster --services $service `
        --query "services[0].deployments[?id=='$deployment'].rolloutState | [0]" --output text
    if ($state -in 'COMPLETED', 'FAILED') { break }
}
if ($state -ne 'COMPLETED') {
    aws ecs describe-services --region $region --cluster $cluster --services $service --query 'services[0].events[:5].message' --output text | Write-Host
    aws logs tail /sns-app/app --region $region --since 15m --format short | Select-Object -Last 40 | Write-Host
    throw "API を起動できませんでした（$state）。上のログを確認してください。"
}

# 3. 画面。名前に中身のハッシュが入るファイルは長くキャッシュし、index.html は毎回確かめてもらう。
#    開いたままの古い画面が困らないよう、前のファイルは消さない（down.ps1 でバケットごと消える）
Write-Host '画面をアップロードしています'
#    種類（Content-Type）は必ず指定する。aws CLI に任せると Windows の設定から決めるので、.js が text/plain になり、
#    ブラウザが実行を断って画面が真っ白になる
$types = @{
    '.html' = 'text/html; charset=utf-8'; '.js' = 'text/javascript; charset=utf-8'; '.css' = 'text/css; charset=utf-8'
    '.json' = 'application/json'; '.svg' = 'image/svg+xml'; '.png' = 'image/png'; '.jpg' = 'image/jpeg'; '.ico' = 'image/x-icon'
    '.webp' = 'image/webp'; '.woff2' = 'font/woff2'; '.txt' = 'text/plain; charset=utf-8'; '.webmanifest' = 'application/manifest+json'
}
# index.html は最後に置く（新しい画面が、まだ無いファイルを読みに行かないように）
$files = Get-ChildItem $dist -Recurse -File | Sort-Object { $_.Name -eq 'index.html' }
foreach ($file in $files) {
    $key = [IO.Path]::GetRelativePath($dist, $file.FullName).Replace('\', '/')
    $type = $types[$file.Extension.ToLower()]
    if (-not $type) { throw "種類の分からないファイルです。deploy.ps1 の `$types に足してください: $key" }
    $cache = if ($key.StartsWith('assets/')) { 'public,max-age=31536000,immutable' } else { 'no-cache' }
    aws s3 cp $file.FullName "s3://$web/$key" --region $region --only-show-errors --content-type $type --cache-control $cache
    if ($LASTEXITCODE -ne 0) { throw "画面のアップロードに失敗しました: $key" }
}
# 同じ名前のファイルを直したときも、古いものが CloudFront に残らないようにする（月1,000件まで無料）
$distribution = & $tf output -raw distribution_id
aws cloudfront create-invalidation --distribution-id $distribution --paths '/*' --query Invalidation.Id --output text *> $null
if ($LASTEXITCODE -ne 0) { throw 'CloudFront のキャッシュを消せませんでした。' }

# 4. CloudFront を通して確かめる。ログインなしの /api/auth/me は 401、画面は 200、画面のプログラムは JavaScript として届くこと
$api = ''; $page = ''; $script = ''
$js = (Get-ChildItem "$dist\assets\*.js" | Select-Object -First 1).Name
for ($i = 0; $i -lt 30; $i++) {
    $api = curl.exe -s -o NUL -w '%{http_code}' "${url}api/auth/me"
    $page = curl.exe -s -o NUL -w '%{http_code}' "${url}login"
    $script = curl.exe -s -o NUL -w '%{http_code} %{content_type}' "${url}assets/$js"
    if ($api -eq '401' -and $page -eq '200' -and $script -like '200 text/javascript*') { break }
    Start-Sleep 10
}
if ($api -ne '401' -or $page -ne '200' -or $script -notlike '200 text/javascript*') {
    throw "CloudFront から開けません（API: $api、画面: $page、画面のプログラム: $script）。"
}
Write-Host "デプロイしました: $url"
