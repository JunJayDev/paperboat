<p align="right"><sub><a href="PRIVACY.md">English</a> · <b>简体中文</b></sub></p>

# 隐私

Paperboat 不会收集关于你的任何信息。它的应用没有账号，不会向我们发送任何内容，也没有分析或追踪。本政策说明它们会保留什么，以及保存在哪里。

<sub>更新于 2026 年 12 月 30 日</sub>

## 设备之间的连接

你的设备之间通过本地网络或 Tailscale 直接连接。中间没有我们的服务器，我们也看不到你的任何操作。

首次连接时，两台设备需要先配对：窗口所在的那台 Mac 会显示 6 位数字，你在另一台设备上输入这组数字，或者输入那台 Mac 上设置的配对密码。之后，它们之间传输的一切内容都会使用 TLS 加密，包括画面、声音、点击、按键、剪贴板、麦克风，以及你发送、打开或下载的文件。

Apple Watch 通过你的 iPhone 连接 Mac：iPhone 转发手表的请求和窗口画面，手表 App 关闭后不会保留任何画面。为了在表盘上显示，手表会保存你上次查看的 Mac 的名称、当时最前面的 App 名称和时间。

Paperboat Host 会以所在 Mac 的名称在本地网络中广播自己，以便 Paperboat 发现它。已配对的设备会知道彼此的名称。

## 留在你设备上的内容

- 配对密钥以文件形式保存在 `~/Library/Application Support/Paperboat` 中，只有你的用户账号可以读取。
- 设置和应用日志也留在设备上，应用不会将它们发送到任何地方。
- 你拖到另一台 Mac 窗口上的文件，会保存在窗口所在那台 Mac 的「下载」文件夹中，直到你自己删除。
- 你从 Mac 下载到 iPhone、iPad 或 Apple Vision Pro 的文件，会保存在“文件”App 的 Paperboat 文件夹中，直到你自己删除。

## 权限

在 Paperboat 使用以下任何权限之前，macOS 都会先征求你的同意。每项权限仅用于下面列出的用途。

- **录屏与系统录音，Paperboat Host：** 用于捕获你带过来或查看的窗口、你在 iPhone、iPad 或 Apple Vision Pro 上打开的整个屏幕，以及你选择收听的声音。
- **辅助功能，Paperboat Host：** 用于移动这些窗口，并将你的点击、滚动和按键操作传递给这台 Mac。
- **文件与文件夹，Paperboat Host：** 当你在已配对的 iPhone、iPad 或 Apple Vision Pro 上打开“文件”时，用于显示 Mac 上的文件夹，并发送、保存和移动你选择的文件。
- **本地网络，所有应用：** 用于发现你的其他设备并与之连接。
- **麦克风，Paperboat：** 让另一台 Mac 上的应用可以使用这台 Mac 的麦克风。Paperboat 仅在那些应用录音时才会开启麦克风，声音也只会传到你的另一台 Mac。你可以在 Paperboat 菜单中关闭此功能。

如果你安装了 Tailscale，或在 Paperboat Host 中打开了内置 Tailscale，Paperboat 可以通过它连接位于其他网络的 Mac。Tailscale 是一项独立服务，有自己的隐私政策。经由它传输时，Paperboat 的连接仍保持 TLS 加密。

## 变更与疑问

如果本隐私政策有变更，本文件和顶部的更新日期也会随之更新。如有疑问，请[在 GitHub 上提交 issue](https://github.com/JunJayDev/paperboat/issues)。
