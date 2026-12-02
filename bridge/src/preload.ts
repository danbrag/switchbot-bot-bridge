import { contextBridge, ipcRenderer } from 'electron';

contextBridge.exposeInMainWorld('bridgeApi', {
  verifyCode: (code: string) => ipcRenderer.invoke('addbot:verify', code),
  scan: () => ipcRenderer.invoke('addbot:scan'),
  testConnection: (address: string) => ipcRenderer.invoke('addbot:test', address),
  saveBot: (input: unknown) => ipcRenderer.invoke('addbot:save', input),
  getPairing: () => ipcRenderer.invoke('pairing:get'),
  closeWindow: () => ipcRenderer.invoke('window:close'),
});
