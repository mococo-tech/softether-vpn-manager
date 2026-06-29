#Requires -RunAsAdministrator
# Disconnect-SoftEther.ps1
# SoftEther VPN を切断し、ルーティング設定を復元する（スプリット／フルトンネル共用）

$ErrorActionPreference = "Stop"

# 設定ファイル読み込み
$configPath = Join-Path $PSScriptRoot "vpn-config.json"
if (-not (Test-Path $configPath)) {
    throw "設定ファイルが見つかりません: $configPath"
}
$config = Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json

$AccountName    = $config.AccountName
$VpnAdapterName = $config.VpnAdapterName
$VpnGateway     = $config.VpnGateway
$VpnCmd         = $config.VpnCmdPath

# vpncmd ヘルパー: Process を直接使い、終了コードを確実に取得する
function Invoke-VpnCmd {
    param([string[]]$CmdArgs)
    $argStr = "localhost /client /cmd " + ($CmdArgs -join " ")
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $VpnCmd
    $psi.Arguments = $argStr
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $null = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [PSCustomObject]@{ ExitCode = $p.ExitCode; Output = $stdout }
}

# VPN が接続中か確認
$vpnAdapter = Get-NetAdapter -Name $VpnAdapterName -ErrorAction SilentlyContinue
$isVpnUp = $vpnAdapter -and $vpnAdapter.Status -eq "Up"

if (-not $isVpnUp) {
    Write-Host "VPN は接続されていません。切断処理をスキップします。" -ForegroundColor Yellow
    # 接続試行中（再試行中）の場合は切断だけ行う
    Invoke-VpnCmd AccountDisconnect, $AccountName | Out-Null
    Write-Host "VPN切断コマンドを送信しました。" -ForegroundColor Green
    exit 0
}

# 1. 追加ルートを削除（スクリプトが追加したもののみ）
Write-Host "[1/4] VPN側ルートを削除中..." -ForegroundColor Cyan
foreach ($r in $config.VpnRoutes) {
    # VPNゲートウェイ経由のルートのみ削除（on-linkルートは残す）
    $target = Get-NetRoute -DestinationPrefix "$($r.Network)/$($r.Prefix)" -ErrorAction SilentlyContinue |
              Where-Object { $_.NextHop -eq $VpnGateway }
    if ($target) {
        cmd /c "route delete $($r.Network) mask $($r.Mask) $VpnGateway 2>nul" | Out-Null
        Write-Host "  削除: $($r.Network) / $($r.Mask) -> $VpnGateway" -ForegroundColor Gray
    } else {
        Write-Host "  スキップ (該当ルートなし): $($r.Network) / $($r.Mask)" -ForegroundColor DarkGray
    }
}

# 2. VPN経由のデフォルトルートを削除（存在する場合のみ）
Write-Host "[2/4] VPN経由のデフォルトルートを削除中..." -ForegroundColor Cyan
$vpnDefault = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
              Where-Object { $_.NextHop -eq $VpnGateway }
if ($vpnDefault) {
    cmd /c "route delete 0.0.0.0 mask 0.0.0.0 $VpnGateway 2>nul" | Out-Null
    Write-Host "  削除: 0.0.0.0/0 -> $VpnGateway" -ForegroundColor Gray
} else {
    Write-Host "  スキップ (VPN経由のデフォルトルートなし)" -ForegroundColor DarkGray
}

# 3. IPv6 を再有効化
if ($config.DisableIPv6) {
    Write-Host "[3/5] IPv6 を再有効化します: $VpnAdapterName" -ForegroundColor Cyan
    Enable-NetAdapterBinding -Name $VpnAdapterName -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
}

# 4. VPNアダプタのインターフェースメトリックを自動に戻す
#    スプリットトンネルで設定した 9999 を残すと、後で手動フルトンネル接続したときに
#    VPNのデフォルトルートが負けて全経路VPN化に失敗するため、ここでクリアする。
Write-Host "[4/5] VPNアダプタのメトリックを自動に戻します: $VpnAdapterName" -ForegroundColor Cyan
if ($vpnAdapter) {
    Set-NetIPInterface -InterfaceIndex $vpnAdapter.ifIndex -AutomaticMetric Enabled -ErrorAction SilentlyContinue
    Write-Host "  メトリックを自動 (AutomaticMetric) に戻しました。" -ForegroundColor Green
} else {
    Write-Host "  VPNアダプタが見つからないためスキップしました。" -ForegroundColor DarkGray
}

# 5. VPN切断
Write-Host "[5/5] VPN接続を切断します: $AccountName" -ForegroundColor Cyan
Invoke-VpnCmd AccountDisconnect, $AccountName | Out-Null

Write-Host "`nVPN切断が完了しました。" -ForegroundColor Green
Write-Host "--- ルーティングテーブル ---" -ForegroundColor Yellow
route print
