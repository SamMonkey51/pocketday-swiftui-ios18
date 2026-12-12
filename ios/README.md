# VoiceDesk for iPhone / iPad

SwiftUI 移植版，部署目标 iOS / iPadOS 18.0，使用 Xcode 26 的 SDK 构建。项目包含设备端 Go 信令桥和火山引擎 RTC iOS SDK 接口。

## 构建

在 Mac 上安装 Xcode 26、Go 1.22 或更新版本、XcodeGen 和 CocoaPods，选好 Xcode 命令行工具后执行：

```sh
cd ios
bash prepare.sh
open VoiceDesk.xcworkspace
```

在 Xcode 中选择 VoiceDesk scheme。真机运行时，在 Signing & Capabilities 中选择自己的 Team 和可用的 Bundle Identifier。脚本会生成真机和模拟器信令库，并下载固定版本 3.60.108.2300 的 RTC SDK。

## 使用

输入自己的黑盒 Cookie，加载房间，选择房间即可查看频道人数、昵称和共享标记。下拉刷新名单。点击“加入观看”会加入语音频道，收到对应共享流后自动播放，支持全屏和共享声音切换。麦克风默认关闭。RTC 隐身听众可以听频道语音、选择共享者、切换共享声音。点击“转为可见并开麦”会申请麦克风权限并切换本次 RTC 会话身份。黑盒频道保留正常入房信令，成员列表可能显示账号。

隐身听众按本机缓存、远端缓存、本机实时凭据的顺序选择 Token。普通入房直接使用实时凭据。缓存按账号、房间、频道区分，实时凭据记录 11 小时 30 分钟，距离过期 60 秒内停用。所有来源均先完成平台频道入房授权再连接 RTC。频道内会显示实际采用的来源。

如已有桌面版配套 Token 服务器，在侧栏填写其 HTTPS 基础地址和 API Key。客户端通过桌面版相同的 GET /api/remote/credential 接口读取凭据，远端未命中或不可用时使用实时凭据。远端服务器须已配置对应账号与频道。若服务器只提供 HTTP，可在它前面配置 HTTPS。API Key 和本机 RTC 凭据存储于本设备钥匙串。Cookie 仅保留在运行内存中。

## 验证

```sh
cd Signal
go test ./...
go vet ./...
```

真机联调需要有权进入的频道及第二个客户端。可依次检查只听入房、开麦、关闭麦克风、远端启动和停止共享、切换共享声音及离开频道。iOS 18 和 iOS 26 的设备运行结果尚待验证。
