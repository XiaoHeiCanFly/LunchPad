# 安装说明

此包适用于 macOS 26.5 或更高版本，包含 Apple Silicon 与 Intel 两种架构。

更新前请退出 LunchPad。打开 DMG，将 LunchPad.app 拖到 Applications，替换旧版后从“应用程序”启动。

## 签名与权限

GitHub 自动构建使用 ad-hoc 临时签名，每次更新都可能需要重新授权。本机开发包使用同一 Apple Development 签名身份更新时，macOS 通常可以沿用之前的授权。两种构建之间切换时，系统可能要求重新授权。两者均未经过 Apple 公证，Gatekeeper 可能阻止打开。

请只从可信仓库下载并核对 SHA256SUMS.txt。在确认来源后，可按 macOS 的提示进入“系统设置 → 隐私与安全性”处理被阻止的应用。不要关闭系统安全保护或执行全局绕过命令。

在 LunchPad 的“设置 → Dock 预览”中可以授权辅助功能和屏幕录制。四指捏合需要辅助功能权限，显示窗口内容还需要屏幕录制权限。如果 macOS 提示退出并重新打开应用，请按提示操作。

需要面向普通用户分发时，应另行接入 Developer ID 签名和公证。

## 源码与许可

DMG 内附带 LICENSE 和 NOTICE.md。对应版本源码见同一 GitHub Release 中的 `LunchPad-版本-universal-source.tar.gz`。
