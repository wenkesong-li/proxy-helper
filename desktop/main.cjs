const { app, BrowserWindow, ipcMain, dialog, shell } = require('electron');
const { execFile } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const net = require('node:net');
const https = require('node:https');
const path = require('node:path');
const crypto = require('node:crypto');

app.disableHardwareAcceleration();

const ALLOWED_ACTIONS = new Set([
  'status', 'detect', 'test', 'apply', 'clear',
  'startup-on', 'startup-off', 'app-autostart-on', 'app-autostart-off',
  'preview-backup', 'restore-backup', 'delete-backups', 'clear-history',
  'launch-chatgpt', 'create-chatgpt-shortcut', 'build-launchers'
]);

function normalizeProxy(raw) {
  let s = String(raw || '').trim().replace(/\/+$/, '');
  if (!s) return '';
  if (!s.includes('://')) s = 'http://' + s;
  return s;
}

function validateProxy(raw) {
  try {
    const u = new URL(raw);
    const port = Number(u.port);
    return (
      u.protocol === 'http:' &&
      Boolean(u.hostname) &&
      Number.isInteger(port) &&
      port >= 1 &&
      port <= 65535 &&
      !u.username &&
      !u.password &&
      (u.pathname === '/' || u.pathname === '') &&
      !u.search &&
      !u.hash
    );
  } catch {
    return false;
  }
}

// Windows 后端：调用 PowerShell backend.ps1
function runWindowsBackend(action, proxy, payloadObj) {
  const scriptPath = app.isPackaged
    ? path.join(process.resourcesPath, 'backend.ps1')
    : path.join(__dirname, 'backend.ps1');
  const payloadStr = payloadObj ? JSON.stringify(payloadObj) : '';
  return new Promise((resolve, reject) => {
    execFile(
      'powershell.exe',
      [
        '-NoLogo', '-NoProfile', '-NonInteractive',
        '-ExecutionPolicy', 'Bypass',
        '-File', scriptPath,
        '-Action', action,
        '-Proxy', proxy || '',
        '-Payload', payloadStr,
        '-AppExe', process.execPath
      ],
      { windowsHide: true, timeout: 28000, maxBuffer: 4 * 1024 * 1024 },
      (err, out, stderr) => {
        if (err) return reject(new Error((stderr || err.message || '执行失败').trim()));
        try {
          resolve(JSON.parse(String(out).replace(/^\uFEFF/, '').trim()));
        } catch {
          reject(new Error('无法解析系统响应：' + String(out).slice(0, 220)));
        }
      }
    );
  });
}

// macOS / POSIX 后端：原生 Node 实现，支持跨平台运行与调试
function execCmd(bin, args, timeout = 5000) {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout, maxBuffer: 1024 * 1024 }, (err, stdout, stderr) => {
      resolve({ code: err ? (err.code || 1) : 0, out: String(stdout || stderr || '') });
    });
  });
}

function probeHttpConnectNode(proxyUrl, timeoutMs = 1000) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    let u;
    try { u = new URL(proxyUrl); } catch {
      return resolve({ tcpOk: false, tcpMs: 0, connectOk: false, detail: '无效代理地址' });
    }
    const host = u.hostname === 'localhost' ? '127.0.0.1' : u.hostname;
    const port = Number(u.port);
    const sock = new net.Socket();
    let settled = false;
    const finish = (res) => {
      if (settled) return;
      settled = true;
      sock.destroy();
      resolve(res);
    };
    sock.setTimeout(timeoutMs);
    sock.on('timeout', () => finish({ tcpOk: false, tcpMs: Date.now() - t0, connectOk: false, detail: `连接超时 (${host}:${port})` }));
    sock.on('error', (e) => finish({ tcpOk: false, tcpMs: Date.now() - t0, connectOk: false, detail: e.message }));
    sock.connect(port, host, () => {
      const tcpMs = Date.now() - t0;
      sock.setTimeout(1500);
      sock.write('CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nProxy-Connection: close\r\n\r\n');
      sock.once('data', (buf) => {
        const line = buf.toString('utf8').split(/\r?\n/)[0].trim();
        if (/^HTTP\/1\.[01]\s+200\b/.test(line)) {
          finish({ tcpOk: true, tcpMs, connectOk: true, detail: line });
        } else {
          finish({ tcpOk: true, tcpMs, connectOk: false, detail: '非 HTTP CONNECT 代理：' + line });
        }
      });
    });
  });
}

async function runMacBackend(action, rawProxy, payloadObj = {}) {
  const home = os.homedir();
  const dataDir = path.join(home, 'Library/Application Support/ChatGPTProxy');
  const envPath = path.join(home, '.codex/.env');
  const startupPlist = path.join(home, 'Library/LaunchAgents/local.chatgpt.proxy-env.plist');
  const startupScript = path.join(dataDir, 'set-proxy-env.sh');
  const historyPath = path.join(dataDir, 'history.log');
  const launchersDir = path.join(dataDir, '应用启动入口');
  const appListPath = path.join(dataDir, 'applications.json');
  const keys = ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'NO_PROXY', 'no_proxy', 'NODE_USE_ENV_PROXY'];
  fs.mkdirSync(dataDir, { recursive: true });

  const writeHistory = (msg) => {
    const ts = new Date().toISOString().replace('T', ' ').slice(0, 19);
    fs.appendFileSync(historyPath, `${ts}  ${msg.replace(/[\r\n]+/g, ' | ')}\n`, 'utf8');
  };

  const parseEnv = () => {
    const map = {};
    if (!fs.existsSync(envPath)) return map;
    for (const raw of fs.readFileSync(envPath, 'utf8').split(/\r?\n/)) {
      let s = raw.trim();
      if (!s || s.startsWith('#')) continue;
      if (s.startsWith('export ')) s = s.slice(7).trim();
      const idx = s.indexOf('=');
      if (idx < 0) continue;
      const k = s.slice(0, idx).trim();
      let v = s.slice(idx + 1).trim().replace(/^(['"])(.*)\1$/, '$2');
      if (keys.includes(k)) map[k] = v;
    }
    return map;
  };

  const listBackups = () => {
    const specs = [
      { dir: path.join(home, '.codex'), prefix: '.env.backup-', kind: 'Codex .env' },
      { dir: dataDir, prefix: 'environment.backup-', kind: '用户环境变量快照' },
      { dir: dataDir, prefix: 'set-proxy-env.sh.backup-', kind: '登录恢复脚本' },
      { dir: path.join(home, 'Library/LaunchAgents'), prefix: 'local.chatgpt.proxy-env.plist.backup-', kind: 'LaunchAgent 配置' }
    ];
    const out = [];
    for (const sp of specs) {
      if (!fs.existsSync(sp.dir)) continue;
      for (const name of fs.readdirSync(sp.dir)) {
        if (!name.startsWith(sp.prefix)) continue;
        const full = path.join(sp.dir, name);
        try {
          const st = fs.lstatSync(full);
          if (!st.isFile() || st.isSymbolicLink()) continue;
          out.push({
            path: full,
            name,
            kind: sp.kind,
            date: st.mtime.toISOString().replace('T', ' ').slice(0, 19),
            ticks: st.mtimeMs,
            size: st.size
          });
        } catch {}
      }
    }
    return out.sort((a, b) => b.ticks - a.ticks);
  };

  const runStaged = async (proxyUrl) => {
    const t0 = Date.now();
    const stages = [];
    const p = await probeHttpConnectNode(proxyUrl, 1200);
    stages.push({ name: '1. 本地代理端口 TCP 连通', passed: p.tcpOk, detail: p.tcpOk ? '端口监听正常' : p.detail, latencyMs: p.tcpMs });
    if (!p.tcpOk) return { ok: false, summary: '本地端口不可达：' + p.detail, totalMs: Date.now() - t0, stages };
    stages.push({ name: '2. HTTP CONNECT 隧道握手', passed: p.connectOk, detail: p.connectOk ? `握手通过 (${p.detail})` : p.detail, latencyMs: null });
    if (!p.connectOk) return { ok: false, summary: '协议握手失败：' + p.detail, totalMs: Date.now() - t0, stages };
    const hs0 = Date.now();
    const curl = await execCmd('/usr/bin/curl', ['--noproxy', '', '--proxy', proxyUrl, '--connect-timeout', '4', '--max-time', '7', '-sSf', '-o', '/dev/null', 'https://example.com'], 8500);
    const httpsOk = curl.code === 0;
    stages.push({ name: '3. 外网 HTTPS 链路验证', passed: httpsOk, detail: httpsOk ? 'HTTPS 访问正常 (https://example.com)' : '外网请求失败：' + curl.out.trim().slice(0, 100), latencyMs: Date.now() - hs0 });
    return {
      ok: httpsOk,
      summary: httpsOk ? `代理连接测试通过（总耗时 ${Date.now() - t0} ms）。` : 'HTTP 隧道已建立，但外网 HTTPS 访问失败。',
      totalMs: Date.now() - t0,
      stages
    };
  };

  const norm = normalizeProxy(rawProxy);
  let message = '已读取当前代理状态。';
  let diagnostic = null;
  let preview = null;

  if (action === 'test') {
    if (!validateProxy(norm)) throw new Error('请输入有效的 http://主机:端口');
    diagnostic = await runStaged(norm);
    writeHistory(`test · ${norm} · ${diagnostic.summary}`);
    message = diagnostic.summary;
  } else if (action === 'apply') {
    if (!validateProxy(norm)) throw new Error('请输入有效的 http://主机:端口');
    if (payloadObj.verifyFirst !== false) {
      diagnostic = await runStaged(norm);
      if (!diagnostic.ok) throw new Error('连接验证未通过，未修改配置：' + diagnostic.summary);
    }
    fs.mkdirSync(path.dirname(envPath), { recursive: true });
    let lines = [];
    if (fs.existsSync(envPath)) {
      fs.copyFileSync(envPath, `${envPath}.backup-${crypto.randomUUID()}`);
      lines = fs.readFileSync(envPath, 'utf8').split(/\r?\n/).filter((l) => {
        const s = l.trim().replace(/^export\s+/, '');
        const k = s.split('=')[0].trim();
        return !keys.map((x) => x.toLowerCase()).includes(k.toLowerCase()) && l !== '';
      });
    }
    for (const k of keys) {
      const v = k === 'NODE_USE_ENV_PROXY' ? '1' : (k.toLowerCase() === 'no_proxy' ? 'localhost,127.0.0.1,::1' : norm);
      lines.push(`${k}=${v}`);
      await execCmd('/bin/launchctl', ['setenv', k, v]);
    }
    fs.writeFileSync(envPath, lines.join('\n') + '\n', 'utf8');
    message = `已同步 macOS 会话环境与 Codex .env → ${norm}。请重启已打开的目标应用。`;
    writeHistory(`apply · ${norm} · ${message}`);
  } else if (action === 'clear') {
    for (const k of keys) await execCmd('/bin/launchctl', ['unsetenv', k]);
    if (fs.existsSync(envPath)) {
      fs.copyFileSync(envPath, `${envPath}.backup-${crypto.randomUUID()}`);
      const lines = fs.readFileSync(envPath, 'utf8').split(/\r?\n/).filter((l) => {
        const s = l.trim().replace(/^export\s+/, '');
        const k = s.split('=')[0].trim();
        return !keys.map((x) => x.toLowerCase()).includes(k.toLowerCase()) && l !== '';
      });
      fs.writeFileSync(envPath, lines.length ? lines.join('\n') + '\n' : '', 'utf8');
    }
    message = '已备份并清除代理环境变量与 Codex .env 代理项。';
    writeHistory(`clear · ${message}`);
  } else if (action === 'preview-backup') {
    const allowed = new Set(listBackups().map((b) => b.path));
    if (!allowed.has(payloadObj.path)) throw new Error('无效的备份路径');
    preview = fs.readFileSync(payloadObj.path, 'utf8').slice(0, 6000);
    message = '已加载备份预览。';
  } else if (action === 'restore-backup') {
    const allowed = new Set(listBackups().map((b) => b.path));
    if (!allowed.has(payloadObj.path)) throw new Error('无效的备份路径');
    if (path.basename(payloadObj.path).startsWith('.env.backup-')) {
      if (fs.existsSync(envPath)) fs.copyFileSync(envPath, `${envPath}.backup-${crypto.randomUUID()}`);
      fs.copyFileSync(payloadObj.path, envPath);
      message = '已恢复 Codex .env 配置文件。';
    } else {
      throw new Error('请在原生端恢复此类系统备份');
    }
    writeHistory(`restore · ${path.basename(payloadObj.path)}`);
  } else if (action === 'delete-backups') {
    const allowed = new Set(listBackups().map((b) => b.path));
    let count = 0;
    for (const p of payloadObj.paths || []) {
      if (allowed.has(p) && fs.existsSync(p)) { fs.unlinkSync(p); count++; }
    }
    message = `已永久删除 ${count} 个备份文件。`;
  } else if (action === 'clear-history') {
    if (fs.existsSync(historyPath)) fs.unlinkSync(historyPath);
    message = '已清空操作历史记录。';
  }

  const sc = await execCmd('/usr/sbin/scutil', ['--proxy']);
  let sysProxy = '';
  const mEnable = sc.out.match(/HTTPEnable\s*:\s*1/);
  const mHost = sc.out.match(/HTTPProxy\s*:\s*(\S+)/);
  const mPort = sc.out.match(/HTTPPort\s*:\s*(\d+)/);
  if (mEnable && mHost && mPort) sysProxy = `http://${mHost[1]}:${mPort[1]}`;

  const envMap = parseEnv();
  const values = [];
  for (const k of keys) {
    const r = await execCmd('/bin/launchctl', ['getenv', k]);
    values.push({ name: k, user: r.out.trim() || null, machine: null, env: envMap[k] || null });
  }

  const candidates = [];
  const seen = new Set();
  const pushCand = async (url, source) => {
    const n = normalizeProxy(url);
    if (!validateProxy(n) || seen.has(n)) return;
    seen.add(n);
    const pr = await probeHttpConnectNode(n, 220);
    candidates.push({ url: n, source, reachable: pr.tcpOk && pr.connectOk });
  };
  if (sysProxy) await pushCand(sysProxy, '系统代理');
  if (values[0]?.user) await pushCand(values[0].user, '会话环境');
  if (envMap.HTTP_PROXY) await pushCand(envMap.HTTP_PROXY, 'Codex .env');
  for (const pt of [7890, 7891, 7897, 10808, 6152]) {
    const u = `http://127.0.0.1:${pt}`;
    if (!seen.has(u)) {
      const pr = await probeHttpConnectNode(u, 150);
      if (pr.tcpOk && pr.connectOk) candidates.push({ url: u, source: '本地活跃端口', reachable: true });
    }
  }

  const history = fs.existsSync(historyPath)
    ? fs.readFileSync(historyPath, 'utf8').split(/\r?\n/).filter(Boolean).reverse().slice(0, 120)
    : [];
  const apps = fs.existsSync(appListPath) ? JSON.parse(fs.readFileSync(appListPath, 'utf8')) : [];

  return {
    ok: true,
    platform: process.platform,
    system: sysProxy,
    enabled: Boolean(sysProxy),
    values,
    startup: fs.existsSync(startupPlist),
    startupProxy: '',
    appAutostart: false,
    candidates,
    diagnostic,
    backups: listBackups(),
    history,
    apps,
    preview,
    paths: { envFile: envPath, dataDir, startupScript, launchersDir },
    message
  };
}

function createWindow() {
  const win = new BrowserWindow({
    width: 1080,
    height: 760,
    minWidth: 940,
    minHeight: 660,
    title: '代理配置助手',
    backgroundColor: '#f4f7f9',
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true
    }
  });
  win.setMenuBarVisibility(false);
  win.loadFile('index.html');
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
}

app.whenReady().then(createWindow);

ipcMain.handle('action', async (_, action, proxy, payload) => {
  if (!ALLOWED_ACTIONS.has(action)) throw new Error('不支持的操作：' + action);
  const norm = normalizeProxy(proxy);
  if (['apply', 'test', 'startup-on', 'launch-chatgpt', 'create-chatgpt-shortcut', 'build-launchers'].includes(action)) {
    if (!validateProxy(norm)) throw new Error('请输入有效的 http://主机:端口（1–65535，不含账号密码）');
  }
  if (process.platform === 'win32') {
    return runWindowsBackend(action, norm, payload);
  }
  return runMacBackend(action, norm, payload);
});

ipcMain.handle('pick-app', async () => {
  const isWin = process.platform === 'win32';
  const res = await dialog.showOpenDialog({
    title: '选择应用程序',
    properties: ['openFile', 'multiSelections'],
    filters: isWin
      ? [{ name: 'Windows 可执行程序', extensions: ['exe'] }]
      : [{ name: 'macOS 应用', extensions: ['app'] }]
  });
  if (res.canceled) return [];
  return res.filePaths;
});

ipcMain.handle('open-path', async (_, target) => {
  if (!target || typeof target !== 'string') return false;
  if (fs.existsSync(target)) {
    const st = fs.statSync(target);
    if (st.isDirectory()) {
      await shell.openPath(target);
    } else {
      shell.showItemInFolder(target);
    }
    return true;
  }
  const parent = path.dirname(target);
  if (fs.existsSync(parent)) {
    await shell.openPath(parent);
    return true;
  }
  return false;
});

app.on('window-all-closed', () => app.quit());
