(async () => {
  const info = await window.bridgeApi.getPairing();
  document.getElementById('qr').src = info.qrDataUrl;
  document.getElementById('manual').textContent = info.manualFormatted;
  document.getElementById('state').textContent = info.commissioned
    ? 'This bridge is already paired with at least one home app.'
    : 'Not paired yet.';
  document.documentElement.dataset.rendered = '1';
})();
