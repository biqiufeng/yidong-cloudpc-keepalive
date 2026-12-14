# 移动云电脑保活（YidongKeepAlive）

[![Platform](https://img.shields.io/badge/macOS-13%2B-007AFF?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5%20%2F%20SwiftUI-F05138?logo=swift&logoColor=white)](https://www.swift.org/)
[![Dependencies](https://img.shields.io/badge/Dependencies-Zero-2EA043)](#项目结构)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

一款专为 **macOS 移动云电脑客户端** 设计的极简原生保活小工具，用于防止云电脑默认 **30 分钟无操作自动休眠 / 断开连接**。

不切屏、不抢鼠标、不弹广告、无第三方依赖，**关闭 App 窗口即彻底停止所有监控**，不在后台留任何常驻守护进程。

![界面预览](assets/preview.png)

---

## 核心特性

- **真正后台静默保活**：即使移动云电脑放在另一个全屏空间（macOS Space）且已切入后台，也能把保活输入直接送达底层 SPICE 通道——**不切屏、不抢焦点、不动你 Mac 的物理鼠标**。
- **零误触设计**：不会在你上次停留的位置乱点左键或弹出右键菜单，只向 Windows 底部任务栏左侧空白区域发送纯坐标微移与无前置按下的抬起事件。
- **按需运行，自动跳过**：
  - 移动云电脑**未启动 / 未连接** → 自动跳过，什么也不做；
  - 你**正在前台操作**移动云电脑（本机键鼠空闲 `< 2 分钟`）→ 自动跳过，不打扰；
  - 切到**后台其他桌面**，或前台挂机离开超过 2 分钟 → 自动定时保活。
- **关窗即停，干净无残留**：无隐藏 `launchd` 守护进程，点左上角关闭按钮或 `Cmd+Q` 退出即完全停止监控。
- **一键打开自动连接 & 一键关闭移动云电脑**：底部内置「打开并连接云电脑」与「关闭移动云电脑」快捷按钮，支持「打开后自动连接」开关（默认开启：启动移动云电脑客户端后自动识别并点击界面上的「连接」按钮进入云桌面；关闭时会同时安全退出云桌面视图与启动器）。
- **100% 本地开源透明**：单文件纯原生 Swift + SwiftUI（约 400 行），零网络请求、零遥测，编译产物仅约 340 KB。

---

## 工作原理

macOS 版移动云电脑的远程桌面视图进程为 `com.chinaMobile.SOHOCloudComputer`，底层基于 `CocoaSpice / spice-client-glib`（SPICE 协议）。客户端在进入后台全屏空间后会暂停渲染，并忽略普通的 `mouseMoved` 事件；但经过实测与客户端日志验证：

```mermaid
flowchart LR
    A["YidongKeepAlive.app<br/>定时检测 (默认 10 分钟)"] --> B{"云桌面进程<br/>是否运行?"}
    B -- 否 --> C["静默跳过"]
    B -- 是 --> D{"正在前台操作?<br/>(空闲 < 2 分钟)"}
    D -- 是 --> C
    D -- 否 --> E["窗口定向 CGEvent.postToPid<br/>otherMouseDragged + leftMouseUp"]
    E --> F["CocoaSpice 视图接收<br/>drop=none → stage=route"]
    F --> G["SPICE 输入通道<br/>kind=absolute (button=0)<br/>kind=up (button=1)"]
    G --> H["云桌面服务端 & Windows<br/>重置无操作计时器"]
```

1. **窗口定向投递**：通过 `CGWindowListCopyWindowInfo` 定位移动云电脑主显示窗口（自动过滤悬浮小条），借助 `NSEvent.mouseEvent(...).cgEvent` 附加目标 PID 与 WindowID 后调用 `CGEvent.postToPid`。
2. **为什么选 `otherMouseDragged` + 独立 `leftMouseUp`**：
   - `otherMouseDragged`（`type=27`）在客户端后台（`active=0, keyWindow=0`）仍会被路由为 `SPICE kind=absolute, button=0`（无任何按键按下，纯坐标微移 `2px` 到 Windows 任务栏左侧空白区），不会拖拽选中任何内容；
   - 单独发送无前置按下的 `leftMouseUp`（`type=2`）会被路由为 `SPICE kind=up, button=1`，不会触发 macOS 的「点击激活窗口」，也不会误点网页链接或弹出菜单。
3. **投递自检**：每次保活后自动检查 `~/Library/Logs/移动云电脑/com.chinaMobile.SOHOCloudComputer*.log` 是否写入 `stage=api_return`，实时在界面上反馈「保活成功」或权限异常。

---

## 快速开始

### 环境要求
- macOS 13.0 及以上（支持 Apple Silicon 与 Intel）
- Xcode Command Line Tools（未安装时运行 `xcode-select --install` 即可）
- 已安装 macOS 版「移动云电脑」客户端

### 一键编译与安装

```bash
git clone https://github.com/biqiufeng/yidong-cloudpc-keepalive.git
cd yidong-cloudpc-keepalive

# 编译并安装到 ~/Applications/YidongKeepAlive.app
./scripts/build.sh --install

# 启动应用
open ~/Applications/YidongKeepAlive.app
```

> 仅编译不安装（产物输出到 `./dist/YidongKeepAlive.app`）：
> ```bash
> ./scripts/build.sh
> ```
>
> 构建 Apple Silicon + Intel 通用二进制（Universal Binary）：
> ```bash
> ./scripts/build.sh --universal
> ```

---

## 首次权限设置（必看）

因为需要向移动云电脑窗口投递后台事件，首次打开需要授予 macOS 辅助功能 / 设备控制权限：

1. 点击窗口中的 **「去设置」** 按钮（或手动打开 **系统设置 → 隐私与安全**）：
   - **macOS 13 – 15**：进入 **辅助功能（Accessibility）**
   - **macOS 26 / 27+**：进入 **设备控制和数据访问**
2. 点击列表左下角 **`+`**，选择 `~/Applications/YidongKeepAlive.app`（绿色显示器图标）并确认开关处于开启状态。
3. **关闭并重新打开一次 `YidongKeepAlive.app`**（如需完全刷新系统 `PostEvent` 缓存可重启一次；勾选后界面上的辅助功能状态指示会实时变绿）。
4. 窗口状态栏显示绿色 **「已授权」** 后，点一下 **「立即保活一次」**，看到 **「保活成功（第 1 次）」** 即配置完成。

> **重新编译后的提示**：本地自签名 App 重新编译后签名哈希会变化。如果在权限列表里看到开关明明开着、窗口仍提示「需重新勾选」，请先选中旧条目点 **`-`（减号）删除**，再点 **`+` 重新添加**，最后重启 App 即可。

---

## 命令行模式（可选）

如果你习惯脚本调用，编译后的二进制也支持无界面单次运行：

```bash
# 检查当前环境的事件投递与辅助功能权限
~/Applications/YidongKeepAlive.app/Contents/MacOS/YidongKeepAlive --check-perms

# 单次执行保活（若正在前台操作会自动跳过）
~/Applications/YidongKeepAlive.app/Contents/MacOS/YidongKeepAlive --once

# 强制单次执行保活
~/Applications/YidongKeepAlive.app/Contents/MacOS/YidongKeepAlive --once --force
```

运行日志默认记录在：`~/Library/Logs/yidong-keepalive.log`（超过 1 MB 自动轮转清理）。

---

## 项目结构

```text
yidong-cloudpc-keepalive/
├── Sources/
│   └── main.swift            # 核心保活引擎 + SwiftUI 原生界面（零第三方依赖）
├── Resources/
│   └── Info.plist            # App Bundle 元数据
├── scripts/
│   ├── build.sh              # 一键生成图标、编译、签名、打包与安装脚本
│   └── make-icon.swift       # 使用 AppKit + SF Symbols 生成 AppIcon.icns
├── assets/
│   └── preview.png           # 应用界面预览图
├── LICENSE                   # MIT 开源协议
└── README.md
```

---

## 常见问题（FAQ）

**Q：关闭窗口后还会在后台偷偷运行吗？**
不会。应用实现了 `applicationShouldTerminateAfterLastWindowClosed -> true`，关闭窗口即完全退出进程，没有任何后台残留。

**Q：为什么没有用第三方工具或 Electron？**
纯原生 Swift + AppKit/SwiftUI 打包只有 ~340 KB，内存占用极低，且直接调用系统 CoreGraphics / IOKit API，源码透明便于所有人审计。

**Q：保活期间会影响我在 Mac 主桌面打字、看视频或开会吗？**
不会。事件通过 `CGEvent.postToPid` 定向发往云电脑进程窗口，不会切换桌面空间，不会抢走输入法焦点，也不会移动你的物理鼠标光标。

---

## 隐私与安全声明

- 本项目**不包含任何网络请求代码**，不收集任何个人数据、账号信息或屏幕内容。
- 仅在本地读取 `~/Library/Logs/移动云电脑/` 下的客户端输入路由日志以判断 `stage=api_return` 是否投递成功。
- 仅用于个人合法拥有的云电脑防误休眠，请遵守相关服务条款。

## License

[MIT](LICENSE)
