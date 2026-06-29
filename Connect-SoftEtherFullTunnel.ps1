#Requires -RunAsAdministrator
# Connect-SoftEtherFullTunnel.ps1
# SoftEther VPN に接続し、全トラフィックを VPN 経由にする（フルトンネル）。
# 普段はスプリットトンネル（Connect-SoftEtherSplitTunnel.ps1）を使い、
# IP を固定したい等で一時的に全経路を VPN に通したいときにこちらを使う。
# 切断は Disconnect-SoftEther.ps1 が共用で使える。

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
    Write-Host "再接続する場合は先に Disconnect-SoftEther.ps1 を実行してください。" -ForegroundColor Yellow
    exit 0
}

# 0. 仮想LANカードの確認・作成
Write-Host "[0/6] 仮想LANカードを確認中: $($config.NicName)" -ForegroundColor Cyan
$result = Invoke-VpnCmd NicGetSetting, $config.NicName
if ($result.ExitCode -ne 0) {
    Write-Host "  仮想LANカードが見つかりません。作成します..." -ForegroundColor Yellow
    Invoke-VpnCmd NicCreate, $config.NicName | Out-Null
    Write-Host "  仮想LANカードを作成しました。" -ForegroundColor Green
} else {
    Write-Host "  仮想LANカードは既に存在します。" -ForegroundColor Green
}

# 1. 接続設定の確認・作成
Write-Host "[1/6] 接続設定を確認中: $AccountName" -ForegroundColor Cyan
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

# 2. VPN接続
Write-Host "[2/6] VPN接続を開始します: $AccountName" -ForegroundColor Cyan
Invoke-VpnCmd AccountConnect, $AccountName | Out-Null

# 3. VPNアダプタが上がるのを待つ
Write-Host "[3/6] VPNアダプタの起動を待機中..." -ForegroundColor Cyan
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

# 4. デフォルトルートを VPN 側へ向ける（フルトンネル化）
#    経路選択は「InterfaceMetric + RouteMetric」の合計で決まるため、両方を最優先 (1) に
#    下げて VPN のデフォルトルートをローカル回線より優先させる。
#    （自動メトリックだと VPN 仮想アダプタに高めの値が割り当てられ、RouteMetric だけ下げても
#      ローカル回線に負けてフルトンネル化に失敗するため、ここでは明示的に 1 を設定する。
#      9999 等の置き土産は Disconnect-SoftEther.ps1 が自動メトリックへ戻して掃除する。）
Write-Host "[4/6] デフォルトルートを VPN 経由に設定中..." -ForegroundColor Cyan

# インターフェースメトリックを最優先に固定（残骸の高メトリックも上書きされる）
Set-NetIPInterface -InterfaceIndex $ifIndex -InterfaceMetric 1 -ErrorAction SilentlyContinue

# VPN ゲートウェイ経由のデフォルトルートが存在しなければ追加する
$vpnDefault = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
              Where-Object { $_.InterfaceIndex -eq $ifIndex }
if (-not $vpnDefault) {
    Write-Host "  VPN経由のデフォルトルートが無いため追加します: via $VpnGateway" -ForegroundColor Yellow
    cmd /c "route add 0.0.0.0 mask 0.0.0.0 $VpnGateway metric 1 if $ifIndex 2>nul" | Out-Null
    $vpnDefault = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
                  Where-Object { $_.InterfaceIndex -eq $ifIndex }
}

# VPN のデフォルトルートを最優先メトリックに設定
foreach ($rt in $vpnDefault) {
    Set-NetRoute -DestinationPrefix "0.0.0.0/0" -InterfaceIndex $ifIndex -NextHop $rt.NextHop -RouteMetric 1 -ErrorAction SilentlyContinue
}
Write-Host "  VPNのデフォルトルートを最優先 (RouteMetric 1) に設定しました。" -ForegroundColor Green

# 5. IPv6 無効化（IPv6 経由でVPNを迂回するリーク防止）
if ($config.DisableIPv6) {
    Write-Host "[5/6] IPv6 を無効化します: $VpnAdapterName" -ForegroundColor Cyan
    Disable-NetAdapterBinding -Name $VpnAdapterName -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
}

# 6. 経路確認
Write-Host "[6/6] フルトンネルの判定中..." -ForegroundColor Cyan
$routes = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Sort-Object RouteMetric
Write-Host "  現在のデフォルトルート:" -ForegroundColor Gray
foreach ($rt in $routes) {
    $mark = if ($rt.InterfaceIndex -eq $ifIndex) { " <-- VPN" } else { "" }
    Write-Host "    -> $($rt.NextHop) metric $($rt.RouteMetric) if $($rt.InterfaceIndex) ($($rt.InterfaceAlias))$mark" -ForegroundColor Gray
}

Write-Host "`nフルトンネル構成が完了しました。" -ForegroundColor Green

# 接続確認
Write-Host "`n--- 接続確認 ---" -ForegroundColor Yellow
$probe = Find-NetRoute -RemoteIPAddress "8.8.8.8" -ErrorAction SilentlyContinue |
         Where-Object { $_.NextHop -and $_.NextHop -ne "0.0.0.0" } |
         Select-Object -First 1
if ($probe -and $probe.InterfaceIndex -eq $ifIndex) {
    Write-Host "  経路判定: OK (8.8.8.8 は VPN 経由 / $($probe.InterfaceAlias))" -ForegroundColor Green
} else {
    Write-Host "  経路判定: NG (8.8.8.8 が VPN 経由になっていません)" -ForegroundColor Red
}

$pingResult = Test-Connection -ComputerName "8.8.8.8" -Count 1 -ErrorAction SilentlyContinue
if ($pingResult) {
    Write-Host "  インターネット接続: OK (8.8.8.8 到達可能)" -ForegroundColor Green
} else {
    Write-Host "  インターネット接続: NG (8.8.8.8 到達不可)" -ForegroundColor Red
}

try {
    $publicIp = Invoke-RestMethod -Uri "https://api.ipify.org" -TimeoutSec 10
    Write-Host "  現在のグローバルIP: $publicIp (VPNサーバ側のIPになっていれば成功)" -ForegroundColor Green
} catch {
    Write-Host "  グローバルIPの取得に失敗しました（接続不良の可能性）。" -ForegroundColor Red
}

Write-Host "`n--- ルーティングテーブル ---" -ForegroundColor Yellow
route print
