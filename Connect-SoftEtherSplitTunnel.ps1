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

# --- 既に接続中か確認 ---
$vpnAdapter = Get-NetAdapter -Name $VpnAdapterName -ErrorAction SilentlyContinue
$vpnIp = Get-NetIPAddress -InterfaceAlias $VpnAdapterName -AddressFamily IPv4 -ErrorAction SilentlyContinue
if ($vpnAdapter -and $vpnAdapter.Status -eq "Up" -and $vpnIp) {
    Write-Host "VPN は既に接続中です。(IP: $($vpnIp.IPAddress))" -ForegroundColor Yellow
    Write-Host "再接続する場合は先に Disconnect-SoftEtherSplitTunnel.ps1 を実行してください。" -ForegroundColor Yellow
    exit 0
}

# 0. 仮想LANカードの確認・作成
Write-Host "[0/9] 仮想LANカードを確認中: $($config.NicName)" -ForegroundColor Cyan
$result = Invoke-VpnCmd NicGetSetting, $config.NicName
if ($result.ExitCode -ne 0) {
    Write-Host "  仮想LANカードが見つかりません。作成します..." -ForegroundColor Yellow
    Invoke-VpnCmd NicCreate, $config.NicName | Out-Null
    Write-Host "  仮想LANカードを作成しました。" -ForegroundColor Green
} else {
    Write-Host "  仮想LANカードは既に存在します。" -ForegroundColor Green
}

# 1. 接続設定の確認・作成
Write-Host "[1/9] 接続設定を確認中: $AccountName" -ForegroundColor Cyan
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
Write-Host "[2/9] 現在のデフォルトゲートウェイを取得中..." -ForegroundColor Cyan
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
Write-Host "[3/9] VPN接続を開始します: $AccountName" -ForegroundColor Cyan
Invoke-VpnCmd AccountConnect, $AccountName | Out-Null

# 4. VPNアダプタが上がるのを待つ
Write-Host "[4/9] VPNアダプタの起動を待機中..." -ForegroundColor Cyan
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
    Write-Host "[5/9] IPv6 を無効化します: $VpnAdapterName" -ForegroundColor Cyan
    Disable-NetAdapterBinding -Name $VpnAdapterName -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
}

# 6. VPNアダプタのインターフェースメトリックを高く設定（ローカル回線を優先させる）
Write-Host "[6/9] VPNアダプタのインターフェースメトリックを設定中..." -ForegroundColor Cyan
Set-NetIPInterface -InterfaceIndex $ifIndex -InterfaceMetric 9999 -ErrorAction SilentlyContinue
Write-Host "  VPNアダプタのメトリックを 9999 に設定しました。" -ForegroundColor Green

# 7. デフォルトルートをローカル回線へ戻す
Write-Host "[7/9] デフォルトルートをローカルゲートウェイへ設定: $LocalGateway" -ForegroundColor Cyan

# VPN経由のデフォルトルートをすべて削除（PowerShell + route コマンド両方で確実に）
Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
    Where-Object { $_.InterfaceIndex -eq $ifIndex } |
    ForEach-Object {
        Remove-NetRoute -InputObject $_ -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "  削除 (PS): 0.0.0.0/0 via $($_.NextHop) if $ifIndex" -ForegroundColor Gray
    }
cmd /c "route delete 0.0.0.0 mask 0.0.0.0 if $ifIndex 2>nul" | Out-Null

# VPNゲートウェイ経由のデフォルトルートも削除（別インターフェースに紐付いている場合）
cmd /c "route delete 0.0.0.0 mask 0.0.0.0 $VpnGateway 2>nul" | Out-Null

# ローカルゲートウェイ経由のデフォルトルートを削除してから再追加（メトリックを確実に低く設定）
cmd /c "route delete 0.0.0.0 mask 0.0.0.0 $LocalGateway 2>nul" | Out-Null
cmd /c "route add 0.0.0.0 mask 0.0.0.0 $LocalGateway metric 1 if $LocalIfIndex" | Out-Null

# 確認
$routes = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue
Write-Host "  現在のデフォルトルート:" -ForegroundColor Gray
foreach ($rt in $routes) {
    $mark = if ($rt.InterfaceIndex -eq $LocalIfIndex) { " <-- ローカル" } else { "" }
    Write-Host "    -> $($rt.NextHop) metric $($rt.RouteMetric) if $($rt.InterfaceIndex) ($($rt.InterfaceAlias))$mark" -ForegroundColor Gray
}
Write-Host "  デフォルトルート設定完了。" -ForegroundColor Green

# 8. DNS設定: VPNアダプタのDNSを無効化し、ローカル回線のDNSを使用する
Write-Host "[8/9] DNS設定を調整中..." -ForegroundColor Cyan
# VPNアダプタのDNSサーバーをクリア（VPN側DNSを使わない）
Set-DnsClientServerAddress -InterfaceIndex $ifIndex -ResetServerAddresses -ErrorAction SilentlyContinue
# DNSの名前解決がVPN経由にならないようNRPTではなくアダプタ優先度で制御
# RegisterThisConnectionsAddress を無効化してVPNアダプタのDNS登録を防ぐ
$regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($adapter.InterfaceGuid)"
if (Test-Path $regPath) {
    Set-ItemProperty -Path $regPath -Name "RegisterAdapterName" -Value 0 -ErrorAction SilentlyContinue
}
# DNSキャッシュをフラッシュ
Clear-DnsClientCache
Write-Host "  DNS設定完了。ローカル回線のDNSを使用します。" -ForegroundColor Green

# 9. VPN側へ流す追加ルートを設定
Write-Host "[9/9] VPN側ルートを追加中..." -ForegroundColor Cyan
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

# 接続確認
Write-Host "`n--- 接続確認 ---" -ForegroundColor Yellow
$pingResult = Test-Connection -ComputerName "8.8.8.8" -Count 1 -ErrorAction SilentlyContinue
if ($pingResult) {
    Write-Host "  インターネット接続: OK (8.8.8.8 到達可能)" -ForegroundColor Green
} else {
    Write-Host "  インターネット接続: NG (8.8.8.8 到達不可)" -ForegroundColor Red
}
$dnsResult = Resolve-DnsName -Name "www.google.com" -ErrorAction SilentlyContinue
if ($dnsResult) {
    Write-Host "  DNS解決: OK (www.google.com 解決可能)" -ForegroundColor Green
} else {
    Write-Host "  DNS解決: NG (名前解決に失敗。DNSサーバーを確認してください)" -ForegroundColor Red
}

Write-Host "`n--- ルーティングテーブル ---" -ForegroundColor Yellow
route print
