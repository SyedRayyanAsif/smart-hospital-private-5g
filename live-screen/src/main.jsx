import React, { useEffect, useRef, useState } from 'react';
import { createRoot } from 'react-dom/client';
import './style.css';

const CHARTS = 'http://127.0.0.1:3333/d/lab5g?orgId=1&refresh=2s&kiosk';
const mbit = (v) => v.toFixed(1);
const ms = (v) => (v === null ? 'No answer' : `${v.toFixed(1)} ms`);

function post(what, on) {
  return fetch(`/api/${what}`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ on }),
  });
}

// The server sends new numbers every second.
function useLive() {
  const [data, setData] = useState(null);
  const [online, setOnline] = useState(true);
  useEffect(() => {
    let last = Date.now();
    const source = new EventSource('/events');
    source.onmessage = (e) => { last = Date.now(); setOnline(true); setData(JSON.parse(e.data)); };
    const timer = setInterval(() => setOnline(Date.now() - last < 6000), 1000);
    return () => { source.close(); clearInterval(timer); };
  }, []);
  return { data, online };
}

function Verdict({ data, online }) {
  const { heart, staff, visitor, late, radio } = data;
  let state = 'good';
  let title = 'Heart monitor data is on time';
  let detail = `${ms(heart.delay)} delay. Visitors use ${mbit(visitor.speed)} and staff use ${mbit(staff.speed)} of ${radio} Mbit/s.`;
  if (!online) {
    state = 'bad'; title = 'The live screen lost the virtual machine';
    detail = 'The numbers below are old. Start the live screen again from Terminal.';
  } else if (!heart.connected) {
    state = 'bad'; title = 'The heart monitor is not connected';
    detail = 'If this stays for one minute, start the live screen again from Terminal.';
  } else if (heart.delay === null) {
    state = 'bad'; title = 'Heart monitor data is not arriving'; detail = 'No answer for 3 seconds.';
  } else if (heart.delay > late) {
    state = 'bad'; title = 'Heart monitor data is late';
  }
  return (
    <section className={`verdict ${state}`} role="status">
      <svg viewBox="0 0 48 48" aria-hidden="true">
        {state === 'good'
          ? <path d="M10 25l10 10 19-22" />
          : <><path d="M24 9v20" /><path d="M24 38v.5" /></>}
      </svg>
      <div><h2>{title}</h2><p>{detail}</p></div>
    </section>
  );
}

function Radio({ data }) {
  const { heart, staff, visitor, radio } = data;
  const share = (v) => `${Math.min(100, (v / radio) * 100)}%`;
  const free = Math.max(0, radio - heart.speed - staff.speed - visitor.speed);
  return (
    <section className="radio">
      <h2>The shared radio, {radio} Mbit/s for everyone</h2>
      <div className="pipe" role="img"
        aria-label={`Heart monitor ${mbit(heart.speed)}, staff ${mbit(staff.speed)}, visitors ${mbit(visitor.speed)}, free ${mbit(free)} Mbit per second`}>
        <i className="heart" style={{ width: share(heart.speed) }} />
        <i className="staff" style={{ width: share(staff.speed) }} />
        <i className="visitor" style={{ width: share(visitor.speed) }} />
      </div>
      <ul className="key">
        <li><i className="heart" />Heart monitor <b>{mbit(heart.speed)}</b></li>
        <li><i className="staff" />Staff <b>{mbit(staff.speed)}</b></li>
        <li><i className="visitor" />Visitors <b>{mbit(visitor.speed)}</b></li>
        <li><i className="free" />Free <b>{mbit(free)}</b></li>
      </ul>
    </section>
  );
}

function Controls({ data, online }) {
  const [busy, setBusy] = useState(false);
  const act = async (what, on) => {
    setBusy(true);
    try { await post(what, on); } catch (e) { /* the page shows the lost connection */ }
    setBusy(false);
  };
  return (
    <section className="controls">
      <button type="button" className={data.flood ? 'flood on' : 'flood'} disabled={busy || !online}
        onClick={() => act('flood', !data.flood)}>
        {data.flood ? 'Stop flood' : 'Flood visitors'}
      </button>
      <button type="button" className={data.staffBusy ? 'flood on' : 'flood'} disabled={busy || !online}
        onClick={() => act('staff', !data.staffBusy)}>
        {data.staffBusy ? 'Stop staff download' : 'Make staff busy'}
      </button>
      <button type="button" role="switch" aria-checked={Boolean(data.limitOn)} className="switch"
        disabled={busy || !online} onClick={() => act('limit', !data.limitOn)}>
        <i /><span>Visitor speed limit <b>{data.limitOn ? 'On' : 'Off'}</b></span>
      </button>
      <p className={data.message ? 'note problem' : 'note'}>
        {data.message || (data.flood || data.staffBusy
          ? 'Heavy downloads stop by themselves after 2 minutes.'
          : 'Both buttons start a download that is as fast as the network allows.')}
      </p>
    </section>
  );
}

function Chart({ points, field, unit, floor, line, color, label }) {
  const box = useRef(null);
  const [width, setWidth] = useState(600);
  const [hover, setHover] = useState(null);
  useEffect(() => {
    const watch = new ResizeObserver(([e]) => setWidth(e.contentRect.width));
    watch.observe(box.current);
    return () => watch.disconnect();
  }, []);
  const H = 170, L = 46, R = 8, T = 10, B = 24;
  const top = Math.max(floor, ...points.map((p) => p[field] || 0));
  const step = [5, 10, 20, 25, 50, 100, 200, 500, 1000].find((s) => top / s <= 4) || 2000;
  const max = Math.ceil(top / step) * step;
  const now = points.length ? points[points.length - 1].t : 0;
  const x = (t) => L + (width - L - R) * (1 - (now - t) / 60000);
  const y = (v) => T + (H - T - B) * (1 - v / max);
  let d = '', pen = false;
  for (const p of points) {
    if (p[field] === null || p.t < now - 60000) { pen = false; continue; }
    d += `${pen ? 'L' : 'M'}${x(p.t).toFixed(1)} ${y(p[field]).toFixed(1)}`;
    pen = true;
  }
  const ticks = [];
  for (let v = 0; v <= max; v += step) ticks.push(v);
  const move = (e) => {
    const at = e.clientX - box.current.getBoundingClientRect().left;
    let best = null;
    for (const p of points) if (!best || Math.abs(x(p.t) - at) < Math.abs(x(best.t) - at)) best = p;
    setHover(best && best.t);
  };
  const h = points.find((p) => p.t === hover);
  return (
    <div className="chart" ref={box} onPointerMove={move} onPointerLeave={() => setHover(null)}>
      <svg width={width} height={H} role="img" aria-label={`${label}, last 60 seconds`}>
        {ticks.map((v) => (
          <g key={v}>
            <line className="grid" x1={L} x2={width - R} y1={y(v)} y2={y(v)} />
            <text x={L - 8} y={y(v) + 4} textAnchor="end">{v}</text>
          </g>
        ))}
        {line && (
          <g>
            <line className="limit" x1={L} x2={width - R} y1={y(line.at)} y2={y(line.at)} />
            <text className="limit-text" x={L + 6} y={y(line.at) - 6}>{line.text}</text>
          </g>
        )}
        <text x={L} y={H - 5}>60 s ago</text>
        <text x={width - R} y={H - 5} textAnchor="end">now</text>
        <path d={d} className="line" style={{ stroke: color }} />
        {h && <line className="cross" x1={x(h.t)} x2={x(h.t)} y1={T} y2={H - B} />}
        {h && h[field] !== null && <circle cx={x(h.t)} cy={y(h[field])} r="5" className="dot" style={{ fill: color }} />}
      </svg>
      {h && (
        <div className="tip" style={x(h.t) > width / 2 ? { right: width - x(h.t) + 10 } : { left: x(h.t) + 10 }}>
          <b>{h[field] === null ? 'No answer' : `${h[field].toFixed(1)} ${unit}`}</b>
          {Math.round((now - h.t) / 1000)} s ago
        </div>
      )}
    </div>
  );
}

function Device({ name, slice, device, className, children }) {
  return (
    <section className={`device ${className}`}>
      <header>
        <h2>{name}</h2>
        <span className={device.connected ? 'link yes' : 'link no'}>{device.connected ? 'Connected' : 'Not connected'}</span>
      </header>
      <p className="slice">{slice}</p>
      <dl>
        <div><dt>Delay</dt><dd>{device.connected ? ms(device.delay) : 'None'}</dd></div>
        <div><dt>Download speed</dt><dd>{mbit(device.speed)} Mbit/s</dd></div>
      </dl>
      {children}
    </section>
  );
}

function Numbers({ points }) {
  return (
    <details>
      <summary>Show the last 10 readings</summary>
      <table>
        <thead><tr><th>Time</th><th>Heart delay (ms)</th><th>Heart speed (Mbit/s)</th><th>Staff speed (Mbit/s)</th><th>Visitor speed (Mbit/s)</th><th>Visitor limit</th></tr></thead>
        <tbody>
          {points.slice(-10).reverse().map((p) => (
            <tr key={p.t}>
              <td>{new Date(p.t).toLocaleTimeString('en-GB')}</td>
              <td>{p.delay === null ? 'No answer' : p.delay.toFixed(1)}</td>
              <td>{mbit(p.heart)}</td><td>{mbit(p.staff)}</td><td>{mbit(p.visitor)}</td><td>{p.limitOn ? 'On' : 'Off'}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </details>
  );
}

function App() {
  const { data, online } = useLive();
  if (!data) return <main><h1>Smart hospital private 5G</h1><p className="wait">{online ? 'Reading the first numbers.' : 'No numbers yet. Start the live screen again from Terminal.'}</p></main>;
  return (
    <main>
      <div className="top"><h1>Smart hospital private 5G</h1><a href={CHARTS} target="_blank" rel="noreferrer">Open the Grafana charts</a></div>
      <Verdict data={data} online={online} />
      <Radio data={data} />
      <Controls data={data} online={online} />
      <div className="devices">
        <Device name="Heart monitor" slice="Patient care slice, no speed limit" device={data.heart} className="is-heart">
          <h3>Delay, ms</h3>
          <Chart points={data.history} field="delay" unit="ms" floor={50} color="var(--heart)" label="Heart monitor delay"
            line={{ at: data.late, text: `Late above ${data.late} ms` }} />
        </Device>
        <Device name="Staff tablet" slice={`Hospital staff slice, limit ${data.staffLimit} Mbit/s`} device={data.staff} className="is-staff">
          <h3>Download speed, Mbit/s</h3>
          <Chart points={data.history} field="staff" unit="Mbit/s" floor={20} color="var(--staff)" label="Staff download speed" />
        </Device>
        <Device name="Visitor phone" slice={`Guest slice, limit 5 Mbit/s is ${data.limitOn ? 'on' : 'off'}`} device={data.visitor} className="is-visitor">
          <h3>Download speed, Mbit/s</h3>
          <Chart points={data.history} field="visitor" unit="Mbit/s" floor={20} color="var(--visitor)" label="Visitor download speed" />
        </Device>
      </div>
      <Numbers points={data.history} />
      <p className="truth">The 5G core is real software (Open5GS). The radio, its {data.radio} Mbit/s limit and all three devices are simulated. The {data.late} ms warning level is our own choice, not a medical rule.</p>
    </main>
  );
}

createRoot(document.getElementById('root')).render(<App />);
