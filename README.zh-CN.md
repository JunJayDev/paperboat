<p align="right"><sub><a href="README.md">English</a> · <b>简体中文</b> · <a href="https://junjaydev.github.io/paperboat/zh/">官网</a></sub></p>

<div align="center">

<img src=".github/assets/icon.png" width="128" height="128" alt="Paperboat">

<h1>Paperboat</h1>

<h3>只打开你要的 Mac 窗口，在每台 Apple 设备上都是合适的大小。</h3>

<p>选一个窗口，它会按 iPhone、iPad 或另一台 Mac 的屏幕自动调整大小，清晰可用，而不是缩小的整个桌面。</p>

<p><a href="https://github.com/JunJayDev/paperboat/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/JunJayDev/paperboat?style=flat-square&label=release&color=0b6f86"></a> <a href="https://apps.apple.com/app/id6845955362"><img alt="App Store: iPhone / iPad" src="https://img.shields.io/badge/App%20Store-iPhone%20%2F%20iPad-0b6f86?style=flat-square&logo=apple&logoColor=white"></a> <img alt="macOS 15+ · Apple silicon" src="https://img.shields.io/badge/macOS-15%2B%20%C2%B7%20Apple%20silicon-0b6f86?style=flat-square&logo=apple&logoColor=white"> <a href="LICENSE"><img alt="License: GPL-3.0" src="https://img.shields.io/badge/license-GPL--3.0-0b6f86?style=flat-square"></a></p>

<p><a href="https://github.com/JunJayDev/paperboat/releases/latest/download/Paperboat.dmg"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/download-zh-dark.svg"><img src=".github/assets/download-zh-light.svg" alt="下载 Mac 版" height="52"></picture></a>&ensp;<a href="https://apps.apple.com/app/id6845955362"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/appstore-zh-dark.svg"><img src=".github/assets/appstore-zh-light.svg" alt="在 App Store 下载 iPhone 和 iPad 版" height="52"></picture></a></p>

<p><sub>Mac 版免费且开源（macOS 15+，Apple 芯片）· iPhone / iPad 版在 App Store 免费观看（一次买断解锁完整操作） · Apple Vision Pro 版即将推出</sub></p>

<br>

<picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/demo-dark.gif"><img src=".github/assets/demo-light.gif" alt="Paperboat 演示动画：在当前 Mac 上列出 Mac mini 的窗口，先将备忘录带到本地，程序坞随即出现备忘录图标且窗口左上角外侧悬浮“送回”按钮，拖动备忘录调整位置后再将终端带到本地，最后点击“送回”依次将两个窗口送回 Mac mini。" width="100%"></picture>

</div>

## 功能特性

<table>
<tr>
<td width="33%" valign="top"><img src=".github/assets/icons/sharp.svg" width="40" height="40" alt=""><br><b>原生 Retina 清晰度</b><br>原生分辨率，最高支持 120 Hz，完整保留每个窗口的轮廓与圆角。</td>
<td width="33%" valign="top"><img src=".github/assets/icons/pointer.svg" width="40" height="40" alt=""><br><b>本地指针与手势</b><br>指针不经串流，无指针延迟；触控板手势与滚动惯性完整传递。</td>
<td width="33%" valign="top"><img src=".github/assets/icons/home.svg" width="40" height="40" alt=""><br><b>融入这台 Mac</b><br>菜单显示在本机菜单栏，应用拥有独立程序坞图标，包括 ⌘Q、⌘W 和 ⌘M 在内的所有按键均发送给远程应用。</td>
</tr>
<tr>
<td width="33%" valign="top"><img src=".github/assets/icons/clipboard.svg" width="40" height="40" alt=""><br><b>剪贴板与文件</b><br>在 Mac 之间复制粘贴文字和图像。把文件拖到远程窗口上，即可发往另一台 Mac。</td>
<td width="33%" valign="top"><img src=".github/assets/icons/sound.svg" width="40" height="40" alt=""><br><b>声音与麦克风</b><br>带到这台 Mac 的应用在此播放声音，远程应用也可以使用这台 Mac 的麦克风。</td>
<td width="33%" valign="top"><img src=".github/assets/icons/lock.svg" width="40" height="40" alt=""><br><b>一次配对，全程加密</b><br>确认六位配对码即可完成配对，通信经 TLS 加密，无需账号，也没有我们的服务器。</td>
</tr>
<tr>
<td width="33%" valign="top"><img src=".github/assets/icons/globe.svg" width="40" height="40" alt=""><br><b>跨网络可用</b><br>借助 Tailscale 跨网络使用；外出或回家均无需手动切换。</td>
<td width="33%" valign="top"><img src=".github/assets/icons/back.svg" width="40" height="40" alt=""><br><b>随时送回</b><br>用完后可将窗口送回另一台 Mac 原处，应用保持打开状态。</td>
<td width="33%" valign="top"><img src=".github/assets/icons/update.svg" width="40" height="40" alt=""><br><b>自动更新，双语界面</b><br>通过 Sparkle 自动更新，界面支持英文与中文。</td>
</tr>
</table>

## iPhone、iPad 与 Apple Watch 版

Paperboat 的 iPhone / iPad 版现已上架 [App Store](https://apps.apple.com/app/id6845955362)（需要 iOS / iPadOS 18 及以上）。配合 Mac 端 Paperboat 使用，可以把单个 Mac 窗口直接带到 iPhone、iPad 或 iPhone Duo 上，按手头设备的屏幕自然排版。

<table>
<tr>
<td width="64%" valign="middle" align="center"><img src=".github/assets/ios-ipad-zh.jpg" alt="Paperboat 在 iPad 上同时运行多个可自由缩放重排的原生 Mac 窗口" width="100%"></td>
<td width="36%" valign="middle" align="center"><img src=".github/assets/ios-iphone-zh.jpg" alt="Paperboat 在 iPhone 上用画中画实时监控 Mac 终端窗口" width="100%"></td>
</tr>
</table>

- **实时重排，不缩小桌面**：每个 Mac 应用按设备屏幕或窗口尺寸重新排版；横竖屏切换、拉角缩放或弹出键盘时，界面实时自适应。
- **iPad 原生多窗口**：每个带过来的 Mac 窗口都是真正的 iPadOS 窗口，最多同时开 4 个，与 Safari、备忘录等原生应用并排使用。
- **触控、键盘与画中画**：完整触控手势、本地键盘与中文输入法直输、Mac 快捷键栏（⌘、Esc、Tab、功能键）、外接键鼠、文件拖放，以及后台画中画实时查看。
- **整个屏幕、声音与文件**：打开 Mac 的整个屏幕，程序坞和菜单栏都在；调节声音和亮度，直接播放文件夹里的音乐和视频，也可以下载文件。
- **Apple Watch**：抬手就能看到 Mac 上打开的任意窗口，还能调音量、给 PPT 翻页、锁定屏幕。手表通过 iPhone 连接 Mac。
- **局域网、Tailscale 或 USB 直连**：在家连局域网，出门走 Tailscale，也可以直接插 USB 线零网络直连。
- **定价**：免费下载、连接并查看窗口；一次买断完整访问权限（美区 $0.99，无订阅）即可在同账号的设备上解锁触控、打字、多窗口、画中画，以及手表上的控制。

整个屏幕、声音、文件和 Apple Watch 功能需要 Mac 上装有 Paperboat 0.7.0 或更高版本。

## Apple Vision Pro

**即将上架 App Store。**在 Apple Vision Pro 上，每个 Mac 窗口都可独立摆放在房间里：正前方放 Xcode，左侧摆电子表格，右侧开终端，大小都能随意调整。这是一款原生应用，需要 visionOS 26 及以上。

<p align="center"><img src=".github/assets/vision-windows.jpg" alt="在 Apple Vision Pro 上，电子表格、Xcode 与日记三个 Mac 窗口并排摆放在房间里" width="100%"></p>

- **窗口自适应重排**：拖动边角缩放，Mac 应用即按新尺寸重新排版。单台 Mac 最多同时打开 4 个窗口。
- **注视、捏合、输入**：注视并捏合即可点击，捏合并拖移即可滚动，捏合并按住触发右键，连捏两下并拖移可选中文字。
- **先编辑，再发送**：在窗口下方的输入框中打字或听写，核对后将整段文字一次性发送至 Mac 应用。
- **自定义按钮**：每个窗口下方都提供撤销、复制、粘贴和 Mac 应用菜单，还可将常用键盘快捷键添加为按钮。
- **整个屏幕、声音与文件**：功能与 iPhone、iPad 版一致。
- **定价**：免费查看窗口；一次买断完整访问权限，与 iPhone、iPad 版通用。

## 工作原理

您最多可以同时连接 4 台 Mac，窗口和应用按 Mac 分组显示。运行 Paperboat Host 0.5.0 或更高版本的 Mac 也可以同时向最多 4 台设备共享窗口。另一台设备打开您正在使用的窗口时，只有这个窗口会转到那台设备上，其他窗口留在原处。

当您打开第一个远程窗口时，Paperboat Host 会在另一台 Mac 上为您的设备创建一个虚拟显示器。它将窗口所在区域编码为 HEVC 视频，连同声音、菜单和指针形状一起传回。通过 Tailscale 连接时，Paperboat 会先以较低的码率传输，再根据网络状况调整。

## 快速开始

<table>
<tr>
<td width="40%" valign="middle"><h3>1&ensp;打开窗口共享</h3>在有窗口的 Mac 上安装 Paperboat，并打开“共享这台 Mac 的窗口”。首次开启时，Paperboat Host 的设置窗口会引导你授予所需的两项权限。</td>
<td width="60%" align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/setup-zh-dark.png"><img src=".github/assets/setup-zh-light.png" alt="Paperboat Host 的首次设置窗口，用于请求两项 macOS 权限" width="440"></picture></td>
</tr>
<tr>
<td width="40%" valign="middle"><h3>2&ensp;打开 Paperboat</h3>在您面前的 Mac 上打开 Paperboat，从附近的 Mac 列表中选择另一台 Mac，或手动输入其主机名或 IP 地址。</td>
<td width="60%" align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/choose-zh-dark.png"><img src=".github/assets/choose-zh-light.png" alt="Paperboat 显示附近正在共享窗口的 Mac 列表" width="440"></picture></td>
</tr>
<tr>
<td width="40%" valign="middle"><h3>3&ensp;配对并选择窗口</h3>输入另一台 Mac 上显示的六位配对码。随后点击列表中的任意窗口即可将其带过来。</td>
<td width="60%" align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/assets/pair-zh-dark.png"><img src=".github/assets/pair-zh-light.png" alt="输入另一台 Mac 上显示的六位配对码" width="440"></picture></td>
</tr>
</table>

<p><a href="https://github.com/JunJayDev/paperboat/releases/latest/download/Paperboat.dmg"><b>下载 Mac 版</b></a> · <a href="https://apps.apple.com/app/id6845955362"><b>App Store（iPhone / iPad）</b></a> · <a href="https://junjaydev.github.io/paperboat/zh/"><b>官网</b></a> · 若设备处于不同网络，请安装 <a href="https://tailscale.com">Tailscale</a> 并登录同一账号。</p>

## 常见问题

<details>
<summary><b>它以前是不是叫 Ferry？</b></summary>
<br>

是的。0.5.0 及以前的版本叫 Ferry，仓库是 JunJayDev/ferry。App Store 上已经有一款同名的 App，所以改了名字。原来的配对和设置都会保留，之前给 Ferry Host 的权限也不用重新授权。

</details>

<details>
<summary><b>Paperboat Host 需要哪些权限，原因是什么？</b></summary>
<br>

Paperboat Host 需要在「系统设置」中获取两项权限：「屏幕与系统录音」用于采集窗口画面及其应用的音频；「辅助功能」用于移动这些窗口，并将点击、滚动和按键操作传递给对应应用。

</details>

<details>
<summary><b>权限已经打开，Paperboat Host 仍提示缺少权限，怎么办？</b></summary>
<br>

「屏幕与系统录音」权限需要退出并重新打开 Paperboat Host 后才会生效。如果仍然无效，说明「系统设置」中保留的是旧条目：前往「隐私与安全性」，在对应权限的列表中选中 Paperboat Host，点击「−」移除，然后回到 Paperboat Host 重新点击「允许」。

</details>

<details>
<summary><b>列表中没有另一台 Mac，应该检查什么？</b></summary>
<br>

另一台 Mac 需要处于开机和唤醒状态，并在 Paperboat 中打开「共享这台 Mac 的窗口」；两台 Mac 需要位于同一网络。macOS 询问是否允许 Paperboat 查找本地网络上的设备时，请点击「允许」。你也可以直接输入另一台 Mac 的主机名（例如 Mac-mini.local）或 IP 地址。

</details>

<details>
<summary><b>Paperboat 会收集哪些信息？有哪些数据会离开我的 Mac？</b></summary>
<br>

不会向我们发送任何信息。Paperboat 无需账号，没有我们的服务器，也不包含任何统计分析或追踪。所有流量仅在您自己的设备之间通过局域网或 Tailscale 传输。

</details>

<details>
<summary><b>连接如何保障安全？</b></summary>
<br>

首次连接时，输入存放窗口的 Mac 上显示的六位配对码；也可以在那台 Mac 的 Paperboat 设置中通过「使用密码配对」改为输入密码。此后两台 Mac 使用共同协商的密钥连接，密钥本身不会在网络中传输，仅保存在当前用户账户可读的本地文件中。画面、声音、点击、按键、剪贴板和麦克风等全部流量均经 TLS 加密。已配对的 Mac 会列在 Paperboat Host 菜单中，随时可以移除。

</details>

<details>
<summary><b>两台 Mac 位于不同网络时如何使用？</b></summary>
<br>

Paperboat 借助 <a href="https://tailscale.com">Tailscale</a> 实现跨网络连接。在两台 Mac 上安装 Tailscale 并登录同一账号后，Tailscale 网络中运行 Paperboat Host 的 Mac 会显示在单独分组中，在家配对过的 Mac 也会沿用同一配对记录自动识别。共享窗口的 Mac 也可以不安装 Tailscale：在 Paperboat Host 的设置中打开“内置 Tailscale”并登录即可。出门或回家均无需切换，Paperboat 会自动使用能够连通的地址。另一台 Mac 需保持唤醒状态；若两台 Mac 无法直接连通，Tailscale 会通过中继转发流量，此时画面会变柔和，延迟也会有所增加。

</details>

<details>
<summary><b>为什么 Paperboat 没有上架 Mac App Store？</b></summary>
<br>

Paperboat Host 使用了少量 macOS 私有接口，主要用于创建虚拟显示器。使用私有接口的应用无法上架 Mac App Store，且未来的 macOS 更新可能会使其失效。

</details>

<details>
<summary><b>另一台 Mac 上的应用如何使用这台 Mac 的麦克风？</b></summary>
<br>

在另一台 Mac 上安装免费的虚拟音频设备 <a href="https://existential.audio/blackhole/">BlackHole 2ch</a>，并将其设为该 Mac 的默认输入设备；Paperboat Host 的菜单会显示是否已配置完成。配置好后，另一台 Mac 上的应用即可使用这台 Mac 的麦克风进行听写、语音聊天和通话。Paperboat 仅在远程应用正在录音时开启本机麦克风。

</details>

<details>
<summary><b>应用如何更新？</b></summary>
<br>

Paperboat 通过 Sparkle 自动更新，大约每天检查一次，并在安装前询问。如果一台 Mac 只用来共享窗口、平时不会打开 Paperboat，它会在后台每天检查一次，自动下载并安装更新，在没有设备连接时切换到新版本。

</details>

<details>
<summary><b>界面提供哪些语言？</b></summary>
<br>

界面提供中文与英文。当 Mac 的首选语言中中文排在英文之前时，界面显示中文；其余情况显示英文。

</details>

<details>
<summary><b>Paperboat 收费吗？</b></summary>
<br>

Mac 版 Paperboat 完全免费且开源，采用 GPL-3.0 许可证。iPhone 与 iPad 版在 <a href="https://apps.apple.com/app/id6845955362">App Store</a> 免费下载，可免费连接和查看窗口；完整控制权限（触控、输入、多窗口与画中画）为一次性买断（美区 $0.99），无任何订阅。同一次买断也将适用于即将推出的 Apple Vision Pro 版。

</details>

<details>
<summary><b>目前有哪些已知限制？</b></summary>
<br>

- 操作远程窗口时，Paperboat 会使用另一台 Mac 唯一的指针，因此坐在那台 Mac 前的人无法同时操作（结束后指针会回到原位）。
- 带入第一个窗口时需要创建虚拟显示器，大约耗时两秒。
- 将文件拖到远程窗口上，文件会存入另一台 Mac 的「下载」文件夹，Paperboat 还会尝试将文件交给指针下的应用。文件暂时只能单向拖入，每次最多 4 GB、500 个文件。文件夹请先压缩。
- 远程应用的声音在这台 Mac 播放的同时，仍会在另一台 Mac 自身的扬声器中播放。
- 较早版本的 Paperboat Host 一次只能连接一台设备。要同时连接多台设备或接收文件，请更新共享窗口的 Mac。
- 在 macOS 27 上，系统的「正在共享」胶囊会遮挡被采集窗口的红、黄、绿按钮；请改用「送回」、⌘W 和 ⌘M。

</details>

## 隐私

Paperboat 无需账号，在您的 Mac 之间不经过我们的任何服务器，也不包含任何分析或追踪。两台 Mac 之间的所有通信均经 TLS 加密，配对密钥仅保存在您的 Mac 上，且仅您的用户账户可读。 [阅读完整隐私政策 →](PRIVACY.zh-CN.md)

## 开发者

Paperboat 使用 Swift 构建；从源码编译的方法、项目结构与测试说明请参阅独立文档。

```sh
swift build          # compile everything
swift test           # run the unit tests
Scripts/build.sh     # build and sign the apps into build/
```

[从源码构建](BUILDING.md) · [贡献指南](CONTRIBUTING.md)

## 许可证

Paperboat 是采用 [GNU General Public License](LICENSE) 第 3 版许可协议的自由软件。

<sub>Mac、macOS、iPhone、iPad、Apple Watch、Apple Vision Pro、visionOS 和 App Store 是 Apple Inc. 的商标；Tailscale 和 BlackHole 归其各自所有者所有；Paperboat 与上述各方均无关联。</sub>
