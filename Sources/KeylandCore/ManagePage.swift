import Foundation

/// `GET /manage` 出的管理页。内嵌在二进制里（没有静态目录这回事），打开时带 `#token=…`
/// （`keyland ui page` 会拼好）—— token 只活在 fragment 与 sessionStorage，读完立刻
/// `replaceState` 把地址栏里的抹掉，不进 localStorage。
///
/// 页面四个 tab（issue #6 定的形状）：**密钥**（列表/搜索/造/导入/装/分享/删）、**Token**
/// （生成/录入外部签发的/统计/到期与健康列/续期向导）、**插件**（已装 + 可自定义地址的市场）、
/// **同步**（作用域筛选 + iCloud 推拉 + 冲突逐条选）。设置是右上齿轮拉出来的抽屉。
/// alert/confirm/prompt 一律不用：确认走 Modal，长结果走 Drawer，反馈走 Toast。
/// 剪贴板三层兜底：clipboard API → execCommand → 值显示出来手选（值丢失不可接受）。
public enum ManagePage {
    public static let html = """
<!doctype html>
<meta charset="utf-8">
<title>keyland 管理</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
  :root { color-scheme: light dark; }
  body { font: 15px/1.5 -apple-system, "SF Pro Text", sans-serif; margin: 1.2rem auto 3rem; max-width: 62rem; padding: 0 1rem; }
  h1 { font-size: 1.3rem; margin: 0; } h1 small { color: gray; font-weight: normal; font-size: .85rem; }
  input, select, button, textarea { font: inherit; padding: .35rem .6rem; border-radius: 8px; border: 1px solid gray; background: transparent; color: inherit; }
  button { cursor: pointer; } button:hover { border-color: currentColor; }
  button.primary { background: color-mix(in srgb, #37a 18%, transparent); }
  .top { display: flex; gap: .5rem; align-items: center; flex-wrap: wrap; margin-top: .6rem; }
  .top .spacer { flex: 1; }
  .tabs { display: flex; gap: .4rem; margin: .8rem 0 0; border-bottom: 1px solid color-mix(in srgb, gray 40%, transparent); }
  .tabs button { border: none; border-bottom: 2px solid transparent; border-radius: 8px 8px 0 0; color: gray; }
  .tabs button.active { color: inherit; border-bottom-color: currentColor; }
  table { border-collapse: collapse; width: 100%; margin-top: 1rem; }
  th, td { text-align: left; padding: .45rem .6rem; border-bottom: 1px solid color-mix(in srgb, gray 35%, transparent); vertical-align: top; }
  th { color: gray; font-weight: 600; font-size: .8rem; }
  .hint, .muted { color: gray; font-size: .85rem; }
  .row-actions { white-space: nowrap; }
  .ok { color: #2a2; } .err { color: #c33; }
  .warn { color: #b80; }
  .cards { display: flex; gap: .6rem; flex-wrap: wrap; margin-top: 1rem; }
  .card2 { border: 1px solid color-mix(in srgb, gray 40%, transparent); border-radius: 12px; padding: .55rem .9rem; min-width: 8.5rem; }
  .card2 b { font-size: 1.25rem; display: block; }
  .card2 .hint { font-size: .78rem; }
  .toolbar { display: flex; gap: .5rem; flex-wrap: wrap; margin-top: 1rem; align-items: center; }
  form.card { border: 1px solid color-mix(in srgb, gray 40%, transparent); border-radius: 12px; padding: .8rem 1rem; margin-top: .8rem; }
  form.card label, .field { display: inline-flex; flex-direction: column; gap: .15rem; font-size: .85rem; color: gray; margin-right: .8rem; margin-bottom: .4rem; }
  form.card details { margin: .2rem 0 .6rem; }
  form.card summary { cursor: pointer; color: gray; font-size: .85rem; }
  code { background: color-mix(in srgb, gray 18%, transparent); padding: .1rem .35rem; border-radius: 5px; }
  .value-out { width: 100%; font-family: ui-monospace, monospace; }
  .hi td { background: color-mix(in srgb, #6a9 22%, transparent); }
  /* Modal：确认与表单 */
  .mask { position: fixed; inset: 0; background: color-mix(in srgb, #000 45%, transparent); display: flex; align-items: center; justify-content: center; z-index: 40; }
  .modal { background: Canvas; color: CanvasText; border: 1px solid color-mix(in srgb, gray 45%, transparent); border-radius: 14px; padding: 1rem 1.2rem; width: min(30rem, 92vw); box-shadow: 0 12px 40px rgba(0,0,0,.25); }
  .modal h3 { margin: 0 0 .5rem; font-size: 1.02rem; }
  .modal .acts { display: flex; gap: .5rem; justify-content: flex-end; margin-top: .9rem; }
  /* Drawer：长结果与向导 */
  .drawer { position: fixed; top: 0; right: 0; bottom: 0; width: min(30rem, 94vw); background: Canvas; color: CanvasText;
            border-left: 1px solid color-mix(in srgb, gray 45%, transparent); box-shadow: -12px 0 40px rgba(0,0,0,.2);
            z-index: 30; overflow: auto; padding: 1rem 1.2rem 3rem; }
  .drawer h3 { margin: 0 0 .6rem; font-size: 1.05rem; }
  .drawer .close { float: right; }
  .step { border: 1px solid color-mix(in srgb, gray 35%, transparent); border-radius: 10px; padding: .55rem .8rem; margin: .55rem 0; }
  #toast { position: fixed; bottom: 1rem; left: 50%; transform: translateX(-50%); background: #333; color: #fff;
           padding: .55rem 1rem; border-radius: 10px; opacity: 0; transition: opacity .25s; max-width: 80vw; z-index: 60; }
  #toast.show { opacity: 1; }
  .chip { display: inline-block; padding: .05rem .55rem; border-radius: 999px; font-size: .78rem;
          border: 1px solid color-mix(in srgb, gray 45%, transparent); cursor: pointer; }
  .chip.on { background: color-mix(in srgb, #37a 25%, transparent); }
</style>
<h1>keyland <small id="who"></small></h1>
<div class="top">
  <input id="q" placeholder="过滤名字 / 项目 / 提示" size="22">
  <button onclick="loadAll()">刷新</button>
  <label class="hint"><input type="checkbox" id="menubar-sw" onchange="patchSetting('menuBar', this.checked)"> 菜单栏</label>
  <button onclick="window.open(location.href)">浏览器打开</button>
  <span class="spacer"></span>
  <span class="hint" id="ver"></span>
  <span class="hint" id="update-state"></span>
  <button onclick="openHelp()" title="操作指南">？</button>
  <button onclick="openSettings()" title="设置">⚙</button>
</div>

<div class="tabs">
  <button id="tabbtn-keys" class="active" onclick="showTab('keys')">密钥</button>
  <button id="tabbtn-token" onclick="showTab('token')">Token</button>
  <button id="tabbtn-plugins" onclick="showTab('plugins')">插件</button>
  <button id="tabbtn-sync" onclick="showTab('sync')">同步</button>
</div>

<div id="tab-keys">
  <div class="toolbar">
    <button class="primary" onclick="show('ssh-form')">＋ SSH 密钥</button>
    <button onclick="show('import-form')">导入已有私钥</button>
    <select id="scope-filter" onchange="loadKeys()">
      <option value="">作用域：全部</option>
      <option value="shared">仅共享（跟 iCloud 走）</option>
      <option value="local">仅本机</option>
    </select>
    <button onclick="loadKeys()">刷新</button>
  </div>

  <form class="card" id="ssh-form" hidden onsubmit="return askSsh(event)">
    <label>名字（留空 = id_ed25519 等默认名）<input id="ssh-name" placeholder="留空用默认名"></label>
    <label>类型
      <select id="ssh-type" onchange="typeWarn()">
        <option value="ed25519" selected>ed25519（默认）</option>
        <option value="ecdsa-p256">ecdsa-p256</option>
        <option value="rsa-2048">rsa-2048</option>
        <option value="rsa-3072">rsa-3072</option>
        <option value="rsa-4096">rsa-4096</option>
      </select>
    </label>
    <p class="warn" id="type-warn" hidden>⚠ 装进 ~/.ssh 时死钥模式只认 ed25519（issue #8 定的）——
      这把导出/分享/存库没问题，「装进 ~/.ssh」会被拒。要用它就选 ed25519。</p>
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

  <form class="card" id="import-form" hidden onsubmit="return doImport(event)">
    <label>私钥文件 <input type="file" id="imp-file"></label>
    <label>或粘贴 PEM 文本 <textarea id="imp-text" rows="4" cols="48" placeholder="-----BEGIN OPENSSH PRIVATE KEY----- …"></textarea></label>
    <label>名字（留空 = 文件名 / 默认名）<input id="imp-name" placeholder="留空自动取"></label>
    <label><span>导入后装进 ~/.ssh</span> <input type="checkbox" id="imp-install"></label>
    <details><summary>位置（项目 / 环境，默认 default / dev）</summary>
      <label>项目 <input id="imp-project" value="default" size="10"></label>
      <label>环境 <input id="imp-env" value="dev" size="8"></label>
    </details>
    <button type="submit">导入</button>
    <button type="button" onclick="hide('import-form')">收起</button>
  </form>

  <div id="made"></div>
  <table>
    <thead><tr><th>名字</th><th>种类</th><th>项目 / 环境</th><th>提示</th><th>作用域</th><th></th></tr></thead>
    <tbody id="rows"></tbody>
  </table>
</div>

<div id="tab-token" hidden>
  <div class="cards" id="tok-stats"></div>
  <div class="toolbar">
    <button class="primary" onclick="show('token-form')">＋ 生成 Token</button>
    <button onclick="openImportToken()">录入外部签发的 Token</button>
    <button onclick="loadTokens()">刷新</button>
    <span class="hint">到期由插件的 health/expires 钩子扫，到点系统通知（issue #4）</span>
  </div>

  <form class="card" id="token-form" hidden onsubmit="return askToken(event)">
    <label>名字 <input id="tok-name" placeholder="GITHUB_TOKEN" required></label>
    <label>生成方案
      <select id="tok-format"><option value="hex32">hex32（默认）</option></select>
      <span class="hint" id="fmt-note">内置几种形状</span>
    </label>
    <label>过期（可空）<input type="date" id="tok-expires"></label>
    <details><summary>位置（项目 / 环境，默认 default / dev）</summary>
      <label>项目 <input id="tok-project" value="default" size="10"></label>
      <label>环境 <input id="tok-env" value="dev" size="8"></label>
    </details>
    <button type="submit">造</button>
    <button type="button" onclick="hide('token-form')">收起</button>
  </form>

  <table>
    <thead><tr><th>名字</th><th>项目 / 环境</th><th>提示</th><th>到期</th><th>健康</th><th>作用域</th><th></th></tr></thead>
    <tbody id="tok-rows"></tbody>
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

<div id="tab-sync" hidden>
  <div class="cards" id="sync-cards"></div>
  <div class="toolbar">
    <button class="primary" onclick="openPush()">推送（只出共享条目）</button>
    <button onclick="openPull(true)">拉取预检（dry-run）</button>
    <button onclick="openPull(false)">拉取并合并</button>
    <button onclick="loadSync()">刷新</button>
    <label class="hint"><input type="checkbox" id="cloud-sw" onchange="patchSetting('cloud', this.checked)"> iCloud 同步</label>
  </div>
  <p class="hint">同步以 <code>.klb</code> 快照为单位（不是实时双向）：push 只出「共享」作用域的条目，pull 默认本地赢，
    逐条勾了「云端赢」的才覆盖（issue #5）。本地备份（灾备）永远全量。</p>
  <table>
    <thead><tr><th>条目</th><th>项目 / 环境</th><th>作用域</th></tr></thead>
    <tbody id="sync-rows"></tbody>
  </table>
</div>

<div id="toast"></div>
<script>
  const TOK = new URLSearchParams(location.hash.slice(1)).get('token')
      || sessionStorage.getItem('keyland-token') || '';
  if (TOK) sessionStorage.setItem('keyland-token', TOK);
  // 只活在 fragment 与 sessionStorage：读完立刻把地址栏里的抹掉（issue #6）
  if (location.hash.includes('token')) history.replaceState(null, '', location.pathname + location.search);
  document.getElementById('who').textContent = TOK ? '' : '（缺 token：用 keyland ui page 打开这页）';

  // ---------- 基础件 ----------
  function showTab(name) {
    for (const t of ['keys', 'token', 'plugins', 'sync']) {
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
  const esc = s => String(s).replace(/[&<>"']/g, c =>
    ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const toast = (t) => {
    const el = document.getElementById('toast');
    el.textContent = t; el.classList.add('show');
    setTimeout(() => el.classList.remove('show'), 3200);
  };
  const show = (id) => { document.getElementById(id).hidden = false; };
  const hide = (id) => { document.getElementById(id).hidden = true; };

  // Modal（确认 / 表单）与 Drawer（长结果 / 向导）—— alert/confirm/prompt 一律不用
  function modal(title, bodyHTML, okText = '确定') {
    return new Promise(resolve => {
      const mask = document.createElement('div');
      mask.className = 'mask';
      mask.innerHTML = `<div class="modal"><h3>${title}</h3><div class="mbody">${bodyHTML}</div>
        <div class="acts"><button data-x>取消</button><button class="primary" data-ok>${esc(okText)}</button></div></div>`;
      document.body.appendChild(mask);
      const done = v => { mask.remove(); resolve(v); };
      mask.querySelector('[data-x]').onclick = () => done(null);
      mask.querySelector('[data-ok]').onclick = () => {
        const out = {};
        for (const el of mask.querySelectorAll('[name]')) out[el.name] =
          el.type === 'checkbox' ? el.checked : el.value;
        done(out);
      };
      mask.addEventListener('keydown', e => { if (e.key === 'Escape') done(null); });
    });
  }
  const confirmModal = async (title, bodyHTML, okText = '确定') =>
    (await modal(title, `<p>${bodyHTML}</p>`, okText)) !== null;
  function openDrawer(title, bodyHTML) {
    closeDrawer();
    const d = document.createElement('div');
    d.className = 'drawer'; d.id = 'drawer';
    d.innerHTML = `<button class="close" onclick="closeDrawer()">关闭</button><h3>${title}</h3>${bodyHTML}`;
    document.body.appendChild(d);
    return d;
  }
  const closeDrawer = () => { const d = document.getElementById('drawer'); if (d) d.remove(); };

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
  // 造完的东西显示在这：值永远显示在一个可选中的框里（复制失败也不丢）
  function showMade(html, value) {
    document.getElementById('made').innerHTML = html +
      (value !== undefined ? `<p><input class="value-out" readonly value="${esc(value)}"
        onclick="this.select()"> <button onclick="copy(${JSON.stringify(value).replace(/"/g, '&quot;')})">复制</button></p>` : '');
  }
  const dayLeft = ts => ts ? Math.ceil((ts - Date.now() / 1000) / 86400) : null;
  // 按**本地时区**出 YYYY-MM-DD（toISOString 是 UTC：东八区显示早一天、保存逐次提前 —— issue #15）
  const fmtDate = ts => { const d = new Date(ts * 1000);
    return d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0'); };
  const expiryCell = ts => {
    const d = dayLeft(ts);
    if (d === null) return '<span class="muted">—</span>';
    const cls = d < 0 ? 'err' : d <= 30 ? 'warn' : 'muted';
    return `<span class="${cls}">${new Date(ts * 1000).toLocaleDateString()}（${d < 0 ? '已过期 ' + (-d) + ' 天' : d + ' 天后'}）</span>`;
  };
  const scopeChip = (id, scope) =>
    `<span class="chip ${scope === 'shared' ? 'on' : ''}" title="点击切换：共享 = 跟 iCloud 同步走；仅本机 = 不同步"
       onclick="toggleScope('${esc(id)}')">${scope === 'shared' ? '共享' : '仅本机'}</span>`;
  async function toggleScope(id) {
    try {
      await api('PATCH', '/api/v1/keys/meta', { id, syncScope: 'toggle' });
      loadAll();
    } catch (e) { toast('切不动：' + e.message); }
  }

  // ---------- 密钥 ----------
  function typeWarn() {
    document.getElementById('type-warn').hidden =
      document.getElementById('ssh-type').value === 'ed25519';
  }
  async function loadKeys() {
    try {
      const { items } = await api('GET', '/api/v1/keys');
      const q = document.getElementById('q').value.toLowerCase();
      const scope = document.getElementById('scope-filter').value;
      const rows = items.filter(i =>
        (!scope || (i.syncScope || 'shared') === scope) &&
        (!q || (i.name + ' ' + i.project + ' ' + i.environment + ' ' + (i.hint || '')).toLowerCase().includes(q)));
      document.getElementById('rows').innerHTML = rows.map(i => `
        <tr data-id="${esc(i.id)}" data-name="${esc(i.name)}" data-env="${esc(i.environment)}"
            data-project="${esc(i.project)}" data-hint="${esc(i.hint || '')}" data-expires="${i.expiresAt || ''}">
          <td>${esc(i.name)}</td>
          <td>${esc(i.kind)}</td>
          <td class="muted">${esc(i.project)} / ${esc(i.environment)}</td>
          <td class="hint">${esc(i.hint || '—')}${i.expiresAt ? ' · ' + expiryCell(i.expiresAt) : ''}</td>
          <td>${scopeChip(i.id, i.syncScope || 'shared')}</td>
          <td class="row-actions">
            ${i.kind === 'ssh_key' ? `<button onclick="pub('${esc(i.id)}')">复制公钥</button>
            <button onclick="install('${esc(i.id)}')">装进 ~/.ssh</button>
            <button onclick="toIcloud('${esc(i.id)}')">公钥进 iCloud</button>
            <button onclick="shareKey('${esc(i.id)}')">分享公钥</button>` : ''}
            <button onclick="editMeta('${esc(i.id)}')">编辑</button>
            <button onclick="del('${esc(i.id)}')">删</button>
          </td>
        </tr>`).join('') || '<tr><td colspan="6" class="muted">没有条目</td></tr>';
    } catch (e) { toast('读不到：' + e.message); }
  }
  const byId = id => {
    const tr = document.querySelector(`#rows tr[data-id="${CSS.escape(id)}"], #tok-rows tr[data-id="${CSS.escape(id)}"]`);
    return tr ? { name: tr.dataset.name, env: tr.dataset.env, project: tr.dataset.project } : null;
  };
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
      hide('ssh-form'); loadAll();
    } catch (e) { toast('没建成：' + e.message); }
    return false;
  }
  async function pub(id) {
    const a = byId(id) || {};
    try {
      const v = (await api('POST', '/api/v1/ssh-keys/public', { name: a.name, env: a.env, project: a.project })).publicKey;
      if (!(await copy(v))) showMade('<p>公钥：</p>', v);
    } catch (e) { toast('取公钥失败：' + e.message); }
  }
  async function toIcloud(id) {
    const a = byId(id) || {};
    try {
      const r = await api('POST', '/api/v1/ssh-keys/install', { name: a.name, env: a.env, project: a.project, dotssh: false, icloud: true });
      toast('公钥进 iCloud 了：' + r.icloudPath);
    } catch (e) { toast('没放上去：' + e.message); }
  }
  // 分享对外的只能是公钥（issue #7）：走系统分享面板（NSSharingService），私钥不给路
  async function shareKey(id) {
    const a = byId(id) || {};
    try {
      const r = await api('POST', '/api/v1/share', { kind: 'public', name: a.name, env: a.env, project: a.project });
      toast(r.started ? '已拉起系统分享面板（选 Airdrop / 信息 / 邮件…）' : '分享面板没起来：' + (r.note || ''));
    } catch (e) { toast('分享失败：' + e.message); }
  }
  async function install(id, force = false) {
    const a = byId(id) || {};
    try {
      const r = await api('POST', '/api/v1/ssh-keys/install', { name: a.name, env: a.env, project: a.project, force });
      toast(force ? '覆盖了：' + r.path : '装好了：' + r.path);
    } catch (e) {
      // 409 = 重名且是另一把 key（标准公私钥语义：同一把是幂等的，不会走到这）—— Modal 确认
      if (String(e.message).includes('占着')) {
        if (await confirmModal('覆盖确认', esc(e.message) + '<br><br>确定 = 覆盖它；取消 = 不动', '覆盖')) install(id, true);
      } else { toast('没装上：' + e.message); }
    }
  }
  async function del(id) {
    const a = byId(id) || {};
    // ssh：先列"装出去的副本"问要不要一起删（✓ = 内容哈希一致，✗ = 用户改过不碰）
    let purge = false;
    try {
      const { copies } = await api('POST', '/api/v1/ssh-keys/copies', { name: a.name, env: a.env, project: a.project });
      if (copies.length) {
        const list = copies.map(c => `<li>${c.matches ? '✓' : '✗'} <code>${esc(c.path)}</code>${c.matches ? '' : '（内容不一样，不碰）'}</li>`).join('');
        purge = await confirmModal('装出去的副本', `<ul>${list}</ul><p>确定 = 条目和 ✓ 副本一起删；取消 = 只删条目</p>`, '一起删');
      }
    } catch (e) { /* 预览失败就走普通删 */ }
    if (!(await confirmModal('删除确认',
      `删掉 <code>${esc(a.name)}</code> 的条目？${purge ? '（副本一起删）' : ''}不可恢复（旧值进 item_history 供审计）。`, '删'))) return;
    try {
      const r = await api('DELETE', '/api/v1/keys', { name: a.name, env: a.env, project: a.project, purge });
      toast('删了 ' + a.name + ((r.deletedCopies || []).length ? `，副本 ${r.deletedCopies.length} 份也删了` : ''));
      loadAll();
    } catch (e) { toast('没删掉：' + e.message); }
  }
  // 列表内联编辑（issue #6）：名字/提示/到期/作用域
  async function editMeta(id) {
    const a = byId(id) || {};
    const r = await modal('编辑 ' + esc(a.name || ''), `
      <div class="field">提示 <input name="hint" value="${esc(a.hint || '')}"></div>
      <div class="field">到期（清空 = 不过期）<input type="date" name="expires" value="${a.expires ? fmtDate(a.expires) : ''}"></div>`, '存');
    if (!r) return;
    try {
      await api('PATCH', '/api/v1/keys/meta', {
        id, hint: r.hint,
        expires: r.expires || null, env: a.env, project: a.project,
      });
      toast('改好了'); loadAll();
    } catch (e) { toast('没改成：' + e.message); }
  }

  // ---------- Token ----------
  async function loadFormats() {
    try {
      const { formats } = await api('GET', '/api/v1/formats');
      document.getElementById('tok-format').innerHTML = formats.map(f =>
        `<option value="${esc(f.id)}">${esc(f.label)}</option>`).join('');
    } catch (e) { /* 内置 hex32 兜底已经在框里 */ }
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
      hide('token-form'); loadAll();
    } catch (e) { toast('没建成：' + e.message); }
    return false;
  }
  // 录入外部签发的 token（issue #4）：单条或批量粘贴（每行一条），形状按生成方案校验
  async function openImportToken() {
    const r = await modal('录入外部签发的 Token', `
      <div class="field">名字 <input name="name" placeholder="GITHUB_TOKEN"></div>
      <div class="field">值（一行一条 = 批量，名字自动加序号）
        <textarea name="values" rows="4" cols="42" placeholder="ghp_xxx 或每行一条"></textarea></div>
      <div class="field">形状（校验用）<select name="format"><option value="">不校验</option>
        <option value="ghp_">GitHub ghp_</option><option value="hex32">hex32</option>
        <option value="uuid">uuid</option><option value="base62">base62</option></select></div>
      <div class="field">提示 <input name="hint" placeholder="到期时间/来源备注（可空）"></div>
      <div class="field">到期（可空）<input type="date" name="expires"></div>
      <div class="field">项目 <input name="project" value="default"></div>
      <div class="field">环境 <input name="env" value="dev"></div>
      <label class="hint"><input type="checkbox" name="force"> 形状对不上也存（确认没错才勾）</label>`, '存');
    if (!r) return;
    const lines = r.values.split('\n').map(s => s.trim()).filter(Boolean);
    if (!lines.length) { toast('要值'); return; }
    let ok = 0, fail = 0;
    for (let i = 0; i < lines.length; i++) {
      const body = {
        name: lines.length > 1 ? r.name + '_' + (i + 1) : r.name,
        value: lines[i], project: r.project, env: r.env,
        format: r.format, force: !!r.force, hint: r.hint,
      };
      if (r.expires) body.expires = r.expires;
      try { await api('POST', '/api/v1/tokens/import', body); ok++; }
      catch (e) { fail++; toast('第 ' + (i + 1) + ' 条没存上：' + e.message); }
    }
    toast(`存了 ${ok} 条${fail ? '，失败 ' + fail + ' 条' : ''}`);
    loadAll();
  }
  async function loadTokens() {
    try {
      const { items } = await api('GET', '/api/v1/keys');
      const toks = items.filter(i => i.kind !== 'ssh_key');
      // 统计卡：总数 / 30 天内到期 / 已过期 / 仅本机
      const soon = toks.filter(i => { const d = dayLeft(i.expiresAt); return d !== null && d >= 0 && d <= 30; }).length;
      const over = toks.filter(i => { const d = dayLeft(i.expiresAt); return d !== null && d < 0; }).length;
      const local = toks.filter(i => (i.syncScope || 'shared') !== 'shared').length;
      document.getElementById('tok-stats').innerHTML = `
        <div class="card2"><b>${toks.length}</b><span class="hint">Token 总数</span></div>
        <div class="card2"><b class="warn">${soon}</b><span class="hint">30 天内到期</span></div>
        <div class="card2"><b class="err">${over}</b><span class="hint">已过期</span></div>
        <div class="card2"><b>${local}</b><span class="hint">仅本机（不同步）</span></div>`;
      document.getElementById('tok-rows').innerHTML = toks.map(i => `
        <tr data-id="${esc(i.id)}" data-name="${esc(i.name)}" data-env="${esc(i.environment)}"
            data-project="${esc(i.project)}" data-hint="${esc(i.hint || '')}" data-expires="${i.expiresAt || ''}">
          <td>${esc(i.name)}</td>
          <td class="muted">${esc(i.project)} / ${esc(i.environment)}</td>
          <td class="hint">${esc(i.hint || '—')}</td>
          <td>${expiryCell(i.expiresAt)}</td>
          <td class="hint" id="health-${esc(i.id)}"><button onclick="checkHealth('${esc(i.id)}')">查</button></td>
          <td>${scopeChip(i.id, i.syncScope || 'shared')}</td>
          <td class="row-actions">
            <button onclick="renewWizard('${esc(i.id)}')">续期向导</button>
            <button onclick="editMeta('${esc(i.id)}')">编辑</button>
            <button onclick="del('${esc(i.id)}')">删</button>
          </td>
        </tr>`).join('') || '<tr><td colspan="7" class="muted">还没有 token</td></tr>';
    } catch (e) { toast('读不到：' + e.message); }
  }
  // 健康（issue #4）：插件 health/expires 钩子对单条跑
  async function checkHealth(id) {
    const a = byId(id) || {};
    const cell = document.getElementById('health-' + id);
    try {
      const { findings } = await api('POST', '/api/v1/plugins/health', { id, name: a.name, project: a.project, env: a.env });
      cell.innerHTML = findings.length
        ? findings.map(f => `<span class="${f.state === 'expiring' || f.state === 'expired' ? 'err' : 'ok'}"
            title="${esc(f.detail)}">${esc(f.plugin)}: ${esc(f.state)}</span>`).join(' ')
        : '<span class="ok">没毛病</span>';
    } catch (e) { cell.innerHTML = '<span class="err">查不了</span>'; }
  }
  // 续期向导（issue #4）：走插件的 install 钩子出 steps，照着做完 → 改值 + 刷提示/到期
  async function renewWizard(id) {
    const a = byId(id) || {};
    let steps;
    try {
      const r = await api('POST', '/api/v1/plugins/steps', { id, name: a.name, project: a.project, env: a.env, reason: 'renew' });
      steps = r.steps || [];
    } catch (e) { steps = []; }
    const stepsHTML = steps.length ? steps.map((s, n) => `
      <div class="step">
        <b>${n + 1}. ${esc(s.label || s.kind)}</b>
        ${s.url ? `<p><a href="${esc(s.url)}" target="_blank" rel="noopener">${esc(s.url)}</a>
          <button onclick="copy('${esc(s.url)}')">复制</button></p>` : ''}
        ${s.value ? `<p><code>${esc(s.value)}</code>
          <button onclick="copy(${JSON.stringify(s.value).replace(/"/g, '&quot;')})">复制</button></p>` : ''}
        ${s.prompt ? `<p>${esc(s.prompt)}</p>` : ''}
        ${s.command ? `<p><code>${esc(s.command)}</code>
          <button onclick="copy(${JSON.stringify(s.command).replace(/"/g, '&quot;')})">复制命令</button></p>` : ''}
        ${s.line ? `<p class="hint">${esc(s.line)}</p>` : ''}
      </div>`).join('') : '<p class="muted">这个条目没有可用的续期插件 —— 自己去网页上换，回来录入新值。</p>';
    const d = openDrawer('续期向导：' + esc(a.name || ''), stepsHTML + `
      <div class="step"><b>完成动作</b>
        <div class="field">新值 <textarea name="wv" rows="3" cols="40"></textarea></div>
        <div class="field">新到期（可空）<input type="date" name="we"></div>
        <div class="field">提示（到期时间备注）<input name="wh" value="${esc(a.hint || '')}"></div>
        <button class="primary" onclick="renewFinish('${esc(id)}')">存新值</button>
      </div>`);
    d.querySelectorAll('input[name="we"]').forEach(el => {
      if (a.expires) el.value = fmtDate(a.expires);
    });
  }
  async function renewFinish(id) {
    const a = byId(id) || {};
    const d = document.getElementById('drawer');
    const value = d.querySelector('[name="wv"]').value.trim();
    if (!value) { toast('要新值'); return; }
    const exp = d.querySelector('[name="we"]').value;
    const hint = d.querySelector('[name="wh"]').value.trim();
    try {
      await api('PUT', '/api/v1/tokens', {
        id, name: a.name, project: a.project, env: a.env, value, reason: 'renew',
        expires: exp || null, hint,
      });
      toast('续期好了'); closeDrawer(); loadAll();
    } catch (e) { toast('没存上：' + e.message); }
  }

  // ---------- 插件 ----------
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
    if (!(await confirmModal('卸载确认', `卸载插件 <code>${esc(name)}</code>？`, '卸载'))) return;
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

  // 导入已有私钥（issue #8）：选文件或粘贴 PEM，离线解析（API 侧 parsePrivate → 指纹），
  // 名字留空 = 文件名/默认名（重名自动加 _2）。
  async function doImport(ev) {
    ev.preventDefault();
    const file = document.getElementById('imp-file').files[0];
    let value = document.getElementById('imp-text').value;
    let filename = '';
    if (file) { value = await file.text(); filename = file.name; }
    if (!value.trim()) { toast('要私钥内容（选文件或粘贴）'); return false; }
    const body = {
      value, filename,
      project: document.getElementById('imp-project').value.trim() || 'default',
      env: document.getElementById('imp-env').value.trim() || 'dev',
      install: document.getElementById('imp-install').checked,
    };
    const name = document.getElementById('imp-name').value.trim();
    if (name) body.name = name;
    await importBody(body);
    return false;
  }
  // 冲突闭环（issue #12）：库里同名、~/.ssh 被占，都当场「覆盖 / 换名 / 取消」三选。
  // 覆盖 ~/.ssh 前后端会把旧私钥与 .pub 备份成 0600 回滚副本。
  async function importBody(body) {
    try {
      const r = await api('POST', '/api/v1/ssh-keys/import', body);
      if (r.installConflict) {
        const pick = await modal('装进 ~/.ssh 冲突', `
          <p><code>${esc(r.installConflict.path)}</code> 被另一把 key 占着：<code>${esc(r.installConflict.occupant || '认不出')}</code></p>
          <fieldset><legend>怎么办</legend>
            <label><input type="radio" name="how" value="overwrite" checked> 覆盖装入（旧文件先备份成 0600 回滚副本）</label><br>
            <label><input type="radio" name="how" value="rename"> 换个名字重新导入</label><br>
            <label><input type="radio" name="how" value="keep"> 只留在库，不装</label>
          </fieldset>`, '继续');
        if (pick && pick.how === 'overwrite') {
          body.installForce = true;
          return importBody(body);
        }
        if (pick && pick.how === 'rename') {
          const nm = await modal('换个名字', '<div class="field">新名字 <input name="name"></div>', '重新导入');
          if (nm && nm.name) { body.name = nm.name; return importBody(body); }
        }
        showMade(`<p class="ok">导入好了 <code>${esc(r.name)}</code>（只留在库，没装进 ~/.ssh）</p>`);
        hide('import-form'); loadAll();
        return;
      }
      showMade(`<p class="ok">导入好了 <code>${esc(r.name)}</code> · ${esc(r.fingerprint || '')}${r.path ? ' —— 已装进 <code>' + esc(r.path) + '</code>' : ''}${(r.backups || []).length ? '<br>旧文件已备份：' + r.backups.map(b => '<code>' + esc(b) + '</code>').join('、') : ''}</p>`);
      hide('import-form'); loadAll();
    } catch (e) {
      if (String(e.message).includes('已经有另一把')) {
        const pick = await modal('名字冲突', `
          <p>${esc(e.message)}</p>
          <fieldset><legend>怎么办</legend>
            <label><input type="radio" name="how" value="overwrite" checked> 覆盖库里的条目（旧值进历史，可回滚）</label><br>
            <label><input type="radio" name="how" value="rename"> 换个名字</label>
          </fieldset>`, '继续');
        if (pick && pick.how === 'overwrite') { body.force = true; return importBody(body); }
        if (pick && pick.how === 'rename') {
          const nm = await modal('换个名字', '<div class="field">新名字 <input name="name"></div>', '重新导入');
          if (nm && nm.name) { body.name = nm.name; return importBody(body); }
        }
        return;
      }
      toast('没导入：' + e.message);
    }
  }

  // ---------- 同步（issue #5） ----------
  async function loadSync() {
    try {
      const s = await api('GET', '/api/v1/sync/status');
      document.getElementById('cloud-sw').checked = s.cloudEnabled !== false;
      const f = ts => ts ? new Date(ts * 1000).toLocaleString() : '从没';
      document.getElementById('sync-cards').innerHTML = `
        <div class="card2"><b>${s.cloudAvailable ? '有' : '没'}</b><span class="hint">iCloud 目录</span></div>
        <div class="card2"><b>${s.shared}</b><span class="hint">共享条目</span></div>
        <div class="card2"><b>${s.localOnly}</b><span class="hint">仅本机条目</span></div>
        <div class="card2"><b>${(s.cloudFiles || []).length}</b><span class="hint">云端快照</span></div>
        <div class="card2"><b>${(s.localFiles || []).length}</b><span class="hint">本地快照</span></div>
        <div class="card2"><b class="hint" style="font-size:.85rem">${f(s.lastPushAt)}</b><span class="hint">上次推送</span></div>
        <div class="card2"><b class="hint" style="font-size:.85rem">${f(s.lastPullAt)}</b><span class="hint">上次拉取</span></div>`;
      const { items } = await api('GET', '/api/v1/keys');
      document.getElementById('sync-rows').innerHTML = items.map(i => `
        <tr><td>${esc(i.name)} <span class="muted">(${esc(i.kind)})</span></td>
          <td class="muted">${esc(i.project)} / ${esc(i.environment)}</td>
          <td>${scopeChip(i.id, i.syncScope || 'shared')}</td></tr>`).join('')
        || '<tr><td colspan="3" class="muted">没有条目</td></tr>';
    } catch (e) { toast('同步状态读不到：' + e.message); }
  }
  // 推送抽屉：托管口令（本机 KEK）/ 新生成（回一次）/ 手动输入；可选把口令托管进恢复口令库
  function openPush() {
    openDrawer('推送到 iCloud（只出共享条目）', `
      <div class="field">口令来源
        <select name="mode" onchange="pushMode()">
          <option value="managed">托管（本机 KEK 派生，换机器解不开）</option>
          <option value="generate">新生成口令（显示一次）</option>
          <option value="manual">手动输入口令</option>
        </select></div>
      <div class="field" id="push-pass" hidden>口令 <input name="passphrase" type="password"></div>
      <label class="hint"><input type="checkbox" name="storeAs"> 把口令托管进恢复口令库（同机恢复不再问人）</label>
      <label class="hint"><input type="checkbox" name="icloud"> 托管的口令交给 iCloud 钥匙串（端到端加密）</label>
      <p><button class="primary" onclick="doPush()">推送</button></p>
      <div id="push-out"></div>`);
  }
  function pushMode() {
    const d = document.getElementById('drawer');
    d.querySelector('#push-pass').hidden = d.querySelector('[name="mode"]').value !== 'manual';
  }
  async function doPush() {
    const d = document.getElementById('drawer');
    const body = { mode: d.querySelector('[name="mode"]').value };
    if (body.mode === 'manual') body.passphrase = d.querySelector('[name="passphrase"]').value;
    if (d.querySelector('[name="storeAs"]').checked) {
      body.storeAs = 'keyland-push';
      body.icloud = d.querySelector('[name="icloud"]').checked;
    }
    try {
      const r = await api('POST', '/api/v1/sync/push', body);
      d.querySelector('#push-out').innerHTML = `<p class="ok">推了 ${r.items} 条 →
        本地 <code>${esc(r.local)}</code>${r.cloud ? ' + 云端 <code>' + esc(r.cloud) + '</code>' : '（没有云目录，只写了本地）'}</p>`
        + (r.storedAs ? `<p class="hint">口令已托管为 <code>${esc(r.storedAs)}</code>（每份备份各留一条，旧口令不覆盖）</p>` : '')
        + (r.passphrase ? `<p>口令（只显示这一次，抄进密码管理器）：</p>
           <p><input class="value-out" readonly value="${esc(r.passphrase)}" onclick="this.select()">
           <button onclick="copy(${JSON.stringify(r.passphrase).replace(/"/g, '&quot;')})">复制</button></p>` : '');
      loadSync();
    } catch (e) { d.querySelector('#push-out').innerHTML = `<p class="err">没推成：${esc(e.message)}</p>`; }
  }
  // 拉取：先选口令来源（跨机/口令备份必须能输口令 —— issue #10），dry-run 报冲突，逐条勾「云端赢」再合并
  function openPull(dry) {
    openDrawer('拉取并合并', `
      <div class="field">口令来源
        <select name="mode" onchange="pullMode()">
          <option value="managed">托管（本机 KEK 派生）</option>
          <option value="manual">输入推送时的口令</option>
        </select></div>
      <div class="field" id="pull-pass" hidden>口令 <input name="passphrase" type="password"></div>
      <p><button onclick="doPull(true)">预检（dry-run，不动库）</button>
         <button class="primary" onclick="doPull(false)">拉取合并</button></p>
      <div id="pull-out"></div>`);
  }
  function pullMode() {
    const d = document.getElementById('drawer');
    d.querySelector('#pull-pass').hidden = d.querySelector('[name="mode"]').value !== 'manual';
  }
  async function doPull(dry) {
    const d = document.getElementById('drawer');
    const body = { dryRun: dry, mode: d.querySelector('[name="mode"]').value };
    if (body.mode === 'manual') body.passphrase = d.querySelector('[name="passphrase"]').value;
    const preferCloud = [...d.querySelectorAll('input[name="cf"]:checked')].map(el => el.value).join('\n');
    if (preferCloud) body.preferCloud = preferCloud;
    const out = d.querySelector('#pull-out');
    out.innerHTML = '<p class="muted">拉取中…</p>';
    try {
      const r = await api('POST', '/api/v1/sync/pull', body);
      const conflicts = r.conflicts || [];
      out.innerHTML = `
        <p>来源：<code>${esc(r.source)}</code>，共 ${r.items} 条${r.dryRun ? '（预检，没动库）' : ''}。</p>
        <p>写入 <b>${r.written}</b> 条，跳过 <b>${r.skipped}</b> 条${(r.overwritten || []).length ? '，云端覆盖 <b>' + r.overwritten.length + '</b> 条' : ''}。</p>
        ${r.dryRun && conflicts.length ? `<p class="warn">冲突 ${conflicts.length} 条（两边值不一样）。默认本地赢；勾上的以云端为准，再点「拉取合并」：</p>
          <ul>${conflicts.map(c => `<li><label><input type="checkbox" name="cf" value="${esc(c)}"> <code>${esc(c)}</code></label></li>`).join('')}</ul>` : ''}
        ${r.dryRun ? '' : '<p class="ok">拉好了。</p>'}`;
      if (!r.dryRun) loadAll();
    } catch (e) {
      out.innerHTML = `<p class="err">没拉成：${esc(e.message)}</p>`;
    }
  }

  // ---------- 操作指南 ----------
  function openHelp() {
    openDrawer('操作指南', `
      <h3>核心场景：交换公钥，多机免密</h3>
      <ol>
        <li><b>造 key</b>：「生成 SSH 密钥」（默认 ed25519）；已有的用「导入 ~/.ssh 里的密钥」收进来。</li>
        <li><b>本机免密</b>：密钥行 →「导入到 ssh」，私钥装进 <code>~/.ssh</code>（0600；重名会让你选覆盖/换名/取消，覆盖前自动留 0600 回滚副本）。</li>
        <li><b>给别的机器免密</b>：把<b>公钥</b>给对方 —— 菜单或行里「复制公钥 / 分享… / 公钥进 iCloud」；对方是台服务器就一条命令：
          <br><code>keyland install ssh --name 名字 --target user@host</code>
          <br>（= ssh-copy-id：公钥进对方 authorized_keys、整行去重、私钥不出机。）</li>
        <li><b>同一把 key 铺多台机</b>：同步 Tab 推 iCloud（只出「共享」条目），别机拉回来再各自「导入到 ssh」；或
          <code>keyland export ssh --name 名字 --dest 路径</code> 导出私钥文件（0600）带过去。</li>
        <li><b>给手机 / 第三方客户端</b>：私钥只以<b>导出文件</b>分享（两步确认）；对外永远只给公钥。</li>
      </ol>
      <p class="warn">铁规矩：<b>私钥的去向只有「安装到 ~/.ssh」和「导出文件」，永远不裸分享。</b>出去的都是公钥。</p>
      <p class="hint">Token：「＋ 生成」按方案造；外部签发的用「录入」（形状对不上当场拦）；到期与续期在 Token 列表，续期走插件向导。更多看 <code>keyland --help</code> 与仓库 docs。</p>`);
  }
  // ---------- 设置抽屉 ----------
  async function openSettings() {
    let s = {};
    try { s = await api('GET', '/api/v1/settings'); } catch (e) {}
    openDrawer('设置', `
      <label class="hint"><input type="checkbox" name="menuBar" ${s.menuBar ? 'checked' : ''}
        onchange="patchSetting('menuBar', this.checked)"> 显示菜单栏图标</label><br>
      <label class="hint"><input type="checkbox" name="cloud" ${s.cloud ? 'checked' : ''}
        onchange="patchSetting('cloud', this.checked)"> iCloud 同步（keyland/ 目录）</label><br>
      <label class="hint"><input type="checkbox" name="updateAuto" ${s.updateAuto ? 'checked' : ''}
        onchange="patchSetting('updateAuto', this.checked)"> 自动下载更新（装不装由你点）</label>
      <label class="hint"><input type="checkbox" name="launchAtLogin" ${s.launchAtLogin ? 'checked' : ''}
        onchange="patchSetting('launchAtLogin', this.checked)"> 开机启动（登录时拉起 Keyland）</label>
      ${s.launchAtLoginNote ? '<p class="hint">' + esc(s.launchAtLoginNote) + '</p>' : ''}
      <p class="hint">版本：<code>${esc(s.version || '?')}</code>${s.latestTag ? '，最新 <code>' + esc(s.latestTag) + '</code>' : ''}</p>
      <p class="hint">通知授权：${esc(s.notify || '未知')}（到期提醒走系统通知）</p>
      <p><button class="primary" onclick="checkUpdate()">检查更新</button></p>
      <div id="upd-out"></div>`);
    if (s.menuBar !== undefined) document.getElementById('menubar-sw').checked = !!s.menuBar;
    if (s.version) document.getElementById('ver').textContent = 'v' + s.version;
  }
  async function patchSetting(key, val) {
    try {
      await api('PATCH', '/api/v1/settings', { [key]: val });
      if (key === 'menuBar') document.getElementById('menubar-sw').checked = val;
    } catch (e) {
      toast('设置没存上：' + e.message);
      // 没存上就把开关翻回去（拿服务端真状态）—— 501（没接登录项）也走这条（issue #16）
      try {
        const s = await api('GET', '/api/v1/settings');
        if (key in s) {
          document.querySelectorAll('[name="' + key + '"]').forEach(el => { el.checked = !!s[key]; });
          if (key === 'menuBar') document.getElementById('menubar-sw').checked = !!s.menuBar;
        }
      } catch {}
    }
  }
  async function checkUpdate() {
    const out = document.getElementById('upd-out');
    out.innerHTML = '<p class="muted">查 GitHub Releases…</p>';
    try {
      const r = await api('POST', '/api/v1/settings/check-update');
      document.getElementById('update-state').textContent =
        r.upToDate ? '已是最新 v' + (r.latest || '') : '有新版 ' + (r.latest || '');
      out.innerHTML = r.upToDate
        ? `<p class="ok">已是最新（v${esc(r.latest || '')}）。</p>`
        : `<p class="warn">有新版 <b>${esc(r.latest || '')}</b>${r.url ? '：<a href="' + esc(r.url) + '" target="_blank" rel="noopener">' + esc(r.url) + '</a>' : ''}</p>`;
    } catch (e) { out.innerHTML = `<p class="err">查不了：${esc(e.message)}</p>`; }
  }

  // ---------- 启动 ----------
  // 管理页深链：#item=名字 → 滚到那行并高亮（菜单 ssh 子项「在管理页打开」用它）
  function highlight(retry = 3) {
    const params = new URLSearchParams(location.hash.slice(1));
    const tab = params.get('tab');
    if (tab) showTab(tab);
    if (params.get('help')) openHelp();
    // 深链按条目 id 定位（issue #2）：同名不同项目/环境也不点错行；老的 #item=名字 兜底
    const id = params.get('id');
    const name = params.get('item');
    const tr = id
      ? document.querySelector(`#rows tr[data-id="${CSS.escape(id)}"]`)
      : name ? [...document.querySelectorAll('#rows tr')].find(r => r.cells[0]?.textContent === name) : null;
    if (tr) { tr.classList.add('hi'); tr.scrollIntoView({ block: 'center' }); }
    else if ((id || name) && retry > 0) setTimeout(() => highlight(retry - 1), 250);
  }
  async function loadAll() {
    await Promise.all([loadKeys(), loadTokens(), loadSync()]);
    highlight();
  }
  document.getElementById('q').addEventListener('input', () => { loadKeys(); loadTokens(); });
  loadFormats();
  loadAll();
  loadPlugins();
  loadMarket();
  // 顶部栏马上亮版本与更新状态
  api('GET', '/api/v1/settings').then(s => {
    if (s.version) document.getElementById('ver').textContent = 'v' + s.version;
    if (s.menuBar !== undefined) document.getElementById('menubar-sw').checked = !!s.menuBar;
  }).catch(() => {});
</script>
"""
}
