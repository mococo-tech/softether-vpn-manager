#Requires -RunAsAdministrator
# Connect-SoftEtherSplitTunnel.ps1
# SoftEther VPN に接続し、スプリットトンネルを構成する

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
$TimeoutSec     = $config.TimeoutSec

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

# 0. 仮想LANカードの確認・作成
Write-Host "[0/7] 仮想LANカードを確認中: $($config.NicName)" -ForegroundColor Cyan
$result = Invoke-VpnCmd NicGetSetting, $config.NicName
if ($result.ExitCode -ne 0) {
    Write-Host "  仮想LANカードが見つかりません。作成します..." -ForegroundColor Yellow
    Invoke-VpnCmd NicCreate, $config.NicName | Out-Null
    Write-Host "  仮想LANカードを作成しました。" -ForegroundColor Green
} else {
    Write-Host "  仮想LANカードは既に存在します。" -ForegroundColor Green
}

# 1. 接続設定の確認・作成
Write-Host "[1/7] 接続設定を確認中: $AccountName" -ForegroundColor Cyan
$result = Invoke-VpnCmd AccountGet, $AccountName
if ($result.ExitCode -ne 0) {
    Write-Host "  接続設定が見つかりません。作成します..." -ForegroundColor Yellow
    $server = "$($config.ServerHost):$($config.ServerPort)"
    Invoke-VpnCmd AccountCreate, $AccountName, "/SERVER:$server", "/HUB:$($config.HubName)", "/USERNAME:$($config.AuthUsername)", "/NICNAME:$($config.NicName)" | Out-Null
    Write-Host "  接続設定を作成しました。" -ForegroundColor Green
} else {
    Write-Host "  接続設定は既に存在します。" -ForegroundColor Green
}

# パスワードを設定（作成・既存問わず毎回反映）
Invoke-VpnCmd AccountPasswordSet, $AccountName, "/PASSWORD:$($config.AuthPassword)", "/TYPE:standard" | Out-Null

# 2. 接続前のデフォルトゲートウェイを記録（復元用）
Write-Host "[2/7] 現在のデフォルトゲートウェイを取得中..." -ForegroundColor Cyan
$currentDefault = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
                  Where-Object { $_.InterfaceAlias -ne $VpnAdapterName } |
                  Sort-Object RouteMetric |
                  Select-Object -First 1
if (-not $currentDefault) {
    throw "デフォルトゲートウェイが見つかりません。ネットワーク接続を確認してください。"
}
$LocalGateway = $currentDefault.NextHop
$LocalIfIndex = $currentDefault.InterfaceIndex
Write-Host "  ゲートウェイ: $LocalGateway (if $LocalIfIndex)" -ForegroundColor Green

# 3. VPN接続
Write-Host "[3/7] VPN接続を開始します: $AccountName" -ForegroundColor Cyan
Invoke-VpnCmd AccountConnect, $AccountName | Out-Null

# 4. VPNアダプタが上がるのを待つ
Write-Host "[4/7] VPNアダプタの起動を待機中..." -ForegroundColor Cyan
$sw = [Diagnostics.Stopwatch]::StartNew()
do {
    Start-Sleep -Seconds 1
    $adapter = Get-NetAdapter -Name $VpnAdapterName -ErrorAction SilentlyContinue
    $ip = Get-NetIPAddress -InterfaceAlias $VpnAdapterName -AddressFamily IPv4 -ErrorAction SilentlyContinue
} while (
    $sw.Elapsed.TotalSeconds -lt $TimeoutSec -and
    (-not $adapter -or $adapter.Status -ne "Up" -or -not $ip)
)

if (-not $adapter -or $adapter.Status -ne "Up" -or -not $ip) {
    throw "VPNアダプタの起動待ちでタイムアウトしました (${TimeoutSec}秒)。"
}

$ifIndex = $adapter.ifIndex
Write-Host "  アダプタ起動完了 (IP: $($ip.IPAddress), ifIndex: $ifIndex)" -ForegroundColor Green

# 5. IPv6 無効化
if ($config.DisableIPv6) {
    Write-Host "[5/7] IPv6 を無効化します: $VpnAdapterName" -ForegroundColor Cyan
    Disable-NetAdapterBinding -Name $VpnAdapterName -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
}

# 6. デフォルトルートをローカル回線へ戻す
Write-Host "[6/7] デフォルトルートをローカルゲートウェイへ設定: $LocalGateway" -ForegroundColor Cyan
cmd /c "route delete 0.0.0.0 mask 0.0.0.0 $VpnGateway 2>nul" | Out-Null
cmd /c "route add 0.0.0.0 mask 0.0.0.0 $LocalGateway if $LocalIfIndex 2>nul" | Out-Null

# 7. VPN側へ流す追加ルートを設定
Write-Host "[7/7] VPN側ルートを追加中..." -ForegroundColor Cyan
foreach ($r in $config.VpnRoutes) {
    $existing = Get-NetRoute -DestinationPrefix "$($r.Network)/$($r.Prefix)" -ErrorAction SilentlyContinue |
                Where-Object { $_.InterfaceIndex -eq $ifIndex }
    if ($existing) {
        Write-Host "  スキップ (既存): $($r.Network) / $($r.Prefix) (if $ifIndex)" -ForegroundColor DarkGray
    } else {
        cmd /c "route add $($r.Network) mask $($r.Mask) $VpnGateway if $ifIndex 2>nul" | Out-Null
        Write-Host "  追加: $($r.Network) / $($r.Mask) -> $VpnGateway (if $ifIndex)" -ForegroundColor Gray
    }
}

Write-Host "`nスプリットトンネル構成が完了しました。" -ForegroundColor Green
Write-Host "--- ルーティングテーブル ---" -ForegroundColor Yellow
route print
