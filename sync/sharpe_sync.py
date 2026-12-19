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
        b = by_month.setdefault(dt.datetime.fromtimestamp(tm / 1000, ET).strftime('%Y-%m'), [0.0, 0])
        b[0] += g
        b[1] += 1
    y, mo = map(int, dt.datetime.fromtimestamp(pnl_rows[0][0] / 1000, ET).strftime('%Y-%m').split('-'))
    end_m, months = now.strftime('%Y-%m'), []
    while True:
        key = f"{y:04d}-{mo:02d}"
        b = by_month.get(key, [0.0, 0])
        months.append({'m': key, 'g': r2(b[0]), 'n': b[1]})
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
      + (f", fm.put('sharpe/pnl', {lit(pnl_doc)}) as pnl_v" if pnl_doc else '') + ';')
print(f"-- total {money(total)}, day {money(day_pl)}, {len(stocks)} stocks, {len(options)} options, "
      f"{len(crypto)} crypto, {len(activity)} trades in window", file=sys.stderr)
