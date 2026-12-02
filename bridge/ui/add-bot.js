const $ = (id) => document.getElementById(id);
const api = window.bridgeApi;
let verified = false;
let chosen = null;

function say(el, text, kind) { el.textContent = text; el.className = 'msg grow' + (kind ? ' ' + kind : ''); }
function sayMain(text, kind) { $('msg').textContent = text; $('msg').className = 'msg' + (kind ? ' ' + kind : ''); }
function update() {
  $('save').disabled = !(verified && chosen && $('name').value.trim());
  $('test').disabled = !chosen;
}

$('verify').onclick = async () => {
  $('verify').disabled = true;
  say($('verifyMsg'), 'Checking with the sharing server…');
  const r = await api.verifyCode($('code').value);
  verified = r.ok;
  say($('verifyMsg'), r.message, r.ok ? 'ok' : 'bad');
  $('verify').disabled = false;
  update();
};
$('code').oninput = () => { verified = false; say($('verifyMsg'), ''); update(); };

$('scan').onclick = async () => {
  $('scan').disabled = true;
  chosen = null;
  say($('scanMsg'), 'Scanning…');
  const r = await api.scan();
  $('scan').disabled = false;
  const list = $('bots');
  list.textContent = '';
  if (!r.ok) { say($('scanMsg'), r.message, 'bad'); list.hidden = true; update(); return; }
  if (!r.bots.length) { say($('scanMsg'), 'No Bots found. Move closer and scan again.', 'bad'); list.hidden = true; update(); return; }
  say($('scanMsg'), `${r.bots.length} Bot${r.bots.length === 1 ? '' : 's'} found. Strongest signal first.`, 'ok');
  list.hidden = false;
  for (const b of r.bots) {
    const label = document.createElement('label');
    const radio = document.createElement('input');
    radio.type = 'radio'; radio.name = 'bot'; radio.style.width = 'auto'; radio.disabled = b.protected;
    radio.onchange = () => { chosen = b.address; if (!$('name').value) $('name').value = b.name; update(); };
    const name = document.createElement('span');
    name.textContent = `${b.name} · ${b.address.slice(-8)}${b.protected ? ' (password protected, unsupported)' : ''}`;
    const sig = document.createElement('span');
    sig.className = 'sig'; sig.textContent = `${b.rssi} dBm`;
    label.append(radio, name, sig);
    list.append(label);
  }
  update();
};

$('name').oninput = update;

$('test').onclick = async () => {
  $('test').disabled = true;
  sayMain('Connecting to the Bot to read its info…');
  const r = await api.testConnection(chosen);
  sayMain(r.message, r.ok ? 'ok' : 'bad');
  update();
};

$('save').onclick = async () => {
  $('save').disabled = true;
  const r = await api.saveBot({
    code: $('code').value, address: chosen, name: $('name').value,
    wakeTap: $('tap').value || null, wakeDelay: Number($('delay').value),
  });
  sayMain(r.message, r.ok ? 'ok' : 'bad');
  if (r.ok) setTimeout(() => api.closeWindow(), 1500); else update();
};
