'use strict';
// 所有数据只用 textContent 写进页面，不拼 HTML。

const $ = (id) => document.getElementById(id);
const view = $('view');

function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === 'text') node.textContent = v;
    else if (k === 'on') for (const [type, fn] of Object.entries(v)) node.addEventListener(type, fn);
    else if (k in node && k !== 'list') node[k] = v;
    else node.setAttribute(k, v);
  }
  node.append(...children.filter((c) => c != null));
  return node;
}

const pad = (n) => String(n).padStart(2, '0');
function time(unix) {
  if (!unix) return '无';
  const d = new Date(unix * 1000);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

class ApiError extends Error {}

async function api(path, body) {
  const init = { credentials: 'same-origin', cache: 'no-store' };
  if (body !== undefined) {
    init.method = 'POST';
    init.headers = { 'Content-Type': 'application/json', 'X-Admin-Request': '1' };
    init.body = JSON.stringify(body);
  }
  let res, data;
  try {
    res = await fetch('/admin/api/' + path, init);
    data = await res.json();
  } catch {
    throw new ApiError(res ? '服务器没有正常响应，请稍后重试' : '网络连接失败，请重试');
  }
  if (res.status === 401 && path !== 'login') {
    // 第一次打开时本来就没有登录，不用提示
    showLogin($('app').hidden ? '' : '登录已过期，请重新登录');
    throw new ApiError('登录已过期');
  }
  if (!res.ok || data.code !== 200) throw new ApiError(data.msg || '操作失败');
  return data.data;
}

let toastTimer;
function toast(text) {
  $('toast').textContent = text;
  $('toast').hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { $('toast').hidden = true; }, 3000);
}

// 提交期间禁用按钮，出错写在 errorNode 里
async function submit(button, errorNode, fn) {
  errorNode.textContent = '';
  button.disabled = true;
  try {
    await fn();
  } catch (e) {
    if (!(e instanceof ApiError)) console.error(e);
    errorNode.textContent = e instanceof ApiError ? e.message : '页面出错，请刷新后重试';
  } finally {
    button.disabled = false;
  }
}

// ---------- 登录 ----------

function showLogin(message = '') {
  if ($('dialog').open) $('dialog').close();
  $('dialog').replaceChildren();
  view.replaceChildren();
  $('app').hidden = true;
  $('login').hidden = false;
  $('login-error').textContent = message;
  $('login-password').value = '';
  $('login-password').focus();
}

$('login-form').addEventListener('submit', (e) => {
  e.preventDefault();
  submit(e.submitter, $('login-error'), async () => {
    const password = $('login-password').value;
    $('login-password').value = '';
    await api('login', { password, revoke_others: $('login-revoke').checked });
    $('login-revoke').checked = false;
    route();
  });
});

$('logout').addEventListener('click', async () => {
  try {
    await api('logout', {});
    showLogin();
  } catch (e) {
    toast(e.message);
  }
});

$('logout-all').addEventListener('click', () => confirmDialog({
  title: '退出所有会话？', text: '所有浏览器上登录的后台都会退出，包括这里。', action: '全部退出',
  run: async () => { await api('logout-all', {}); showLogin('已退出所有会话'); },
}));

// ---------- 对话框 ----------

function openDialog(...nodes) {
  const d = $('dialog');
  d.replaceChildren(...nodes);
  d.oncancel = null;
  if (!d.open) d.showModal();
  return d;
}

// warning 不为空时要勾选确认才能提交。run 拿到管理员密码（不需要时为空串）；返回 true 表示它自己换了对话框内容，不用关
function confirmDialog({ title, text, action, danger, needPassword, warning, run }) {
  const error = el('p', { className: 'error', role: 'alert' });
  const password = el('input', { type: 'password', id: 'confirm-password', autocomplete: 'current-password', required: true });
  const ok = el('button', { type: 'submit', className: danger ? 'danger' : 'primary', text: action });
  const form = el('form', {
    on: {
      submit: (e) => {
        e.preventDefault();
        submit(ok, error, async () => {
          const value = password.value;
          password.value = '';
          if (!(await run(value))) $('dialog').close();
        });
      },
    },
  },
  el('h2', { text: title }), el('p', { text }),
  warning ? el('p', { className: 'warning', text: warning }) : null,
  warning ? el('label', { className: 'check' }, el('input', { type: 'checkbox', required: true }), el('span', { text: '我确认新版本已经可以下载' })) : null,
  needPassword ? el('label', { htmlFor: 'confirm-password', text: '管理员密码' }) : null,
  needPassword ? password : null, error,
  el('div', { className: 'actions' },
    el('button', { type: 'button', text: '取消', on: { click: () => $('dialog').close() } }), ok));
  openDialog(form);
}

function showTempPassword(username, result) {
  const secret = el('p', { className: 'secret', text: result.temp_password });
  const close = () => {
    secret.textContent = '';
    $('dialog').close();
    route();
  };
  const d = openDialog(
    el('h2', { text: '一次性密码' }),
    el('p', { text: `请发给 ${username}。关闭后不会再显示。` }),
    secret,
    el('p', { className: 'muted', text: `${time(result.expires_at)} 前有效，登录后必须先修改密码。` }),
    el('div', { className: 'actions' },
      el('button', {
        type: 'button', text: '复制', on: {
          click: async () => {
            try {
              await navigator.clipboard.writeText(secret.textContent);
              toast('已复制');
            } catch {
              toast('复制失败，请手动选中复制');
            }
          },
        },
      }),
      el('button', { type: 'button', className: 'primary', text: '我已记下，关闭', on: { click: close } })));
  // 按 Esc 不关，避免还没记下就消失
  d.oncancel = (e) => e.preventDefault();
}

// ---------- 页面 ----------

// 这几列内容短，不换行
const nowrapColumns = new Set(['编号', '手机号', '注册时间', '最近登录', '时间', '操作']);

function table(headers, rows) {
  return el('div', { className: 'card table' }, el('table', {},
    el('thead', {}, el('tr', {}, ...headers.map((h) => el('th', { scope: 'col', text: h })))),
    el('tbody', {}, ...rows.map((cells) => el('tr', {}, ...cells.map((c, i) => {
      const td = el('td', { 'data-label': headers[i], className: nowrapColumns.has(headers[i]) ? 'nowrap' : '' });
      td.append(c instanceof Node ? c : el('span', { text: String(c) }));
      return td;
    }))))));
}

const tag = (kind, text) => el('span', { className: 'tag ' + kind, text });

function userTags(u) {
  return el('span', {},
    u.banned ? tag('bad', '已封禁') : tag('ok', '正常'),
    u.must_change_password ? tag('warn', '待改密码') : null,
    u.has_password ? null : tag('warn', '没有密码'));
}

async function overviewPage() {
  const o = await api('overview');
  const stat = (name, n) => el('div', { className: 'card' }, el('dt', { text: name }), el('dd', { text: n.toLocaleString('zh-CN') }));
  return [
    el('h1', { text: '概况' }),
    el('dl', { className: 'stats' },
      stat('总用户', o.total_users), stat('当前在线', o.online_users), stat('今天的消息', o.messages_today), stat('今天的通话', o.calls_today)),
    el('p', { className: 'muted', text: `今天从 ${time(o.day_start)} 算起。已被删除的消息不计入。` }),
  ];
}

async function usersPage(params) {
  const q = params.get('q') || '';
  const input = el('input', { type: 'search', value: q, placeholder: '用户名，或带国家码的手机号', maxLength: 50, 'aria-label': '用户名或手机号', autocomplete: 'off' });
  const form = el('form', {
    className: 'search', on: {
      submit: (e) => {
        e.preventDefault();
        const next = '#users?q=' + encodeURIComponent(input.value.trim());
        if (location.hash === next) route(); else location.hash = next;
      },
    },
  }, input, el('button', { type: 'submit', className: 'primary', text: '查找' }));
  const nodes = [el('h1', { text: '用户' }), form];
  if (!q) return [...nodes, el('p', { className: 'muted', text: '输入开头几个字就能查到。' })];

  const { users, has_more: hasMore } = await api('users?q=' + encodeURIComponent(q));
  if (!users.length) return [...nodes, el('p', { className: 'muted', text: '没有找到。手机号要带国家码，例如 65 开头。' })];
  nodes.push(table(['编号', '用户名', '手机号', '注册时间', '最近登录', '设备', '状态'], users.map((u) => [
    u.id, el('a', { href: '#user/' + u.id, text: u.username }), u.phone, time(u.created_at), time(u.last_login_at), u.device_count, userTags(u),
  ])));
  if (hasMore) nodes.push(el('p', { className: 'muted', text: '只显示前 50 个，请输入得更具体一些。' }));
  return nodes;
}

async function userPage(id) {
  const u = await api('users/' + encodeURIComponent(id));
  const facts = [
    ['编号', u.id], ['用户名', u.username], ['手机号', u.phone], ['状态', userTags(u)],
    ['注册时间', time(u.created_at)], ['最近登录', time(u.last_login_at)], ['设备数', u.device_count],
    ['密码', u.has_password ? '已设置，' + time(u.password_set_at) : '没有设置'],
  ];
  if (u.banned) facts.push(['封禁时间', time(u.banned_at)]);
  if (u.must_change_password) facts.push(['一次性密码', time(u.temp_password_expires_at) + ' 过期']);

  const ban = u.banned
    ? el('button', {
      type: 'button', text: '解封', on: {
        click: () => confirmDialog({
          title: `解封 ${u.username}？`, text: '解封后对方可以重新登录。', action: '解封', needPassword: true,
          run: async (password) => { await api(`users/${u.id}/unban`, { confirm: true, admin_password: password }); toast('已解封'); route(); },
        }),
      },
    })
    : el('button', {
      type: 'button', className: 'danger', text: '封禁', on: {
        click: () => confirmDialog({
          title: `封禁 ${u.username}？`, text: '所有设备会立即退出登录，解封前无法再登录。', action: '封禁', danger: true, needPassword: true,
          run: async (password) => {
            await api(`users/${u.id}/ban`, { confirm: true, admin_password: password });
            toast('已封禁');
            route();
          },
        }),
      },
    });
  const reset = el('button', {
    type: 'button', text: '重置密码', on: {
      click: () => confirmDialog({
        title: `重置 ${u.username} 的密码？`, text: '原密码立即失效，所有设备退出登录。新的一次性密码只显示一次，72 小时内有效。',
        action: '重置密码', danger: true, needPassword: true,
        run: async (password) => {
          showTempPassword(u.username, await api(`users/${u.id}/reset-password`, { confirm: true, admin_password: password }));
          return true;
        },
      }),
    },
  });
  return [
    el('a', { className: 'back', href: lastSearch, text: '返回用户列表' }),
    el('h1', { text: u.username }),
    el('div', { className: 'card' },
      el('dl', { className: 'facts' }, ...facts.flatMap(([k, v]) => [el('dt', { text: k }), v instanceof Node ? el('dd', {}, v) : el('dd', { text: String(v) })])),
      el('div', { className: 'actions' }, reset, ban)),
  ];
}

const platforms = [['ios', 'iPhone'], ['android', '安卓'], ['macos', 'Mac']];
const upgradeNames = {
  ...Object.fromEntries(platforms.flatMap(([key, name]) => [[`min_${key}_version`, name + '最低版本'], [`released_${key}_version`, name + '已发布版本']])),
  app_store_url: 'iPhone 下载链接', play_store_url: '安卓下载链接', message: '提示文字',
};

// 与服务端的 compareVersion 相同：空串和格式不对的最小，没写构建号按 0 算。这里只决定界面怎么提示，最终以服务端为准
function compareVersion(a, b) {
  const parts = (v) => (/^\d{1,5}\.\d{1,5}\.\d{1,5}(\+\d{1,9})?$/.test(v) ? [...v.split(/[.+]/).map(Number), 0].slice(0, 4) : [-1]);
  const [x, y] = [parts(a), parts(b)];
  for (let i = 0; i < Math.max(x.length, y.length); i++) if ((x[i] ?? -1) !== (y[i] ?? -1)) return (x[i] ?? -1) - (y[i] ?? -1);
  return 0;
}

function releasedWarning(body) {
  for (const [key, name] of platforms) {
    const [lowest, released] = [body[`min_${key}_version`], body[`released_${key}_version`]];
    if (lowest && !released) return `没有填${name}已发布版本，无法核对最低版本是否过高。`;
    if (lowest && compareVersion(lowest, released) > 0) return `${name}最低版本 ${lowest} 高于已发布版本 ${released}，用户会没有版本可升级。`;
  }
  return '';
}

async function upgradePage() {
  const s = await api('upgrade');
  const inputs = Object.fromEntries(Object.keys(upgradeNames).map((key) => [key, key === 'message'
    ? el('textarea', { id: key, value: s[key], maxLength: 500 })
    : el('input', { id: key, value: s[key], type: 'text', autocomplete: 'off', spellcheck: false, placeholder: key.endsWith('url') ? 'https://' : '例如 1.10.0+20' })]));
  const force = el('input', { type: 'checkbox', checked: s.force });
  const field = (key) => el('div', {}, el('label', { htmlFor: key, text: upgradeNames[key] }), inputs[key]);
  const save = el('button', { type: 'submit', className: 'primary', text: '保存' });
  const form = el('form', {
    className: 'card', on: {
      submit: (e) => {
        e.preventDefault();
        const body = { force: force.checked, confirm: true };
        for (const key of Object.keys(upgradeNames)) body[key] = inputs[key].value.trim();
        const stricter = (body.force && !s.force) || platforms.some(([key]) => compareVersion(body[`min_${key}_version`], s[`min_${key}_version`]) > 0);
        const warning = stricter ? releasedWarning(body) : '';
        confirmDialog({
          title: '保存升级设置？',
          text: body.force ? '保存后立即生效。低于最低版本的用户必须升级才能继续使用。' : '保存后立即生效。',
          action: '保存', needPassword: stricter, warning,
          run: async (password) => {
            await api('upgrade', { ...body, admin_password: password, confirm_above_released: warning !== '' });
            toast('已保存');
            route();
          },
        });
      },
    },
  },
  el('label', { className: 'check' }, force, el('span', { text: '强制升级' })),
  el('p', { className: 'muted', text: '打开后，低于最低版本的用户必须升级才能使用。最低版本留空表示不检查。已发布版本只用来核对，不会发给用户。' }),
  el('div', { className: 'grid' }, ...platforms.flatMap(([key]) => [field(`min_${key}_version`), field(`released_${key}_version`)])),
  el('fieldset', {}, el('legend', { text: '旧版专用' }),
    el('p', { className: 'muted', text: '只对 1.9.0 及更早的版本有效，新版不使用这几项。' }),
    el('div', { className: 'grid' }, field('app_store_url'), field('play_store_url')), field('message')),
  el('div', { className: 'actions' }, save));
  return [
    el('h1', { text: '版本升级' }),
    s.from_db ? null : el('p', { className: 'muted', text: '还没有在这里保存过，下面是服务器配置文件里的值。' }),
    form,
  ];
}

const actionNames = {
  login_success: '登录成功', login_failed: '登录失败', logout: '退出登录', logout_all: '退出所有会话', confirm_failed: '操作时密码错误',
  ban_user: '封禁用户', unban_user: '解封用户', reset_password: '重置密码', update_upgrade: '修改升级设置',
};
const fieldNames = {
  force: '强制升级', ...upgradeNames, banned: '封禁', has_password: '有密码',
  must_change_password: '需要改密码', temp_password_expires_at: '一次性密码过期时间', reason: '原因', revoke_others: '退出旧会话',
};
const reasonNames = { wrong_password: '密码错误', locked: '错误次数过多，已锁定', rate_limited: '过于频繁' };

function showValue(key, v) {
  if (typeof v === 'boolean') return v ? '是' : '否';
  if (key === 'temp_password_expires_at') return time(v);
  if (key === 'reason') return reasonNames[v] || v;
  return v === '' || v == null ? '空' : String(v);
}

function changes(log) {
  let before, after;
  try {
    before = log.before ? JSON.parse(log.before) : null;
    after = log.after ? JSON.parse(log.after) : {};
  } catch {
    return log.before + ' ' + log.after;
  }
  const box = el('div');
  for (const key of Object.keys(after)) {
    if (before && before[key] === after[key]) continue;
    const name = fieldNames[key] || key;
    const now = showValue(key, after[key]);
    box.append(el('div', { text: before && key in before ? `${name}：${showValue(key, before[key])} → ${now}` : `${name}：${now}` }));
  }
  return box.childNodes.length ? box : (before ? '没有变化' : '');
}

const targetText = (t) => t.replace(/^user:(\d+) ?/, '用户 $1 ').replace(/^upgrade$/, '升级设置').trim();

async function auditPage() {
  const headers = ['时间', '操作', '对象', '改动', '来源 IP'];
  const box = el('div');
  const error = el('p', { className: 'error', role: 'alert' });
  let last = 0;
  const load = async () => {
    const { logs, has_more: hasMore } = await api('audit' + (last ? '?before_id=' + last : ''));
    if (logs.length) {
      last = logs[logs.length - 1].id;
      const t = table(headers, logs.map((l) => [time(l.created_at), actionNames[l.action] || l.action, targetText(l.target), changes(l), l.ip]));
      const body = box.querySelector('tbody');
      if (body) body.append(...t.querySelectorAll('tbody tr')); else box.append(t);
    }
    more.hidden = !hasMore;
  };
  const more = el('button', { type: 'button', className: 'more', text: '显示更早的记录', on: { click: () => submit(more, error, load) } });
  await load();
  return [el('h1', { text: '操作记录' }), box, error, more];
}

// ---------- 路由 ----------

let lastSearch = '#users';
let routeSeq = 0;

async function route() {
  const seq = ++routeSeq;
  const [path, query = ''] = location.hash.slice(1).split('?');
  const [name, id] = path.split('/');
  const pages = { overview: overviewPage, users: usersPage, user: userPage, upgrade: upgradePage, audit: auditPage };
  const page = Object.hasOwn(pages, name) ? name : 'overview';
  if (page === 'users') lastSearch = location.hash;
  let nodes;
  try {
    nodes = await pages[page](page === 'user' ? id : new URLSearchParams(query));
  } catch (e) {
    if (!(e instanceof ApiError)) console.error(e);
    if (!$('login').hidden && $('app').hidden && e.message === '登录已过期') return;
    nodes = [el('p', { className: 'error', role: 'alert', text: e instanceof ApiError ? e.message : '页面出错，请刷新后重试' }),
      el('button', { type: 'button', text: '重试', on: { click: route } })];
  }
  if (seq !== routeSeq) return;
  for (const a of document.querySelectorAll('nav a')) {
    if (a.hash === '#' + (page === 'user' ? 'users' : page)) a.setAttribute('aria-current', 'page');
    else a.removeAttribute('aria-current');
  }
  view.replaceChildren(...nodes.filter(Boolean));
  $('login').hidden = true;
  $('app').hidden = false;
}

window.addEventListener('hashchange', () => { scrollTo(0, 0); route(); });
route();
