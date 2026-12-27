-- 028: the Family Office's weekly close runs by itself (applied live 2026-12-27).
-- Every 5 minutes pg_cron closes any finished week that isn't closed yet; a week ends Monday 12:00 AM New York time,
-- so each week's half lands within 5 minutes of Sunday 11:59 PM. fm.fo_close_due() does nothing in between.
create extension if not exists pg_cron;
select cron.schedule('fo-week-close', '*/5 * * * *', $$select fm.fo_close_due()$$);
