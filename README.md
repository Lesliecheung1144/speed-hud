# SpeedHUD

自用 iOS 网速悬浮 HUD 原型：在 LiveContainer 内运行，用系统画中画显示
上下行网速，尽量接近 TrollSpeed 的极小条状显示。

- 只显示上下行网速（↓ / ↑，自动换算 B/s、KB/s、MB/s、GB/s）
- 画中画帧为 480×120（4:1）纯黑底、绿/蓝等宽数字，窗口占屏尽量小
- 每秒读一次网卡计数器（Wi-Fi `en*` + 蜂窝 `pdp_ip*`，不含 VPN 隧道，
  避免重复计数），32 位计数器溢出用 wrapping 减法处理
- 静音混音音频会话 + 画中画保活后台采样
- 不上架、不走 TestFlight，仅 LiveContainer 侧载自用

## 编译

GitHub Actions（macOS runner）+ XcodeGen，产出未签名 IPA，
下载后导入 LiveContainer。workflow 文件见 `.github/workflows/build.yml`，
需手动在仓库中创建（GitHub App 无 workflows 权限）。

## 真机验证清单（原型阶段）

1. LiveContainer 内能否启动画中画
2. 切到其他 app 后悬浮窗是否保持、数字是否每秒更新
3. 锁屏再解锁后是否恢复
4. 横屏游戏时窗口位置和大小
5. 网速数值与实际下载是否大致吻合（Wi-Fi / 蜂窝 / VPN 各测一次）
6. 长时间开启的耗电与发热
