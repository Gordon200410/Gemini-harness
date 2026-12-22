// Gemini 對話台遙控：讓 Claude 把寫程式的任務交給 Gemini 對話台，不必先手動開啟對話台。
// 只使用 Node 內建功能，沒有外部套件。API 金鑰留在對話台的瀏覽器裡，這支程式看不到也不需要。
'use strict';
const http = require('http'), fs = require('fs'), path = require('path');
const { spawn } = require('child_process');
const VERSION = '1.0.0', PORT = Number(process.env.HARNESS_PORT) || 8765;
const HARNESS = process.env.HARNESS_DIR || '';
const ALLOWED = process.argv.slice(2).filter(d => d && !d.includes('${'));
const sleep = ms => new Promise(r => setTimeout(r, ms));

/* ---------- 連線到本機伺服器 ---------- */
let token = '';
function request(method, url, body, timeout) {
  return new Promise((res, rej) => {
    const data = body == null ? null : Buffer.from(JSON.stringify(body), 'utf8');
    const rq = http.request({ host: 'localhost', port: PORT, method, path: url, timeout: timeout || 10000,
      headers: Object.assign({ 'X-GH-Token': token }, data ? { 'Content-Type': 'application/json', 'Content-Length': data.length } : {}) }, r => {
      const parts = []; r.on('data', d => parts.push(d)); r.on('error', rej);
      r.on('end', () => res({ status: r.statusCode, text: Buffer.concat(parts).toString('utf8') }));
    });
    rq.on('timeout', () => rq.destroy(Object.assign(new Error('timeout'), { code: 'TIMEOUT' })));
    rq.on('error', rej); if (data) rq.write(data); rq.end();
  });
}
async function getToken() {
  const r = await request('GET', '/');
  const m = r.text.match(/GH_LOCAL=\{token:'([0-9a-f]+)'/);
  if (!m) throw new Error('連接埠 ' + PORT + ' 上的程式不是 Gemini 對話台。');
  token = m[1];
}
async function api(name, body) {
  if (!token) await getToken();
  let r = await request('POST', '/api/' + name, body || {});
  if (r.status === 403) { await getToken(); r = await request('POST', '/api/' + name, body || {}); }
  let j = null; try { j = JSON.parse(r.text); } catch {}
  if (r.status === 404 && /^(state|task-)/.test(name)) throw new Error('正在執行的是舊版對話台。請使用者關掉對話台的黑色啟動視窗，之後會自動用新版重新啟動。');
  if (!j || r.status >= 400 || j.error) throw new Error((j && j.error) || '對話台伺服器錯誤（HTTP ' + r.status + '）');
  return j;
}
async function alive() {
  try { return (await request('GET', '/api/hello', null, 3000)).status === 200; }
  catch (e) { return e.code === 'TIMEOUT'; }   // 有回應只是很慢，代表伺服器在
}
let starting = null;
function ensureServer() { return starting || (starting = start().finally(() => { starting = null; })); }
async function start() {
  if (await alive()) return false;
  token = '';
  const script = path.join(HARNESS, 'server.ps1');
  if (!HARNESS || !fs.existsSync(script)) throw new Error('找不到對話台的 server.ps1（目前設定的資料夾：' + (HARNESS || '未設定') + '）。請到 Claude 設定的擴充功能「Gemini 對話台遙控」修改「對話台資料夾」。');
  if (process.platform !== 'win32') throw new Error('只支援 Windows。');
  // 透過一個馬上結束的 PowerShell 轉一手，讓對話台獨立執行，不會跟著 Claude 一起關閉
  const q = s => "'" + s.replace(/'/g, "''") + "'";
  const cmd = 'Start-Process -FilePath powershell.exe -WindowStyle Hidden -WorkingDirectory ' + q(HARNESS) +
    ' -ArgumentList ' + q('-NoProfile -ExecutionPolicy Bypass -File "' + script + '" -Auto');
  const p = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', Buffer.from(cmd, 'utf16le').toString('base64')], { windowsHide: true, stdio: 'ignore' });
  let fail = null; p.on('error', e => { fail = e; });
  for (let i = 0; i < 50; i++) { await sleep(500); if (fail) throw new Error('無法啟動 PowerShell：' + fail.message); if (await alive()) return true; }
  throw new Error('對話台在 25 秒內沒有啟動成功，請查看對話台資料夾裡的「啟動紀錄.txt」。');
}

/* ---------- 資料夾限制 ---------- */
const real = d => { try { return fs.realpathSync.native(d); } catch { return path.resolve(d); } };
const norm = d => { const r = real(d).replace(/[\\/]+$/, ''); return process.platform === 'win32' ? r.toLowerCase() : r; };
const inside = d => { const x = norm(d); return ALLOWED.some(a => { const y = norm(a); return x === y || x.startsWith(y + path.sep); }); };
function checkDir(d) {
  if (!path.isAbsolute(d)) throw new Error('folder 要用完整路徑。');
  if (!fs.existsSync(d) || !fs.statSync(d).isDirectory()) throw new Error('資料夾不存在：' + d);
  if (!inside(d)) throw new Error('「' + d + '」不在使用者允許的範圍內。目前允許：' + (ALLOWED.join('、') || '（沒有）') + '。要增加範圍，請使用者到 Claude 設定的擴充功能「Gemini 對話台遙控」修改。');
}

/* ---------- 給 Claude 看的文字，盡量精簡 ---------- */
const MODES = { ask: '每次詢問', edits: '自動允許修改檔案', all: '全部自動執行' };
const ST = { queued: '排隊中', running: '執行中', waiting: '等使用者核准', done: '完成', error: '失敗', stopped: '已停止', limit: '已自動停下', lost: '中斷（對話台視窗關閉或沒有回應）' };
const ENDED = ['done', 'error', 'stopped', 'limit', 'lost'];
const stateOf = t => t.status === 'running' && t.snap && t.snap.status === 'waiting' ? 'waiting' : t.status;
function whyQueued(t) {
  const i = t.info;
  if (!t.page) return '對話台視窗還沒連上，正在開啟。超過一分鐘的話，請使用者看看視窗有沒有出現。';
  if (i && !i.enabled) return '使用者在對話台設定關閉了「讓 Claude 指派任務給程式代理」。';
  if (i && !i.has_key) return '對話台還沒填 API 金鑰，請使用者在對話台「設定」填入。';
  return '對話台正在做別的事，做完會自動開始。';
}
function show(t) {
  const st = stateOf(t), s = t.snap, out = ['任務 ' + t.id + '：' + ST[st]];
  if (st === 'queued') out.push(whyQueued(t));
  if (!s) return out.join('\n');
  if (s.error) out.push('錯誤：' + s.error);
  if (st === 'waiting') out.push('正在等使用者在對話台視窗按「允許」：' + s.waiting);
  out.push('步驟 ' + s.steps + '，花費約 US$' + Number(s.usd || 0).toFixed(3) + (s.chat_id ? '，chat_id ' + s.chat_id : ''));
  const todo = [].concat(s.todos || []);
  if (todo.length && !ENDED.includes(st)) out.push('待辦：' + todo.map(x => (x.status === 'completed' ? '[x] ' : x.status === 'in_progress' ? '[>] ' : '[ ] ') + x.content).join('；'));
  if (!ENDED.includes(st) && s.recent) out.push('最近動作：' + [].concat(s.recent).join('；'));
  const files = [].concat(s.files || []);
  if (files.length) out.push('改過的檔案：' + files.join('、'));
  if (s.check) out.push('最近一次 Godot 檢查：' + (s.check.ok ? '通過' : '未通過\n' + s.check.text));
  if (s.note) out.push('備註：' + s.note);
  if (ENDED.includes(st) && s.text) out.push('Gemini 的回報：\n' + s.text);
  return out.join('\n');
}
async function waitFor(id, sec, stopOnWaiting) {
  const end = Date.now() + Math.max(0, Math.min(50, Number(sec) || 0)) * 1000;
  for (;;) {
    const t = await api('task-get', { id }), st = stateOf(t);
    if (ENDED.includes(st) || (stopOnWaiting && st === 'waiting') || Date.now() >= end) return show(t);
    await sleep(Math.min(1500, Math.max(50, end - Date.now())));
  }
}

const str = d => ({ type: 'string', description: d }), int = d => ({ type: 'integer', description: d });
const TOOLS = [
  { name: 'harness_status', description: '查看 Gemini 對話台的狀態：是否連上、使用的模型、核准方式、工作資料夾、最近的任務對話。對話台沒開時會自動啟動。',
    inputSchema: { type: 'object', properties: {} }, annotations: { title: '查看對話台狀態', readOnlyHint: true },
    async run() {
      const started = await ensureServer();
      let j = await api('state', { open: true });
      for (let i = 0; i < 20 && !(j.page && j.info); i++) { await sleep(1000); j = await api('state', {}); }
      const i = j.info, out = [(started ? '已自動啟動對話台。' : '對話台執行中。') + (j.page ? '視窗已連上。' : '視窗還沒連上。')];
      if (i) {
        if (!i.enabled) out.push('注意：使用者關閉了「讓 Claude 指派任務給程式代理」。');
        if (!i.has_key) out.push('注意：還沒填 API 金鑰。');
        out.push('版本 ' + i.version + '；模型 ' + i.model + (i.think ? '（思考 ' + i.think + '）' : '') + '；核准方式：' + (MODES[i.mode] || i.mode) + '；步數上限：' + (i.max_steps || '不限') + '；Godot 執行檔：' + (i.godot_exe ? '已設定' : '未設定'));
        out.push('目前工作資料夾：' + (i.root || '未選擇'), '可用模型：' + [].concat(i.models || []).join('、'));
        const cs = [].concat(i.chats || []).filter(c => c && c.root);
        if (cs.length) out.push('最近的任務對話（可用 chat_id 接續）：', ...cs.map(c => '- ' + c.id + '　' + c.title + '　' + c.root));
      }
      out.push('允許的範圍：' + (ALLOWED.join('、') || '（沒有設定）'));
      const ts = [].concat(j.tasks || []); if (ts.length) out.push('任務：' + ts.map(t => t.id + ' ' + (ST[t.status] || t.status)).join('、'));
      return out.join('\n');
    } },
  { name: 'harness_run', description: '把一個寫程式的任務交給 Gemini 對話台的程式代理（在使用者的電腦上讀寫檔案、執行指令、做 Godot 檢查）。對話台沒開時會自動啟動，不需要請使用者先開。prompt 要寫清楚目標、限制與完成條件，因為代理看不到這裡的對話。修改同一個主題時用 chat_id 接續，可以省 token。會等到完成、需要使用者核准、或 wait_sec 到了才回傳；還沒完成就用 harness_wait 繼續等。',
    inputSchema: { type: 'object', required: ['prompt'], properties: {
      prompt: str('給 Gemini 的完整任務說明'), folder: str('工作資料夾的完整路徑；不填就用對話台目前選的資料夾'), chat_id: str('接續先前的任務對話'),
      title: str('顯示在對話清單的簡短標題'), model: str('模型 ID；不填就用對話台目前選的'), think: str('思考程度，例如 low、medium、high'),
      max_steps: int('這次最多幾個步驟；不填就用對話台的設定'), wait_sec: int('最多等幾秒，預設 45，上限 50') } },
    annotations: { title: '指派任務給 Gemini', readOnlyHint: false, destructiveHint: true, openWorldHint: true },
    async run(a) {
      const prompt = String(a.prompt || '').trim(); if (!prompt) throw new Error('prompt 不能是空的。');
      await ensureServer();
      let info = (await api('state', { open: true })).info;
      for (let i = 0; i < 25 && !info; i++) { await sleep(1000); info = (await api('state', {})).info; }
      if (!info) throw new Error('對話台視窗沒有連上，請使用者看看視窗有沒有開啟。');
      let root = a.folder || info.root;
      if (a.chat_id) {
        const find = i => [].concat(i.chats || []).find(x => x && x.id === a.chat_id);
        let c = find(info);
        for (let i = 0; i < 5 && !c; i++) { await sleep(1000); c = find((await api('state', {})).info || {}); }   // 剛結束的對話要等視窗下一次回報
        if (!c) throw new Error('最近的任務對話裡沒有這個 chat_id，請先用 harness_status 查看。');
        root = c.root;
      }
      if (!root) throw new Error('對話台還沒選工作資料夾，請指定 folder。');
      checkDir(root);
      const j = await api('task-new', { prompt, root, title: a.title || '', model: a.model || '', think: a.think || '', max_steps: a.max_steps == null ? null : a.max_steps, chat_id: a.chat_id || '' });
      return waitFor(j.id, a.wait_sec == null ? 45 : a.wait_sec, true);
    } },
  { name: 'harness_wait', description: '等待並查看任務進度或結果。長任務可以重複呼叫，每次最多等 50 秒。',
    inputSchema: { type: 'object', required: ['task_id'], properties: { task_id: str('harness_run 回傳的任務編號'), wait_sec: int('最多等幾秒，預設 45，上限 50；0 是立刻回傳') } },
    annotations: { title: '等待任務結果', readOnlyHint: true },
    async run(a) { if (!await alive()) throw new Error('對話台沒有在執行，這個任務已經中斷。已改好的檔案還在，可以重新指派。'); return waitFor(a.task_id, a.wait_sec == null ? 45 : a.wait_sec, false); } },
  { name: 'harness_stop', description: '停止一個由 Claude 指派的任務。已經改過的檔案不會復原。',
    inputSchema: { type: 'object', required: ['task_id'], properties: { task_id: str('任務編號') } }, annotations: { title: '停止任務', readOnlyHint: false, destructiveHint: false },
    async run(a) { await api('task-stop', { id: a.task_id }); return waitFor(a.task_id, 12, false); } }
];

/* ---------- MCP（標準輸入輸出，一行一個 JSON） ---------- */
const send = o => process.stdout.write(JSON.stringify(Object.assign({ jsonrpc: '2.0' }, o)) + '\n');
async function handle(m) {
  if (m.id === undefined || m.method === undefined) return;   // 通知或回應不必回
  const ok = result => send({ id: m.id, result });
  if (m.method === 'initialize') return ok({ protocolVersion: (m.params && m.params.protocolVersion) || '2025-06-18', capabilities: { tools: {} }, serverInfo: { name: 'gemini-harness-remote', version: VERSION } });
  if (m.method === 'ping') return ok({});
  if (m.method === 'tools/list') return ok({ tools: TOOLS.map(({ run, ...t }) => t) });
  if (m.method === 'tools/call') {
    const t = TOOLS.find(x => x.name === m.params.name);
    if (!t) return send({ id: m.id, error: { code: -32602, message: '沒有這個工具' } });
    try { return ok({ content: [{ type: 'text', text: await t.run(m.params.arguments || {}) }] }); }
    catch (e) { token = e.code ? '' : token; return ok({ isError: true, content: [{ type: 'text', text: e.code === 'ECONNREFUSED' || e.code === 'ECONNRESET' ? '連不到對話台，伺服器可能剛被關閉，請再試一次。' : e.message }] }); }
  }
  send({ id: m.id, error: { code: -32601, message: 'Method not found' } });
}
let buf = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', d => {
  buf += d; let i;
  while ((i = buf.indexOf('\n')) >= 0) { const l = buf.slice(0, i).trim(); buf = buf.slice(i + 1); if (!l) continue; let m; try { m = JSON.parse(l); } catch { continue; } handle(m).catch(e => process.stderr.write(String(e) + '\n')); }
});
process.stdin.on('end', () => process.exit(0));
