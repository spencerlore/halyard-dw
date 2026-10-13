-- =====================================================================
-- NOTEBOOK 3 · Fund performance pack
-- Who:   CFO, partners, investor relations; quarterly, before LP reports
-- Replaces: rebuilding fund metrics and capital accounts in Excel every
--           quarter
-- Note:  every metric comes from mart.v_* views, so these numbers match
--        Power BI and anything an AI agent reports.
-- =====================================================================


-- ── Cell 0 ───────────────────────────────────────────────────────────
use halyard;


-- ── Cell 1 · Fund summary for the quarter ────────────────────────────
-- Paid-in, distributed and NAV in $mm. DPI = cash back / paid in;
-- TVPI = (cash back + NAV) / paid in. IRR is as of the LATEST quarter.
with params as (select date '2026-06-30' as quarter_end)
select p.fund_name, p.vintage_year,
       round(p.committed / 1e6, 1)    as committed_mm,
       round(p.paid_in / 1e6, 1)      as paid_in_mm,
       round(p.distributed / 1e6, 1)  as distributed_mm,
       round(p.nav / 1e6, 1)          as nav_mm,
       round(p.unfunded / 1e6, 1)     as unfunded_mm,
       p.pct_called, p.dpi, p.rvpi, p.tvpi,
       i.net_irr
from mart.v_fund_performance p
left join mart.v_fund_irr i using (fund_key)
where p.quarter_end = (select quarter_end from params)
order by p.vintage_year;


-- ── Cell 2 · TVPI and DPI over time (chart: line per fund) ───────────
-- Young funds show TVPI before DPI. Investors watch DPI catch up.
select quarter_end, fund_name, tvpi, dpi
from mart.v_fund_performance
where paid_in > 0
order by fund_name, quarter_end;


-- ── Cell 3 · NAV bridge for the quarter ──────────────────────────────
-- start NAV + purchases + calls paid - distributions received
--   + value change = end NAV.  The "what moved our NAV" table.
with params as (select date '2026-06-30' as quarter_end)
select fund_name,
       round(start_nav / 1e6, 2)               as start_nav_mm,
       round(purchases / 1e6, 2)               as purchases_mm,
       round(calls_paid / 1e6, 2)              as calls_paid_mm,
       round(-distributions_received / 1e6, 2) as distributions_mm,
       round(value_change / 1e6, 2)            as value_change_mm,
       round(end_nav / 1e6, 2)                 as end_nav_mm
from mart.v_fund_nav_bridge
where quarter_end = (select quarter_end from params)
order by fund_name;


-- ── Cell 4 · One LP's capital account statement ──────────────────────
-- Set investor_id. This is the roll-forward an LP sees each quarter.
with params as (select 'LP-0002' as investor_id, date '2026-06-30' as quarter_end)
select f.fund_name, i.legal_name, q.quarter_label,
       round(c.commitment_amount, 2)    as commitment,
       round(c.beginning_balance, 2)    as beginning_balance,
       round(c.contributions, 2)        as contributions,
       round(-c.distributions, 2)       as distributions,
       round(c.allocated_gain_loss, 2)  as net_income_allocated,
       round(c.ending_balance, 2)       as ending_balance,
       round(c.unfunded_commitment, 2)  as unfunded_commitment
from mart.fct_capital_account_qtr c
join core.dim_investor i using (investor_key)
join core.dim_fund f using (fund_key)
join mart.dim_quarter q using (quarter_key)
where i.investor_id = (select investor_id from params)
  and q.quarter_end = (select quarter_end from params);


-- ── Cell 5 · All LPs in a fund: what each put in and got back ────────
-- Used for LP questionnaires and to spot LPs with large unfunded balances.
with params as (select 'HSF-II' as fund_id, date '2026-06-30' as quarter_end),
cum as (
    select c.investor_key, sum(c.contributions) as paid_in, sum(c.distributions) as distributed
    from mart.fct_capital_account_qtr c
    join core.dim_fund f using (fund_key)
    join mart.dim_quarter q using (quarter_key)
    where f.fund_id = (select fund_id from params) and q.quarter_end <= (select quarter_end from params)
    group by all
)
select i.investor_id, i.legal_name, i.investor_type,
       round(c.commitment_amount / 1e6, 2)   as commitment_mm,
       round(cu.paid_in / 1e6, 2)            as paid_in_mm,
       round(cu.distributed / 1e6, 2)        as distributed_mm,
       round(c.ending_balance / 1e6, 2)      as nav_mm,
       round((cu.distributed + c.ending_balance) / nullif(cu.paid_in, 0), 3) as tvpi
from mart.fct_capital_account_qtr c
join core.dim_fund f using (fund_key)
join mart.dim_quarter q using (quarter_key)
join core.dim_investor i using (investor_key)
join cum cu using (investor_key)
where f.fund_id = (select fund_id from params) and q.quarter_end = (select quarter_end from params)
order by commitment_mm desc;


-- ── Cell 6 · Pre-publication tie-out (run before anything goes out) ──
-- LP-side NAV (sum of capital accounts) must equal portfolio NAV (sum
-- of holdings). Pennies of difference = allocation rounding; more = stop.
with params as (select date '2026-06-30' as quarter_end)
select p.fund_name,
       round(p.nav, 2)                  as lp_side_nav,
       round(b.end_nav, 2)              as portfolio_nav,
       round(p.nav - b.end_nav, 2)      as difference,
       case when abs(p.nav - b.end_nav) <= 100 then 'ties' else 'STOP: investigate' end as status
from mart.v_fund_performance p
join mart.v_fund_nav_bridge b using (fund_key, quarter_key)
where p.quarter_end = (select quarter_end from params)
order by p.fund_name;
