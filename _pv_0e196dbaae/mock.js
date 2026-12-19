/* Preview only: stands in for the database with made-up data so the new look can be checked on a real browser.
   Every name and number here is invented. This folder is removed once the check is done. */
(function () {
  var now = Date.now(), H = 3600e3, D = 24 * H;
  var q = new URLSearchParams(location.search);
  try {
    if (q.has('signed')) {
      sessionStorage.setItem('fm-token', 'a'.repeat(48));
      sessionStorage.setItem('fm-me', JSON.stringify({ m: 'm1', u: 'u_m1', r: 'owner', n: 'Alex', s: true }));
    } else if (q.has('gate')) { sessionStorage.removeItem('fm-token'); sessionStorage.removeItem('fm-me'); }
    if (q.has('dark')) localStorage.setItem('fm-theme', 'dark'); else if (q.has('light')) localStorage.setItem('fm-theme', 'light');
  } catch (e) {}
  var names = ['Alex', 'Blake', 'Casey', 'Drew', 'Evan', 'Finn', 'Gray', 'Harper'];
  var members = names.map(function (n, i) { return { id: 'm' + (i + 1), name: n, deposits: [{ at: now - 10 * D, amount: 50 }] }; });
  var docs = [{ p: 'pool/main', v: 1, d: { name: 'Football Mafia', slush: [{ at: now - 10 * D, note: 'Start', amount: 100 }], awards: [], prizes: [], members: members } }];
  var picks = [
    ['b1', 'Arsenal vs Everton', 'Arsenal', 'Premier League', 'open', 58, 66, 20, ['m1', 'm2']],
    ['b2', 'Barcelona vs Getafe', 'Barcelona', 'La Liga', 'open', 71, 74, 15, ['m3']],
    ['b3', 'Inter vs Roma', 'Tie', 'Serie A', 'open', 29, 22, 10, ['m4', 'm5']],
    ['b4', 'Chelsea vs Spurs', 'Chelsea', 'Premier League', 'won', 52, 100, 20, ['m1', 'm6']],
    ['b5', 'Lyon vs Nice', 'Nice', 'Ligue 1', 'lost', 38, 0, 10, ['m2']],
    ['b6', 'Bayern vs Mainz', 'Bayern', 'Bundesliga', 'won', 80, 100, 25, ['m7', 'm8']]
  ];
  picks.forEach(function (b, i) {
    var paid = Math.round(b[5] * b[7] + 15);
    var d = { id: b[0], match: b[1], pick: b[2], league: b[3], status: b[4], price: b[5], now: b[4] === 'open' ? b[6] : null, contracts: b[7], paidC: paid, member: b[8][0],
      kickoff: new Date(now + (b[4] === 'open' ? (i + 1) * D : -(i + 1) * D)).toISOString().slice(0, 16), createdAt: now - (6 - i) * D, updatedAt: now - H };
    if (b[4] === 'won') d.gotC = b[7] * 100; if (b[4] === 'lost') d.gotC = 0;
    docs.push({ p: 'bets/' + b[0], v: 1, d: d });
    b[8].forEach(function (m) { docs.push({ p: 'backs/' + b[0] + '__' + m, v: 1, d: { n: Math.round(b[7] / b[8].length), at: now - 5 * D, pick: b[0], member: m } }); });
  });
  for (var k = 0; k < 14; k++) {
    var players = {}; members.forEach(function (m, i) { players[m.id] = 5000 + Math.round(Math.sin(k / 2 + i) * 400 + k * (i - 3) * 30); });
    var tot = Object.keys(players).reduce(function (a, x) { return a + players[x]; }, 0);
    docs.push({ p: 'hist/h' + k, v: 1, d: { at: now - (14 - k) * D, total: tot, pot: 40000, players: players, ins: members.reduce(function (o, m) { o[m.id] = 5000; return o; }, {}) } });
  }
  docs.push({ p: 'chat/u_m2', v: 1, d: { uid: 'u_m2', msgs: [{ at: now - 3 * H, id: 'c1', ch: 'free', text: 'Arsenal at 58 is a steal' }, { at: now - 2 * H, id: 'c2', ch: 'free', text: 'who is in on Barcelona?' }] } });

  var act = [], add = function (o) { act.push(o); };
  var t = function (daysAgo) { return now - daysAgo * D; };
  var dayOf = function (ms) { return new Date(ms).toLocaleDateString('en-CA', { timeZone: 'America/New_York' }); };
  add({ id: 'op_a', at: t(4), kind: 'option', sym: 'MSFT', qty: 1, side: 'debit', cash: -42, amount: 42, strategy: 'long call', title: 'Bought to open 1 MSFT $520 call · Jan 16 \'27', legs: [{ exp: '2027-01-16', side: 'buy', type: 'call', effect: 'open', strike: 520 }] });
  add({ id: 'op_b', at: t(5), kind: 'option', sym: 'XOM', qty: 1, side: 'debit', cash: -61, amount: 61, strategy: 'short put', title: 'Bought to close 1 XOM $108 put · Dec 26', legs: [{ exp: '2026-12-26', side: 'buy', type: 'put', effect: 'close', strike: 108 }] });
  add({ id: 'op_c', at: t(5) + 60000, kind: 'option', sym: 'XOM', qty: 1, side: 'credit', cash: 140, amount: 140, strategy: 'short put', title: 'Sold to open 1 XOM $106 put · Jan 23 \'27', legs: [{ exp: '2027-01-23', side: 'sell', type: 'put', effect: 'open', strike: 106 }] });
  add({ id: 'op_d', at: t(20), kind: 'option', sym: 'XOM', qty: 1, side: 'credit', cash: 118, amount: 118, strategy: 'short put', title: 'Sold to open 1 XOM $108 put · Dec 26' });
  add({ id: 'eq_a', at: t(9), kind: 'stock', sym: 'AAPL', qty: 10, side: 'buy', cash: -2410, amount: 2410, title: 'Bought 10 AAPL @ $241.00' });
  add({ id: 'eq_b', at: t(30), kind: 'stock', sym: 'VOO', qty: 4, side: 'buy', cash: -2280, amount: 2280, title: 'Bought 4 VOO @ $570.00' });
  add({ id: 'eq_c', at: t(40), kind: 'stock', sym: 'KO', qty: 30, side: 'buy', cash: -1950, amount: 1950, title: 'Bought 30 KO @ $65.00' });
  add({ id: 'eq_d', at: t(60), kind: 'stock', sym: 'KO', qty: 0.12, side: 'buy', drip: true, cash: -8, amount: 8, title: 'Dividend reinvested: 0.12 KO' });
  add({ id: 'op_e', at: t(70), kind: 'option', sym: 'KO', qty: 1, side: 'credit', cash: 55, amount: 55, strategy: 'short put', title: 'Sold to open 1 KO $62 put · Oct 17' });
  add({ id: 'cr_a', at: t(12), kind: 'crypto', sym: 'ETH', qty: 0.05, side: 'buy', cash: -160, amount: 160, title: 'Bought $160.00 of ETH' });
  act.forEach(function (a) { a.day = dayOf(a.at); });
  act.sort(function (a, b) { return b.at - a.at; });
  var months = [], run = 0;
  ['2025-06', '2025-07', '2025-08', '2025-09', '2025-10', '2025-11', '2025-12', '2026-01', '2026-02', '2026-03', '2026-04', '2026-05', '2026-06', '2026-07', '2026-08', '2026-09', '2026-10', '2026-11', '2026-12']
    .forEach(function (m, i) { var g = Math.round((Math.sin(i * 1.3) * 90 + 60 + i * 6) * 100) / 100; months.push({ m: m, g: g, n: 2 + (i % 5) }); });
  var hist = []; var v = 12000, idx = 1, spy = 600;
  for (var j = 20; j >= 0; j--) { var dd = new Date(now - j * D); if (dd.getUTCDay() === 0 || dd.getUTCDay() === 6) continue; var pl = Math.round((Math.sin(j) * 90 + 25) * 100) / 100; v += pl; idx *= 1 + pl / v; spy *= 1 + Math.sin(j / 1.7) * 0.006; hist.push({ d: dayOf(dd.getTime()), v: Math.round(v * 100) / 100, idx: idx, spy: Math.round(spy * 100) / 100, dayPL: pl }); }
  var sharpe = {
    'sharpe/summary': { at: now - 2 * H, total: 12640.5, cash: 3120.4, buyingPower: 3600, stocks: 9125.3, options: 214.8, crypto: 180, events: 0, dayPL: 88.2, dayPct: 0.7, counts: { stocks: 4, options: 2, crypto: 1 } },
    'sharpe/holdings': { at: now, stocks: [
      { sym: 'AAPL', qty: 10, avg: 241, price: 247.1, value: 2471, cost: 2410, pl: 61, plPct: 2.53, dayPL: 18, dayPct: 0.73, weight: 19.5, sector: 'Technology', lo52: 169.2, hi52: 260.1 },
      { sym: 'VOO', qty: 4, avg: 570, price: 612.4, value: 2449.6, cost: 2280, pl: 169.6, plPct: 7.44, dayPL: 12, dayPct: 0.49, weight: 19.4, fund: 'S&P 500 fund', lo52: 480, hi52: 620 },
      { sym: 'XOM', qty: 20, avg: 110.2, price: 106.9, value: 2138, cost: 2204, pl: -66, plPct: -2.99, dayPL: -24, dayPct: -1.11, weight: 16.9, sector: 'Energy', div: { yield: 3.6 } },
      { sym: 'KO', qty: 30.12, avg: 64.8, price: 68.6, value: 2066.2, cost: 1951.8, pl: 114.4, plPct: 5.86, dayPL: 6, dayPct: 0.29, weight: 16.3, sector: 'Consumer goods', div: { yield: 2.9 } }
    ], crypto: [{ sym: 'ETH', name: 'Ethereum', qty: 0.05, price: 3600, value: 180, cost: 160, pl: 20, plPct: 12.5, dayPL: 4 }] },
    'sharpe/stockhist': { bySym: { AAPL: Array.from({ length: 60 }, function (_, i) { return [i, 200 + i * 0.8 + Math.sin(i / 3) * 6]; }) } },
    'sharpe/options': { at: now, items: [
      { id: 'o1', sym: 'XOM', type: 'put', side: 'short', strike: 106, exp: '2027-01-23', qty: 1, costPer: 140, mark: 0.9, value: -90, cost: -140, pl: 50, plPct: 35.7, dte: 35, breakEven: 104.6, opened: dayOf(t(5)), delta: -0.28 },
      { id: 'o2', sym: 'MSFT', type: 'call', side: 'long', strike: 520, exp: '2027-01-16', qty: 1, costPer: 42, mark: 0.55, value: 55, cost: 42, pl: 13, plPct: 30.9, dte: 28, breakEven: 520.42, opened: dayOf(t(4)), delta: 0.12 }
    ] },
    'sharpe/dates': { at: now, items: [
      { sym: 'MSFT', date: '2027-01-16', kind: 'expiry', text: 'MSFT $520 call (long) expires' },
      { sym: 'KO', date: '2027-01-20', kind: 'dividend', text: 'KO goes ex-dividend' },
      { sym: 'AAPL', date: '2027-01-29', kind: 'earnings', text: 'AAPL earnings after the close', tentative: true }
    ] },
    'sharpe/pnl': { since: '2025-06', total: months.reduce(function (a, m) { return a + m.g; }, 0), wins: 41, losses: 12, avgWin: 61.2, avgLoss: -33.4, best: { d: '2026-08-11', g: 410.5, sym: 'AMD' }, worst: { d: '2026-03-02', g: -188.1, sym: 'SNAP' }, months: months },
    'sharpe/bench': { at: now, months: (function () { var o = [], c = 560, m = '2025-05'; for (var i = 0; i < 20; i++) { o.push({ m: m, close: Math.round(c * 100) / 100 }); c *= 1 + Math.sin(i) * 0.02 + 0.009; var p = m.split('-'), y = +p[0], n = +p[1] + 1; if (n > 12) { n = 1; y++; } m = y + '-' + (n < 10 ? '0' : '') + n; } return o; })() },
    'sharpe/balances': { months: (function () { var o = [], b = 0, m = '2025-06'; for (var i = 0; i < 18; i++) { var dep = i === 0 ? 8000 : i % 4 === 0 ? 1000 : 0, st = b; b = st + dep + Math.round((Math.sin(i * 1.3) * 160 + 110) * 100) / 100; o.push({ m: m, start: Math.round(st * 100) / 100, end: Math.round(b * 100) / 100, dep: dep, wd: 0 }); var p = m.split('-'), y = +p[0], n = +p[1] + 1; if (n > 12) { n = 1; y++; } m = y + '-' + (n < 10 ? '0' : '') + n; } return o; })() },
    'sharpe/history': { points: hist },
    'sharpe/notes': { byId: { op_c: { text: 'Rolled down and out for more credit; happy to own XOM near $100.', at: now } } },
    'sharpe/activity': { items: act }
  };
  var roster = { members: members.map(function (m, i) { return { id: m.id, name: m.name, hasPin: i !== 5, owner: i === 0 }; }) };
  var real = window.fetch;
  window.fetch = function (url, opts) {
    var m = /\/rest\/v1\/rpc\/([a-z_]+)/.exec(String(url));
    if (!m) return real.apply(this, arguments);
    var fn = m[1], out = { ok: true }, a = {}; try { a = JSON.parse((opts && opts.body) || '{}'); } catch (e) {}
    if (fn === 'fm_roster') out = roster;
    else if (fn === 'fm_login') out = { error: 'wrong_pin', left: 4 };
    else if (fn === 'fm_pull') out = { full: true, seq: 1, me: { m: 'm1', u: 'u_m1', r: 'owner', n: 'Alex', s: true }, docs: docs };
    else if (fn === 'fm_sharpe') out = { full: true, seq: 1, docs: Object.keys(sharpe).map(function (p) { return { p: p, d: sharpe[p] }; }) };
    else if (fn === 'fm_sharpe_note') out = { error: 'preview' };
    else if (fn === 'fm_my_page') { var rws = [
      { d: '2026-12-15', sym: 'AMD', desc: 'Advanced Micro Devices', code: 'SELL', qty: 5, price: 150, amt: 750 },
      { d: '2026-12-10', sym: 'F', desc: 'F 1/16/2027 Put $11.00', code: 'STO', qty: 2, price: 0.3, amt: 59.9 },
      { d: '2026-12-03', sym: 'F', desc: 'F 12/5/2026 Put $11.00', code: 'BTC', qty: 2, price: 0.2, amt: -40.1 },
      { d: '2026-11-20', sym: 'F', desc: 'F 12/5/2026 Put $11.00', code: 'STO', qty: 2, price: 0.45, amt: 89.9 },
      { d: '2026-10-15', sym: 'AMD', desc: 'Advanced Micro Devices', code: 'BUY', qty: 10, price: 120, amt: -1200 },
      { d: '2026-10-02', sym: 'KO', desc: 'Cash dividend', code: 'CDIV', qty: 0, price: 0, amt: 12.4 },
      { d: '2026-09-01', sym: '', desc: 'ACH Deposit', code: 'ACH', qty: 0, price: 0, amt: 3000 } ];
      out = a.p_member === 'm1' ? { trades: rws, lastUpload: new Date(now - 9 * D).toISOString(), viewers: ['m2'], canSee: ['m2'] } : { trades: rws.slice(0, 4).concat(rws.slice(5)) }; }
    else if (fn === 'fm_sharpe_seen') out = { views: { op_a: ['m1', 'm2', 'm3'], op_b: ['m1'] } };
    else if (fn === 'fm_my_share' || fn === 'fm_my_upload' || fn === 'fm_my_clear') out = { error: 'preview' };
    return new Promise(function (r) { setTimeout(function () { r(new Response(JSON.stringify(out), { status: 200, headers: { 'Content-Type': 'application/json' } })); }, 250); });
  };
})();
