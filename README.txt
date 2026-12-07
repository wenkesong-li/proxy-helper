Proxy Helper / 代理配置助手 v5.1.0

跨平台（macOS 与 Windows）代理环境集中诊断、同步、隔离与备份恢复工具。
专为解决 ChatGPT 桌面端、Codex CLI / 桌面端、Node 工具子进程及终端因代理端口不一致或环境变量未同步导致的连接异常而设计。

================ 核心功能（v5.1 全端统一架构） ================

1. 概览与智能连接
   - 自动发现系统网络代理与本地活跃代理客户端监听端口（Clash / Mihomo / Surge / Sing-box / V2Ray / Xray 等），支持候选端口一键点选与地址自动补全 http://。
   - 分阶段连接诊断：依次检测 ① 本地端口 TCP 连通 → ② HTTP CONNECT 隧道握手 → ③ 外网 HTTPS 链路 → ④ OpenAI API 节点可达性与耗时（ms）。
   - 灵活作用域同步：macOS 同步 launchctl GUI 会话环境与 ~/.codex/.env；Windows 支持自由勾选“仅当前用户（免管理员 UAC）”或“同时写入系统级全局环境（UAC）”，并自动广播 WM_SETTINGCHANGE。
   - 支持勾选“应用前先验证连接（推荐）”，也可取消勾选用于离线或特殊内网代理写入。

2. 配置对照与终端辅助
   - 可视化多列对比当前用户环境、系统全局环境与 Codex ~/.codex/.env，实时标记一致 / 差异 / 未设置状态。
   - 内置终端 Shell（zsh/bash/PowerShell）与 Git 全局 HTTP/HTTPS 代理快捷命令复制面板，以及一键复制脱敏诊断报告。

3. 应用专属启动入口（防全局污染）
   - macOS：可为 ChatGPT.app、Codex.app 生成注入代理的独立 .app 启动器，为 ToDesk.app 等远控软件生成强制清空代理变量的“直连”启动器，支持按应用隔离模式。
   - Windows：支持单次注入代理直接启动 ChatGPT、创建桌面“ChatGPT - Green Proxy”绿色快捷方式，以及为任意 EXE 生成专属代理 / 直连快捷入口（.lnk）。

4. 历史审计与备份一键回滚
   - 每次应用或清除配置前自动创建快照备份（按时间倒序排列，自动过滤软链接）。
   - 支持在线预览备份内容、一键回滚恢复指定备份（.env、环境变量快照、登录脚本、启动项）、全选批量清理以及操作历史日志查看与清空。

5. 登录启动项管理
   - macOS：管理 local.chatgpt.proxy-env LaunchAgent，更新端口时自动执行 bootout + bootstrap 重新加载。
   - Windows：独立管理“登录时后台自动恢复代理变量”与“登录后自动打开助手主窗口”。

================ 发行包选择与构建说明 ================

GitHub Releases 提供三种成品包：
1. ProxyHelper-macOS-universal.zip：macOS 原生通用版（SwiftUI，支持 Apple Silicon macOS 12+ 与 Intel macOS 14+，零外部依赖，体积 < 1 MB）。
2. ProxyHelper-Windows-Lightweight-x64.exe：Windows 原生零依赖轻量单文件版（基于系统内置 .NET Framework 与 PowerShell 5.1，体积约 270 KB，双击即用）。
3. ProxyHelper-Windows-Desktop-x64.zip：Electron 5.1 完整桌面版（支持浅色/深色主题切换，解压后运行 ProxyHelper.exe）。

本地构建与自检命令：
- macOS 原生自检与通用打包：
  swiftc -O -target arm64-apple-macosx12.0 source/main.swift -o ProxyHelper-arm64
  swiftc -O -target x86_64-apple-macosx14.0 source/main.swift -o ProxyHelper-x86_64
  ./ProxyHelper-arm64 --self-test
- Windows PowerShell 语法与功能单元测试：
  pwsh -NoProfile -File source/Windows.Tests.ps1
- Electron 跨平台桌面版：
  cd desktop && npm install && npm start
  打包 Windows：npm run build   |   打包 macOS：npm run build:mac

注意：
- PowerShell 脚本（Windows/ProxyHelper.ps1 与 desktop/backend.ps1）必须保留 UTF-8 with BOM 编码，兼容 Windows PowerShell 5.1。
- 已运行的桌面应用或终端不会自动热刷新环境变量；修改或清除代理后，请保存工作并完全退出、重新打开目标应用。
