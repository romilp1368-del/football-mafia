"""Build the Sharpe Money follow page's data from saved Robinhood tool results.

Usage: python3 sharpe_sync.py <input dir> > out.sql

The input dir holds the raw JSON results of the Robinhood connector, one file each (a missing optional file is skipped):
  portfolio.json      get_portfolio
  positions.json      get_equity_positions
  options.json        get_option_positions (nonzero=true)
  opt_instruments.json get_option_instruments (ids of the open options)
  opt_quotes.json     get_option_quotes (same ids)
  quotes.json         get_equity_quotes (held symbols plus SPY)
  crypto.json         get_crypto_positions          (optional)
  crypto_quotes.json  get_crypto_quotes             (optional)
  orders_eq.json      get_equity_orders  (recent)   (optional)
  orders_opt.json     get_option_orders  (recent)   (optional)
  orders_crypto.json  get_crypto_orders  (recent)   (optional)
  earnings_*.json     get_earnings_calendar windows (optional)
  pnl_*.json          get_pnl_trade_history pages: span=all, asset_classes equity/option/crypto (optional)
  orders_opt_all.json get_option_orders, every page (all history; for the wheel tracker) (optional)
  fundamentals.json   get_equity_fundamentals for held symbols (sectors, dividends) (optional)
  spy_hist.json       get_equity_historicals SPY, interval month, from 2024-11-01 (optional)
  quotes.json may also hold the watchlist and copied-trade symbols (select fm.sharpe_extra_symbols())

Prints one SQL statement for the Supabase project: it replaces sharpe/summary, sharpe/holdings, sharpe/options and
sharpe/dates, merges new trades into sharpe/activity and adds today's point to sharpe/history.
"""
import datetime as dt
import glob
import json
import os
import sys
from zoneinfo import ZoneInfo

ET = ZoneInfo('America/New_York')
SRC = sys.argv[1]
TAG = '$SHARPE$'


def load(name, required=False):
    p = os.path.join(SRC, name)
    if not os.path.exists(p):
        if required:
            sys.exit(f'missing {name}')
        return None
    j = json.load(open(p, encoding='utf-8'))
    return j.get('data', j) if isinstance(j, dict) else j


def num(x, default=0.0):
    try:
        return float(x)
    except (TypeError, ValueError):
        return default


def r2(x):
    return round(x + 0.0, 2)


def ms(ts):
    if not ts:
        return None
    t = dt.datetime.fromisoformat(str(ts).replace('Z', '+00:00'))
    if t.tzinfo is None:
        t = t.replace(tzinfo=dt.timezone.utc)
    return int(t.timestamp() * 1000)


def et_day(msv):
    return dt.datetime.fromtimestamp(msv / 1000, ET).strftime('%Y-%m-%d')


now = dt.datetime.now(ET)
today = now.strftime('%Y-%m-%d')
now_ms = int(now.timestamp() * 1000)

# ---------- account totals ----------
pf = load('portfolio.json', True)
total = num(pf.get('total_value'))
cash = num(pf.get('cash'))
bp = num((pf.get('buying_power') or {}).get('buying_power'))

# ---------- stocks ----------
quotes = {}
for r in (load('quotes.json', True) or {}).get('results', []):
    q = r.get('quote') or {}
    sym = r.get('symbol') or q.get('symbol')
    last = num(q.get('last_trade_price'))
    prev = num(q.get('adjusted_previous_close')) or num(q.get('previous_close'))
    quotes[sym] = (last, prev)

stocks, day_pl = [], 0.0
for p in (load('positions.json', True) or {}).get('positions', []):
    qty = num(p.get('quantity'))
    if qty == 0:
        continue
    sym = p['symbol']
    avg = num(p.get('average_buy_price'))
    last, prev = quotes.get(sym, (avg, avg))
    value, cost = qty * last, qty * avg
    dpl = qty * (last - prev) if prev else 0.0
    day_pl += dpl
    stocks.append({'sym': sym, 'qty': round(qty, 6), 'avg': r2(avg), 'price': r2(last), 'prev': r2(prev),
                   'value': r2(value), 'cost': r2(cost), 'pl': r2(value - cost),
                   'plPct': round((value - cost) / cost * 100, 2) if cost else None,
                   'dayPL': r2(dpl), 'dayPct': round((last - prev) / prev * 100, 2) if prev else None})

# ---------- options ----------
inst = {i['id']: i for i in (load('opt_instruments.json') or {}).get('instruments', [])}
oq = {}
for r in (load('opt_quotes.json') or {}).get('results', []):
    q = r.get('quote') or {}
    oq[q.get('instrument_id')] = (num(q.get('mark_price')), num(q.get('previous_close_price')), num(q.get('break_even_price')) or None)
options = []
for p in (load('options.json') or {}).get('positions', []):
    qty = num(p.get('quantity'))
    if qty == 0:
        continue
    i = inst.get(p['option_id'], {})
    mult = num(p.get('trade_value_multiplier'), 100) or 100
    mark, prev, be = oq.get(p['option_id'], (0.0, 0.0, None))
    short = p.get('type') == 'short'
    sign = -1 if short else 1
    cost_per = num(p.get('average_price'))          # dollars per contract
    value = sign * mark * mult * qty
    cost = sign * cost_per * qty
    dpl = sign * (mark - prev) * mult * qty if prev else 0.0
    day_pl += dpl
    exp = p.get('expiration_date') or i.get('expiration_date')
    dte = (dt.date.fromisoformat(exp) - now.date()).days if exp else None
    options.append({'id': p['option_id'], 'sym': p.get('chain_symbol') or i.get('chain_symbol'),
                    'type': i.get('type') or '', 'side': 'short' if short else 'long',
                    'strike': num(i.get('strike_price')), 'exp': exp, 'qty': round(qty, 4),
                    'costPer': r2(cost_per), 'mark': round(mark, 4), 'prev': round(prev, 4),
                    'value': r2(value), 'cost': r2(cost), 'pl': r2(value - cost),
                    'plPct': round((value - cost) / abs(cost) * 100, 2) if cost else None,
                    'dayPL': r2(dpl), 'dte': dte, 'breakEven': be,
                    'opened': (p.get('opened_at') or '')[:10]})
options.sort(key=lambda o: (o['exp'] or '', o['sym'] or ''))

# ---------- crypto ----------
cq = {}
for r in (load('crypto_quotes.json') or {}).get('results', []):
    s = (r.get('symbol') or '').replace('-', '')
    cq[s] = (num(r.get('mark_price')), num(r.get('open_price')))
crypto = []
for c in (load('crypto.json') or {}).get('results', []):
    qty = num(c.get('quantity'))
    code = (c.get('currency') or {}).get('code', '')
    mark, opn = cq.get(code + 'USD', (0.0, 0.0))
    value = qty * mark
    if value < 0.01:
        continue
    cost = sum(num(b.get('direct_cost_basis')) + num(b.get('intraday_cost_basis')) for b in c.get('cost_bases') or [])
    dpl = qty * (mark - opn) if opn else 0.0
    day_pl += dpl
    crypto.append({'sym': code, 'name': (c.get('currency') or {}).get('name', code), 'qty': qty,
                   'price': r2(mark), 'value': r2(value), 'cost': r2(cost), 'pl': r2(value - cost),
                   'plPct': round((value - cost) / cost * 100, 2) if cost else None, 'dayPL': r2(dpl)})

for s in stocks:
    s['weight'] = round(s['value'] / total * 100, 2) if total else None

# ---------- sectors and dividends (fundamentals.json) ----------
FUND_LABEL = {'VOO': 'S&P 500 fund', 'SPY': 'S&P 500 fund', 'VTI': 'Total US market fund', 'EWZ': 'Brazil fund', 'QQQ': 'Nasdaq-100 fund',
              'QQQM': 'Nasdaq-100 fund', 'SCHD': 'Dividend fund', 'SCHG': 'Growth fund', 'VUG': 'Growth fund', 'IBB': 'Biotech fund',
              'INDA': 'India fund', 'FXI': 'China fund', 'XLE': 'Energy fund', 'EWZS': 'Brazil small-cap fund'}
fund = {f.get('symbol'): f for f in (load('fundamentals.json') or {}).get('results', [])}
for st in stocks:
    f = fund.get(st['sym']) or {}
    sec = f.get('sector') or ''
    if st['sym'] in FUND_LABEL or sec == 'Miscellaneous' or 'Fund' in (f.get('industry') or ''):
        sec = 'Funds'
    st['sector'] = sec or 'Other'
    if st['sym'] in FUND_LABEL:
        st['fund'] = FUND_LABEL[st['sym']]
    dy = num(f.get('dividend_yield'), None)
    freq = f.get('distribution_frequency') or ''
    if dy and dy > 0 and freq and freq != 'No Frequency':
        st['div'] = {'yield': round(dy, 3), 'perShare': num(f.get('dividend_per_share'), None), 'freq': freq,
                     'ex': f.get('ex_dividend_date'), 'pay': f.get('payable_date'), 'annual': r2(st['value'] * dy / 100)}

# ---------- S&P 500 month by month (spy_hist.json), for the monthly report card ----------
bench = None
sh = load('spy_hist.json')
if sh:
    bars = next((r.get('bars') or [] for r in sh.get('results', []) if r.get('symbol') == 'SPY'), [])
    bm = [{'m': b['begins_at'][:7], 'close': round(num(b.get('close_price')), 2)} for b in bars if b.get('begins_at')]
    spy_now = quotes.get('SPY', (None, None))[0]
    if spy_now and (not bm or bm[-1]['m'] < today[:7]):
        bm.append({'m': today[:7], 'close': round(spy_now, 2), 'partial': True})
    bench = {'at': now_ms, 'months': bm}

# ---------- last prices for the watchlist and copied trades ----------
quotes_doc = {'at': now_ms, 'q': {k: {'p': r2(v[0]), 'prev': r2(v[1])} for k, v in quotes.items() if v[0]}}

summary = {
    'at': now_ms, 'asOf': now.strftime('%Y-%m-%dT%H:%M'), 'total': r2(total), 'cash': r2(cash), 'buyingPower': r2(bp),
    'stocks': r2(num(pf.get('equity_value'))), 'options': r2(num(pf.get('options_value'))),
    'crypto': r2(num(pf.get('crypto_value'))), 'events': r2(num(pf.get('event_contracts_value'))),
    'dayPL': r2(day_pl), 'dayPct': round(day_pl / (total - day_pl) * 100, 2) if total - day_pl else None,
    'counts': {'stocks': len(stocks), 'options': len(options), 'crypto': len(crypto)},
}

# ---------- upcoming dates ----------
dates = []
for o in options:
    if o['exp'] and o['exp'] >= today:
        strike = ('%g' % o['strike'])
        dates.append({'date': o['exp'], 'kind': 'expiry', 'sym': o['sym'],
                      'text': f"{o['sym']} ${strike} {o['type']} ({o['side']}) expires"})
held = {s['sym'] for s in stocks} | {o['sym'] for o in options}
for st in stocks:
    dv = st.get('div')
    if dv and dv.get('ex') and dv['ex'] >= today:
        dates.append({'date': dv['ex'], 'kind': 'dividend', 'sym': st['sym'],
                      'text': f"{st['sym']} goes ex-dividend" + (f" (about ${dv['perShare'] * st['qty']:,.2f} for this account)" if dv.get('perShare') else '')})
for f in sorted(glob.glob(os.path.join(SRC, 'earnings_*.json'))):
    j = json.load(open(f, encoding='utf-8'))
    for e in (j.get('data', j) or {}).get('results', []):
        rep = e.get('report') or {}
        d = rep.get('date')
        if not d or d < today or e.get('symbol') not in held or (e.get('eps') or {}).get('actual') is not None:
            continue
        dates.append({'date': d, 'kind': 'earnings', 'sym': e['symbol'],
                      'text': f"{e['symbol']} earnings" + {'am': ' before the open', 'pm': ' after the close'}.get(rep.get('timing'), ''),
                      'tentative': rep.get('verified') is False})
seen = set()
dates = [x for x in sorted(dates, key=lambda x: (x['date'], x['kind'], x['sym'])) if not ((x['date'], x['text']) in seen or seen.add((x['date'], x['text'])))]

# ---------- trades ----------
def money(x):
    return f"${x:,.2f}"


def strike_txt(s):
    s = num(s)
    return f"${s:g}" if s == int(s) else f"${s:.2f}"


def exp_txt(d):
    try:
        x = dt.date.fromisoformat(d)
        return x.strftime('%b %-d') + ('' if x.year == now.year else x.strftime(" '%y"))
    except Exception:
        return d or ''


activity = []
for o in (load('orders_eq.json') or {}).get('orders', []):
    qty = num(o.get('cumulative_quantity'))
    if qty <= 0 or o.get('state') not in ('filled', 'partially_filled_rest_cancelled', 'partially_filled'):
        continue
    ex = o.get('executions') or []
    t = ms(o.get('last_transaction_at') or (ex[-1]['timestamp'] if ex else o.get('created_at')))
    price = num(o.get('average_price')) or (sum(num(e['price']) * num(e['quantity']) for e in ex) / qty if ex else 0)
    amount = qty * price
    drip = o.get('placed_agent') == 'drip'
    side = o.get('side')
    verb = 'Reinvested dividend in' if drip else ('Bought' if side == 'buy' else 'Sold')
    q = f"{qty:g}" if qty == int(qty) else f"{qty:.{4 if qty >= 0.0001 else 6}f}".rstrip('0').rstrip('.')
    activity.append({'id': 'eq_' + o['id'], 'at': t, 'day': et_day(t), 'kind': 'stock', 'sym': o.get('symbol'),
                     'side': side, 'qty': qty, 'price': round(price, 4), 'amount': r2(amount),
                     'fees': r2(num(o.get('fees'))), 'drip': drip,
                     **({'auto': True} if o.get('placed_agent') == 'recurring' else {}),
                     'title': f"{verb} {q} {o.get('symbol')} @ {money(price)}",
                     'cash': r2(-amount if side == 'buy' else amount)})

for o in (load('orders_opt.json') or {}).get('orders', []):
    if o.get('state') not in ('filled', 'partially_filled'):
        continue
    legs = o.get('legs') or []
    qty = num(o.get('processed_quantity')) or num(o.get('quantity'))
    if qty <= 0 or not legs:
        continue
    t = None
    for lg in legs:
        for e in lg.get('executions') or []:
            t = max(t or 0, ms(e.get('timestamp')) or 0)
    t = t or ms(o.get('updated_at') or o.get('created_at'))
    prem = num(o.get('processed_premium')) or num(o.get('premium'))
    credit = o.get('direction') == 'credit'
    parts = []
    for lg in legs:
        verb = {('sell', 'open'): 'Sold to open', ('buy', 'close'): 'Bought to close',
                ('buy', 'open'): 'Bought to open', ('sell', 'close'): 'Sold to close'}.get((lg.get('side'), lg.get('position_effect')), lg.get('side', ''))
        parts.append(f"{verb} {qty:g} {o.get('chain_symbol')} {strike_txt(lg.get('strike_price'))} {lg.get('option_type')} · {exp_txt(lg.get('expiration_date'))}")
    strat = (o.get('opening_strategy') or o.get('closing_strategy') or '').replace('_', ' ')
    activity.append({'id': 'op_' + o['id'], 'at': t, 'day': et_day(t), 'kind': 'option', 'sym': o.get('chain_symbol'),
                     'side': 'credit' if credit else 'debit', 'qty': qty, 'price': round(num(o.get('price')), 4),
                     'amount': r2(prem), 'strategy': strat, 'title': ' + '.join(parts),
                     'legs': [{'side': lg.get('side'), 'effect': lg.get('position_effect'), 'type': lg.get('option_type'),
                               'strike': num(lg.get('strike_price')), 'exp': lg.get('expiration_date')} for lg in legs],
                     'cash': r2(prem if credit else -prem)})

for o in (load('orders_crypto.json') or {}).get('results', []):
    qty = num(o.get('cumulative_quantity'))
    if qty <= 0 or o.get('state') not in ('filled', 'partially_filled'):
        continue
    t = ms(o.get('updated_at') or o.get('created_at'))
    notional = num(o.get('rounded_executed_notional')) or num(o.get('total_executed_notional'))
    side = o.get('side')
    code = o.get('currency_code')
    price = num(o.get('average_price'))
    activity.append({'id': 'cr_' + o['id'], 'at': t, 'day': et_day(t), 'kind': 'crypto', 'sym': code, 'side': side,
                     'qty': qty, 'price': r2(price), 'amount': r2(notional),
                     'title': f"{'Bought' if side == 'buy' else 'Sold'} {money(notional)} of {code} @ {money(price)}",
                     'cash': r2(-notional if side == 'buy' else notional)})

activity.sort(key=lambda a: a['at'] or 0, reverse=True)

# realized profit on closed trades since the account started (stocks, options, crypto; never event contracts)
pnl_doc = None
pnl_rows, pnl_seen = [], set()
for p in sorted(glob.glob(os.path.join(SRC, 'pnl_*.json'))):
    try:
        j = json.load(open(p, encoding='utf-8'))
    except Exception:
        continue
    d = j.get('data', j) if isinstance(j, dict) else {}
    for t in d.get('trades') or []:
        k = (t.get('timestamp'), t.get('symbol'), t.get('quantity'), t.get('price'), t.get('realized_gain'))
        g = num(t.get('realized_gain'), None)
        tm = ms(t.get('timestamp'))
        if k in pnl_seen or g is None or not tm:
            continue
        pnl_seen.add(k)
        pnl_rows.append((tm, (t.get('symbol') or '').strip(), g))
if pnl_rows:
    pnl_rows.sort()
    by_month = {}
    for tm, sym, g in pnl_rows:
        b = by_month.setdefault(dt.datetime.fromtimestamp(tm / 1000, ET).strftime('%Y-%m'), {'g': 0.0, 'n': 0, 'w': 0, 'best': None, 'worst': None})
        b['g'] += g
        b['n'] += 1
        b['w'] += 1 if g > 0 else 0
        if b['best'] is None or g > b['best'][2]:
            b['best'] = (tm, sym, g)
        if b['worst'] is None or g < b['worst'][2]:
            b['worst'] = (tm, sym, g)
    y, mo = map(int, dt.datetime.fromtimestamp(pnl_rows[0][0] / 1000, ET).strftime('%Y-%m').split('-'))
    end_m, months = now.strftime('%Y-%m'), []
    while True:
        key = f"{y:04d}-{mo:02d}"
        b = by_month.get(key)
        row = {'m': key, 'g': r2(b['g']) if b else 0.0, 'n': b['n'] if b else 0}
        if b:
            row['w'] = b['w']
            row['best'] = {'sym': b['best'][1], 'g': r2(b['best'][2])}
            if b['worst'][2] < 0:
                row['worst'] = {'sym': b['worst'][1], 'g': r2(b['worst'][2])}
        months.append(row)
        if key >= end_m:
            break
        y, mo = (y + 1, 1) if mo == 12 else (y, mo + 1)
    wins = [g for _, _, g in pnl_rows if g > 0]
    losses = [g for _, _, g in pnl_rows if g < 0]
    best = max(pnl_rows, key=lambda r: r[2])
    worst = min(pnl_rows, key=lambda r: r[2])
    pnl_doc = {'at': now_ms, 'since': months[0]['m'], 'total': r2(sum(r[2] for r in pnl_rows)), 'n': len(pnl_rows),
               'wins': len(wins), 'losses': len(losses),
               'avgWin': r2(sum(wins) / len(wins)) if wins else 0, 'avgLoss': r2(sum(losses) / len(losses)) if losses else 0,
               'best': {'sym': best[1], 'd': et_day(best[0]), 'g': r2(best[2])},
               'worst': {'sym': worst[1], 'd': et_day(worst[0]), 'g': r2(worst[2])},
               'months': months}

# ---------- wheel tracker: every option sold, how it ended and the premium kept (orders_opt_all.json + pnl_*.json) ----------
wheel_doc = None
allopt = (load('orders_opt_all.json') or {}).get('orders', [])
if allopt:
    def leg_cash(lg):
        ex = lg.get('executions') or []
        return (sum(num(e.get('price')) * num(e.get('quantity')) for e in ex) * 100, sum(num(e.get('quantity')) for e in ex),
                max((ms(e.get('timestamp')) or 0 for e in ex), default=0))
    shorts, closes = [], []
    for o in allopt:
        if o.get('state') not in ('filled', 'partially_filled'):
            continue
        for lg in o.get('legs') or []:
            amt, q, t = leg_cash(lg)
            if q <= 0:
                continue
            key = (o.get('chain_symbol'), lg.get('option_type'), num(lg.get('strike_price')), lg.get('expiration_date'))
            t = t or ms(o.get('created_at'))
            if lg.get('side') == 'sell' and lg.get('position_effect') == 'open':
                shorts.append({'key': key, 'q': q, 'left': q, 'credit': amt, 'at': t, 'debit': 0.0})
            elif lg.get('side') == 'buy' and lg.get('position_effect') == 'close':
                closes.append({'key': key, 'q': q, 'debit': amt, 'at': t})
    shorts.sort(key=lambda x: x['at'])
    closes.sort(key=lambda x: x['at'])
    for c in closes:
        rem = c['q']
        for sh_ in shorts:
            if rem <= 1e-9:
                break
            if sh_['key'] != c['key'] or sh_['left'] <= 1e-9 or sh_['at'] > c['at']:
                continue
            take = min(sh_['left'], rem)
            sh_['left'] -= take
            rem -= take
            sh_['debit'] += c['debit'] * take / c['q']
            sh_['closedAt'] = c['at']
    prow = []
    for pth in sorted(glob.glob(os.path.join(SRC, 'pnl_*.json'))):
        try:
            jj = json.load(open(pth, encoding='utf-8'))
        except Exception:
            continue
        for t in (jj.get('data', jj) if isinstance(jj, dict) else {}).get('trades') or []:
            if (t.get('side') or '') == '':
                prow.append({'sym': t.get('symbol'), 'd': (t.get('timestamp') or '')[:10], 'q': num(t.get('quantity')), 'p': num(t.get('price'), None)})

    def near(sym, exp, pred):
        e = dt.date.fromisoformat(exp)
        for r in prow:
            try:
                dd = dt.date.fromisoformat(r['d'])
            except ValueError:
                continue
            if r['sym'] == sym and 0 <= (dd - e).days <= 4 and pred(r):
                return True
        return False
    witems = []
    for sh_ in shorts:
        sym, typ, k, exp = sh_['key']
        kept = sh_['credit'] - sh_['debit']
        if sh_['left'] <= 1e-9:
            outcome, end = 'closed', sh_.get('closedAt')
        elif exp and exp >= today:
            outcome, end = 'open', None
        else:
            end = ms(exp + 'T21:00:00Z')
            if near(sym, exp, lambda r: r['p'] == 0 and abs(r['q'] - sh_['left']) < 1e-6):
                outcome = 'expired'
            elif typ == 'call' and near(sym, exp, lambda r: abs(r['q'] - 100 * sh_['left']) < 1e-6):
                outcome = 'called'
            elif typ == 'put':
                outcome = 'assigned'
            else:
                outcome = 'expired'
        coll = k * 100 * sh_['q']
        witems.append({'sym': sym, 'type': typ, 'strike': k, 'exp': exp, 'q': sh_['q'], 'opened': et_day(sh_['at']),
                       'end': et_day(end) if end else None, 'credit': r2(sh_['credit']), 'debit': r2(sh_['debit']), 'kept': r2(kept),
                       'ret': round(kept / coll * 100, 2) if coll else None, 'outcome': outcome,
                       'days': max(1, round((end - sh_['at']) / 86400000)) if end else None})
    by_m, by_w, by_sym = {}, {}, {}
    for t, amt, sym in [(x['at'], x['credit'], x['key'][0]) for x in shorts] + [(c['at'], -c['debit'], c['key'][0]) for c in closes]:
        d = dt.datetime.fromtimestamp(t / 1000, ET)
        mk, wk = d.strftime('%Y-%m'), (d - dt.timedelta(days=d.weekday())).strftime('%Y-%m-%d')
        by_m[mk] = by_m.get(mk, 0) + amt
        by_w[wk] = by_w.get(wk, 0) + amt
        by_sym[sym] = by_sym.get(sym, 0) + amt
    held_pos = {x['sym']: x for x in stocks}
    wsyms = []
    for sym in sorted(by_sym, key=lambda z: -by_sym[z]):
        its = [i for i in witems if i['sym'] == sym]
        done = [i for i in its if i['outcome'] != 'open']
        row = {'sym': sym, 'net': r2(by_sym[sym]), 'trades': len(its), 'done': len(done), 'wins': sum(1 for i in done if i['kept'] > 0),
               'assigned': sum(1 for i in its if i['outcome'] == 'assigned'), 'called': sum(1 for i in its if i['outcome'] == 'called'),
               'avgRet': round(sum(i['ret'] or 0 for i in done) / len(done), 2) if done else None}
        h = held_pos.get(sym)
        if h and h['qty'] >= 1:
            row.update({'shares': h['qty'], 'avg': h['avg'], 'adj': r2(h['avg'] - by_sym[sym] / h['qty'])})
        wsyms.append(row)
    wheel_doc = {'at': now_ms, 'total': r2(sum(by_sym.values())), 'months': [{'m': k2, 'net': r2(v)} for k2, v in sorted(by_m.items())],
                 'weeks': [{'w': k2, 'net': r2(v)} for k2, v in sorted(by_w.items())][-26:], 'symbols': wsyms,
                 'items': sorted(witems, key=lambda i: (i['opened'], i['exp'] or ''), reverse=True)}

point = {'d': today, 'v': r2(total), 'dayPL': r2(day_pl), 'spy': quotes.get('SPY', (None, None))[0]}


def lit(o):
    s = json.dumps(o, ensure_ascii=False, separators=(',', ':'))
    assert TAG not in s
    return f"{TAG}{s}{TAG}::jsonb"


print('select '
      f"fm.put('sharpe/summary', {lit(summary)}) as summary_v, "
      f"fm.put('sharpe/holdings', {lit({'at': now_ms, 'stocks': stocks, 'crypto': crypto})}) as holdings_v, "
      f"fm.put('sharpe/options', {lit({'at': now_ms, 'items': options})}) as options_v, "
      f"fm.put('sharpe/dates', {lit({'at': now_ms, 'items': dates})}) as dates_v, "
      f"fm.sharpe_activity_add({lit(activity)}) as new_trades, "
      f"fm.sharpe_history_add({lit(point)}) as history_point"
      + (f", fm.put('sharpe/pnl', {lit(pnl_doc)}) as pnl_v" if pnl_doc else '')
      + (f", fm.put('sharpe/wheel', {lit(wheel_doc)}) as wheel_v" if wheel_doc else '')
      + (f", fm.put('sharpe/bench', {lit(bench)}) as bench_v" if bench else '')
      + f", fm.put('sharpe/quotes', {lit(quotes_doc)}) as quotes_v" + ';')
print(f"-- total {money(total)}, day {money(day_pl)}, {len(stocks)} stocks, {len(options)} options, "
      f"{len(crypto)} crypto, {len(activity)} trades in window", file=sys.stderr)
