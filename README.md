# Sharpe Syndicate: Football Mafia + Sharpe Money

The pool's app: standings, picks, the worth chart and the group chat, open to the group without Claude.

**Link:** https://romilp1368-del.github.io/football-mafia/

## For players

1. Open the link and tap your name.
2. The first time, pick a 4-digit PIN (you type it twice). After that you just enter it.
3. Add it to your home screen so it opens like an app:
   - **iPhone:** Share button → **Add to Home Screen**
   - **Android:** browser menu (⋮) → **Add to Home screen** or **Install app**

Five wrong PINs in a row lock that name for 15 minutes; ten wrong in a day lock it for 24 hours. Forgot your PIN? Ask the owner to reset it.

## For the owner

- **More → You → Logins:** reset someone's PIN, sign them out, or switch them between **Can edit** and **View + chat**.
- Everything else (prices, picks, bonuses, slush fund, payouts) works the same as the old board.

## How it works

- `index.html` is the board itself. `fm.js` connects it to the database and runs the name + PIN sign-in.
- The data lives in a Supabase database (project `football-mafia`, id `qlswlduxyvayiiyqrqmf`). Nobody can read or change it without signing in with a PIN. The key in `config.js` is Supabase's publishable key, which is meant to be public.
- `db/schema.sql` is the database setup.
- The site is hosted free on GitHub Pages from this repo's `main` branch.

### Notes for Claude (updating the pool)

Use the Supabase connector's `execute_sql` on project `qlswlduxyvayiiyqrqmf`. Documents live in `fm.docs`, read through the view `fm.live` (`path`, `coll`, `id`, `data`, `version`):

- `pool/main`: name, members (with deposits), slush, awards, prizes, fine print
- `bets/<id>`: picks (status `vote` / `pending` / `open` / `won` / `lost` / `sold`; money in cents)
- `backs/<pick>__<member>`: who backs a pick and with how many contracts (`n`)
- `sells/<pick>__<member>`: requests to sell
- `hist/<id>`: chart points `{at, total, pot, players, ins}`
- `chat/<uid>`: each player's chat messages (`msgs`) and board posts (`bot`)

Write only through these functions, so open apps pick up the change within a few seconds:

- `select fm.put('bets/b123', '{...}'::jsonb)`: replace a document
- `select fm.patch('bets/b123', '{"now": 68, "updatedAt": 1797000000000}'::jsonb)`: merge fields (`{"__delete__": true}` removes one)
- `select fm.del('bets/b123')`: delete a document
- `select fm.bot('England vs Spain is over: picks settled.', 'win')`: post in the Results room as the board
