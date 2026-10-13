-- =====================================================================
-- NOTEBOOK 2 · Quarter-end close tracker
-- Who:   accounting / CFO, daily during the 45-90 days after quarter-end
-- Replaces: the spreadsheet of "which GP statements are still missing"
--           and the email chase that goes with it
-- Parameters: each cell starts with a `params` CTE. Set quarter_end to
--   the quarter you're closing and as_of to "today" (or any past date
--   to replay how a previous close went).
-- =====================================================================


-- ── Cell 0 ───────────────────────────────────────────────────────────
use halyard;


-- ── Cell 1 · Headline: how complete is the close? ────────────────────
with params as (select date '2026-06-30' as quarter_end, date '2026-08-20' as as_of)
select s.quarter_end,
       (select as_of from params)                                              as as_of,
       count(*)                                                                as expected,
       count(*) filter (where s.first_received <= (select as_of from params))  as received,
       count(*) filter (where s.first_received >  (select as_of from params))  as missing,
       round(count(*) filter (where s.first_received <= (select as_of from params)) / count(*), 3) as pct_complete,
       (select as_of from params) - s.quarter_end                              as days_since_quarter_end
from mart.v_statement_status s
where s.quarter_end = (select quarter_end from params)
group by s.quarter_end;


-- ── Cell 2 · The chase list: missing statements by GP ────────────────
-- Sorted by GP so one email covers all of a GP's missing funds.
-- typical_days = how long this GP usually takes (last 8 quarters).
with params as (select date '2026-06-30' as quarter_end, date '2026-08-20' as as_of),
typical as (
    select gp_name, round(median(days_to_receive)) as typical_days
    from mart.v_statement_status
    where quarter_end >= (select quarter_end from params) - interval 2 year
    group by all
)
select s.gp_name, s.fund_name, s.asset_name,
       (select as_of from params) - s.quarter_end    as days_outstanding,
       t.typical_days,
       case when (select as_of from params) - s.quarter_end > t.typical_days
            then 'LATE vs. usual' else 'within normal' end as status
from mart.v_statement_status s
join typical t using (gp_name)
where s.quarter_end = (select quarter_end from params)
  and s.first_received > (select as_of from params)
order by s.gp_name, s.asset_name;


-- ── Cell 3 · GP report cards: who is consistently slow? ──────────────
-- Use this to set expectations with the CFO and to prioritize chasing.
select gp_name,
       count(*)                                  as statements,
       round(avg(days_to_receive))               as avg_days,
       max(days_to_receive)                      as worst_days,
       round(avg(was_restated::int), 3)          as restatement_rate
from mart.v_statement_status
where quarter_end >= date '2024-06-30'
group by all
order by avg_days desc;


-- ── Cell 4 · Arrival curve: % received by days after quarter-end ─────
-- Chart this (x = days_after_qe, one line per quarter). It shows when a
-- close is realistically "done" and whether this quarter is behind.
select s.quarter_end, k.days_after_qe,
       round(count(*) filter (where s.days_to_receive <= k.days_after_qe) / count(*), 3) as pct_received
from mart.v_statement_status s
cross join (select unnest(range(30, 121, 5)) as days_after_qe) k
where s.quarter_end in (select distinct quarter_end from mart.v_statement_status order by quarter_end desc limit 4)
group by all
order by s.quarter_end, k.days_after_qe;


-- ── Cell 5 · Restatements received since the last close ──────────────
-- Prior-quarter NAVs that changed after we reported them. Accounting
-- decides whether to true up; the warehouse just keeps both versions.
with params as (select date '2026-03-31' as last_close_quarter, date '2026-08-20' as as_of)
select s.fund_name, s.asset_name, s.quarter_end, s.latest_version, s.last_received,
       round(v1.reported_nav_usd, 0)                          as nav_as_first_reported,
       round(vl.reported_nav_usd, 0)                          as nav_latest,
       round(vl.reported_nav_usd - v1.reported_nav_usd, 0)    as change_usd
from mart.v_statement_status s
join core.fct_asset_valuation v1 on v1.asset_key = s.asset_key
     and v1.as_of_date_key = cast(strftime(s.quarter_end, '%Y%m%d') as int) and v1.version = 1
join core.fct_asset_valuation vl on vl.asset_key = s.asset_key
     and vl.as_of_date_key = v1.as_of_date_key and vl.is_latest
where s.was_restated
  and s.quarter_end <= (select last_close_quarter from params)
  and s.last_received > (select last_close_quarter from params) + interval 45 day
  and s.last_received <= (select as_of from params)
order by abs(change_usd) desc;


-- ── Cell 6 · Close readiness by fund ─────────────────────────────────
-- A fund is ready to report when statements are in AND recons tie.
with params as (select date '2026-06-30' as quarter_end, date '2026-08-20' as as_of),
stmts as (
    select fund_key, fund_name,
           count(*) as expected,
           count(*) filter (where first_received <= (select as_of from params)) as received
    from mart.v_statement_status
    where quarter_end = (select quarter_end from params)
    group by all
),
recon as (
    select fund_key, count(*) as recon_breaks from (
        select fund_key, quarter_end from audit.recon_investments_fv_gl
        union all select fund_key, quarter_end from audit.recon_realized_gain_gl
        union all select fund_key, quarter_end from audit.recon_contributions_gl
    ) x
    where quarter_end = (select quarter_end from params)
    group by all
)
select s.fund_name, s.received || ' / ' || s.expected as statements_in,
       coalesce(r.recon_breaks, 0) as recon_breaks,
       case when s.received = s.expected and coalesce(r.recon_breaks, 0) = 0 then 'READY'
            when s.received < s.expected then 'waiting on statements'
            else 'statements in, recon breaks' end as status
from stmts s left join recon r using (fund_key)
order by s.fund_name;
