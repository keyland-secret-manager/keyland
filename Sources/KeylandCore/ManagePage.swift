import Foundation

/// `GET /manage` 出的管理页。内嵌在二进制里（没有静态目录这回事），打开时带 `#token=…`
/// （`keyland ui page` 会拼好）—— token 只活在 fragment 与 sessionStorage，不进 localStorage。
///
/// 页面是主界面（用户原话："搞个网页就是因为走命令麻烦"）：造 ssh key 选类型/过期，
/// 造 token 选**生成方案**（下拉来自 `/api/v1/formats`：内置 + 插件的 `generate` 钩子）与过期，
/// 项目/环境收进"位置"折叠（默认 default/dev）。剪贴板写入**必有兜底**（浏览器权限/兼容都可能
/// 拦）：clipboard API → execCommand → 显示出来手选。值的出口只有创建那一次。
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
           padding: .55rem 1rem; border-radius: 10px; opacity: 0; transition: opacity .25s; max-width: 80vw; }
  #toast.show { opacity: 1; }
  .toolbar { display: flex; gap: .5rem; flex-wrap: wrap; margin-top: 1rem; align-items: center; }
  form.card { border: 1px solid color-mix(in srgb, gray 40%, transparent); border-radius: 12px; padding: .8rem 1rem; margin-top: .8rem; }
  form.card label { display: inline-flex; flex-direction: column; gap: .15rem; font-size: .85rem; color: gray; margin-right: .8rem; margin-bottom: .4rem; }
  form.card details { margin: .2rem 0 .6rem; }
  form.card summary { cursor: pointer; color: gray; font-size: .85rem; }
  code { background: color-mix(in srgb, gray 18%, transparent); padding: .1rem .35rem; border-radius: 5px; }
  .value-out { width: 100%; font-family: ui-monospace, monospace; }
</style>
<h1>keyland 管理 <small id="who"></small></h1>
<p class="muted">造密钥（选类型）/ 造 token（选生成方案）/ 装进 <code>~/.ssh</code> / 删条目。存量条目的<strong>值</strong>不在这页上 —— 复制值用菜单栏或 <code>keyland get</code>。</p>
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
  <label>过期（可空）<input type="date" id="ssh-expires"></label>
  <label>注释 <input id="ssh-comment" placeholder="keyland 名字（可空）" size="18"></label>
  <label><span>造完顺手装进 ~/.ssh</span> <input type="checkbox" id="ssh-install" checked></label>
  <details><summary>位置（项目 / 环境，默认 default / dev）</summary>
    <label>项目 <input id="ssh-project" value="default" size="10"></label>
    <label>环境 <input id="ssh-env" value="dev" size="8"></label>
  </details>
  <button type="submit">造一把</button>
  <button type="button" onclick="hide('ssh-form')">收起</button>
</form>

<form class="card" id="token-form" hidden onsubmit="return askToken(event)">
  <label>名字 <input id="tok-name" placeholder="GITHUB_TOKEN" required></label>
  <label>生成方案
    <select id="tok-format"><option value="hex32">hex32（默认）</option></select>
    <span class="hint" id="fmt-note">内置几种 + 插件的 generate 钩子</span>
  </label>
  <label>过期（可空）<input type="date" id="tok-expires"></label>
  <details><summary>位置（项目 / 环境，默认 default / dev）</summary>
    <label>项目 <input id="tok-project" value="default" size="10"></label>
    <label>环境 <input id="tok-env" value="dev" size="8"></label>
  </details>
  <button type="submit">造</button>
  <button type="button" onclick="hide('token-form')">收起</button>
</form>

<div class="toolbar" style="margin-top:1.4rem">
  <strong>插件</strong>
  <button onclick="updatePlugins()">检查更新</button>
  <input id="plugin-source" placeholder="从源装：zip URL / 目录基址 / 本地路径" size="36">
  <button onclick="installFromSource()">装</button>
</div>
<table>
  <thead><tr><th>插件</th><th>钩子</th><th>来源</th><th>状态</th><th></th></tr></thead>
  <tbody id="plugins-rows"></tbody>
</table>

<div class="toolbar" style="margin-top:1.4rem">
  <strong>市场</strong>
  <input id="market-add" placeholder="添加市场：owner/repo（Claude Code 同款 marketplace.json）" size="42">
  <button onclick="addMarket()">添加</button>
</div>
<table>
  <thead><tr><th>插件</th><th>市场</th><th>说明</th><th></th></tr></thead>
  <tbody id="market-rows"></tbody>
</table>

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
    setTimeout(() => el.classList.remove('show'), 3200);
  };

  // 剪贴板三层兜底：clipboard API（可能被权限/兼容拦）→ execCommand → 显示出来手选。
  // 不兜底就真会"报错无法写入剪贴板"把值弄丢。
  async function copy(t) {
    try { await navigator.clipboard.writeText(t); toast('已复制'); return true; } catch (e) {}
    try {
      const ta = document.createElement('textarea');
      ta.value = t; ta.style.position = 'fixed'; ta.style.opacity = '0';
      document.body.appendChild(ta); ta.select();
      const ok = document.execCommand('copy');
      ta.remove();
      if (ok) { toast('已复制'); return true; }
    } catch (e) {}
    toast('自动复制没成 —— 已经把值显示出来，自己 ⌘C');
    return false;
  }
  const show = (id) => { document.getElementById(id).hidden = false; };
  const hide = (id) => { document.getElementById(id).hidden = true; };
  const esc = s => String(s).replace(/[&<>"']/g, c =>
    ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  // 造完的东西显示在这：值永远显示在一个可选中的框里（复制失败也不丢）
  function showMade(html, value) {
    document.getElementById('made').innerHTML = html +
      (value !== undefined ? `<p><input class="value-out" readonly value="${esc(value)}"
        onclick="this.select()"> <button onclick="copy(${JSON.stringify(value).replace(/"/g, '&quot;')})">复制</button></p>` : '');
  }

  async function loadFormats() {
    try {
      const { formats } = await api('GET', '/api/v1/formats');
      document.getElementById('tok-format').innerHTML = formats.map(f =>
        `<option value="${esc(f.id)}">${esc(f.label)}</option>`).join('');
    } catch (e) { /* 内置 hex32 兜底已经在框里 */ }
  }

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
    const exp = document.getElementById('ssh-expires').value;
    if (exp) body.expires = exp;
    try {
      const r = await api('POST', '/api/v1/ssh-keys', body);
      let extra = '';
      if (document.getElementById('ssh-install').checked) {
        const inst = await api('POST', '/api/v1/ssh-keys/install',
                               { name: body.name, project: body.project, env: body.env });
        extra = ` —— 已装进 <code>${esc(inst.path)}</code>`;
      }
      showMade(`<p class="ok">造好了 <code>${esc(body.name)}</code>（${esc(body.type)}）· ${esc(r.fingerprint)}${extra}</p>
         <p><code>${esc(r.publicKey)}</code> <button onclick="copy(${JSON.stringify(r.publicKey).replace(/"/g, '&quot;')})">复制公钥</button></p>`);
      hide('ssh-form'); load();
    } catch (e) { toast('没建成：' + e.message); }
    return false;
  }

  async function askToken(ev) {
    ev.preventDefault();
    const body = {
      name: document.getElementById('tok-name').value.trim(),
      format: document.getElementById('tok-format').value,
      project: document.getElementById('tok-project').value.trim() || 'default',
      env: document.getElementById('tok-env').value.trim() || 'dev',
    };
    const exp = document.getElementById('tok-expires').value;
    if (exp) body.expires = exp;
    try {
      const r = await api('POST', '/api/v1/tokens', body);
      await copy(r.value);
      showMade(`<p class="ok">造好了 <code>${esc(body.name)}</code>（${esc(r.hint)}）—— 值已试着进剪贴板；下面这框永远能手选 ⌘C，这页不会再显示它。</p>`,
               r.value);
      hide('token-form'); load();
    } catch (e) { toast('没建成：' + e.message); }
    return false;
  }

  async function pub(name, env) {
    try {
      const v = (await api('POST', '/api/v1/ssh-keys/public', { name, env })).publicKey;
      if (!(await copy(v))) showMade('<p>公钥：</p>', v);
    } catch (e) { toast('取公钥失败：' + e.message); }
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

  // ---- 插件与市场（照 Claude Code 的 marketplace 模式：市场 = 仓库 + marketplace.json）----
  async function loadPlugins() {
    try {
      const { plugins } = await api('GET', '/api/v1/plugins');
      document.getElementById('plugins-rows').innerHTML = plugins.map(p => `
        <tr>
          <td>${esc(p.name)}</td>
          <td class="hint">${esc((p.hooks || []).join('/'))}</td>
          <td class="muted">${p.hasRecord ? esc(p.market || p.source || '') : '手动放的'}</td>
          <td class="hint">${p.usable ? '' : esc((p.problems || []).join('；'))}</td>
          <td class="row-actions"><button onclick="removePlugin('${esc(p.name)}')">卸载</button></td>
        </tr>`).join('') || '<tr><td colspan="5" class="muted">没装插件</td></tr>';
    } catch (e) { toast('插件读不到：' + e.message); }
  }

  async function loadMarket() {
    try {
      const { markets, errors } = await api('GET', '/api/v1/marketplace');
      document.getElementById('market-rows').innerHTML = markets.map(m =>
        (m.plugins || []).map(p => `
          <tr>
            <td>${esc(p.name)}</td>
            <td class="muted">${esc(m.name)}</td>
            <td class="hint">${esc(p.description)}</td>
            <td class="row-actions">${p.installed
              ? '<span class="hint">已装</span>'
              : `<button onclick="installPlugin('${esc(p.name)}','${esc(m.id)}')">安装</button>`}</td>
          </tr>`).join('')).join('') || '<tr><td colspan="4" class="muted">市场里没有插件</td></tr>';
      if (errors && errors.length) toast('有市场拉不到：' + errors.join('；'));
    } catch (e) { toast('市场读不到：' + e.message); }
  }

  async function installPlugin(name, market) {
    try {
      const r = await api('POST', '/api/v1/plugins/install', { name, market });
      toast('装好了：' + r.name); loadPlugins(); loadMarket();
    } catch (e) { toast('没装上：' + e.message); }
  }

  async function installFromSource() {
    const s = document.getElementById('plugin-source').value.trim();
    if (!s) return;
    try {
      const r = await api('POST', '/api/v1/plugins/install', { source: s });
      toast('装好了：' + r.name); loadPlugins();
    } catch (e) { toast('没装上：' + e.message); }
  }

  async function removePlugin(name) {
    if (!confirm(`卸载插件 ${name}？`)) return;
    try {
      await api('DELETE', '/api/v1/plugins', { name });
      toast('卸了 ' + name); loadPlugins(); loadMarket();
    } catch (e) { toast('没卸掉：' + e.message); }
  }

  async function updatePlugins() {
    try {
      const { results } = await api('POST', '/api/v1/plugins/update');
      toast(results.map(r => r.name + '：' + r.note).join('；') || '没有可更新的');
      loadPlugins();
    } catch (e) { toast('更新失败：' + e.message); }
  }

  async function addMarket() {
    const m = document.getElementById('market-add').value.trim();
    if (!m) return;
    try {
      const r = await api('POST', '/api/v1/marketplace', { market: m });
      toast(`加了市场：${r.name}（${r.plugins} 个插件）`);
      document.getElementById('market-add').value = '';
      loadMarket();
    } catch (e) { toast('没加上：' + e.message); }
  }

  loadPlugins();
  loadMarket();
  document.getElementById('q').addEventListener('input', load);
  loadFormats();
  load();
</script>
"""
}
