/* Preview only: stands in for the database with made-up data. Every name and number is invented.
   This folder is removed once the check is done. ?as=owner (manager) or ?as=friend (paper account holder). */
(function () {
  var q = new URLSearchParams(location.search), as = q.get('as') || 'friend';
  var me = as === 'owner' ? { m: 'm1', u: 'u_m1', r: 'owner', n: 'Alex', s: false } : { m: 'm6', u: 'u_m6', r: 'editor', n: 'Finn', s: false };
  try { sessionStorage.setItem('fm-token', 'a'.repeat(48)); sessionStorage.setItem('fm-me', JSON.stringify(me)); if (q.has('dark')) localStorage.setItem('fm-theme', 'dark'); else localStorage.setItem('fm-theme', 'light'); } catch (e) {}
  var names = ['Alex', 'Blake', 'Casey', 'Drew', 'Evan', 'Finn', 'Gray', 'Harper'];
  var roster = { members: names.map(function (n, i) { return { id: 'm' + (i + 1), name: n, hasPin: true, owner: i === 0 }; }) };
  var day = function (n) { var d = new Date(Date.now() - n * 864e5); return d.toLocaleDateString('en-CA', { timeZone: 'America/New_York' }); };
  var iso = function (n, h) { var d = new Date(day(n) + 'T' + (h || '10:30') + ':00-05:00'); return d.toISOString(); };
  var acct = {
    m6: { manager: 'm1', flows: [{ id: 1, d: day(18), amt: 250, note: 'Starting balance' }], trades: [
      { id: 11, at: iso(17, '10:05'), sym: 'AAPL', side: 'buy', qty: 0.5, price: 240, note: 'iPhone sales', by: 'm6' },
      { id: 12, at: iso(14, '14:20'), sym: 'NVDA', side: 'buy', qty: 0.8, price: 140, note: null, by: 'm6' },
      { id: 13, at: iso(6, '11:00'), sym: 'AAPL', side: 'sell', qty: 0.2, price: 251.5, note: 'took some profit', by: 'm1' }], viewers: ['m2'] },
    m4: { manager: 'm1', flows: [{ id: 2, d: day(18), amt: 250, note: 'Starting balance' }], trades: [
      { id: 21, at: iso(16, '09:45'), sym: 'TSLA', side: 'buy', qty: 0.3, price: 410, note: null, by: 'm4' }], viewers: [] }
  };
  var quotes = { AAPL: { p: 255.3, prev: 252.1 }, NVDA: { p: 146.8, prev: 149.2 }, TSLA: { p: 398.4, prev: 401 }, MSFT: { p: 431.2, prev: 428 } };
  var closes = function (sym) { var base = { AAPL: 238, NVDA: 138, TSLA: 405, MSFT: 420 }[sym], out = []; for (var i = 20; i >= 1; i--) out.push([day(i), Math.round((base + Math.sin(i / 2) * base * 0.03 + (20 - i) * base * 0.003) * 100) / 100]); return out; };
  var nid = 100;
  function check(a) {
    var ev = a.flows.map(function (f) { return { d: f.d, k: 0, ms: 0, f: f }; }).concat(a.trades.map(function (t) { return { d: new Date(t.at).toLocaleDateString('en-CA', { timeZone: 'America/New_York' }), k: 1, ms: Date.parse(t.at), t: t }; }));
    ev.sort(function (x, y) { return x.d < y.d ? -1 : x.d > y.d ? 1 : x.k - y.k || x.ms - y.ms; });
    var cash = 0, held = {};
    for (var i = 0; i < ev.length; i++) { var e = ev[i]; if (!e.k) { cash += e.f.amt; if (cash < -0.005) return 'cash'; continue; }
      var t = e.t, amt = Math.round(t.qty * t.price * 100) / 100, h = held[t.sym] || 0;
      if (t.side === 'buy') { cash -= amt; if (cash < -0.005) return 'cash'; held[t.sym] = h + t.qty; } else { if (t.qty > h + 1e-6) return 'shares'; cash += amt; held[t.sym] = h - t.qty; } }
    return null;
  }
  function page(member) {
    var a = acct[member], mine = member === me.m;
    if (!a) return { trades: [], viewers: [], canSee: [], manages: me.m === 'm1' ? ['m4', 'm6'] : [], paper: null };
    if (!mine && a.manager !== me.m && a.viewers.indexOf(me.m) < 0) return { error: 'private' };
    var syms = {}; a.trades.forEach(function (t) { syms[t.sym] = 1; });
    var qq = {}, cc = {}; Object.keys(syms).forEach(function (s) { if (quotes[s]) qq[s] = Object.assign({ at: new Date(Date.now() - 3 * 36e5).toISOString() }, quotes[s]); cc[s] = closes(s); });
    return { trades: [], reviews: [], viewers: mine ? a.viewers.slice() : null, canSee: mine ? [] : null, manages: mine ? [] : null,
      paper: { manager: a.manager, canEdit: mine || a.manager === me.m, isManager: a.manager === me.m, flows: a.flows.slice(), trades: a.trades.map(function (t) { return Object.assign({}, t); }), quotes: qq, closes: cc } };
  }
  var real = window.fetch;
  window.fetch = function (url, opts) {
    var m = /\/rest\/v1\/rpc\/([a-z_]+)/.exec(String(url));
    if (!m) return real.apply(this, arguments);
    var fn = m[1], out = { ok: true }, p = {}; try { p = JSON.parse((opts && opts.body) || '{}'); } catch (e) {}
    if (fn === 'fm_roster') out = roster;
    else if (fn === 'fm_pull') out = { full: true, seq: 1, me: me, docs: [{ p: 'pool/main', v: 1, d: { name: 'Football Mafia', members: roster.members } }] };
    else if (fn === 'fm_sharpe') out = { error: 'no_access' };
    else if (fn === 'fm_my_page') { out = page(p.p_member); if (p.p_member === me.m && me.m === 'm1') out.manages = ['m4', 'm6']; }
    else if (fn === 'fm_paper_quote') out = quotes[String(p.p_sym).toUpperCase()] ? { p: quotes[String(p.p_sym).toUpperCase()].p, at: new Date().toISOString() } : {};
    else if (fn === 'fm_paper_trade') { var a = acct[p.p_member], old = JSON.stringify(a.trades);
      var t = { id: p.p_id || ++nid, at: p.p_at, sym: p.p_sym, side: p.p_side, qty: p.p_qty, price: p.p_price, note: p.p_note, by: me.m, edited: !!p.p_id };
      if (p.p_id) a.trades = a.trades.map(function (x) { return x.id === p.p_id ? t : x; }); else a.trades.push(t);
      var er = check(a); if (er) { a.trades = JSON.parse(old); out = { error: er }; } else out = { ok: true, id: t.id }; }
    else if (fn === 'fm_paper_del') { var a2 = acct[p.p_member], o2 = JSON.stringify(a2.trades); a2.trades = a2.trades.filter(function (x) { return x.id !== p.p_id; }); var e2 = check(a2); if (e2) { a2.trades = JSON.parse(o2); out = { error: e2 }; } }
    else if (fn === 'fm_paper_flow') { var a3 = acct[p.p_member]; a3.flows.push({ id: ++nid, d: p.p_date, amt: p.p_amount, note: p.p_note }); var e3 = check(a3); if (e3) { a3.flows.pop(); out = { error: e3 }; } else out = { ok: true }; }
    else if (fn === 'fm_paper_flow_del') { var a4 = acct[p.p_member], o4 = a4.flows.slice(); a4.flows = a4.flows.filter(function (f) { return f.id !== p.p_id; }); var e4 = check(a4); if (e4) { a4.flows = o4; out = { error: e4 }; } }
    else if (fn === 'fm_my_share') { var v = acct[me.m].viewers; if (p.p_on) v.push(p.p_viewer); else acct[me.m].viewers = v.filter(function (x) { return x !== p.p_viewer; }); }
    return new Promise(function (r) { setTimeout(function () { r(new Response(JSON.stringify(out), { status: 200, headers: { 'Content-Type': 'application/json' } })); }, 150); });
  };
})();
