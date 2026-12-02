import { contextBridge, ipcRenderer } from 'electron';

contextBridge.exposeInMainWorld('bridgeApi', {
  getDashboard: () => ipcRenderer.invoke('dashboard:get'),
  openPage: (name: string) => ipcRenderer.invoke('dashboard:open', name),
  removeBot: (id: string) => ipcRenderer.invoke('dashboard:remove', id),
  testSavedBot: (id: string) => ipcRenderer.invoke('dashboard:test', id),
  setSetting: (key: string, value: boolean) => ipcRenderer.invoke('dashboard:setting', key, value),
  openLogs: () => ipcRenderer.invoke('dashboard:logs'),
  verifyCode: (code: string) => ipcRenderer.invoke('addbot:verify', code),
  scan: () => ipcRenderer.invoke('addbot:scan'),
  testConnection: (address: string) => ipcRenderer.invoke('addbot:test', address),
  saveBot: (input: unknown) => ipcRenderer.invoke('addbot:save', input),
  getPairing: () => ipcRenderer.invoke('pairing:get'),
  closeWindow: () => ipcRenderer.invoke('window:close'),
});
