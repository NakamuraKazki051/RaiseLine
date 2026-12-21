# AWS 環境（Terraform）

RaiseLine を、EC2（自分で管理するサーバー）を使わずに AWS で動かします。無料プランのクレジットで動かし、**使うときだけ作って、終わったら消します**。

## 構成

```
ブラウザ ──HTTPS──▶ CloudFront ─┬─ 画面 ──▶ S3（非公開。CloudFront だけが読める）
                                └─ /api/* ─▶ ALB（非公開）──▶ Fargate の Spring Boot ──3306──▶ RDS（MySQL）
                                                                   └──▶ S3（投稿の画像）
```

画面と API は同じオリジンなので、ログインの Cookie がそのまま使えます。CloudFront は ALB に「VPC オリジン」でつなぐので、ALB はインターネットに公開しません。

## 作られるもの

| リソース | 内容 |
|---|---|
| CloudFront | 入り口。HTTPS にし、`/api/*` だけをアプリへ渡す。証明書は標準のもの（`xxxx.cloudfront.net`）。`/posts/1` などを直接開くと `index.html` を返す（CloudFront Functions） |
| S3（画面） | `frontend/dist` の中身。非公開・暗号化。環境と一緒に消える |
| S3（デプロイ用） | `app.jar`。タスクが起動のたびに取りに行く。非公開・暗号化。環境と一緒に消える |
| S3（画像） | 投稿の画像（`post-images/`）。非公開・暗号化・https のみ。**`storage/` の別の Terraform で作り、`down.ps1` では消さない**（投稿は DB のスナップショットで残るので、画像も残す）。消すには `prevent_destroy` を外してから `storage/` で destroy する |
| ALB | 非公開のロードバランサー。CloudFront からの80番だけを受ける |
| ECS（Fargate） | アプリのタスク1つ。ARM、0.5 vCPU、メモリ1GB。イメージは公開の Java のもので、自分では作らない |
| RDS | MySQL 8.4、`db.t4g.micro`、シングルAZ、20GB（暗号化）、自動バックアップ1日分。アプリのタスクからだけ接続できる |
| Parameter Store | DB のパスワード、JWT の鍵、秘密のヘッダーの値（SecureString。無料） |
| IAM ロール | タスクの起動用（秘密の値を読む、ログを送る）と、アプリ用（`app.jar` を読む、画像の `post-images/` の中だけを読み書き・削除する） |
| CloudWatch | ログとアラーム（[`docs/monitoring.md`](../../docs/monitoring.md)） |

## アプリの設定（`ecs.tf`）

- `SESSION_COOKIE_SECURE=true`：ログインの Cookie に `Secure` を付ける
- `APP_CORS_ALLOWED_ORIGINS`：CloudFront の URL。アプリには `http` で届くので、これが無いと POST が 403 になる
- `JWT_SECRET`：ログインの JWT に署名する鍵。環境を作り直すたびに変わる（全員がログインし直す）
- `APP_ORIGIN_SECRET`：CloudFront が付ける秘密のヘッダー（`X-Origin-Verify`）の値。無いリクエストは 403
- `REGISTER_PER_HOUR=5`：1つの IP から1時間に登録できる回数
- `APP_PUBLIC_URL`：確認メールのリンクの先（CloudFront の URL）
- `MAIL_USERNAME`・`MAIL_PASSWORD`：確認メールを送る Gmail（下の「確認メールの送信」）

ALB は `X-Forwarded-For` を書き換えない設定（`preserve`）です。アプリは最後の1つを利用者の IP として読むので、ALB が足すと全員が同じ IP に見えてしまいます。

テーブルは、アプリの起動時に Flyway が作ります。DB のパスワードは `terraform apply` の間だけ作られ、state にも Git にも残りません（ephemeral + write-only）。

つながり（WebSocket）と回数の制限をアプリのメモリに持つので、タスクは1つです。デプロイで入れ替わるあいだだけ2つになります。

## 料金と注意点

東京の公式の料金表（2026-12-17）から計算した、動かしているあいだの料金です。

| もの | 1時間あたり |
|---|---|
| Fargate（ARM、0.5 vCPU、1GB） | 0.025 ドル |
| ALB | 0.024 ドル + わずかな従量 |
| RDS（db.t4g.micro） | 0.025 ドル |
| パブリック IPv4（タスクが外へ出るため） | 0.005 ドル |
| **合計** | **約0.08 ドル**（月20時間で約1.6ドル、つけっぱなしだと月約58ドル） |

- **ずっと無料の枠ではなく、無料プランのクレジットから引かれます。** 使い終わったら必ず `down.ps1` で消してください。消しているあいだは、DB のスナップショットと画像の保存だけです（ほぼ0円）
- NAT ゲートウェイ・Secrets Manager・Container Insights は使いません
- `terraform destroy` を直接実行すると、スナップショットを取らずに DB のデータが消えます。消すときは必ず `down.ps1` を使ってください
- CloudFront〜ALB〜アプリの間は http ですが、インターネットは通りません

## 使い方

前提：`aws login` でログインしていること。PowerShell 7（`pwsh`）で実行します。Terraform は `~/tools/terraform/terraform.exe` にあります。

```powershell
cd infra/terraform
./up.ps1       # 使うとき：環境を作り、アプリもデプロイする。終わるとURLが表示される
./deploy.ps1   # コードを変えたとき：ビルドして、今ある環境にデプロイし直す（3〜5分）
./down.ps1     # 使い終わったら：DBをスナップショットに保存してから、環境を全部消す（10分ほど）
```

| スクリプト | やること |
|---|---|
| `up.ps1` | 画像のバケットが無ければ作る（`storage/`）。最新のDBスナップショットがあれば、そこから RDS を復元して環境を作る（なければ空のDB）。そのあと `deploy.ps1` を実行してURLを表示する。`-SkipDeploy` を付けると作るだけ |
| `deploy.ps1` | 画面（`npm run build`）と `app.jar`（`mvn package`）をビルドして S3 に置き、Fargate のタスクを入れ替える。CloudFront から画面が 200、画面のプログラムが JavaScript として届き、ログインなしの `/api/auth/me` が 401 を返したら完了。`-SkipBuild` を付けるとビルドを省く |
| `down.ps1` | RDSのスナップショットを取り、完成を待ってから `terraform destroy` で全部消す（CloudFront も消える）。スナップショットに失敗したら何も消さずに止まる。スナップショットは最新の1つだけ残す（取り終えてから古いものを消すので、失敗しても前のものは残る）。CloudFront の反映待ちで消せなかったときは、反映が終わるのを待って自動で消し直す（最大3回） |

- **作り直すたびに URL（`xxxx.cloudfront.net`）が変わります。** `up.ps1` の最後に表示されるURLを使ってください
- 管理者やタスクの大きさなどを変えたい場合は、`terraform.tfvars.example` を `terraform.tfvars` という名前でコピーして編集します

## 確認メールの送信

新規登録の確認メールは Gmail から送ります。最初に1回だけ、次の準備が要ります。

1. Google アカウントで2段階認証を有効にし、アプリパスワードを作ります。
2. Gmail のアドレスとアプリパスワードを Parameter Store に入れます（公開リポジトリと Terraform の state に載せないためです）。`down.ps1` では消えません。

```powershell
aws ssm put-parameter --region ap-northeast-1 --type SecureString --name /sns-app/mail/username --value 'Gmail のアドレス'
aws ssm put-parameter --region ap-northeast-1 --type SecureString --name /sns-app/mail/password --value 'アプリパスワード'
```

- 値はタスクの起動時に読みます。値を変えたら `./deploy.ps1 -SkipBuild` でタスクを入れ替えてください。未登録のまま作った環境に初めて登録したときは、`up.ps1` をもう一度実行してください。
- 未登録のままだと、メールは送られず、リンクはアプリのログに出るだけです（`up.ps1` が警告します）。
- Gmail の送信数には1日の上限があります。受信者には送信元の Gmail アドレスが見えます。

## ログと状態を見る

サーバーが無いので、中に入る代わりにログと ECS の状態を見ます。

```powershell
aws logs tail /sns-app/app --region ap-northeast-1 --since 15m --follow
aws ecs describe-services --region ap-northeast-1 --cluster sns-app --services sns-app-app --query "services[0].events[:5].message"
```

## 品質チェック

```powershell
$tf = "$env:USERPROFILE\tools\terraform\terraform.exe"
$r = 'ap-northeast-1'

& $tf fmt -check -recursive   # 書式（何も表示されなければ OK）
& $tf validate                # 「Success! The configuration is valid.」なら OK
& $tf plan                    # 環境があるとき。「No changes.」なら、コンソールで手で変えたものはない

# RDS がインターネットに公開されていないこと（False なら OK）
aws rds describe-db-instances --region $r --db-instance-identifier sns-app-db --query "DBInstances[0].PubliclyAccessible"

# state にDBのパスワードが入っていないこと（0 なら OK）
$p = aws ssm get-parameter --region $r --name /sns-app/db/password --with-decryption --query Parameter.Value --output text
(Select-String -Path terraform.tfstate -Pattern $p -SimpleMatch).Count
Remove-Variable p

# ALB が非公開で、画面のバケットを直接開けないこと（internal と 403 なら OK）
aws elbv2 describe-load-balancers --region $r --names sns-app-alb --query "LoadBalancers[0].Scheme" --output text
curl.exe -s -o NUL -w "%{http_code}" "https://$(& $tf output -raw web_bucket).s3.$r.amazonaws.com/index.html"
```

`down.ps1` のあとの消し忘れ確認（どれも空なら OK。スナップショットは1つ）:

```powershell
aws ecs list-clusters --region $r --query clusterArns --output text
aws elbv2 describe-load-balancers --region $r --query "LoadBalancers[].LoadBalancerName" --output text
aws cloudfront list-vpc-origins --query "VpcOriginList.Items[].Name" --output text
aws rds describe-db-instances --region $r --query "DBInstances[].DBInstanceIdentifier" --output text
aws cloudfront list-distributions --query "DistributionList.Items[?Comment=='sns-app'].Id" --output text
aws rds describe-db-snapshots --region $r --snapshot-type manual --query "DBSnapshots[?starts_with(DBSnapshotIdentifier, 'sns-app-db-')].DBSnapshotIdentifier" --output text
```

## state について

`terraform.tfstate` と `storage/terraform.tfstate` には、作ったリソースの情報が入っています。このPCにだけ保存していて、Gitには入れません（`.gitignore` 済み）。消すと Terraform がリソースを管理できなくなるので、消さないでください。`terraform.tfstate` には、秘密のヘッダーの値も入っています（CloudFront の設定に必要なため）。DB のパスワードは入っていません。特に `storage/` の state は `down.ps1` のあとも画像のバケットを指しています。消すと、次の `up.ps1` がバケットを作ろうとして失敗します。
