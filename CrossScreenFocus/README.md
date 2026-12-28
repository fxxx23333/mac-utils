# CrossScreenFocus

超轻量的原生 macOS 跨显示器自动聚焦菜单栏工具（Objective-C + AppKit + `CGEventTap` + `AXUIElement`）。

## 解决什么问题
在 macOS 扩展多屏模式下，从笔记本屏幕把鼠标移到外接显示器时，焦点默认仍停留在原屏幕，往往需要先点一下才能正常操作目标屏幕上的窗口。

相比 `AutoRaise` 等同屏高频轮询工具，**CrossScreenFocus 只在「跨显示器那一瞬间」触发一次聚焦**：
- **纯事件驱动（零轮询）**：`kCGEventTapOptionListenOnly`，绝不阻塞鼠标指针，空闲唤醒 `IDLEW = 0`
- **单屏自动休眠**：拔掉外接显示器后自动关闭事件监听
- **同屏不干预**：避开关闭按钮点不掉、多窗口乱抬升、JetBrains/Electron 误触发等常见痛点
- **跳过拖拽**：按住鼠标左/右/中键拖动时不会切换焦点
- **无废弃 Carbon API**：仅使用现代 `NSRunningApplication` + `AXUIElement`
- **体积小 / 占用低**：原生 `arm64`，运行内存约 `14 MB`，CPU `~0.0%`

## 目录内容
- `CrossScreenFocus.m`：完整源码
- `Info.plist`：应用配置（`LSUIElement=true`，仅显示顶部菜单栏图标，无 Dock 图标）
- `build.sh`：一键编译并签名脚本（输出 `CrossScreenFocus.app`）
- `CrossScreenFocus.app`：已编译签名的 Apple Silicon (`arm64`) 应用包
- `CrossScreenFocus.app.zip`：方便直接下载解压的版本

## 安装与使用
1. 将 `CrossScreenFocus.app` 拖入 `/Applications/`（或运行 `./build.sh` 自行编译）。
2. 如提示未验证开发者，执行：
   ```bash
   xattr -cr /Applications/CrossScreenFocus.app
   ```
3. 启动后，点击顶部菜单栏右上角的**双屏小图标** → **「打开辅助功能设置…」**，添加并勾选 `应用程序 → CrossScreenFocus`。
4. 授权后即可生效：鼠标从一块屏移到另一块屏停约 `40ms` 即自动聚焦该屏最前窗口。

## 开机自启（可选）
将以下内容保存为 `~/Library/LaunchAgents/com.local.cross-screen-focus.plist`：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.local.cross-screen-focus</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/CrossScreenFocus.app/Contents/MacOS/CrossScreenFocus</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
</dict>
</plist>
```

加载：
```bash
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.local.cross-screen-focus.plist
```
