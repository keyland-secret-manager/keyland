import Foundation

/// `GET /manage` 出的管理页。内嵌在二进制里（没有静态目录这回事），打开时带 `#token=…`
/// （`keyland ui page` 会拼好）—— token 只活在 fragment 与 sessionStorage，不进 localStorage。
///
/// 页面两个 tab（用户定的形状）：**管理** = 条目（列表/搜索/造 SSH/造 token/删），
/// **插件** = 已装插件 + 市场。市场就一个**可自定义的地址**（owner/repo 或 URL，缺省官方市场），
/// 市场 = 仓库里的 `.claude-plugin/marketplace.json`（Claude Code 模式）。剪贴板三层兜底：
/// clipboard API → execCommand → 值显示出来手选（值丢失不可接受）。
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
  .tabs { display: flex; gap: .4rem; margin: 1rem 0 0; border-bottom: 1px solid color-mix(in srgb, gray 40%, transparent); }
  .tabs button { border: none; border-bottom: 2px solid transparent; border-radius: 8px 8px 0 0; color: gray; }
  .tabs button.active { color: inherit; border-bottom-color: currentColor; }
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
  .hi td { background: color-mix(in srgb, #6a9 22%, transparent); }
</style>
<h1>keyland 管理 <small id="who"></small></h1>

<div class="tabs">
  <button id="tabbtn-manage" class="active" onclick="showTab('manage')">管理</button>
  <button id="tabbtn-plugins" onclick="showTab('plugins')">插件</button>
</div>

<div id="tab-manage">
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
    <label><span>公钥放 iCloud（keyland/ssh/）</span> <input type="checkbox" id="ssh-icloud"></label>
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

  <div id="made"></div>
  <table>
    <thead><tr><th>名字</th><th>种类</th><th>项目 / 环境</th><th>提示</th><th></th></tr></thead>
    <tbody id="rows"></tbody>
  </table>
</div>

<div id="tab-plugins" hidden>
  <div class="toolbar">
    <strong>已装</strong>
    <button onclick="updatePlugins()">检查更新</button>
    <input id="plugin-source" placeholder="从源装：zip URL / 目录基址 / 本地路径" size="36">
    <button onclick="installFromSource()">装</button>
  </div>
  <table>
    <thead><tr><th>插件</th><th>钩子</th><th>来源</th><th>状态</th><th></th></tr></thead>
    <tbody id="plugins-rows"></tbody>
  </table>

  <div class="toolbar">
    <strong>市场</strong>
    <input id="market-url" placeholder="市场地址：owner/repo 或 URL（缺省 = 官方市场）" size="42">
    <button onclick="useMarket()">用这个市场</button>
  </div>
  <p class="hint">市场 = 一个仓库里的 <code>.claude-plugin/marketplace.json</code>（Claude Code 同款）。模版不用装：<code>keyland plugin init NAME</code> 就地生成一套。</p>
  <table>
    <thead><tr><th>插件</th><th>说明</th><th></th></tr></thead>
    <tbody id="market-rows"></tbody>
  </table>
</div>

<div id="toast"></div>
<script>
  const TOK = new URLSearchParams(location.hash.slice(1)).get('token')
      || sessionStorage.getItem('keyland-token') || '';
  if (TOK) sessionStorage.setItem('keyland-token', TOK);
  document.getElementById('who').textContent = TOK ? '' : '（缺 token：用 keyland ui page 打开这页）';

  function showTab(name) {
    for (const t of ['manage', 'plugins']) {
      document.getElementById('tab-' + t).hidden = (t !== name);
      document.getElementById('tabbtn-' + t).classList.toggle('active', t === name);
    }
  }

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
        <tr data-id="${esc(i.id)}">
          <td>${esc(i.name)}</td>
          <td>${esc(i.kind)}</td>
          <td class="muted">${esc(i.project)} / ${esc(i.environment)}</td>
          <td class="hint">${esc(i.hint || '—')}${i.expiresAt ? ' · 到期 ' + new Date(i.expiresAt * 1000).toLocaleDateString() : ''}</td>
          <td class="row-actions">
            ${i.kind === 'ssh_key' ? `<button onclick="pub('${esc(i.name)}','${esc(i.environment)}','${esc(i.project)}')">复制公钥</button>
            <button onclick="install('${esc(i.name)}','${esc(i.environment)}','${esc(i.project)}')">装进 ~/.ssh</button>
            <button onclick="toIcloud('${esc(i.name)}','${esc(i.environment)}','${esc(i.project)}')">公钥进 iCloud</button>` : ''}
            <button onclick="del('${esc(i.name)}','${esc(i.environment)}','${esc(i.kind)}','${esc(i.project)}')">删</button>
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
      const instBody = { name: body.name, project: body.project, env: body.env,
                         dotssh: document.getElementById('ssh-install').checked,
                         icloud: document.getElementById('ssh-icloud').checked };
      if (instBody.dotssh || instBody.icloud) {
        const inst = await api('POST', '/api/v1/ssh-keys/install', instBody);
        if (inst.path) extra += ` —— 已装进 <code>${esc(inst.path)}</code>`;
        if (inst.icloudPath) extra += ` —— 公钥进 iCloud：<code>${esc(inst.icloudPath)}</code>`;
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

  async function pub(name, env, project) {
    try {
      const v = (await api('POST', '/api/v1/ssh-keys/public', { name, env, project })).publicKey;
      if (!(await copy(v))) showMade('<p>公钥：</p>', v);
    } catch (e) { toast('取公钥失败：' + e.message); }
  }

  async function toIcloud(name, env, project) {
    try {
      const r = await api('POST', '/api/v1/ssh-keys/install', { name, env, project, dotssh: false, icloud: true });
      toast('公钥进 iCloud 了：' + r.icloudPath);
    } catch (e) { toast('没放上去：' + e.message); }
  }

  async function install(name, env, project, force = false) {
    try {
      const r = await api('POST', '/api/v1/ssh-keys/install', { name, env, project, force });
      toast(force ? '覆盖了：' + r.path : '装好了：' + r.path);
    } catch (e) {
      // 409 = 重名且是另一把 key（标准公私钥语义：同一把是幂等的，不会走到这）
      if (String(e.message).includes('占着')) {
        if (confirm(e.message + '\n\n确定 = 覆盖它；取消 = 不动')) install(name, env, project, true);
      } else { toast('没装上：' + e.message); }
    }
  }

  async function del(name, env, kind, project) {
    // ssh：先列"装出去的副本"问要不要一起删（✓ = 内容哈希一致，✗ = 用户改过不碰）
    let purge = false;
    if (kind === 'ssh_key') {
      try {
        const { copies } = await api('POST', '/api/v1/ssh-keys/copies', { name, env, project });
        if (copies.length) {
          const list = copies.map(c => `  ${c.matches ? '✓' : '✗'} ${c.path}${c.matches ? '' : '（内容不一样，不碰）'}`).join('\n');
          purge = confirm(`装出去的副本：\n${list}\n\n确定 = 条目和 ✓ 副本一起删；取消 = 只删条目`);
        }
      } catch (e) { /* 预览失败就走普通删 */ }
    }
    if (!confirm(`删掉 ${name} 的条目？${purge ? '（副本一起删）' : ''}不可恢复（旧值进 item_history 供审计）。`)) return;
    try {
      const r = await api('DELETE', '/api/v1/keys', { name, env, project, purge });
      toast('删了 ' + name + ((r.deletedCopies || []).length ? `，副本 ${r.deletedCopies.length} 份也删了` : ''));
      load();
    } catch (e) { toast('没删掉：' + e.message); }
  }

  // ---- 插件 tab ----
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

  // 市场就一个地址：存 sessionStorage，换地址 = 换市场（缺省官方市场）
  function marketAddr() {
    return sessionStorage.getItem('keyland-market') || '';
  }
  async function useMarket() {
    const m = document.getElementById('market-url').value.trim();
    if (m) {
      try {
        await api('POST', '/api/v1/marketplace', { market: m });
        sessionStorage.setItem('keyland-market', m);
      } catch (e) { toast('这个市场用不了：' + e.message); return; }
    } else {
      sessionStorage.removeItem('keyland-market');
    }
    loadMarket();
  }

  async function loadMarket() {
    try {
      const { markets, errors } = await api('GET', '/api/v1/marketplace');
      const want = marketAddr();
      const shown = want ? markets.filter(m => m.id === want) : markets.slice(0, 1);
      document.getElementById('market-rows').innerHTML = shown.map(m =>
        (m.plugins || []).map(p => `
          <tr>
            <td>${esc(p.name)}</td>
            <td class="hint">${esc(p.description)}</td>
            <td class="row-actions">${p.installed
              ? '<span class="hint">已装</span>'
              : `<button onclick="installPlugin('${esc(p.name)}','${esc(m.id)}')">安装</button>`}</td>
          </tr>`).join('')).join('') || '<tr><td colspan="3" class="muted">这个市场里没有插件（模版用 keyland plugin init 就地生成）</td></tr>';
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

  // 管理页深链：#item=名字 → 滚到那行并高亮（菜单 ssh 子项「在管理页打开」用它）
  function highlight(retry = 3) {
    const params = new URLSearchParams(location.hash.slice(1));
    const tab = params.get('tab');
    if (tab) showTab(tab);
    // 深链按条目 id 定位（issue #2）：同名不同项目/环境也不点错行；老的 #item=名字 兜底
    const id = params.get('id');
    const name = params.get('item');
    const tr = id
      ? document.querySelector(`#rows tr[data-id="${CSS.escape(id)}"]`)
      : name ? [...document.querySelectorAll('#rows tr')].find(r => r.cells[0]?.textContent === name) : null;
    if (tr) { tr.classList.add('hi'); tr.scrollIntoView({ block: 'center' }); }
    else if ((id || name) && retry > 0) setTimeout(() => highlight(retry - 1), 250);
  }
  highlight();
  document.getElementById('q').addEventListener('input', load);
  loadFormats();
  load();
  loadPlugins();
  loadMarket();
</script>
"""
}
