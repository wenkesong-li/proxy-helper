Electron 5.1 跨平台完整桌面版（Windows & macOS）
基于 Electron（MIT）与 electron-builder（MIT），源码与依赖记录在 package.json。
完整功能：
1. 概览与连接：智能探测系统代理与本地活跃代理端口、三阶段连接诊断（TCP / HTTP CONNECT / 外网 HTTPS / OpenAI 路由可达）、用户级与可选系统级（UAC）同步、WM_SETTINGCHANGE 实时环境广播。
2. 配置对照：逐项对比当前用户环境、系统全局环境与 Codex ~/.codex/.env，支持一键复制终端与 Git 代理命令。
3. 应用入口：Windows ChatGPT 独立代理启动、桌面绿色快捷方式、自定义应用代理/直连快捷方式生成。
4. 历史与备份：按时间倒序展示备份快照，支持在线预览、一键回滚恢复、批量清理与历史审计日志管理。
5. 启动项管理：登录代理环境自动恢复脚本与助手开机自启动管理，内置浅色/深色主题切换。

构建 Windows 包：cd desktop && npm install && npm run build
构建 macOS 包：cd desktop && npm install && npm run build:mac
