# SoftEther VPN Split Tunnel Manager

SoftEther VPN クライアントの接続・切断とスプリットトンネルの自動構成を行う PowerShell スクリプト集です。

## 機能

- **自動セットアップ** — 仮想 LAN カード・接続設定・パスワードが未作成でも、設定ファイルの内容をもとに自動で作成
- **スプリットトンネル** — VPN 接続後にデフォルトルートをローカル回線に維持し、指定ネットワークのみ VPN 経由にする
- **ルート重複回避** — ルート追加時に既存ルート（on-link 等）を確認し、重複があればスキップ
- **IPv6 無効化** — VPN アダプタの IPv6 を無効化（オプション）
- **安全な切断** — VPN 未接続時はルート操作をスキップし、ローカルのデフォルトルートを破壊しない
- **ゲートウェイ自動検出** — 接続前のデフォルトゲートウェイを自動取得するため、ネットワーク環境が変わっても対応可能

## 前提条件

- Windows 10/11
- [SoftEther VPN Client](https://www.softether-download.com/) がインストール済み（`vpncmd.exe` が必要）
- PowerShell 5.1 以降
- 管理者権限（ルーティングテーブルの操作に必要）

## セットアップ

`vpn-config.example.json` をコピーして `vpn-config.json` を作成し、環境に合わせて編集します。

```powershell
Copy-Item vpn-config.example.json vpn-config.json
```

### 設定項目

| キー | 説明 |
|------|------|
| `AccountName` | 接続設定名（未作成なら自動で作成される） |
| `VpnAdapterName` | 仮想 LAN カードの Windows 上の表示名（例: `VPN - VPN Client`） |
| `VpnGateway` | VPN 側のゲートウェイ IP |
| `VpnCmdPath` | `vpncmd.exe` のフルパス |
| `TimeoutSec` | VPN アダプタ起動待ちのタイムアウト（秒） |
| `DisableIPv6` | VPN アダプタの IPv6 を無効化するか |
| `VpnRoutes` | VPN 経由にするネットワークの一覧（下記参照） |
| `ServerHost` | 接続先 VPN サーバのホスト名または IP |
| `ServerPort` | 接続先ポート番号 |
| `HubName` | 仮想 HUB 名 |
| `AuthUsername` | 認証ユーザー名 |
| `AuthPassword` | 認証パスワード |
| `NicName` | 仮想 LAN カード名（未作成なら自動で作成される） |

> ローカル側のデフォルトゲートウェイは接続前に自動取得されるため、設定ファイルへの記載は不要です。

### VpnRoutes の書式

```json
{ "Network": "172.20.0.0", "Mask": "255.255.0.0", "Prefix": 16 }
```

- `Prefix` は CIDR のプレフィックス長（既存ルートの確認に使用）
- VPN 接続時に on-link で自動生成されるルートも記載可能（既に存在すればスキップされる）

## 使い方

管理者権限の PowerShell で実行してください。

```powershell
# VPN 接続 & スプリットトンネル構成（普段使い：必要なネットワークだけ VPN 経由）
.\Connect-SoftEtherSplitTunnel.ps1

# VPN 接続 & フルトンネル構成（一時的に全トラフィックを VPN 経由にする）
.\Connect-SoftEtherFullTunnel.ps1

# VPN 切断 & 設定復元（スプリット／フルトンネル共用）
.\Disconnect-SoftEther.ps1
```

### Connect の処理フロー

1. 仮想 LAN カードの確認・作成
2. 接続設定（アカウント）の確認・作成 & パスワード設定
3. 現在のデフォルトゲートウェイを自動取得
4. VPN 接続 & アダプタ起動待ち
5. IPv6 無効化（オプション）
6. VPN 経由のデフォルトルートを削除し、ローカル回線を維持
7. 指定ネットワークへのルートを追加（既存があればスキップ）

### Disconnect の処理フロー

1. VPN が接続中か確認（未接続ならルート操作をスキップ）
2. スクリプトが追加したルートを削除（on-link ルートは維持）
3. VPN 経由のデフォルトルートを削除
4. IPv6 再有効化（オプション）
5. VPN 切断

## ライセンス

MIT
