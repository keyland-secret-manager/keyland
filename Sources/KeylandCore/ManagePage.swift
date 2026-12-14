import Foundation

/// `GET /manage` 出的管理页。内嵌在二进制里（没有静态目录这回事），打开时带 `#token=…`
/// （`keyland ui page` 会拼好）—— token 只活在 fragment 与 sessionStorage，不进 localStorage。
///
/// 页面是主界面（用户原话："搞个网页就是因为走命令麻烦"）：造 ssh key 能选**类型/项目/环境**，
/// 造完/存量都能**装进 ~/.ssh**；token 现造现进剪贴板。存量条目的**值**不在这页上（复制值走菜单/CLI）。
public enum ManagePage {
    public static let html = """
<!doctype html>
<meta charset="utf-8">
<title>keyland 管理</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
  :root { color-scheme: light dark; }
  body { font: 15px/1.5 -apple-system, "SF Pro Text", sans-serif; margin: 2rem auto; max-width: 56rem; padding: 0 1rem; }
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
  form.card { border: 1px solid color-mix(in srgb, gray 40%, transparent); border-radius: 12px; padding: .8rem 1rem; margin-top: .8rem; }
  form.card label { display: inline-flex; flex-direction: column; gap: .15rem; font-size: .85rem; color: gray; margin-right: .8rem; margin-bottom: .4rem; }
  code { background: color-mix(in srgb, gray 18%, transparent); padding: .1rem .35rem; border-radius: 5px; }
</style>
<h1>keyland 管理 <small id="who"></small></h1>
<p class="muted">造密钥（可选类型）/ 造 token / 装进 <code>~/.ssh</code> / 删条目。存量条目的<strong>值</strong>不在这页上 —— 复制值用菜单栏或 <code>keyland get</code>。</p>
<div class="toolbar">
  <input id="q" placeholder="过滤名字 / 项目 / 提示" size="24">
  <button onclick="show('ssh-form')">＋ SSH 密钥</button>
  <button onclick="show('token-form')">＋ Token</button>
  <button onclick="load()">刷新</button>
</div>

<form class="card" id="ssh-form" hidden onsubmit="return askSsh(event)">
  <label>名字 <input id="ssh-name" placeholder="id_github" required></label>
  <label>类型
    <select id="ssh-type">
      <option value="ed25519" selected>ed25519（默认）</option>
      <option value="ecdsa-p256">ecdsa-p256</option>
      <option value="rsa-2048">rsa-2048</option>
      <option value="rsa-3072">rsa-3072</option>
      <option value="rsa-4096">rsa-4096</option>
    </select>
  </label>
  <label>项目 <input id="ssh-project" value="default" size="10"></label>
  <label>环境 <input id="ssh-env" value="dev" size="8"></label>
  <label>注释 <input id="ssh-comment" placeholder="keyland 名字（可空）" size="18"></label>
  <label><span>造完顺手装进 ~/.ssh</span> <input type="checkbox" id="ssh-install" checked></label>
  <button type="submit">造一把</button>
  <button type="button" onclick="hide('ssh-form')">收起</button>
</form>

<form class="card" id="token-form" hidden onsubmit="return askToken(event)">
  <label>名字 <input id="tok-name" placeholder="GITHUB_TOKEN" required></label>
  <label>种类 <input id="tok-format" value="hex32" size="10"></label>
  <label>项目 <input id="tok-project" value="default" size="10"></label>
  <label>环境 <input id="tok-env" value="dev" size="8"></label>
  <button type="submit">造</button>
  <button type="button" onclick="hide('token-form')">收起</button>
</form>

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
  const copy = async (t) => { await navigator.clipboard.writeText(t); toast('已复制'); };
  const show = (id) => { document.getElementById(id).hidden = false; };
  const hide = (id) => { document.getElementById(id).hidden = true; };
  const esc = s => String(s).replace(/[&<>"']/g, c =>
    ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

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
            ${i.kind === 'ssh_key' ? `<button onclick="pub('${esc(i.name)}','${esc(i.environment)}')">复制公钥</button>
            <button onclick="install('${esc(i.name)}','${esc(i.environment)}')">装进 ~/.ssh</button>` : ''}
            <button onclick="del('${esc(i.name)}','${esc(i.environment)}')">删</button>
          </td>
        </tr>`).join('') || '<tr><td colspan="5" class="muted">没有条目</td></tr>';
    } catch (e) { toast('读不到：' + e.message); }
  }

  async function askSsh(ev) {
    ev.preventDefault();
    const body = {
      name: document.getElementById('ssh-name').value.trim(),
      type: document.getElementById('ssh-type').value,
      project: document.getElementById('ssh-project').value.trim() || 'default',
      env: document.getElementById('ssh-env').value.trim() || 'dev',
    };
    const comment = document.getElementById('ssh-comment').value.trim();
    if (comment) body.comment = comment;
    try {
      const r = await api('POST', '/api/v1/ssh-keys', body);
      let extra = '';
      if (document.getElementById('ssh-install').checked) {
        const inst = await api('POST', '/api/v1/ssh-keys/install',
                               { name: body.name, project: body.project, env: body.env });
        extra = ` —— 已装进 <code>${esc(inst.path)}</code>`;
      }
      document.getElementById('made').innerHTML =
        `<p class="ok">造好了 <code>${esc(body.name)}</code>（${esc(body.type)}）· ${esc(r.fingerprint)}${extra}</p>
         <p><code id="pubkey">${esc(r.publicKey)}</code> <button onclick="copy(document.getElementById('pubkey').textContent)">复制公钥</button></p>`;
      hide('ssh-form'); load();
    } catch (e) { toast('没建成：' + e.message); }
    return false;
  }

  async function askToken(ev) {
    ev.preventDefault();
    const body = {
      name: document.getElementById('tok-name').value.trim(),
      format: document.getElementById('tok-format').value.trim() || 'hex32',
      project: document.getElementById('tok-project').value.trim() || 'default',
      env: document.getElementById('tok-env').value.trim() || 'dev',
    };
    try {
      const r = await api('POST', '/api/v1/tokens', body);
      await copy(r.value);                       // 值只在这一刻出现，直接进剪贴板
      document.getElementById('made').innerHTML =
        `<p class="ok">造好了 <code>${esc(body.name)}</code>（${esc(r.hint)}）—— 值已进剪贴板；这页不会再显示它。</p>`;
      hide('token-form'); load();
    } catch (e) { toast('没建成：' + e.message); }
    return false;
  }

  async function pub(name, env) {
    try { copy((await api('POST', '/api/v1/ssh-keys/public', { name, env })).publicKey); }
    catch (e) { toast('取公钥失败：' + e.message); }
  }

  async function install(name, env) {
    try {
      const r = await api('POST', '/api/v1/ssh-keys/install', { name, env });
      toast('装好了：' + r.path);
    } catch (e) {
      if (String(e.message).includes('已存在')) {
        if (confirm(name + ' 已在 ~/.ssh —— 覆盖它？')) {
          try {
            const r = await api('POST', '/api/v1/ssh-keys/install', { name, env, force: true });
            toast('覆盖了：' + r.path);
          } catch (e2) { toast('没装上：' + e2.message); }
        }
      } else { toast('没装上：' + e.message); }
    }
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
