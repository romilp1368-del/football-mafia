-- Neel's and Shrey's paper accounts taken off Sharpe Money (asked 2026-12-21).
-- Not deleted: their deposits and the one logged trade stay stored. Unlinking the manager removes the two tabs from
-- Romil's Sharpe Money and blocks edits; to bring them back, set manager = 'm1' again.
update fm.paper_accounts set manager = 'retired:m1' where member_id in ('m4', 'm6') and manager = 'm1';
