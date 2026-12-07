const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('proxyHelper', {
  run: (action, proxy, payload) => ipcRenderer.invoke('action', action, proxy, payload),
  pickApp: () => ipcRenderer.invoke('pick-app'),
  openPath: (target) => ipcRenderer.invoke('open-path', target)
});
