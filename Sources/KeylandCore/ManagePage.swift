import Foundation

/// `GET /manage` 出的管理页。内嵌在二进制里（没有静态目录这回事），打开时带 `#token=…`
/// （`keyland ui page` 会拼好）—— token 只活在 fragment 与 sessionStorage，不进 localStorage。
///
/// 页面的动作就三种：建 ssh_key（当场给公钥行）、建 token（值只在创建响应里出现一次，
/// JS 直接进剪贴板）、删条目。存量条目的明文**不在**这页上（那条线是 UDS/菜单/CLI 的）。
public enum ManagePage {
    public static let html = """
<!doctype html>
<meta charset="utf-8">
<title>keyland 管理</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
  :root { color-scheme: light dark; }
  body { font: 15px/1.5 -apple-system, "SF Pro Text", sans-serif; margin: 2rem auto; max-width: 52rem; padding: 0 1rem; }
  h1 { font-size: 1.3rem; } h1 small { color: gray; font-weight: normal; }
  input, select, button { font: inherit; padding: .35rem .6rem; border-radius: 8px; border: 1px solid gray; background: transparent; color: inherit; }
  button { cursor: pointer; } button:hover { border-color: currentColor; }
  table { border-collapse: collapse; width: 100%; margin-top: 1rem; }
  th, td { text-align: left; padding: .45rem .6rem; border-bottom: 1px solid color-mix(in srgb, gray 35%, transparent); }
  th { color: gray; font-weight: 600; font-size: .8rem; }
  .hint, .muted { color: gray; font-size: .85rem; }
  .row-actions { white-space: nowrap; }
  .ok { color: #2a2; } .err { color: #c33; }
  #toast { position: fixed; bottom: 1rem; left: 50%; transform: translateX(-50%); background: #333; color: #fff;
           padding: .55rem 1rem; border-radius: 10px; opacity: 0; transition: opacity .25s; }
  #toast.show { opacity: 1; }
  .toolbar { display: flex; gap: .5rem; flex-wrap: wrap; margin-top: 1rem; align-items: center; }
  code { background: color-mix(in srgb, gray 18%, transparent); padding: .1rem .35rem; border-radius: 5px; }
</style>
<h1>keyland 管理 <small id="who"></small></h1>
<p class="muted">建密钥 / 建 token / 删条目。存量条目的**值**不在这页上 —— 复制值用菜单栏或 <code>keyland get</code>。</p>
<div class="toolbar">
  <input id="q" placeholder="过滤名字 / 项目 / 提示" size="24">
  <button onclick="askSsh()">＋ SSH 密钥</button>
  <button onclick="askToken()">＋ Token</button>
  <button onclick="load()">刷新</button>
</div>
<div id="made"></div>
<table>
  <thead><tr><th>名字</th><th>种类</th><th>项目 / 环境</th><th>提示</th><th></th></tr></thead>
  <tbody id="rows"></tbody>
</table>
<div id="toast"></div>
<script>
  const TOK = new URLSearchParams(location.hash.slice(1)).get('token')
      || sessionStorage.getItem('keyland-token') || '';
  if (TOK) sessionStorage.setItem('keyland-token', TOK);
  document.getElementById('who').textContent = TOK ? '' : '（缺 token：用 keyland ui page 打开这页）';

  async function api(method, path, body) {
    const r = await fetch(path, {
      method,
      headers: Object.assign({ 'Authorization': 'Bearer ' + TOK },
                             body ? { 'Content-Type': 'application/json' } : {}),
      body: body ? JSON.stringify(body) : undefined,
    });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(j.message || r.status);
    return j;
  }
  const toast = (t) => {
    const el = document.getElementById('toast');
    el.textContent = t; el.classList.add('show');
    setTimeout(() => el.classList.remove('show'), 2600);
  };
  const copy = async (t) => {
    await navigator.clipboard.writeText(t);
    toast('已复制');
  };

  async function load() {
    try {
      const { items } = await api('GET', '/api/v1/keys');
      const q = document.getElementById('q').value.toLowerCase();
      const rows = items.filter(i => !q ||
        (i.name + ' ' + i.project + ' ' + i.environment + ' ' + (i.hint || '')).toLowerCase().includes(q));
      document.getElementById('rows').innerHTML = rows.map(i => `
        <tr>
          <td>${esc(i.name)}</td>
          <td>${esc(i.kind)}</td>
          <td class="muted">${esc(i.project)} / ${esc(i.environment)}</td>
          <td class="hint">${esc(i.hint || '—')}${i.expiresAt ? ' · 到期 ' + new Date(i.expiresAt * 1000).toLocaleDateString() : ''}</td>
          <td class="row-actions">
            ${i.kind === 'ssh_key' ? `<button onclick="pub('${esc(i.name)}','${esc(i.environment)}')">复制公钥</button>` : ''}
            <button onclick="del('${esc(i.name)}','${esc(i.environment)}')">删</button>
          </td>
        </tr>`).join('') || '<tr><td colspan="5" class="muted">没有条目</td></tr>';
    } catch (e) { toast('读不到：' + e.message); }
  }
  const esc = s => String(s).replace(/[&<>"']/g, c =>
    ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  async function askSsh() {
    const name = prompt('新 SSH 密钥的条目名（如 id_github）：');
    if (!name) return;
    try {
      const r = await api('POST', '/api/v1/ssh-keys', { name });
      document.getElementById('made').innerHTML =
        `<p class="ok">造好了 <code>${esc(name)}</code> · ${esc(r.fingerprint)}</p>
         <p><code id="pubkey">${esc(r.publicKey)}</code> <button onclick="copy(document.getElementById('pubkey').textContent)">复制</button></p>`;
      load();
    } catch (e) { toast('没建成：' + e.message); }
  }

  async function askToken() {
    const name = prompt('新 token 的条目名（如 GITHUB_TOKEN）：');
    if (!name) return;
    try {
      const r = await api('POST', '/api/v1/tokens', { name });
      await copy(r.value);                       // 值只在这一刻出现，直接进剪贴板
      document.getElementById('made').innerHTML =
        `<p class="ok">造好了 <code>${esc(name)}</code>（${esc(r.hint)}）—— 值已进剪贴板，粘到要用的地方；这页不会再显示它。</p>`;
      load();
    } catch (e) { toast('没建成：' + e.message); }
  }

  async function pub(name, env) {
    try {
      const { publicKey } = await api('POST', '/api/v1/ssh-keys/public', { name, env });
      copy(publicKey);
    } catch (e) { toast('取公钥失败：' + e.message); }
  }

  async function del(name, env) {
    if (!confirm(`删掉 ${name}？不可恢复（会进 item_history 供审计）。`)) return;
    try {
      await api('DELETE', '/api/v1/keys', { name, env });
      toast('删了 ' + name); load();
    } catch (e) { toast('没删掉：' + e.message); }
  }

  document.getElementById('q').addEventListener('input', load);
  load();
</script>
"""
}
