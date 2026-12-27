// Live screen server. Runs inside the virtual machine (Node.js 12 or newer, no extra packages).
// 1) Measures the three fake devices once per second.
// 2) Sends the numbers to the web page (Server-Sent Events).
// 3) Starts and stops heavy downloads (visitors, staff) and the visitor speed limit when the page asks.
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');
const { spawn, execFile } = require('child_process');

const PORT = 8080;
const RADIO_MBIT = 20;                                // shared radio limit, set by lab-radio
const LATE_MS = Number(process.env.LATE_MS || 30);    // our own warning level, not a medical rule
const STAFF_MBIT = 10;                                // staff limit, always on, set by lab-limit
const BUSY_SECONDS = 120;                             // a heavy download stops by itself after this time
const HISTORY = 60;                                   // seconds shown in the charts
const HOSTS = ['127.0.0.1:3334', 'localhost:3334', '127.0.0.1:8080'];

// Each device lives in its own network namespace. The gateway is its core port.
const devices = {
  heart: { prefix: 'dev1-', net: '10.45.', gateway: '10.45.0.1' },
  staff: { prefix: 'dev3-', net: '10.47.', gateway: '10.47.0.1' },
  visitor: { prefix: 'dev2-', net: '10.46.', gateway: '10.46.0.1' },
};
for (const d of Object.values(devices)) {
  Object.assign(d, { ns: null, connected: false, speed: 0, bytes: null, at: 0, pings: [], heard: 0, ping: null, pingStart: 0 });
}

const viewers = new Set();
const history = [];
let limitOn = null;
// Heavy downloads. Each one is null, or { process, ends, stopped } while it runs.
const busy = { visitor: null, staff: null };
const busyServer = { visitor: ['lab-iperf4', '5204'], staff: ['lab-iperf6', '5206'] };
const busyName = { visitor: 'visitor phone', staff: 'staff tablet' };
let stream = null;      // the heart monitor's steady 1 Mbit/s of data
let streamRetry = 0;
let message = '';
let lastViewer = 0;

function run(cmd, args) {
  return new Promise((done) => {
    execFile(cmd, args, { timeout: 5000 }, (err, out) => done(err ? '' : out));
  });
}

function inside(d, args) {   // start a program inside the device
  return spawn('ip', ['netns', 'exec', d.ns].concat(args), { stdio: ['ignore', 'pipe', 'ignore'] });
}

// ---------- measuring ----------
function startPing(d) {
  const p = inside(d, ['ping', '-n', '-i', '0.5', d.gateway]);
  d.ping = p;
  d.pingStart = Date.now();
  p.stdout.on('data', (text) => {
    for (const m of String(text).matchAll(/time=([\d.]+)/g)) {
      d.pings.push(Number(m[1]));
      d.pings = d.pings.slice(-5);
      d.heard = Date.now();
    }
  });
  p.on('error', () => {});
  p.on('close', () => { if (d.ping === p) d.ping = null; });
}

function delayOf(d) {        // middle value of the last 5 pings, so one odd ping does not shout
  if (!d.pings.length || Date.now() - d.heard > 3000) return null;
  const sorted = d.pings.slice().sort((a, b) => a - b);
  return sorted[Math.floor(sorted.length / 2)];
}

async function measure(d) {
  let names = [];
  try { names = fs.readdirSync('/run/netns').sort(); } catch (e) { /* no devices yet */ }
  d.ns = names.find((n) => n.startsWith(d.prefix)) || null;
  let link = null;
  if (d.ns) {
    try {
      link = JSON.parse(await run('ip', ['-n', d.ns, '-s', '-j', 'addr', 'show'])).find((l) =>
        (l.ifname || '').startsWith('uesimtun') && l.addr_info.some((a) => (a.local || '').startsWith(d.net)));
    } catch (e) { /* treated as not connected */ }
  }
  const now = Date.now();
  if (link) {
    const bytes = link.stats64.rx.bytes;
    d.speed = d.bytes !== null && bytes >= d.bytes ? ((bytes - d.bytes) * 8) / 1000 / (now - d.at) : 0;
    d.bytes = bytes;
    d.at = now;
    if (!d.ping) startPing(d);
    // After a network restart the old ping sits in a dead namespace. Start a new one.
    else if (now - Math.max(d.heard, d.pingStart) > 6000) d.ping.kill('SIGKILL');
  } else {
    d.speed = 0;
    d.bytes = null;
    if (d.ping) d.ping.kill('SIGKILL');
  }
  // An address alone is not enough. The device must also get answers.
  d.connected = Boolean(link) && now - Math.max(d.heard, d.pingStart) < 5000 && d.heard > 0;
}

// ---------- traffic ----------
const wait = (time) => new Promise((done) => setTimeout(done, time));

// The speed test server takes one client at a time, so it gets a fresh start each time.
async function freshServer(name) {
  await run('systemctl', ['restart', name]);
  await wait(700);
}

async function keepHeartStream() {
  if (stream && !devices.heart.connected && stream.process) stream.process.kill('SIGKILL');
  if (stream || !devices.heart.connected || Date.now() < streamRetry) return;
  const mine = { process: null };
  stream = mine;
  const over = () => { if (stream === mine) { stream = null; streamRetry = Date.now() + 3000; } };
  await freshServer('lab-iperf3');
  if (!devices.heart.ns) return over();
  mine.process = inside(devices.heart, ['iperf3', '-c', '10.45.0.1', '-p', '5203', '-R', '-b', '1M', '--pacing-timer', '50000', '-t', '3600']);
  mine.process.stdout.resume();
  mine.process.on('error', over);
  mine.process.on('close', over);
}

async function setBusy(who, on) {
  const now = busy[who];
  if (!on) {
    if (now) { now.stopped = true; if (now.process) now.process.kill(); }
    return;
  }
  if (now) return;
  if (!devices[who].connected) { message = 'The ' + busyName[who] + ' is not connected, so its download cannot start.'; return; }
  message = '';
  const mine = { process: null, ends: Date.now() + BUSY_SECONDS * 1000, stopped: false };
  busy[who] = mine;
  const over = (code) => {
    if (code !== 0 && !mine.stopped) message = 'The download of the ' + busyName[who] + ' stopped early. Start it again.';
    if (busy[who] === mine) busy[who] = null;
  };
  const server = busyServer[who];
  await freshServer(server[0]);
  if (mine.stopped || !devices[who].ns) return over(1);
  mine.process = inside(devices[who], ['iperf3', '-c', devices[who].gateway, '-p', server[1], '-R', '-t', String(BUSY_SECONDS)]);
  mine.process.stdout.resume();
  mine.process.on('error', () => over(1));
  mine.process.on('close', over);
}

// ---------- one tick per second ----------
function snapshot() {
  const view = (d) => ({ connected: d.connected, speed: d.speed, delay: delayOf(d) });
  return {
    heart: view(devices.heart), staff: view(devices.staff), visitor: view(devices.visitor),
    flood: Boolean(busy.visitor) && !busy.visitor.stopped,
    staffBusy: Boolean(busy.staff) && !busy.staff.stopped,
    limitOn, message, history, radio: RADIO_MBIT, staffLimit: STAFF_MBIT, late: LATE_MS,
  };
}

function send() {
  const text = 'data: ' + JSON.stringify(snapshot()) + '\n\n';
  for (const res of viewers) res.write(text);
}

async function tick() {
  if (viewers.size) lastViewer = Date.now();
  if (Date.now() - lastViewer > 5000) {   // nobody is watching: leave the network quiet
    setBusy('visitor', false);
    setBusy('staff', false);
    if (stream && stream.process) stream.process.kill();
    for (const d of Object.values(devices)) {
      if (d.ping) d.ping.kill();
      Object.assign(d, { bytes: null, speed: 0, connected: false, heard: 0, pings: [] });
    }
    history.length = 0;
    return;
  }
  const results = await Promise.all([
    run('tc', ['qdisc', 'show', 'dev', 'ogstun2']),
    measure(devices.heart), measure(devices.staff), measure(devices.visitor)]);
  limitOn = results[0].includes('tbf');
  keepHeartStream();
  history.push({
    t: Date.now(), delay: delayOf(devices.heart),
    heart: devices.heart.speed, staff: devices.staff.speed, visitor: devices.visitor.speed, limitOn,
  });
  while (history.length > HISTORY) history.shift();
  send();
}

// ---------- web ----------
const types = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.woff2': 'font/woff2' };
const files = {};
for (const name of fs.readdirSync(path.join(__dirname, 'public'))) {
  if (types[path.extname(name)]) files['/' + name] = fs.readFileSync(path.join(__dirname, 'public', name));
}
files['/'] = files['/index.html'];

http.createServer((req, res) => {
  const end = (code, text) => { res.writeHead(code, { 'Content-Type': 'text/plain' }); res.end(text); };
  // Only this Mac's page may use the buttons, not other web sites and not the fake devices.
  if (!HOSTS.includes(req.headers.host)) return end(403, 'Wrong address');
  if (req.method === 'GET' && req.url === '/events') {
    res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-store' });
    viewers.add(res);
    lastViewer = Date.now();
    req.on('close', () => viewers.delete(res));
    return undefined;
  }
  if (req.method === 'POST' && ['/api/flood', '/api/staff', '/api/limit'].includes(req.url)) {
    if (req.headers['content-type'] !== 'application/json') return end(415, 'Send JSON');
    let body = '';
    req.on('data', (part) => { body += part; if (body.length > 200) req.destroy(); });
    req.on('end', async () => {
      let on;
      try { on = JSON.parse(body).on; } catch (e) { /* checked below */ }
      if (typeof on !== 'boolean') return end(400, 'Send {"on": true} or {"on": false}');
      if (req.url === '/api/flood') setBusy('visitor', on);
      else if (req.url === '/api/staff') setBusy('staff', on);
      else {
        await run('/usr/local/sbin/lab-limit', [on ? 'on' : 'off']);
        limitOn = (await run('tc', ['qdisc', 'show', 'dev', 'ogstun2'])).includes('tbf');
      }
      send();
      return end(200, 'ok');
    });
    return undefined;
  }
  const file = req.method === 'GET' && files[req.url.split('?')[0]];
  if (!file) return end(404, 'Not found');
  res.writeHead(200, { 'Content-Type': types[path.extname(req.url.split('?')[0])] || types['.html'], 'Cache-Control': 'no-cache' });
  return res.end(file);
}).listen(PORT, '0.0.0.0', () => console.log('Live screen on port ' + PORT));

(async function loop() {
  const start = Date.now();
  try { await tick(); } catch (e) { console.error(e); }
  setTimeout(loop, Math.max(100, 1000 - (Date.now() - start)));
}());
