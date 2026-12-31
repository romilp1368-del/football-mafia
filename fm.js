/* Football Mafia — connects the board to its Supabase database, with name + PIN sign-in.
   The board was first built inside Claude, so this file gives it the same small interface it had there
   (window.claude.use('user' | 'db' | 'assets')), backed by the database's fm_* functions. */
(function () {
  'use strict';

  // Always use the secure address: the app can only be installed from https, and it keeps the PIN screen safe.
  if (location.protocol === 'http:' && /(^|\.)sharpesyn\.com$/i.test(location.hostname)) {
    try { location.replace('https://' + location.host + location.pathname + location.search + location.hash); } catch (e) {}
  }

  var CFG = window.FM_CONFIG || {};
  var REST = String(CFG.url || '').replace(/\/+$/, '') + '/rest/v1';
  var KEY = String(CFG.key || '');
  var TK = 'fm-token', MEK = 'fm-me';
  var LS = {
    get: function (k) { try { return localStorage.getItem(k); } catch (e) { return null; } },
    set: function (k, v) { try { localStorage.setItem(k, v); } catch (e) {} },
    del: function (k) { try { localStorage.removeItem(k); } catch (e) {} }
  };
  // The sign-in is kept on this device and stays through reloads and new tabs; the PIN is asked again only after
  // 30 minutes with no activity (taps, keys, scrolling) on any of the site's pages.
  var SS = {
    get: function (k) { try { return sessionStorage.getItem(k); } catch (e) { return null; } },
    set: function (k, v) { try { sessionStorage.setItem(k, v); } catch (e) {} },
    del: function (k) { try { sessionStorage.removeItem(k); } catch (e) {} }
  };
  var IDLE = 30 * 60 * 1000, LAST = 'fm-last';
  var fresh = function () { var t = Number(LS.get(LAST)) || 0; return Date.now() - t < IDLE; };
  (function () { // move a sign-in from this tab's storage (older versions) to the device, if it's still recent
    var t = SS.get(TK), m = SS.get(MEK);
    if (t && m && !LS.get(TK)) { LS.set(TK, t); LS.set(MEK, m); LS.set(LAST, String(Date.now())); }
    SS.del(TK); SS.del(MEK);
  })();
  var staleTok = null;
  if (LS.get(TK) && !fresh()) { staleTok = LS.get(TK); LS.del(TK); LS.del(MEK); }

  /* Open the side of the app (Football Mafia or Sharpe Money) the person used last. Only on a fresh open:
     going back, reloading, or arriving from Sharpe Money keeps them on the board. */
  if ((window.FM_PAGE || 'board') === 'board') {
    try {
      var nav0 = performance.getEntriesByType ? performance.getEntriesByType('navigation')[0] : null;
      var me0 = JSON.parse(LS.get(MEK) || 'null');
      var app0 = LS.get('fm-app');
      if (((app0 === 'sharpe' && me0 && me0.s) || ((app0 === 'casino' || app0 === 'wealth') && me0)) && LS.get(TK) && (!nav0 || nav0.type === 'navigate') &&
          !/(sharpe|casino|wealth)\.html/.test(document.referrer || '') && !/[?&]board(=|&|$)/.test(location.search)) {
        location.replace(app0 + '.html');
      }
    } catch (e) {}
  }
  document.addEventListener('click', function (e) {
    var a = e.target && e.target.closest ? e.target.closest('a[data-app]') : null;
    if (!a) return;
    LS.set('fm-app', a.getAttribute('data-app'));
    if (a.getAttribute('aria-current') === 'page') e.preventDefault();
  }, true);
  // light or dark mode, remembered on this device; every page follows it
  try { var th = LS.get('fm-theme'); if (LS.get('fm-theme-v2') !== '1') { th = 'dark'; LS.set('fm-theme', 'dark'); LS.set('fm-theme-v2', '1'); } document.documentElement.setAttribute('data-theme', th === 'light' ? 'light' : 'dark'); } catch (e) {}
  /* the light / dark switch in every page's header (Sharpe Money keeps its own button); remembered on this device.
     Light is cream and espresso with gold, dark is navy with brass. Pages that draw charts listen for 'fm-theme'. */
  var TH_SUN = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
  var TH_MOON = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round" aria-hidden="true"><path d="M20 14.5A8 8 0 1 1 9.5 4a6.5 6.5 0 0 0 10.5 10.5z"/></svg>';
  function curTheme() { return document.documentElement.getAttribute('data-theme') === 'light' ? 'light' : 'dark'; }
  function themeLabel() { return curTheme() === 'light' ? 'Switch to dark mode' : 'Switch to light mode'; }
  function themeBtn() {
    return '<button type="button" class="fm-theme" data-fm-theme aria-label="' + themeLabel() + '" title="' + themeLabel() + '">' + (curTheme() === 'light' ? TH_MOON : TH_SUN) + '</button>';
  }
  function themeColor() {
    var m = document.querySelector('meta[name="theme-color"]'); if (!m) return;
    if (!m.getAttribute('data-dark')) m.setAttribute('data-dark', m.getAttribute('content') || '#0b1628');
    m.setAttribute('content', curTheme() === 'light' ? '#2a2018' : m.getAttribute('data-dark'));
  }
  function setTheme(t) {
    document.documentElement.setAttribute('data-theme', t === 'light' ? 'light' : 'dark');
    LS.set('fm-theme', curTheme()); LS.set('fm-theme-v2', '1');
    document.querySelectorAll('[data-fm-theme]').forEach(function (b) {
      b.innerHTML = curTheme() === 'light' ? TH_MOON : TH_SUN; b.setAttribute('aria-label', themeLabel()); b.setAttribute('title', themeLabel());
    });
    themeColor();
    try { window.dispatchEvent(new CustomEvent('fm-theme', { detail: curTheme() })); } catch (e) {}
  }
  document.addEventListener('click', function (e) {
    var b = e.target && e.target.closest ? e.target.closest('[data-fm-theme]') : null;
    if (b) setTheme(curTheme() === 'light' ? 'dark' : 'light');
  });
  window.addEventListener('storage', function (e) { if (e.key === 'fm-theme' && e.newValue && e.newValue !== curTheme()) setTheme(e.newValue); });
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', themeColor); else themeColor();
  var sleep = function (ms) { return new Promise(function (r) { setTimeout(r, ms); }); };
  var clone = function (o) { return o == null ? o : JSON.parse(JSON.stringify(o)); };
  var $ = function (id) { return document.getElementById(id); };
  var esc = function (s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  };

  /* ---------- talking to the database ---------- */
  async function rpc(fn, args, tries) {
    var headers = { 'Content-Type': 'application/json', 'apikey': KEY };
    if (KEY && KEY.indexOf('sb_') !== 0) headers.Authorization = 'Bearer ' + KEY;
    var n = tries == null ? 2 : tries, last = null;
    for (var i = 0; i <= n; i++) {
      try {
        var res = await fetch(REST + '/rpc/' + fn, { method: 'POST', headers: headers, body: JSON.stringify(args || {}), cache: 'no-store' });
        var txt = await res.text(), j = null;
        try { j = txt ? JSON.parse(txt) : null; } catch (e) { j = null; }
        if (!res.ok) { var he = new Error((j && j.message) || ('HTTP ' + res.status)); he.status = res.status; throw he; }
        return j;
      } catch (e) {
        last = e;
        if (e.status && e.status < 500) break;
        if (i < n) await sleep(500 * (i + 1));
      }
    }
    throw last;
  }

  /* ---------- session ---------- */
  var S = null;               // {token, uid, member, role, name}
  var loginDone;
  var loginP = new Promise(function (r) { loginDone = r; });

  function saveSession(tok, me) {
    S = { token: tok, uid: me.u, member: me.m, role: me.r, name: me.n, sharpe: !!me.s };
    LS.set(TK, tok);
    LS.set(MEK, JSON.stringify(me));
    touch(true);
  }
  var lastTouch = 0;
  function touch(force) {
    var n = Date.now();
    if (!force && n - lastTouch < 10000) return;
    lastTouch = n; LS.set(LAST, String(n));
  }
  ['pointerdown', 'keydown', 'wheel', 'touchstart', 'scroll'].forEach(function (ev) {
    window.addEventListener(ev, function () { if (S) touch(); }, { passive: true, capture: true });
  });
  // 30 minutes without activity anywhere on the site: sign out and ask for the PIN again
  function idleCheck() { if (S && !fresh()) logout(); }
  setInterval(idleCheck, 30000);
  document.addEventListener('visibilitychange', function () { if (!document.hidden) idleCheck(); });
  window.addEventListener('storage', function (e) { if (e.key === TK && !e.newValue && S) location.reload(); }); // signed out in another tab
  function lost() {
    LS.del(TK); LS.del(MEK); S = null;
    clearTimeout(timer);
    location.reload();
  }
  async function logout() {
    var t = S && S.token;
    try { if (t) await rpc('fm_logout', { p_token: t }, 0); } catch (e) {}
    lost();
  }
  function checkMe(me) {
    if (!S || !me || !me.m) return;
    var roleChanged = me.r !== S.role || me.m !== S.member;
    if (me.n !== S.name || roleChanged || !!me.s !== S.sharpe) {
      LS.set(MEK, JSON.stringify(me));
      S.name = me.n;
      S.sharpe = !!me.s;
      paintAccount();
      paintSharpe();
    }
    if (roleChanged) location.reload();
  }

  /* ---------- the document store the board reads and writes ---------- */
  var cache = new Map();      // path -> {d: data, v: version}
  var seq = 0, synced = false, timer = null, pulling = false, fails = 0;
  var docSubs = new Map(), colSubs = new Map();
  var syncDone;
  var syncP = new Promise(function (r) { syncDone = r; });

  var idOf = function (p) { return p.slice(p.indexOf('/') + 1); };
  var collOf = function (p) { return p.slice(0, p.indexOf('/')); };

  function docSnap(path) {
    var e = cache.get(path);
    return {
      id: idOf(path), ref: { id: idOf(path), path: path }, exists: !!e,
      data: function () { return e ? clone(e.d) : undefined; },
      get: function (f) { return e && e.d ? clone(e.d[f]) : undefined; },
      metadata: { fromCache: false, hasPendingWrites: false }
    };
  }
  function colSnap(coll) {
    var keys = [];
    cache.forEach(function (_, p) { if (collOf(p) === coll) keys.push(p); });
    keys.sort();
    var docs = keys.map(docSnap);
    return { docs: docs, size: docs.length, empty: !docs.length, metadata: { fromCache: false, hasPendingWrites: false },
             forEach: function (f) { docs.forEach(f); } };
  }
  function call(cb, snap) { try { cb(snap); } catch (e) { setTimeout(function () { throw e; }); } }
  function notify(paths) {
    var colls = new Set();
    paths.forEach(function (p) {
      colls.add(collOf(p));
      var subs = docSubs.get(p);
      if (subs) subs.forEach(function (s) { call(s.cb, docSnap(p)); });
    });
    colls.forEach(function (c) {
      var subs = colSubs.get(c);
      if (subs) subs.forEach(function (s) { call(s.cb, colSnap(c)); });
    });
  }
  function notifyAll() {
    docSubs.forEach(function (subs, p) { subs.forEach(function (s) { call(s.cb, docSnap(p)); }); });
    colSubs.forEach(function (subs, c) { subs.forEach(function (s) { call(s.cb, colSnap(c)); }); });
  }
  function apply(list, full) {
    if (full) {
      var seen = new Set();
      list.forEach(function (d) { seen.add(d.p); cache.set(d.p, { d: d.d, v: d.v }); });
      Array.from(cache.keys()).forEach(function (p) { if (!seen.has(p)) cache.delete(p); });
      notifyAll();
      return;
    }
    var changed = new Set();
    list.forEach(function (d) {
      var e = cache.get(d.p);
      if (d.x) { if (e && d.v >= e.v) { cache.delete(d.p); changed.add(d.p); } }
      else if (!e || d.v > e.v) { cache.set(d.p, { d: d.d, v: d.v }); changed.add(d.p); }
    });
    if (changed.size) notify(changed);
  }

  function schedule(ms) {
    clearTimeout(timer);
    if (!S) return;
    var wait = ms != null ? ms : (document.visibilityState === 'visible' ? 3000 : 30000);
    timer = setTimeout(pull, wait);
  }
  async function pull() {
    if (pulling || !S) return;
    pulling = true;
    try {
      var r = await rpc('fm_pull', { p_token: S.token, p_since: seq }, 0);
      if (r && r.error === 'session') { lost(); return; }
      if (!r || r.error) throw new Error((r && r.error) || 'pull');
      if (r.me) checkMe(r.me);
      apply(r.docs || [], !!r.full);
      seq = Number(r.seq) || 0;
      fails = 0; setOnline(true);
      if (!synced) { synced = true; syncDone(); }
    } catch (e) {
      fails++;
      if (fails >= 2) setOnline(false);
    } finally {
      pulling = false;
      schedule(fails ? Math.min(30000, 1500 * fails) : null);
    }
  }
  document.addEventListener('visibilitychange', function () { if (document.visibilityState === 'visible' && S && !pulling) schedule(0); });
  window.addEventListener('online', function () { if (S) schedule(0); });
  window.addEventListener('focus', function () { if (S && !pulling) schedule(0); });

  async function write(ops) {
    await loginP;
    if (!S) throw Object.assign(new Error('Signed out'), { code: 'unauthenticated' });
    var r;
    try { r = await rpc('fm_write', { p_token: S.token, p_ops: clone(ops) }, 1); }
    catch (e) { throw Object.assign(new Error('Couldn’t reach the pool. Check your connection and try again.'), { code: 'unavailable' }); }
    if (r && r.error) {
      if (r.error === 'session') lost();
      var code = r.error === 'denied' ? 'permission-denied' : r.error === 'not_found' ? 'not-found' : r.error;
      throw Object.assign(new Error(code), { code: code });
    }
    apply((r && r.docs) || [], false);
    schedule(900);
  }

  function subscribe(map, key, cb, err) {
    var s = { cb: cb, err: err };
    if (!map.has(key)) map.set(key, new Set());
    map.get(key).add(s);
    if (synced) setTimeout(function () { if (map.get(key) && map.get(key).has(s)) call(cb, map === docSubs ? docSnap(key) : colSnap(key)); }, 0);
    return function () { var m = map.get(key); if (m) m.delete(s); };
  }
  var autoId = function () { return Math.random().toString(36).slice(2, 10) + Date.now().toString(36); };
  function docRef(path) {
    if (!/^[A-Za-z0-9_-]+\/[A-Za-z0-9_.-]+$/.test(path)) throw new Error('Bad document path: ' + path);
    return {
      id: idOf(path), path: path,
      get: async function () { await syncP; return docSnap(path); },
      onSnapshot: function (cb, err) { return subscribe(docSubs, path, cb, err); },
      set: function (data, opts) {
        if (opts && opts.merge) {
          var cur = cache.get(path);
          return write([{ op: cur ? 'update' : 'set', path: path, data: data }]);
        }
        return write([{ op: 'set', path: path, data: data }]);
      },
      update: function (data) { return write([{ op: 'update', path: path, data: data }]); },
      delete: function () { return write([{ op: 'delete', path: path }]); }
    };
  }
  function colRef(coll) {
    return {
      id: coll, path: coll,
      doc: function (id) { return docRef(coll + '/' + (id || autoId())); },
      get: async function () { await syncP; return colSnap(coll); },
      onSnapshot: function (cb, err) { return subscribe(colSubs, coll, cb, err); }
    };
  }
  var dbNS = Object.freeze({
    doc: docRef,
    collection: colRef,
    batch: function () {
      var ops = [];
      return {
        set: function (ref, data) { ops.push({ op: 'set', path: ref.path, data: data }); return this; },
        update: function (ref, data) { ops.push({ op: 'update', path: ref.path, data: data }); return this; },
        delete: function (ref) { ops.push({ op: 'delete', path: ref.path }); return this; },
        commit: function () { return ops.length ? write(ops) : Promise.resolve(); }
      };
    }
  });

  var userNS = Object.freeze({
    id: async function () { return S ? S.uid : ''; },
    canEdit: async function () { return !!S && (S.role === 'owner' || S.role === 'editor'); },
    isOwner: async function () { return !!S && S.role === 'owner'; },
    can: async function () { return !!S; },
    profiles: async function () { return {}; }
  });

  /* ---------- proof screenshots ---------- */
  function blobToB64(blob) {
    return new Promise(function (res, rej) {
      var fr = new FileReader();
      fr.onload = function () { var s = String(fr.result || ''); res(s.slice(s.indexOf(',') + 1)); };
      fr.onerror = function () { rej(fr.error); };
      fr.readAsDataURL(blob);
    });
  }
  async function shrink(file) {
    var ok = /^image\/(png|jpeg|webp|gif)$/.test(file.type || '');
    if (ok && file.size <= 700 * 1024) return { blob: file, mime: file.type };
    try {
      var bmp = await createImageBitmap(file);
      var k = Math.min(1, 1800 / Math.max(bmp.width, bmp.height));
      var c = document.createElement('canvas');
      c.width = Math.max(1, Math.round(bmp.width * k)); c.height = Math.max(1, Math.round(bmp.height * k));
      c.getContext('2d').drawImage(bmp, 0, 0, c.width, c.height);
      var out = await new Promise(function (r) { c.toBlob(r, 'image/jpeg', 0.86); });
      if (out) return { blob: out, mime: 'image/jpeg' };
    } catch (e) {}
    if (ok) return { blob: file, mime: file.type };
    throw Object.assign(new Error('Use a PNG or JPEG screenshot.'), { code: 'unsupported_type' });
  }
  var assetsNS = Object.freeze({
    upload: async function (file) {
      var sh = await shrink(file);
      var b64 = await blobToB64(sh.blob);
      var r = await rpc('fm_asset_put', { p_token: S.token, p_mime: sh.mime, p_b64: b64 }, 0);
      if (!r || r.error) {
        if (r && r.error === 'session') lost();
        throw Object.assign(new Error((r && r.message) || 'Upload failed'), { code: (r && r.error) || 'failed' });
      }
      return { id: r.id };
    },
    delete: async function (id) { await rpc('fm_asset_del', { p_token: S.token, p_id: id }, 0); }
  });
  var assetUrls = new Map();
  function assetUrl(id) {
    if (assetUrls.has(id)) return assetUrls.get(id);
    var p = (async function () {
      await loginP;
      var r = await rpc('fm_asset_get', { p_token: S.token, p_id: id });
      if (!r || r.error) throw new Error('missing');
      var bin = atob(r.b64), u8 = new Uint8Array(bin.length);
      for (var i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i);
      return URL.createObjectURL(new Blob([u8], { type: r.mime }));
    })();
    assetUrls.set(id, p);
    p.catch(function () { assetUrls.delete(id); });
    return p;
  }
  function hydrate(root) {
    if (!root) return;
    root.querySelectorAll('[data-fmasset]').forEach(function (el) {
      var id = el.getAttribute('data-fmasset');
      assetUrl(id).then(function (u) {
        if (el.tagName === 'IMG') el.src = u; else el.href = u;
      }).catch(function () {
        if (el.tagName === 'IMG') { el.alt = 'Couldn’t load this picture'; el.classList.add('fm-noimg'); }
      });
    });
  }

  /* ---------- what the board's code asks for ---------- */
  var ready = {};
  window.claude = Object.freeze({
    use: function (name) {
      if (!ready[name]) {
        ready[name] = (async function () {
          if (name === 'user') { await loginP; return userNS; }
          if (name === 'db') { await loginP; return dbNS; }
          if (name === 'assets') { await loginP; return S && (S.role === 'owner' || S.role === 'editor') ? assetsNS : null; }
          return null;
        })();
      }
      return ready[name];
    }
  });

  /* ---------- sign-in screen ---------- */
  var roster = null, pick = null, mode = 'enter', digits = '', first = '', busyGate = false;

  var SHIELD = '<svg viewBox="0 0 100 122" role="img" aria-label="Sharpe Syndicate"><defs><linearGradient id="ssg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#e8cd85"/><stop offset="1" stop-color="#c9a54c"/></linearGradient><linearGradient id="ssn" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#16305a"/><stop offset="1" stop-color="#091528"/></linearGradient></defs><path d="M8,12 Q8,6 14,6 H86 Q92,6 92,12 V58 C92,88.0 72.0,106 50,116.0 C28.0,106 8,88.0 8,58 Z" fill="url(#ssn)" stroke="url(#ssg)" stroke-width="3"/><path d="M13,17 Q13,11 19,11 H81 Q87,11 87,17 V58 C87,86.0 69.0,101 50,109.25 C31.0,101 13,86.0 13,58 Z" fill="none" stroke="#c9a54c" stroke-opacity=".55" stroke-width="1"/><path d="M40.063 84.67699999999999Q36.363 84.67699999999999 32.996 83.64099999999999Q29.629 82.60499999999999 26.669 80.829L27.261000000000003 69.359H28.815L33.255 82.60499999999999L29.851 80.38499999999999L29.629 79.423Q31.479 80.681 33.033 81.42099999999999Q34.587 82.161 36.178 82.457Q37.769 82.753 39.693 82.753Q42.209 82.753 44.355000000000004 81.68Q46.501000000000005 80.607 47.759 78.535Q49.016999999999996 76.463 49.016999999999996 73.577Q49.016999999999996 70.987 47.833 69.211Q46.649 67.435 44.688 66.029Q42.727000000000004 64.62299999999999 40.433 63.51299999999999L38.287 62.32899999999999Q35.549 60.849 33.033 59.036Q30.517000000000003 57.223 28.926000000000002 54.485Q27.335 51.747 27.335 47.677Q27.335 43.681 29.222 40.498999999999995Q31.109 37.317 34.735 35.504Q38.361000000000004 33.690999999999995 43.541 33.690999999999995Q47.093 33.690999999999995 50.016000000000005 34.69Q52.939 35.689 55.010999999999996 37.242999999999995L54.715 48.269H53.087L48.425 35.541L52.272999999999996 37.021L52.421 39.019Q50.275 37.169 48.314 36.391999999999996Q46.353 35.614999999999995 43.911 35.614999999999995Q41.394999999999996 35.614999999999995 39.397 36.614Q37.399 37.613 36.215 39.537Q35.031 41.461 35.031 44.125Q35.031 46.641 36.251999999999995 48.45399999999999Q37.473 50.266999999999996 39.471000000000004 51.599Q41.469 52.931 43.763000000000005 54.18899999999999L45.909 55.29899999999999Q48.795 56.852999999999994 51.348 58.666Q53.900999999999996 60.479 55.566 63.142999999999994Q57.231 65.80699999999999 57.231 70.02499999999999Q57.231 74.169 55.455 77.499Q53.679 80.829 49.905 82.75299999999999Q46.131 84.67699999999999 40.063 84.67699999999999Z" fill="url(#ssg)"/><path d="M58.791000000000004 50.887V49.057Q59.721000000000004 48.037 60.651 47.016999999999996Q61.581 45.997 62.481 45.007Q63.831 43.537 64.80600000000001 42.157Q65.781 40.777 66.33600000000001 39.427Q66.891 38.077 66.891 36.727000000000004Q66.891 34.447 66.021 33.367000000000004Q65.151 32.287000000000006 63.801 32.287000000000006Q63.141 32.287000000000006 62.510999999999996 32.407000000000004Q61.881 32.527 61.101 32.977000000000004L62.691 31.987000000000002L62.121 34.897Q61.971000000000004 35.767 61.716 36.277Q61.461 36.787 61.101 36.982Q60.741 37.177 60.261 37.177Q59.781 37.177 59.361000000000004 36.891999999999996Q58.941 36.607 58.731 35.977000000000004Q58.881 34.507000000000005 59.706 33.532000000000004Q60.531 32.557 61.851 32.032000000000004Q63.171 31.507 64.761 31.507Q67.041 31.507 68.39099999999999 32.212Q69.741 32.917 70.326 34.102000000000004Q70.911 35.287 70.911 36.757000000000005Q70.911 38.377 70.101 39.727000000000004Q69.291 41.077 67.71600000000001 42.472Q66.141 43.867000000000004 63.831 45.607Q63.201 46.087 62.586 46.567Q61.971000000000004 47.047 61.341 47.512Q60.711 47.977000000000004 60.081 48.487L60.951 47.167V47.527H71.331V50.887Z" fill="url(#ssg)"/></svg>';
  function brand() { return '<span class="fm-brand"><span class="fm-mark" aria-hidden="true">' + SHIELD + '</span><span class="fm-word">Sharpe Syndicate</span></span>'; }
  var initials = function (n) { var w = String(n || '?').trim().split(/\s+/); return ((w[0] || '?').charAt(0) + (w.length > 1 ? w[w.length - 1].charAt(0) : '')).toUpperCase(); };
  function gateHtml() {
    return '<div class="fmg-wrap">' +
      '<div class="fmg-head"><span class="fmg-mark" aria-hidden="true">' + SHIELD + '</span><div class="fmg-name" id="fmgPool">Sharpe Syndicate</div><div class="fmg-kick">Members only</div>' +
      '<svg class="fmg-art" viewBox="0 0 400 140" aria-hidden="true"><defs><linearGradient id="fmgA" x1="0" x2="0" y1="0" y2="1"><stop offset="0" stop-color="#c9a54c" stop-opacity=".28"/><stop offset="1" stop-color="#c9a54c" stop-opacity="0"/></linearGradient></defs>' +
      '<path d="M0 120 L40 112 L80 116 L120 96 L160 100 L200 78 L240 84 L280 58 L320 64 L360 36 L400 24 L400 140 L0 140Z" fill="url(#fmgA)"/>' +
      '<path d="M0 120 L40 112 L80 116 L120 96 L160 100 L200 78 L240 84 L280 58 L320 64 L360 36 L400 24" fill="none" stroke="#c9a54c" stroke-width="2" stroke-linejoin="round"/>' +
      '<g stroke="rgba(255,255,255,.07)"><path d="M0 35H400M0 70H400M0 105H400"/></g></svg></div>' +
      '<div class="fmg-card">' +
      '<button type="button" class="fmg-back" data-k="back" id="fmgBack" hidden aria-label="Choose another account"><svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 5l-7 7 7 7"/></svg></button>' +
      '<div class="fmg-who" id="fmgWho" hidden></div>' +
      '<h2 id="fmgT">Choose your account</h2>' +
      '<p class="fmg-sub" id="fmgSub" hidden></p>' +
      '<div class="fmg-names" id="fmgNames"><p class="fmg-load">Loading members…</p></div>' +
      '<div class="fmg-pin" id="fmgPin" hidden>' +
      '<div class="fmg-dots" id="fmgDots" aria-hidden="true"><i></i><i></i><i></i><i></i></div>' +
      '<div class="fmg-keys" id="fmgKeys">' +
      [1, 2, 3, 4, 5, 6, 7, 8, 9].map(function (n) { return '<button type="button" data-k="' + n + '">' + n + '</button>'; }).join('') +
      '<span></span><button type="button" data-k="0">0</button>' +
      '<button type="button" class="fmg-alt" data-k="del" aria-label="Delete last digit"><svg viewBox="0 0 24 24" width="24" height="24" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round" aria-hidden="true"><path d="M21 5H9l-6 7 6 7h12z"/><path d="M17 9l-6 6M11 9l6 6"/></svg></button>' +
      '</div></div>' +
      '<p class="fmg-msg" id="fmgMsg" role="alert"></p>' +
      '</div>' +
      '<p class="fmg-foot" id="fmgFoot"></p>' +
      '<div class="fmg-get">' + getAppBtn() + '</div>' +
      '</div>';
  }
  function gateCss() {
    return 'html.fm-locked,html.fm-locked body{overflow:hidden}' +
      '.fmgate{position:fixed;inset:0;z-index:1000;display:flex;align-items:center;justify-content:center;padding:max(24px,env(safe-area-inset-top)) 18px max(24px,env(safe-area-inset-bottom));background:#08121f;color:#eef1f6;overflow:auto;transition:opacity .35s ease;font-family:Inter,system-ui,-apple-system,"Segoe UI",sans-serif}' +
      '.fmgate::before{content:"";position:fixed;inset:0;background:radial-gradient(1000px 600px at 50% -20%,rgba(46,82,138,.55),transparent 62%),radial-gradient(600px 420px at 50% 120%,rgba(201,165,76,.12),transparent 60%),repeating-linear-gradient(135deg,rgba(255,255,255,.018) 0 2px,transparent 2px 9px);pointer-events:none}' +
      '.fmgate.out{opacity:0;pointer-events:none}' +
      '.fmg-wrap{position:relative;width:min(400px,100%);margin:auto;animation:fmgin .5s ease both}@keyframes fmgin{from{opacity:0;transform:translateY(10px)}to{opacity:1;transform:none}}' +
      '.fmg-head{display:flex;flex-direction:column;align-items:center;text-align:center;margin:0 0 22px}' +
      '.fmg-mark svg{width:58px;height:auto;display:block;filter:drop-shadow(0 10px 22px rgba(0,0,0,.5))}' +
      '.fmg-name{font:700 24px/1.1 "Source Serif 4",Georgia,serif;color:#fff;letter-spacing:.01em;margin-top:12px}' +
      '.fmg-kick{font:600 10.5px/1.4 Inter,sans-serif;letter-spacing:.24em;text-transform:uppercase;color:#c9a54c;margin-top:6px}' +
      '.fmg-card{position:relative;background:linear-gradient(180deg,rgba(255,255,255,.065),rgba(255,255,255,.03));border:1px solid rgba(201,165,76,.28);border-radius:22px;padding:26px 20px 22px;box-shadow:0 30px 70px -30px rgba(0,0,0,.85),inset 0 1px 0 rgba(255,255,255,.06);-webkit-backdrop-filter:blur(10px);backdrop-filter:blur(10px)}' +
      '.fmgate #fmgT{font:600 17px/1.3 Inter,system-ui,sans-serif;margin:0 0 18px;color:#dfe6f0;text-align:center;letter-spacing:.01em}' +
      '.fmg-sub:not([hidden]){display:block}.fmg-sub{margin:-12px 0 16px;color:#9fb0c6;font-size:14px;text-align:center}' +
      '.fmg-back{position:absolute;top:14px;left:12px;width:40px;height:40px;border-radius:50%;border:0;background:transparent;color:#9fb0c6;display:grid;place-items:center;cursor:pointer}.fmg-back:hover{background:rgba(255,255,255,.07);color:#fff}' +
      '.fmg-names{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:16px 8px}' +
      '@media (max-width:360px){.fmg-names{grid-template-columns:repeat(3,minmax(0,1fr))}}' +
      '.fmg-names button{border:0;background:transparent;color:#dfe6f0;font:500 13px/1.25 Inter,system-ui,sans-serif;cursor:pointer;padding:4px 0;display:flex;flex-direction:column;align-items:center;gap:8px;-webkit-tap-highlight-color:transparent}' +
      '.fmg-names .fmg-av{width:58px;height:58px;font-size:18px;transition:transform .15s,box-shadow .15s,background .15s}' +
      '.fmg-names button:hover .fmg-av{box-shadow:inset 0 0 0 2px #c9a54c,0 8px 20px -8px rgba(201,165,76,.55)}.fmg-names button:active .fmg-av,.fmg-names button.sel .fmg-av{transform:scale(.94);background:#c9a54c;color:#1a1405}' +
      '.fmg-names button:focus-visible{outline:none}.fmg-names button:focus-visible .fmg-av{box-shadow:inset 0 0 0 2px #fff}' +
      '.fmg-av{flex:none;width:36px;height:36px;border-radius:50%;display:grid;place-items:center;background:radial-gradient(circle at 30% 25%,#1d3a63,#0f213b);color:#e8cd85;font:700 13px/1 Inter,sans-serif;letter-spacing:.04em;box-shadow:inset 0 0 0 1.5px rgba(201,165,76,.75)}' +
      '.fmg-nm{display:flex;flex-direction:column;align-items:center;min-width:0;max-width:100%}.fmg-nm span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:100%}' +
      '.fmg-names button small{font-size:10.5px;font-weight:600;color:#c9a54c;margin-top:2px}' +
      '.fmg-load{grid-column:1/-1;color:#9fb0c6;margin:8px 0;text-align:center}' +
      '.fmg-who{display:flex;justify-content:center;margin:0 0 12px}.fmg-who .fmg-av{width:64px;height:64px;font-size:21px}' +
      '.fmg-pin{text-align:center}' +
      '.fmg-dots{display:flex;justify-content:center;gap:12px;margin:2px 0 22px}' +
      '.fmg-dots i{width:52px;height:60px;border-radius:14px;background:rgba(255,255,255,.05);border:1.5px solid rgba(255,255,255,.14);display:grid;place-items:center;transition:border-color .15s,background .15s,transform .15s}' +
      '.fmg-dots i::after{content:"";width:12px;height:12px;border-radius:50%;background:#c9a54c;transform:scale(0);transition:transform .15s}' +
      '.fmg-dots i.on::after{transform:scale(1)}.fmg-dots i.on{border-color:rgba(201,165,76,.6)}.fmg-dots i.cur{border-color:#c9a54c;box-shadow:0 0 0 4px rgba(201,165,76,.15)}' +
      '.fmg-dots.ok i{border-color:#4fc58b;background:rgba(79,197,139,.12)}.fmg-dots.ok i::after{background:#4fc58b}' +
      '.fmg-dots.shake{animation:fmgshake .4s}.fmg-dots.shake i{border-color:#ff6f66}@keyframes fmgshake{15%,55%{transform:translateX(-9px)}35%,75%{transform:translateX(9px)}}' +
      '.fmg-keys{display:grid;grid-template-columns:repeat(3,1fr);gap:10px 18px;max-width:280px;margin:0 auto}' +
      '.fmg-keys button{height:62px;border-radius:50%;width:62px;justify-self:center;border:1px solid rgba(255,255,255,.1);background:rgba(255,255,255,.05);color:#fff;font:500 25px/1 Inter,system-ui,sans-serif;cursor:pointer;font-variant-numeric:tabular-nums;transition:background .1s,transform .1s;-webkit-tap-highlight-color:transparent}' +
      '.fmg-keys button:active{background:rgba(201,165,76,.3);transform:scale(.95)}.fmg-keys button.fmg-alt{border-color:transparent;background:transparent;color:#9fb0c6;display:grid;place-items:center}' +
      '.fmg-keys button:disabled{opacity:.45}' +
      '.fmg-msg:empty{display:none}.fmg-msg{min-height:20px;margin:16px 0 0;color:#ff9a92;font-weight:600;font-size:14px;text-align:center}.fmg-msg.ok{color:#7fe0aa}' +
      '.fmg-art{display:none}' +
      '@media (min-width:960px){' +
        '.fmg-wrap{width:min(1020px,100%);display:grid;grid-template-columns:minmax(0,1.05fr) minmax(0,1fr);align-items:center;column-gap:64px}' +
        '.fmg-head{align-items:flex-start;text-align:left;margin:0;grid-row:1/4}' +
        '.fmg-mark svg{width:84px}.fmg-name{font-size:44px;margin-top:22px}.fmg-kick{font-size:12px;margin-top:10px}' +
        '.fmg-art{display:block;width:100%;max-width:420px;margin-top:40px}' +
        '.fmg-card{padding:34px 30px 28px;grid-column:2}.fmg-foot,.fmg-get{grid-column:2}' +
        '.fmgate #fmgT{font-size:19px}' +
        '.fmg-names .fmg-av{width:64px;height:64px;font-size:20px}' +
      '}' +
      '.fmg-foot:empty{display:none}.fmg-foot{margin:16px 4px 0;color:#7d8aa0;font-size:12.5px;text-align:center}.fmg-foot button{background:none;border:0;color:#c9a54c;font:inherit;font-weight:600;text-decoration:underline;cursor:pointer;padding:0}' +
      '.fm-off{position:fixed;left:50%;transform:translateX(-50%);top:calc(10px + env(safe-area-inset-top));z-index:900;background:#3a1512;color:#ffd9d4;border:1px solid #7a2a22;border-radius:999px;padding:6px 14px;font-size:14px;font-weight:600;box-shadow:0 10px 24px -12px rgba(0,0,0,.6)}' +
      '.fm-noimg{min-height:60px;border:1px dashed var(--line);border-radius:10px;padding:10px}' +
      '#proofDlg{padding:20px}' +
      '.fm-apps-row{display:flex;align-items:center;flex-wrap:wrap;gap:8px 14px;padding-bottom:12px}body[data-layout=phone] .fm-apps-row{padding-bottom:8px;gap:6px}' +
      '.fm-brand{display:inline-flex;align-items:center;gap:10px;color:#fff;white-space:nowrap;text-decoration:none}' +
      '.fm-mark svg{width:26px;height:auto;display:block}' +
      '.fm-word{font:700 17px/1 "Source Serif 4",Georgia,serif;letter-spacing:.01em}' +
      '.fm-apps{display:flex;gap:3px;padding:3px;border-radius:999px;background:rgba(0,0,0,.25);box-shadow:inset 0 0 0 1px rgba(255,255,255,.12);width:max-content;max-width:100%}' +
      '.fm-apps a{flex:0 0 auto;min-width:0;display:inline-flex;align-items:center;justify-content:center;gap:7px;min-height:40px;padding:0 16px;border-radius:999px;color:#c7d1df;text-decoration:none;font:600 14px/1 Inter,system-ui,sans-serif;letter-spacing:0;white-space:nowrap;-webkit-tap-highlight-color:transparent}' +
      '@media (max-width:560px){.fm-apps .fm-l2{display:none}}body[data-layout=phone] .fm-apps .fm-l2{display:none}.fm-apps a span{overflow:hidden;text-overflow:ellipsis}.fm-apps a svg{width:18px;height:18px;flex:none}' +
      '.fm-apps a[aria-current=page]{background:#c9a54c;color:#1a1405;box-shadow:0 2px 8px -2px rgba(0,0,0,.45)}' +
      '.fm-apps a:not([aria-current]):hover{background:rgba(255,255,255,.1);color:#fff}.fm-apps a:focus-visible{outline:2px solid #fff;outline-offset:2px}' +
      '.fm-nb:not([hidden]){display:inline-block}.fm-nb{min-width:20px;height:20px;padding:0 6px;border-radius:10px;background:#ff5a4e;color:#fff;font:700 11px/20px Inter,sans-serif;text-align:center;letter-spacing:0}' +
      '@media (max-width:560px){.fm-apps{width:100%}.fm-apps a{flex:1 1 0;padding:0 10px;font-size:14px}}' +
      '@media (max-width:480px){.fm-apps a{gap:5px;padding:0 6px;font-size:13px}.fm-apps a svg{width:16px;height:16px}}@media (max-width:380px){.fm-apps a svg{display:none}}' +
      'body[data-layout=phone] .fm-apps{width:100%}body[data-layout=phone] .fm-apps a{flex:1 1 0;min-height:38px;font-size:13px;padding:0 6px;gap:5px}body[data-layout=phone] .fm-apps a svg{width:16px;height:16px}' +
      '#acctSharpe:not([hidden]){display:inline-flex;align-items:center;text-decoration:none}' +
      '.fm-chk input{width:20px;height:20px;accent-color:#0f213b}' +
      '#fmLoginsDlg table{margin:0}#fmLoginsDlg td{vertical-align:middle}#fmLoginsDlg .btn{min-height:36px;padding:0 10px;font-size:14px;margin:2px 0}#fmLoginsDlg select{min-height:36px;width:auto;border-radius:8px;padding:0 6px}' + getAppCss();
  }
  function setMsg(t, ok) { var m = $('fmgMsg'); if (m) { m.textContent = t || ''; m.className = 'fmg-msg' + (ok ? ' ok' : ''); } }
  function ownerName() {
    var o = roster && roster.members.find(function (m) { return m.owner; });
    return o ? o.name : 'the pool admin';
  }
  async function loadRoster() {
    setMsg('');
    try {
      roster = await rpc('fm_roster', {});
      if (!roster || !Array.isArray(roster.members)) throw new Error('bad roster');
    } catch (e) {
      $('fmgNames').innerHTML = '<p class="fmg-load">Can’t reach the pool right now.</p>';
      $('fmgFoot').innerHTML = '<button type="button" id="fmgRetry">Try again</button>';
      $('fmgRetry').onclick = function () { $('fmgNames').innerHTML = '<p class="fmg-load">Loading…</p>'; loadRoster(); };
      return;
    }
    $('fmgPool').textContent = 'Sharpe Syndicate';
    showNames();
  }
  function showNames() {
    pick = null; digits = ''; first = '';
    $('fmgT').textContent = 'Choose your account';
    $('fmgSub').hidden = true;
    $('fmgPin').hidden = true;
    $('fmgWho').hidden = true;
    $('fmgBack').hidden = true;
    var names = $('fmgNames');
    names.hidden = false;
    names.innerHTML = roster.members.length ? roster.members.map(function (m) {
      return '<button type="button" data-mid="' + esc(m.id) + '"><span class="fmg-av" aria-hidden="true">' + esc(initials(m.name)) + '</span><span class="fmg-nm"><span>' + esc(m.name) + '</span>' + (m.hasPin ? '' : '<small>Set up your PIN</small>') + '</span></button>';
    }).join('') : '<p class="fmg-load">No members yet.</p>';
    $('fmgFoot').textContent = '';
    setMsg('');
  }
  function showPin(m) {
    pick = m; digits = ''; first = '';
    mode = m.hasPin ? 'enter' : 'set1';
    $('fmgNames').hidden = true;
    $('fmgPin').hidden = false;
    $('fmgBack').hidden = false;
    $('fmgFoot').textContent = m.hasPin ? 'Forgot your PIN? Ask ' + ownerName() + ' to reset it.' : '';
    paintPin();
    setMsg('');
  }
  function paintPin() {
    $('fmgWho').hidden = false;
    $('fmgWho').innerHTML = '<span class="fmg-av" aria-hidden="true">' + esc(initials(pick.name)) + '</span>';
    $('fmgT').textContent = mode === 'enter' ? 'Welcome back, ' + pick.name : 'Welcome, ' + pick.name;
    $('fmgSub').hidden = mode === 'enter';
    $('fmgSub').textContent = mode === 'set1' ? 'Choose a 4-digit PIN.' : mode === 'set2' ? 'Enter it again to confirm.' : '';
    var dots = $('fmgDots').children;
    for (var i = 0; i < 4; i++) { dots[i].classList.toggle('on', i < digits.length); dots[i].classList.toggle('cur', i === digits.length && !busyGate); }
  }
  function shake() {
    var d = $('fmgDots');
    d.classList.remove('shake'); void d.offsetWidth; d.classList.add('shake');
    clearTimeout(shake.t); shake.t = setTimeout(function () { d.classList.remove('shake'); }, 600);
  }
  async function press(k) {
    if (busyGate || !pick) return;
    if (k === 'back') { showNames(); return; }
    if (k === 'del') { digits = digits.slice(0, -1); paintPin(); return; }
    if (!/^[0-9]$/.test(k) || digits.length >= 4) return;
    digits += k; paintPin();
    if (digits.length < 4) return;
    if (mode === 'set1') { first = digits; digits = ''; mode = 'set2'; setTimeout(paintPin, 120); return; }
    if (mode === 'set2' && digits !== first) {
      shake(); setMsg('Those didn’t match. Pick your PIN again.');
      first = ''; digits = ''; mode = 'set1'; setTimeout(paintPin, 300); return;
    }
    await submit(mode === 'set2');
  }
  async function submit(isNew) {
    busyGate = true;
    $('fmgKeys').querySelectorAll('button').forEach(function (b) { b.disabled = true; });
    setMsg(isNew ? 'Saving your PIN…' : '', true);
    var r = null;
    try {
      r = await rpc('fm_login', { p_member: pick.id, p_pin: digits, p_new: !!isNew, p_device: (navigator.userAgent || '').slice(0, 150) }, 1);
    } catch (e) { r = { error: 'network' }; }
    busyGate = false;
    $('fmgKeys').querySelectorAll('button').forEach(function (b) { b.disabled = false; });
    if (r && r.token) {
      saveSession(r.token, { m: r.member, u: r.uid, r: r.role, n: r.name, s: !!r.sharpe });
      setMsg('');
      $('fmgDots').classList.add('ok');
      var g = $('fmGate');
      setTimeout(function () { g.classList.add('out'); }, 250);
      setTimeout(function () { g.remove(); }, 650);
      document.documentElement.classList.remove('fm-locked');
      start();
      return;
    }
    var er = (r && r.error) || 'network';
    digits = '';
    if (er === 'wrong_pin') { shake(); setMsg('Wrong PIN. ' + r.left + (r.left === 1 ? ' try' : ' tries') + ' left before a 15-minute lock.'); }
    else if (er === 'locked') { shake(); setMsg('Too many wrong tries. Try again in ' + (r.minutes >= 60 ? Math.round(r.minutes / 60) + ' hours' : r.minutes + ' min') + ', or ask ' + ownerName() + ' to reset your PIN.'); }
    else if (er === 'pin_exists') { mode = 'enter'; pick.hasPin = true; setMsg('This name already has a PIN. Enter it, or ask ' + ownerName() + ' to reset it.'); }
    else if (er === 'no_pin') { mode = 'set1'; pick.hasPin = false; setMsg('No PIN yet for this name. Pick one.'); }
    else if (er === 'no_member') { setMsg('That name isn’t in the pool anymore.'); setTimeout(loadRoster, 1200); return; }
    else if (er === 'network') { setMsg('Can’t reach the pool right now. Check your connection and try again.'); }
    else setMsg('Something went wrong. Try again.');
    if (mode === 'set2') { mode = 'set1'; first = ''; }
    paintPin();
  }
  function showGate() {
    document.documentElement.classList.add('fm-locked');
    var g = document.createElement('div');
    g.id = 'fmGate'; g.className = 'fmgate';
    g.setAttribute('role', 'dialog'); g.setAttribute('aria-modal', 'true'); g.setAttribute('aria-labelledby', 'fmgT');
    g.innerHTML = gateHtml();
    document.body.appendChild(g);
    g.addEventListener('click', function (e) {
      var nb = e.target.closest('[data-mid]');
      if (nb) { var m = roster.members.find(function (x) { return x.id === nb.dataset.mid; }); if (m) { nb.classList.add('sel'); setTimeout(function () { showPin(m); }, 140); } return; }
      var kb = e.target.closest('[data-k]');
      if (kb) press(kb.dataset.k);
    });
    document.addEventListener('keydown', gateKeys);
    loadRoster();
  }
  function gateKeys(e) {
    if (!$('fmGate') || !pick || ($('fmGetDlg') && $('fmGetDlg').open)) return;
    if (/^[0-9]$/.test(e.key)) { e.preventDefault(); press(e.key); }
    else if (e.key === 'Backspace') { e.preventDefault(); press('del'); }
    else if (e.key === 'Escape') { e.preventDefault(); press('back'); }
  }

  /* ---------- "Get the app": put Sharpe Syndicate on a phone's home screen or a computer's dock ---------- */
  var installEvt = null;
  var standalone = function () {
    return (window.matchMedia && (matchMedia('(display-mode: standalone)').matches || matchMedia('(display-mode: window-controls-overlay)').matches)) || navigator.standalone === true;
  };
  // Shown to everyone, except inside the installed app (and, on Chrome and Edge, once it's installed on this device).
  var showGet = function () { return !standalone() && (!!installEvt || LS.get('fm-installed') !== '1'); };
  window.addEventListener('beforeinstallprompt', function (e) { e.preventDefault(); installEvt = e; paintInstall(); });
  window.addEventListener('appinstalled', function () {
    installEvt = null; LS.set('fm-installed', '1'); paintInstall();
    var d = $('fmGetDlg'); if (d && d.open) d.close();
    toast('Installed. Open Sharpe Syndicate from your home screen or apps.');
  });
  var GET_IC = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3.5v11"/><path d="M7.5 10l4.5 4.5 4.5-4.5"/><path d="M5 19.5h14"/></svg>';
  function getAppBtn() {
    return '<button type="button" class="fm-get" data-fm-get' + (showGet() ? '' : ' hidden') + '>' + GET_IC + '<span>Get the app</span></button>';
  }
  function paintInstall() {
    var on = showGet();
    document.querySelectorAll('[data-fm-get]').forEach(function (b) { b.hidden = !on; });
    paintAccount();
  }
  document.addEventListener('click', function (e) {
    var b = e.target && e.target.closest ? e.target.closest('[data-fm-get]') : null;
    if (b) { e.preventDefault(); getApp(); }
  });
  async function getApp() {
    var ev = installEvt;
    if (ev) {
      installEvt = null; // the browser's own install prompt can only be shown once
      try {
        await ev.prompt();
        var ch = await ev.userChoice;
        if (ch && ch.outcome === 'accepted') LS.set('fm-installed', '1');
      } catch (e) { openGetSheet(); }
      paintInstall();
      return;
    }
    openGetSheet();
  }
  function device() {
    var ua = navigator.userAgent || '';
    var ipad = /ipad/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
    var ios = ipad || /iphone|ipod/i.test(ua);
    return {
      ios: ios, ipad: ipad,
      android: /android/i.test(ua),
      inApp: /Instagram|FBAN|FBAV|FB_IAB|Snapchat|musical_ly|BytedanceWebview|TikTok|\bLine\/|LinkedInApp/i.test(ua),
      iosOther: ios && /CriOS|FxiOS|EdgiOS|OPiOS|GSA\//i.test(ua),
      samsung: /SamsungBrowser/i.test(ua),
      firefox: /Firefox\/|FxiOS/i.test(ua),
      edge: /Edg(A|iOS)?\//i.test(ua),
      safariMac: !ios && /Macintosh/i.test(ua) && /Version\/[\d.]+.*Safari\//i.test(ua) && !/Chrome|Chromium|Edg\//i.test(ua),
      chromium: /Chrome\/|Chromium\//i.test(ua)
    };
  }
  var GI = {
    share: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M8.5 9.5H7A1.5 1.5 0 0 0 5.5 11v8.5A1.5 1.5 0 0 0 7 21h10a1.5 1.5 0 0 0 1.5-1.5V11A1.5 1.5 0 0 0 17 9.5h-1.5"/><path d="M12 14.5V3"/><path d="M8.5 6.5L12 3l3.5 3.5"/></svg>',
    add: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="4" y="4" width="16" height="16" rx="4"/><path d="M12 8.5v7M8.5 12h7"/></svg>',
    dotsV: '<svg viewBox="0 0 24 24" fill="currentColor"><circle cx="12" cy="5.5" r="1.9"/><circle cx="12" cy="12" r="1.9"/><circle cx="12" cy="18.5" r="1.9"/></svg>',
    dotsH: '<svg viewBox="0 0 24 24" fill="currentColor"><circle cx="5.5" cy="12" r="1.9"/><circle cx="12" cy="12" r="1.9"/><circle cx="18.5" cy="12" r="1.9"/></svg>',
    menu: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M4 7h16M4 12h16M4 17h16"/></svg>',
    inst: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="13" rx="2"/><path d="M8.5 21h7M12 17v4"/><path d="M12 7.5v6M9.5 11l2.5 2.5 2.5-2.5"/></svg>',
    x: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18"/></svg>'
  };
  // the steps for the phone or browser this person is on
  function getSteps() {
    var d = device(), host = esc(location.host || 'sharpesyn.com');
    var K = function (n) { return '<span class="ki" aria-hidden="true">' + GI[n] + '</span>'; };
    var lead = 'It installs straight from this site, no App Store needed. You get an icon and it opens full screen like a normal app.';
    var steps, note = '';
    var signIn = 'Then open Sharpe Syndicate from your home screen and sign in with your PIN.';
    var already = 'Already installed? Open Sharpe Syndicate from your apps instead.';
    if (d.inApp) {
      lead = 'You’re in another app’s built-in browser, and those can’t install apps.';
      steps = d.ios
        ? ['Tap ' + K('dotsH') + ' (or the Share button) and pick <b>Open in Safari</b>. You can also copy the link below and paste it into Safari.', 'In Safari, tap <b>Get the app</b> again.']
        : ['Tap ' + K('dotsV') + ' and pick <b>Open in Chrome</b> or <b>Open in browser</b>. You can also copy the link below and paste it into Chrome.', 'In Chrome, tap <b>Get the app</b> again.'];
    } else if (d.ios && d.iosOther) {
      steps = ['Tap the Share button ' + K('share') + ' in the address bar.', 'Tap <b>Add to Home Screen</b> ' + K('add') + '. If you don’t see it, tap <b>More</b> first.', 'Tap <b>Add</b>.'];
      note = 'Not there? Open ' + host + ' in Safari and do it from Safari.';
    } else if (d.ios) {
      steps = [d.ipad ? 'Tap the Share button ' + K('share') + ' at the top of the screen.'
                      : 'Tap the Share button ' + K('share') + ' at the bottom of the screen. On newer iPhones, tap ' + K('dotsH') + ' first, then <b>Share</b>.',
        'Scroll down and tap <b>Add to Home Screen</b> ' + K('add') + '.', 'Tap <b>Add</b>.'];
      note = signIn;
    } else if (d.android) {
      if (d.samsung) steps = ['Tap the menu ' + K('menu') + ' at the bottom.', 'Tap <b>Add page to</b>, then <b>Home screen</b>.', 'Tap <b>Add</b>.'];
      else if (d.firefox) steps = ['Tap the menu ' + K('dotsV') + '.', 'Tap <b>Add app to Home screen</b> (some versions say <b>Install</b>).', 'Tap <b>Add</b>.'];
      else steps = ['Tap the menu ' + K('dotsV') + ' at the top right.', 'Tap <b>Add to Home screen</b> or <b>Install app</b>.', 'Tap <b>Install</b>.'];
      note = signIn;
    } else if (d.safariMac) {
      steps = ['In the menu bar at the top of the screen, click <b>File</b>.', 'Click <b>Add to Dock…</b>', 'Click <b>Add</b>. It shows up in your Dock and Launchpad.'];
      note = 'Needs macOS Sonoma or newer. On an older Mac, open ' + host + ' in Chrome or Edge.';
    } else if (d.firefox) {
      lead = 'Firefox on a computer can’t install web apps.';
      steps = ['Copy the link below.', 'Open it in Chrome, Edge or Safari.', 'Click <b>Get the app</b> there.'];
    } else if (d.edge) {
      steps = ['Click the app icon ' + K('inst') + ' at the right end of the address bar. Or open the menu ' + K('dotsH') + ', then <b>Apps</b>, then <b>Install Sharpe Syndicate</b>.', 'Click <b>Install</b>.'];
      note = already;
    } else if (d.chromium) {
      steps = ['Click the install icon ' + K('inst') + ' at the right end of the address bar. Or open the menu ' + K('dotsV') + ' and look for <b>Install Sharpe Syndicate…</b> (under <b>Cast, save and share</b>).', 'Click <b>Install</b>.'];
      note = already;
    } else {
      steps = ['Open ' + host + ' in Chrome, Edge or Safari.', 'Click <b>Get the app</b> there.'];
    }
    return { lead: lead, steps: steps, note: note };
  }
  function getDlg() {
    var d = $('fmGetDlg');
    if (d) return d;
    d = document.createElement('dialog');
    d.id = 'fmGetDlg';
    d.setAttribute('aria-labelledby', 'fmGetT');
    document.body.appendChild(d);
    d.addEventListener('click', function (e) {
      if (e.target === d) { d.close(); return; } // a tap on the dimmed background
      var b = e.target.closest ? e.target.closest('[data-ga]') : null;
      if (!b) return;
      if (b.dataset.ga === 'copy') copyLink(b); else d.close();
    });
    return d;
  }
  function openGetSheet() {
    var d = getDlg(), s = getSteps();
    var url = location.origin + location.pathname.replace(/[^\/]*$/, '');
    d.dataset.url = url;
    d.innerHTML = '<div class="fga">' +
      '<div class="fga-top"><img class="fga-ic" src="icon-192.png" alt="" width="52" height="52"><div><h2 id="fmGetT">Get the app</h2><p class="fga-sub">Members only</p></div>' +
      '<button type="button" class="fga-x" data-ga="close" aria-label="Close">' + GI.x + '</button></div>' +
      '<p class="fga-lead">' + s.lead + '</p>' +
      '<ol>' + s.steps.map(function (t) { return '<li><span>' + t + '</span></li>'; }).join('') + '</ol>' +
      (s.note ? '<p class="fga-note">' + s.note + '</p>' : '') +
      '<div class="fga-link"><span>' + esc(url.replace(/^https?:\/\//, '').replace(/\/$/, '')) + '</span><button type="button" data-ga="copy">Copy link</button></div>' +
      '<div class="fga-btns"><button type="button" data-ga="close">Done</button></div>' +
      '</div>';
    try { if (!d.open) d.showModal(); } catch (e) { d.setAttribute('open', ''); }
  }
  async function copyLink(b) {
    var d = $('fmGetDlg'), url = d.dataset.url, ok = false;
    try { await navigator.clipboard.writeText(url); ok = true; } catch (e) {
      try {
        var t = document.createElement('textarea');
        t.value = url; t.setAttribute('readonly', ''); t.style.cssText = 'position:fixed;top:0;left:0;opacity:0';
        d.appendChild(t); t.select(); ok = document.execCommand('copy'); t.remove();
      } catch (e2) {}
    }
    b.textContent = ok ? 'Copied' : 'Couldn’t copy';
    setTimeout(function () { if (b.isConnected) b.textContent = 'Copy link'; }, 2000);
  }
  function toast(t) {
    if (!document.body) return;
    var el = document.createElement('div');
    el.className = 'fm-toast'; el.setAttribute('role', 'status'); el.textContent = t;
    document.body.appendChild(el);
    setTimeout(function () { el.classList.add('out'); }, 3800);
    setTimeout(function () { el.remove(); }, 4300);
  }
  /* ---------- a banner across the top of every page until a set time ---------- */
  // Splash: when the site is opened as an installed app, show the crest for a moment (once per session).
  (function () {
    try {
      var app = (window.matchMedia && matchMedia('(display-mode: standalone)').matches) || navigator.standalone === true;
      if (!app || SS.get('fm-splash')) return;
      SS.set('fm-splash', '1');
      var st = document.createElement('style');
      st.textContent = '#fmSplash{position:fixed;inset:0;z-index:99999;display:grid;place-items:center;background:#080d16;transition:opacity .45s ease}' +
        '#fmSplash.out{opacity:0;pointer-events:none}#fmSplash div{text-align:center;animation:fmSp .6s ease both}' +
        '#fmSplash img{width:84px;height:84px;display:block;margin:0 auto 14px}' +
        '#fmSplash b{display:block;font:600 22px/1.2 "Source Serif 4",Georgia,serif;color:#efe9dc;letter-spacing:.01em}' +
        '#fmSplash small{display:block;margin-top:6px;font:600 11px/1 system-ui,sans-serif;letter-spacing:.22em;color:#c9a54c;text-transform:uppercase}' +
        '@keyframes fmSp{from{opacity:0;transform:scale(.96)}to{opacity:1;transform:none}}' +
        '@media (prefers-reduced-motion:reduce){#fmSplash div{animation:none}}';
      document.head.appendChild(st);
      var el = document.createElement('div'); el.id = 'fmSplash'; el.setAttribute('aria-hidden', 'true');
      el.innerHTML = '<div><img src="logo.svg" alt=""><b>Sharpe Syndicate</b><small>Est. 2026</small></div>';
      var put = function () { document.body.appendChild(el); setTimeout(function () { el.className = 'out'; setTimeout(function () { el.remove(); }, 500); }, 900); };
      if (document.body) put(); else document.addEventListener('DOMContentLoaded', put);
    } catch (e) {}
  })();
  var BANNER = { text: 'Advik started a rivalry: TOT vs BHA', until: Date.UTC(2026, 11, 29, 21, 30) }; // until Dec 29, 2026, 4:30 PM New York time (the final whistle of Tottenham vs Brighton)
  function paintBanner() {
    if (!BANNER.text || Date.now() > BANNER.until || $('fmBanner') || !document.body) return;
    var el = document.createElement('div');
    el.id = 'fmBanner'; el.className = 'fm-banner'; el.setAttribute('role', 'note');
    el.textContent = BANNER.text;
    document.body.insertBefore(el, document.body.firstChild);
  }
  function getAppCss() {
    return '.fm-banner{position:relative;z-index:5;background:#07090d;color:#fff;text-align:center;font:900 clamp(30px,8.5vw,68px)/1.05 Inter,system-ui,-apple-system,"Segoe UI",sans-serif;letter-spacing:.05em;padding:16px 14px 14px;text-transform:uppercase;border-bottom:1px solid rgba(255,255,255,.12)}' +
      '.fm-get:not([hidden]){display:inline-flex}' +
      '.fm-get{align-items:center;justify-content:center;gap:7px;min-height:40px;padding:0 15px;margin-left:auto;border-radius:999px;border:1px solid rgba(201,165,76,.6);background:rgba(201,165,76,.14);color:#f0d998;font:600 14px/1 Inter,system-ui,-apple-system,"Segoe UI",sans-serif;letter-spacing:0;text-transform:none;white-space:nowrap;cursor:pointer;-webkit-tap-highlight-color:transparent;transition:background .15s,color .15s}' +
      '.fm-get svg{width:17px;height:17px;flex:none}.fm-get:hover{background:rgba(201,165,76,.26);color:#fff}.fm-get:active{transform:scale(.97)}.fm-get:focus-visible{outline:2px solid #fff;outline-offset:2px}' +
      '@media (max-width:560px){.fm-apps-row>.fm-get,#appsSlot>.fm-get,.fm-apps-row>.fm-theme,#appsSlot>.fm-theme{order:2}.fm-apps-row>.fm-apps,#appsSlot>.fm-apps{order:3}}' +
      '.fm-theme{flex:none;width:40px;height:40px;margin-left:auto;padding:0;border:0;border-radius:50%;display:inline-grid;place-items:center;background:rgba(0,0,0,.25);box-shadow:inset 0 0 0 1px rgba(255,255,255,.14);color:#e9dcbd;cursor:pointer;-webkit-tap-highlight-color:transparent;transition:background .15s,color .15s}.fm-get:not([hidden])+.fm-theme{margin-left:0}.fm-theme svg{width:18px;height:18px}.fm-theme:hover{background:rgba(255,255,255,.1);color:#fff}.fm-theme:active{transform:scale(.95)}.fm-theme:focus-visible{outline:2px solid #fff;outline-offset:2px}' +
      'body[data-layout=phone] .fm-apps-row>.fm-theme,body[data-layout=phone] #appsSlot>.fm-theme{order:2}body[data-layout=phone] .fm-apps-row>.fm-get,body[data-layout=phone] #appsSlot>.fm-get{order:2}body[data-layout=phone] .fm-apps-row>.fm-apps,body[data-layout=phone] #appsSlot>.fm-apps{order:3}' +
      '@media (max-width:560px){body #appsSlot{column-gap:6px}}@media (max-width:430px){.fm-get{padding:0 12px}.fm-get svg{display:none}.fm-theme{width:38px;height:38px}}' +
      '@media (max-width:370px){.fm-get{padding:0 12px;font-size:13px}.fm-get svg{display:none}}' +
      '.fmg-get{display:flex;justify-content:center;margin:16px 0 0}.fmg-get .fm-get{margin:0}.fmg-get:has(>.fm-get[hidden]){display:none}' +
      '#fmGetDlg{border:0;padding:0;margin:auto;width:min(440px,calc(100vw - 24px));max-width:none;max-height:calc(100vh - 24px);max-height:calc(100dvh - 24px);overflow:auto;border-radius:22px;background:linear-gradient(180deg,#12253f,#0b1829);color:#e9eef6;box-shadow:0 30px 80px -20px rgba(0,0,0,.85),inset 0 0 0 1px rgba(201,165,76,.32);font:15px/1.5 Inter,system-ui,-apple-system,"Segoe UI",sans-serif;text-align:left;letter-spacing:0}' +
      '#fmGetDlg::backdrop{background:rgba(3,8,16,.72)}' +
      '#fmGetDlg .fga{padding:20px 20px 18px}' +
      '#fmGetDlg .fga-top{display:flex;align-items:center;gap:13px;margin:0 0 14px}#fmGetDlg .fga-top>div{flex:1;min-width:0}' +
      '#fmGetDlg .fga-ic{width:52px;height:52px;border-radius:13px;flex:none;display:block;box-shadow:0 8px 18px -8px rgba(0,0,0,.7),0 0 0 1px rgba(255,255,255,.08)}' +
      '#fmGetDlg h2{margin:0;font:700 20px/1.2 "Source Serif 4",Georgia,serif;color:#fff;letter-spacing:.01em;text-transform:none}' +
      '#fmGetDlg .fga-sub{margin:3px 0 0;font:600 10.5px/1.4 Inter,sans-serif;letter-spacing:.2em;text-transform:uppercase;color:#c9a54c}' +
      '#fmGetDlg .fga-x{flex:none;align-self:flex-start;width:38px;height:38px;margin:-6px -8px 0 0;padding:0;border:0;border-radius:50%;background:transparent;color:#9fb0c6;display:grid;place-items:center;cursor:pointer}#fmGetDlg .fga-x:hover{background:rgba(255,255,255,.08);color:#fff}#fmGetDlg .fga-x svg{width:20px;height:20px}' +
      '#fmGetDlg .fga-lead{margin:0 0 4px;color:#c3cedd}' +
      '#fmGetDlg ol{list-style:none;margin:0 0 12px;padding:0;counter-reset:fga}' +
      '#fmGetDlg li{counter-increment:fga;display:flex;gap:12px;align-items:flex-start;margin:0;padding:11px 0;border-top:1px solid rgba(255,255,255,.08)}#fmGetDlg li:first-child{border-top:0}' +
      '#fmGetDlg li::before{content:counter(fga);flex:none;width:26px;height:26px;margin-top:-1px;border-radius:50%;background:#c9a54c;color:#1a1405;font:700 13px/26px Inter,sans-serif;text-align:center}' +
      '#fmGetDlg li span{min-width:0}#fmGetDlg b{color:#fff;font-weight:600}' +
      '#fmGetDlg .ki{display:inline-grid;place-items:center;width:28px;height:24px;margin:0 2px;vertical-align:-6px;border-radius:7px;background:rgba(143,182,255,.14);color:#b3cdff}#fmGetDlg .ki svg{width:17px;height:17px}' +
      '#fmGetDlg .fga-note{margin:0 0 14px;padding:10px 12px;border-radius:12px;background:rgba(255,255,255,.05);color:#aebbd0;font-size:13.5px}' +
      '#fmGetDlg .fga-link{display:flex;align-items:center;gap:10px;margin:0 0 14px;padding:6px 6px 6px 14px;border-radius:999px;background:rgba(0,0,0,.25);box-shadow:inset 0 0 0 1px rgba(255,255,255,.1)}' +
      '#fmGetDlg .fga-link span{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:#dfe6f0;font-weight:600}' +
      '#fmGetDlg .fga-link button{flex:none;min-height:34px;padding:0 14px;border:0;border-radius:999px;background:rgba(255,255,255,.1);color:#fff;font:600 13.5px/1 Inter,system-ui,sans-serif;cursor:pointer}#fmGetDlg .fga-link button:hover{background:rgba(255,255,255,.18)}' +
      '#fmGetDlg .fga-btns{display:flex;justify-content:flex-end}' +
      '#fmGetDlg .fga-btns button{min-height:44px;padding:0 24px;border:0;border-radius:999px;background:#c9a54c;color:#1a1405;font:700 14.5px/1 Inter,system-ui,sans-serif;cursor:pointer}' +
      '.fm-toast{position:fixed;left:50%;bottom:calc(18px + env(safe-area-inset-bottom));transform:translateX(-50%);z-index:2147483000;max-width:calc(100vw - 32px);background:#11301f;color:#cdf6dd;border:1px solid #2d6c47;border-radius:999px;padding:9px 16px;font:600 14px/1.35 Inter,system-ui,sans-serif;box-shadow:0 14px 30px -14px rgba(0,0,0,.7);transition:opacity .4s}.fm-toast.out{opacity:0}' +
      /* tap areas: header buttons answer a press in at least 44px; how they look doesn't change */
      '/* sign-in screen: the same engraving as the headers, in place of the striped texture and the chart drawing; the small line in normal case */' +
      '.fmgate::before{background:radial-gradient(1000px 600px at 50% -20%,rgba(46,82,138,.55),transparent 62%),radial-gradient(600px 420px at 50% 120%,rgba(201,165,76,.12),transparent 60%)}' +
      '.fmgate::after{content:"";position:fixed;inset:0;z-index:-1;background:url(guilloche.svg?v=da76601f) center/480px 220px repeat;opacity:.05;pointer-events:none}' +
      '.fmg-art{display:none}.fmg-kick,#fmGetDlg .fga-sub{text-transform:none;letter-spacing:0;font-size:13px}@media (min-width:900px){.fmg-kick{font-size:15px}}' +
      '.fm-apps a,.fm-get,.fm-theme{position:relative}.fm-apps a::after,.fm-get::after,.fm-theme::after{content:"";position:absolute;left:50%;top:50%;width:max(100%,44px);height:max(100%,44px);transform:translate(-50%,-50%)}';
  }

  /* ---------- account card and the owner's login controls ---------- */
  function paintAccount() {
    var who = $('acctWho');
    if (!who || !S) return;
    var roleTxt = S.role === 'owner' ? 'You run the pool.' : S.role === 'editor' ? 'You can vote, add and join picks, chat, update prices and change balances.' : 'You can follow the pool and chat.';
    who.textContent = 'Signed in as ' + S.name + (S.role === 'owner' ? ' · pool owner' : '');
    var inst = $('acctInstall'); if (inst) { inst.hidden = !showGet(); inst.textContent = 'Get the app'; }
    var lg = $('acctLogins'); if (lg) lg.hidden = S.role !== 'owner';
    var tip = $('acctTip'); if (tip) tip.hidden = true; // the Get the app sheet explains each phone and browser
  }
  function wireAccount() {
    var out = $('acctOut');
    if (out) out.addEventListener('click', function () {
      if (out.dataset.arm) { logout(); return; }
      out.dataset.arm = '1'; out.textContent = 'Tap again to log out';
      setTimeout(function () { delete out.dataset.arm; out.textContent = 'Log out'; }, 3000);
    });
    var inst = $('acctInstall');
    if (inst) inst.addEventListener('click', getApp);
    var lg = $('acctLogins');
    if (lg) lg.addEventListener('click', openLogins);
    paintAccount();
  }
  function loginsDlg() {
    var d = $('fmLoginsDlg');
    if (d) return d;
    d = document.createElement('dialog');
    d.id = 'fmLoginsDlg';
    d.innerHTML = '<div class="dlg"><h3>Logins</h3>' +
      '<p class="sm" style="margin:0">Everyone signs in with their name and a 4-digit PIN. If someone forgets theirs, reset it and they pick a new one the next time they open the app. “View + chat” players can read everything and chat but can’t change picks or balances. Tick <b>Sharpe</b> for the friends who can open your trading account page; nobody else can see it.</p>' +
      '<div id="fmLoginsList"><p class="sm">Loading…</p></div><p class="err" id="fmLoginsErr" role="alert"></p>' +
      '<div style="text-align:right"><button class="btn" type="button" id="fmLoginsClose">Close</button></div></div>';
    document.body.appendChild(d);
    $('fmLoginsClose').addEventListener('click', function () { d.close(); });
    d.addEventListener('click', async function (e) {
      var b = e.target.closest('[data-la]');
      if (!b) return;
      var act = b.dataset.la, mid = b.dataset.mid;
      if (!b.dataset.arm) {
        b.dataset.arm = '1'; var old = b.textContent; b.textContent = 'Sure?';
        setTimeout(function () { if (b.isConnected) { delete b.dataset.arm; b.textContent = old; } }, 3000);
        return;
      }
      await adminDo(act, mid);
    });
    d.addEventListener('change', async function (e) {
      var s = e.target.closest('select[data-mid]');
      if (s) await adminDo('set_role', s.dataset.mid, s.value);
      var c = e.target.closest('input[data-sharpe]');
      if (c) await adminDo('sharpe', c.dataset.sharpe, c.checked ? 'on' : 'off');
    });
    return d;
  }
  async function adminDo(act, mid, val) {
    $('fmLoginsErr').textContent = '';
    try {
      var r = await rpc('fm_admin', { p_token: S.token, p_action: act, p_member: mid, p_value: val || null }, 0);
      if (!r || r.error) throw new Error((r && r.error) || 'failed');
    } catch (e) { $('fmLoginsErr').textContent = 'Couldn’t save that. Try again.'; }
    renderLogins();
  }
  async function renderLogins() {
    var list = $('fmLoginsList');
    var rows;
    try {
      rows = await rpc('fm_admin', { p_token: S.token, p_action: 'list', p_member: null, p_value: null });
      if (!Array.isArray(rows)) throw new Error('bad');
    } catch (e) { list.innerHTML = '<p class="sm">Couldn’t load the logins.</p>'; return; }
    var ago = function (ms) {
      if (!ms) return 'never';
      var m = Math.round((Date.now() - ms) / 60000);
      return m < 2 ? 'just now' : m < 60 ? m + ' min ago' : m < 1440 ? Math.round(m / 60) + ' h ago' : Math.round(m / 1440) + ' d ago';
    };
    list.innerHTML = '<table class="stack"><thead><tr><th>Player</th><th>PIN</th><th>Last seen</th><th>Access</th><th>Sharpe</th><th></th></tr></thead><tbody>' +
      rows.map(function (r) {
        var me = r.id === S.member;
        return '<tr><td><b>' + esc(r.name) + '</b>' + (me ? ' (you)' : '') + '</td>' +
          '<td>' + (r.locked ? 'Locked' : r.hasPin ? 'Set' : 'Not yet') + '</td>' +
          '<td>' + esc(ago(r.lastSeen)) + (r.devices ? ' · ' + r.devices + (r.devices === 1 ? ' device' : ' devices') : '') + '</td>' +
          '<td>' + (me || r.role === 'owner' ? 'Owner' : '<select data-mid="' + esc(r.id) + '" aria-label="Access for ' + esc(r.name) + '"><option value="editor"' + (r.role === 'editor' ? ' selected' : '') + '>Can edit</option><option value="player"' + (r.role === 'player' ? ' selected' : '') + '>View + chat</option></select>') + '</td>' +
          '<td>' + (me || r.role === 'owner' ? 'Always' : '<label class="fm-chk"><input type="checkbox" data-sharpe="' + esc(r.id) + '"' + (r.sharpe ? ' checked' : '') + ' aria-label="' + esc(r.name) + ' can see Sharpe Money"></label>') + '</td>' +
          '<td class="r">' + (me ? '' : (r.hasPin || r.locked ? '<button class="btn" type="button" data-la="reset_pin" data-mid="' + esc(r.id) + '">Reset PIN</button> ' : '') + (r.devices ? '<button class="btn" type="button" data-la="sign_out" data-mid="' + esc(r.id) + '">Sign out</button>' : '')) + '</td></tr>';
      }).join('') + '</tbody></table>';
  }
  function openLogins() {
    var d = loginsDlg();
    $('fmLoginsErr').textContent = '';
    d.showModal();
    renderLogins();
  }

  /* ---------- offline pill ---------- */
  var offEl = null;
  function setOnline(on) {
    if (on) { if (offEl) { offEl.remove(); offEl = null; } return; }
    if (offEl || !document.body) return;
    offEl = document.createElement('div');
    offEl.className = 'fm-off'; offEl.setAttribute('role', 'status');
    offEl.textContent = 'Offline. Trying to reconnect…';
    document.body.appendChild(offEl);
  }

  /* ---------- start ---------- */
  var started = false;
  var PAGE = window.FM_PAGE || 'board', readyCbs = [];
  function start() {
    if (started) return;
    started = true;
    loginDone();
    paintBanner();
    if (PAGE === 'board') {
      wireAccount();
      paintSharpe();
      pull();
      syncP.then(sharpeBadge);
    } else {
      readyCbs.forEach(function (cb) { try { cb(clone(S)); } catch (e) { setTimeout(function () { throw e; }); } });
    }
  }
  function onReady(cb) {
    if (started && S && PAGE !== 'board') { try { cb(clone(S)); } catch (e) { setTimeout(function () { throw e; }); } return; }
    readyCbs.push(cb);
  }

  /* ---------- links to Sharpe Money for the people who can see it ---------- */
  // the two-tab switch at the top: Football Mafia | Sharpe Money (only for people who can see Sharpe Money)
  function appSwitch(active) {
    var ball = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 7.6l3.9 2.8-1.5 4.6H9.6l-1.5-4.6z"/><path d="M12 3v4.6M20.6 9.4l-4.7 1M17.4 19.3l-3-4.3M6.6 19.3l3-4.3M3.4 9.4l4.7 1"/></svg>';
    var up = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 17l6-6 4 4 8-8"/><path d="M15 7h6v6"/></svg>';
    var tab = function (app, href, icon, label, extra) {
      return '<a href="' + href + '" data-app="' + app + '"' + (active === app ? ' aria-current="page"' : '') + '>' + icon +
        '<span>' + label + '</span>' + (extra || '') + '</a>';
    };
    var chipIc = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" aria-hidden="true"><circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="4.2"/><path d="M12 3v3.6M12 17.4V21M3 12h3.6M17.4 12H21M5.6 5.6l2.6 2.6M15.8 15.8l2.6 2.6M18.4 5.6l-2.6 2.6M8.2 15.8l-2.6 2.6"/></svg>';
    var vault = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 21h18M5 21V10M19 21V10M9.5 21v-7M14.5 21v-7M2.5 10 12 3.5 21.5 10z"/></svg>';
    return '<nav class="fm-apps" aria-label="Switch between Football Mafia, Sharpe Money, Casino and Syndicate Fund">' +
      tab('board', './', ball, 'Football<span class="fm-l2"> Mafia</span>') +
      tab('sharpe', 'sharpe.html', up, 'Sharpe<span class="fm-l2"> Money</span>', active === 'sharpe' ? '' : '<span class="fm-nb" id="fmAppBadge" hidden></span>') +
      tab('casino', 'casino.html', chipIc, 'Casino') +
      tab('wealth', 'wealth.html', vault, '<span class="fm-l2">Syndicate </span>Fund') +
      '</nav>';
  }
  function paintSharpe() {
    if (PAGE !== 'board' || !document.body) return;
    var on = !!S; // every member has a Sharpe Money page of their own; the owner's account stays limited to those with access
    document.body.classList.toggle('fm-has-sharpe', on);
    var row = $('fmAppsRow');
    if (!row) {
      var band = document.querySelector('.topbar .tbband') || document.querySelector('.topbar');
      if (band) {
        row = document.createElement('div');
        row.id = 'fmAppsRow'; row.className = 'wrap fm-apps-row';
        band.insertBefore(row, band.firstChild);
      }
    }
    if (row && row.dataset.on !== String(on)) {
      row.dataset.on = String(on);
      row.innerHTML = brand() + (on ? appSwitch('board') : '') + getAppBtn() + themeBtn();
      try { window.dispatchEvent(new Event('resize')); } catch (e) {}
    }
    if (!on && LS.get('fm-app') === 'sharpe') LS.set('fm-app', 'board');
    var acct = $('acctSharpe'); if (acct) acct.hidden = !on;
  }
  async function sharpeBadge() {
    if (!S || !S.sharpe) return;
    try {
      var r = await rpc('fm_sharpe', { p_token: S.token, p_since: 0 }, 0);
      if (!r || r.error) return;
      var act = (r.docs || []).find(function (d) { return d.p === 'sharpe/activity'; });
      var items = (act && act.d && act.d.items) || [];
      var seen = Number(LS.get('fm-sharpe-seen')) || 0;
      var fresh = seen ? items.filter(function (t) { return (t.at || 0) > seen; }).length : 0;
      var b = $('fmAppBadge'); if (b) { b.hidden = !fresh; b.textContent = fresh > 99 ? '99+' : fresh; b.title = fresh + ' new trade' + (fresh === 1 ? '' : 's'); }
    } catch (e) {}
  }
  /* ---------- swipe between Football Mafia and Sharpe Money on phones ---------- */
  function wireSwipe() {
    var x0 = 0, y0 = 0, t0 = 0, ok = false;
    var scrollsX = function (el) {
      for (; el && el !== document.body; el = el.parentElement) {
        if (el.matches && el.matches('input,textarea,select,dialog,[role=dialog],.fmgate,svg,.ch,.bars,.tmap')) return true;
        if (el.scrollWidth > el.clientWidth + 2) { var ox = getComputedStyle(el).overflowX; if (ox === 'auto' || ox === 'scroll') return true; }
      }
      return false;
    };
    document.addEventListener('touchstart', function (e) {
      ok = e.touches.length === 1 && !!S && !$('fmGate') && !scrollsX(e.target);
      if (!ok) return;
      x0 = e.touches[0].clientX; y0 = e.touches[0].clientY; t0 = Date.now();
    }, { passive: true });
    document.addEventListener('touchend', function (e) {
      if (!ok) return; ok = false;
      var t = e.changedTouches[0], dx = t.clientX - x0, dy = t.clientY - y0;
      if (Date.now() - t0 > 700 || Math.abs(dx) < 80 || Math.abs(dy) > 50 || Math.abs(dx) < Math.abs(dy) * 2) return;
      if (PAGE === 'board' && dx < 0) { LS.set('fm-app', 'sharpe'); location.href = 'sharpe.html'; }
      else if (PAGE === 'sharpe' && dx > 0) { LS.set('fm-app', 'board'); location.href = './'; }
      else if (PAGE === 'sharpe' && dx < 0) { LS.set('fm-app', 'casino'); location.href = 'casino.html'; }
      else if (PAGE === 'casino' && dx > 0) { LS.set('fm-app', 'sharpe'); location.href = 'sharpe.html'; }
      else if (PAGE === 'casino' && dx < 0) { LS.set('fm-app', 'wealth'); location.href = 'wealth.html'; }
      else if (PAGE === 'wealth' && dx > 0) { LS.set('fm-app', 'casino'); location.href = 'casino.html'; }
    }, { passive: true });
  }
  function boot() {
    var st = document.createElement('style');
    st.textContent = gateCss();
    document.head.appendChild(st);
    if (staleTok) { var st0 = staleTok; staleTok = null; rpc('fm_logout', { p_token: st0 }, 0).catch(function () {}); }
    var tok = fresh() ? LS.get(TK) : null, me = null;
    try { me = JSON.parse(LS.get(MEK) || 'null'); } catch (e) { me = null; }
    if (tok && me && me.m && me.u) { saveSession(tok, me); start(); }
    else showGate();
    wireSwipe();
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();

  if ('serviceWorker' in navigator && location.protocol === 'https:') {
    window.addEventListener('load', function () { navigator.serviceWorker.register('sw.js').catch(function () {}); });
  }

  window.FM = Object.freeze({ hydrate: hydrate, logout: logout, session: function () { return S ? clone(S) : null; },
    rpc: function (fn, args) { return rpc(fn, args, 1); }, onReady: onReady, appSwitch: appSwitch, brand: brand,
    getAppBtn: getAppBtn, getApp: getApp, themeBtn: themeBtn, setTheme: setTheme, sync: function () { schedule(pulling ? 500 : 0); } });
})();
