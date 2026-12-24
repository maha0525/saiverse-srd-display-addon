# saiverse-srd-display-addon

SAIVerse のチャット画面「ルームビュー」とリアルタイム連動し、**Sony Spatial Reality Display Mini (`ELF-MN1`)** へペルソナの 3D VRM アバター（VRM 未設定時は外見画像の立体アクリルスタンド風カード）と部屋の内装背景を裸眼立体視で表示する独立アドオンです。

## 主な機能

- **ルームビュー完全連動**: チャット画面の部屋移動・ペルソナ切替・複数タブのアクティブクライアント切替・発話／口パクにリアルタイム追従（SAIVerse 本体のローカル状態ブリッジ `WS /api/room-view/live?role=viewer` を使用）。
- **裸眼立体視＋アイコンタクト**: Godot 4.8 + Direct3D 12 + Sony OpenXR ランタイムで目の位置に連動したオフアクシス視錐台描画と、首・頭・視線 (`lookAt` の `bone` 型 / `expression` 型両対応) のアイコンタクトを行う。
- **電源抜き差し・位置ズレ自動復旧**: スーパーバイザ (`launch_viewer.ps1`) が ELF-MN1 (`SNY0879`) の着脱・モニタ構成変化・`OpenXR for SRD Display Window` の DPI ズレを検知し、`WM_CLOSE` で綺麗に閉じて実機復帰後に自動再起動する。
- **アドオン UI パネル & 自動起動**: SAIVerse の「アドオン管理」画面から ELF-MN1 の接続状態・連動中の部屋/ペルソナ確認、起動・再起動・停止、および「SAIVerse 起動時の自動起動（終了時に自動終了・ELF-MN1 未接続時は裏で待機）」の ON/OFF を切り替えできる（既定 ON）。

## 動作要件

- Windows 10 / 11 (x64) + Direct3D 12 対応 GPU
- Sony Spatial Reality Display Mini (`ELF-MN1`) および公式 **Spatial Reality Display Settings** インストール済み
- SAIVerse 本体 (`/api/room-view/live` 対応版)

## セットアップ

- SAIVerse カタログ導入時、`addon.json` の `setup.steps` により **Godot 4.8-stable (Windows x64)** が公式リリースから SHA256 検証付きで永続データ配下 (`~/.saiverse/user_data/addon_data/saiverse-srd-display-addon/godot/`) へ自動配置されます（アドオン本体には同梱しません）。
- 独自の Godot 4.8 実行ファイルを使いたい場合は、アドオン詳細設定の `godot_exe_path` で指定できます。

## 操作キー (ビューアウィンドウ)

| キー | 操作 |
|---|---|
| `↑` / `↓` | ズーム (カメラ距離) |
| `W` / `S` | 手前への飛び出し / 奥行き |
| `Q` / `E` | 視点の上下移動 |
| `←` / `→` | ペルソナの向き (回転) |
| `B` | 部屋の内装背景 ON / OFF |
| `L` | アイコンタクト ON / OFF |
| `1` / `2` / `3` | 明るさプリセット |
| `R` | 表示位置・ズームを初期化 |
| `F5` | ビューアをクリーン再起動 |
| `Esc` | ビューアを終了 |

## 注意事項

- Sony OpenXR ランタイム環境では `XR_RUNTIME_JSON` を明示指定するとレンチキュラー色分離が発生する事象が確認されているため、既定では `XR_RUNTIME_JSON` を設定せず OS のアクティブ OpenXR ランタイムを使用します。

## ライセンス・謝辞

- 本アドオンのコードは MIT License で提供します。
- オフアクシス立体視カメラのアプローチは [YamaguchiAHI/elf-mn1-godot-sample](https://github.com/YamaguchiAHI/elf-mn1-godot-sample) (MIT) を参考にしています。
- 同梱の VRM / MToon ローダは `godot-vrm` (`addons/vrm`, `addons/mtoon`) を利用しています。
