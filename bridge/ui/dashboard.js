const $ = (id) => document.getElementById(id);
const api = window.bridgeApi;
const labels = { ready: 'Ready', starting: 'Starting', resyncing: 'Syncing', bluetoothOff: 'Bluetooth off', suspended: 'Asleep' };
let working = false;
let refreshing = false;
let renderedBots = '';
function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  if (className) node.className = className;
  return node;
}
function message(text, bad = false) { $('message').textContent = text; $('message').className = bad ? 'bad' : ''; }
async function action(fn) {
  if (working) return;
  working = true;
  try { await fn(); } catch (e) { message(e.message || 'Operation failed.', true); }
  finally { working = false; await refresh(); }
}
function renderBots(s) {
  const key = JSON.stringify([s.bots, s.busy]);
  if (key === renderedBots) return;
  renderedBots = key;
  $('bots').replaceChildren();
  $('count').textContent = s.bots.length;
  $('empty').hidden = s.bots.length > 0;
  for (const b of s.bots) {
    const card = element('article', undefined, 'bot-card');
    const top = element('div', undefined, 'bot-top');
    top.append(element('h3', b.name));
    card.append(top, element('div', b.onOff === null ? 'Unknown' : b.onOff ? 'On' : 'Off', 'bot-state ' + (b.onOff === null ? 'unknown' : b.onOff ? 'on' : 'off')));
    const last = b.lastResult;
    const when = (at) => new Date(at).toLocaleString([], { dateStyle: 'short', timeStyle: 'short' });
    // Another device or a manual report is newer than this bridge's own last command.
    const src = b.stateSource;
    const elsewhere = src && src.kind !== 'bridge' && (!last || src.at > last.at) ? src : undefined;
    const line = b.pendingDirection ? `${b.pendingDirection.toUpperCase()} accepted; waiting for Bot confirmation…`
      : elsewhere ? `${elsewhere.kind === 'manual' ? 'Set manually' : 'Confirmed by another device'} · ${when(elsewhere.at)}`
      : last ? `${last.message} · ${when(last.at)}` : 'No commands from this bridge yet.';
    card.append(element('p', line, !b.pendingDirection && !elsewhere && last && !last.ok ? 'bad' : undefined));
    const bottom = element('div', undefined, 'bot-bottom');
    bottom.append(element('small', b.serverReachable ? 'Sharing server connected' : 'Sharing server unavailable'));
    const test = element('button', 'Test connection');
    test.disabled = s.busy;
    test.setAttribute('aria-label', `Test connection to ${b.name}`);
    test.onclick = () => action(async () => {
      test.disabled = true;
      try { const r = await api.testSavedBot(b.id); message(r.message, !r.ok); }
      finally { test.disabled = false; }
    });
    bottom.append(test);
    const remove = element('button', 'Remove…', 'danger');
    remove.disabled = s.busy;
    remove.setAttribute('aria-label', `Remove ${b.name}`);
    remove.onclick = () => action(async () => { const r = await api.removeBot(b.id); message(r.message, !r.ok); });
    bottom.append(remove); card.append(bottom); $('bots').append(card);
  }
}
async function refresh() {
  if (refreshing) return;
  refreshing = true;
  try {
    const s = await api.getDashboard();
    if (!s) throw new Error('Bridge status is unavailable.');
    $('status').textContent = s.startupError ? 'Startup failed' : s.busy ? 'Working…' : labels[s.state];
    $('status').className = 'badge ' + (s.startupError ? '' : s.state);
    $('startupError').hidden = !s.startupError;
    $('startupError').textContent = s.startupError || '';
    renderBots(s);
    for (const key of ['allowPressing', 'keepAwakeOnPower', 'startAtLogin']) {
      if (!working) $(key).checked = s.settings[key];
      $(key).disabled = working;
    }
    $('pairingState').textContent = s.commissioned ? 'Connected to a home app' : 'Ready to pair';
    $('power').textContent = s.onBattery ? 'Running on battery; idle sleep is allowed.' : s.settings.keepAwakeOnPower ? 'Plugged in; idle sleep is prevented.' : 'Keep awake is off; idle sleep is allowed.';
    document.documentElement.dataset.rendered = '1';
  } catch (e) { message(e.message || 'Could not refresh status.', true); }
  finally { refreshing = false; }
}
$('add').onclick = $('addFirst').onclick = () => action(() => api.openPage('add-bot'));
$('pairing').onclick = () => action(() => api.openPage('pairing'));
$('logs').onclick = () => action(() => api.openLogs());
for (const key of ['allowPressing', 'keepAwakeOnPower', 'startAtLogin']) {
  $(key).onchange = () => action(() => api.setSetting(key, $(key).checked));
}
void refresh();
const timer = setInterval(() => void refresh(), 1000);
window.addEventListener('beforeunload', () => clearInterval(timer));
