# =============================================
# SQL Server インデックス断片化チェック & 再構築
# 閾値: 30%以上でREBUILD、10%以上でREORGANIZE
# =============================================

# ---- パラメータ設定ここから ----
$SqlServer   = "localhost"          # SQL Serverのホスト名
$Database    = "SAMPLE_DB"            # 対象データベース名

$ThresholdRebuild    = 30.0         # REBUILD閾値（%）
$ThresholdReorganize = 10.0         # REORGANIZE閾値（%）

$SmtpServer  = "smtp.example.jp"
$SmtpPort    = 587
$MailFrom    = "system-server@example.co.jp"
$MailTo      = "system-group@example.co.jp"
$SmtpUser    = "user@example.co.jp"
$SmtpPass    = $env:SMTP_PASS       # ユーザーの環境変数に設定
# ---- パラメータ設定ここまで ----

$LogDir = "D:\Logs\IndexMaintenance"
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$LogFile = Join-Path $LogDir "$(Get-Date -Format 'yyyyMMdd_HHmmss').log"

$Results  = @()   # 結果格納用メール本文に使用

# ログ出力関数
function Write-Log {
    param([string]$Message)
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message"
    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}

# メール送信関数
function Send-ResultMail {
    param(
        [string]$Subject,
        [string]$Body
    )
    $MailParams = @{
        SmtpServer  = $SmtpServer
        Port        = $SmtpPort
        From        = $MailFrom
        To          = $MailTo
        Subject     = $Subject
        Body        = $Body
        Credential  = New-Object System.Management.Automation.PSCredential(
                          $SmtpUser,
                          (ConvertTo-SecureString $SmtpPass -AsPlainText -Force)
                      )
        UseSsl      = $true
        Encoding    = [System.Text.Encoding]::UTF8
    }
    Send-MailMessage @MailParams
    Write-Log "メール送信完了 → $MailTo"
}

# ---- 断片化チェック用クエリ ----
# 低い閾値となるREORGANIZEで絞り込み、結果に応じて再構築か再構成か分岐する
$FragmentationCheckQuery = @"
SELECT
    OBJECT_SCHEMA_NAME(i.object_id)  AS SchemaName,
    OBJECT_NAME(i.object_id)         AS TableName,
    i.name                           AS IndexName,
    stat.avg_fragmentation_in_percent   AS Fragmentation
FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') stat
INNER JOIN sys.indexes i
    ON stat.object_id = i.object_id
    AND stat.index_id = i.index_id
WHERE stat.avg_fragmentation_in_percent >= $ThresholdReorganize
    AND i.index_id > 0        -- インデックスなしのテーブルは除外
    AND stat.page_count  > 100   -- ページ数が少ないインデックスは除外
ORDER BY stat.avg_fragmentation_in_percent DESC
"@

# ---- 処理開始 ----
Write-Log "===== 処理開始 DB: $Database ====="

try {
    $fragmentedIndexes = Invoke-Sqlcmd -ServerInstance $SqlServer -Database $Database `
                             -Query $FragmentationCheckQuery -ErrorAction Stop

    if (-not $fragmentedIndexes) {
        Write-Log "[処理終了]対象なし。処理終了。"
        exit 0
    }

    foreach ($idx in $fragmentedIndexes) {
        $frag   = [math]::Round($idx.Fragmentation, 1)
        $target = "[$($idx.SchemaName)].[$($idx.TableName)]"
        $iname  = "[$($idx.IndexName)]"

        if ($frag -ge $ThresholdRebuild) {
            $action = "REBUILD"
            $sql    = "ALTER INDEX $iname ON $target REBUILD WITH (ONLINE = OFF)" # 深夜実行のためONLINE = OFFで問題なし
        } else {
            $action = "REORGANIZE"
            $sql    = "ALTER INDEX $iname ON $target REORGANIZE"
        }

        Write-Log "$action 開始: $target $iname (断片化率: $frag%)"

        try {
            Invoke-Sqlcmd -ServerInstance $SqlServer -Database $Database `
                          -Query $sql -QueryTimeout 3600 -ErrorAction Stop
            $status = "成功"
            Write-Log "$action 完了: $iname"
        } catch {
            $status = "失敗: $($_.Exception.Message)"
            Write-Log "[エラー] $iname $status"
        }

        # メール用に記録
        $Results += [PSCustomObject]@{
            TableName       = "$($idx.SchemaName).$($idx.TableName)"
            IndexName       = $idx.IndexName
            Fragmentation   = "$frag%"
            Action          = $action
            Status          = $status
        }
    }

    # ---- メール通知 ----
    $hasError = $Results | Where-Object { $_.Status -ne "成功" }
    $prefix   = if ($hasError) { "一部失敗" } else { "正常完了" }

    # ---- メール本文の組み立て ----
    $Body = "インデックスメンテナンス結果`n"
    $Body += "($(Get-Date -Format 'yyyy/MM/dd HH:mm'))`n"
    $Body += "=" * 50 + "`n"
    $Body += "[処理インデックス一覧]`n"

    foreach ($r in $Results) {
        $Body += "■$($r.TableName)`n"
        $Body += "  インデックス名 : $($r.IndexName)`n"
        $Body += "  断片化率       : $($r.Fragmentation)`n"
        $Body += "  処理           : $($r.Action)（$($r.Status)）`n"
    }

    $Body += "=" * 50 + "`n"
    $Body += "ログファイル: $LogFile"

    # ---- メール送信 ----
    Send-ResultMail `
        -Subject "[$prefix]インデックスメンテナンス - $Database ($(Get-Date -Format 'yyyy/MM/dd'))" `
        -Body $Body
    Write-Log "[処理結果]$prefix。処理対象:$($Results.Count)件 "

} catch {
    $errMsg = $_.Exception.Message
    Write-Log "[処理エラー] $errMsg"
    Send-ResultMail `
        -Subject "[処理エラー] SQLメンテナンス失敗 - $Database ($(Get-Date -Format 'yyyy/MM/dd'))" `
        -Body "インデックスメンテナンスにおいて、以下のエラーが発生しました。`n`n$errMsg`n`nログ: $LogFile"
    exit 1
}

Write-Log "===== 処理完了 ====="