-- =====================================================================
-- STEP 7 · Gold views for the notebooks (+ tests)
--
-- Decision: metric logic lives HERE, in the warehouse, not in notebook
-- cells. Notebooks, Power BI and AI agents all read the same views, so
-- "TVPI" or "unfunded" means one thing everywhere.
--
-- Run after 05_checks.sql (this file extends audit.summary).
-- In MotherDuck: run `use halyard;` first (or your database name).
--
--   mart.v_fund_performance         fund x quarter: paid-in, distributed, NAV, DPI/RVPI/TVPI, unfunded
--   mart.v_fund_irr                 fund: net IRR to LPs at the latest quarter
--   mart.v_fund_nav_bridge          fund x quarter: start NAV + invested - distributions +/- value = end NAV
--   mart.v_holding_snapshot         holding x quarter with asset/GP attributes and QoQ change
--   mart.v_nav_rollforward          holding x quarter: implied return from statement-to-statement
--   mart.v_statement_status         holding x quarter: when statements arrived, restatements
--   mart.v_cash_position            fund x quarter: what we owe underlying funds vs. what LPs still owe us
--   mart.v_deal_position_performance  position: price paid, discount, results since purchase
-- =====================================================================

-- ---------------------------------------------------------------------
-- Fund performance, LP view. Grain: fund x quarter.
-- Flows are cumulative since inception; NAV and unfunded are balances.
-- Ratios are computed here from additive parts, never summed later.
-- ---------------------------------------------------------------------
create or replace view mart.v_fund_performance as
with lp as (
    select quarter_key, fund_key,
           sum(commitment_amount)   as committed,
           sum(contributions)       as contributions_qtd,
           sum(distributions)       as distributions_qtd,
           sum(ending_balance)      as nav,
           sum(unfunded_commitment) as unfunded
    from mart.fct_capital_account_qtr
    group by all
),
cum as (
    select *,
           sum(contributions_qtd) over w as paid_in,
           sum(distributions_qtd) over w as distributed
    from lp
    window w as (partition by fund_key order by quarter_key rows between unbounded preceding and current row)
)
select c.quarter_key, q.quarter_end, c.fund_key, f.fund_name, f.vintage_year,
       c.committed, c.contributions_qtd, c.distributions_qtd,
       c.paid_in, c.distributed, c.nav, c.unfunded,
       round(c.paid_in / nullif(c.committed, 0), 4)                 as pct_called,
       round(c.distributed / nullif(c.paid_in, 0), 4)               as dpi,
       round(c.nav / nullif(c.paid_in, 0), 4)                       as rvpi,
       round((c.distributed + c.nav) / nullif(c.paid_in, 0), 4)     as tvpi
from cum c
join mart.dim_quarter q using (quarter_key)
join core.dim_fund f using (fund_key);

-- ---------------------------------------------------------------------
-- Net IRR to LPs, per fund, at the latest quarter-end.
-- LP perspective: calls are money out (-), distributions money in (+),
-- and today's NAV is treated as a final distribution.
-- Method: evaluate NPV on a grid of rates (-50% to +100%, 0.01% steps)
-- and take the rate where NPV crosses zero. DuckDB has no XIRR, and at
-- Nimble's size this brute-force approach runs in well under a second.
-- ---------------------------------------------------------------------
create or replace view mart.v_fund_irr as
with latest as (select max(quarter_key) as qk, max(quarter_end) as qe from mart.v_fund_performance),
flows as (
    select l.fund_key, d.calendar_date as dt, -sum(l.amount) as cf      -- flip to LP perspective
    from core.fct_lp_cash_flow l
    join core.dim_date d on d.date_key = l.effective_date_key
    where d.calendar_date <= (select qe from latest)
    group by all
    union all
    select fund_key, (select qe from latest), nav
    from mart.v_fund_performance where quarter_key = (select qk from latest)
),
t as (
    select fund_key, cf::double as cf,
           (dt - min(dt) over (partition by fund_key)) / 365.0 as yrs
    from flows
),
grid as (select -0.5 + i * 0.0001 as r from range(0, 15001) g(i)),
npv as (
    select t.fund_key, g.r, sum(t.cf / pow(1 + g.r, t.yrs)) as npv
    from t cross join grid g
    group by all
),
crossing as (
    select fund_key, r, npv,
           lead(r)   over (partition by fund_key order by r) as r_next,
           lead(npv) over (partition by fund_key order by r) as npv_next
    from npv
)
select c.fund_key, f.fund_name, (select qe from latest) as as_of,
       round(c.r + (c.r_next - c.r) * c.npv / (c.npv - c.npv_next), 4) as net_irr
from crossing c
join core.dim_fund f using (fund_key)
where c.npv >= 0 and c.npv_next < 0
qualify row_number() over (partition by c.fund_key order by c.r) = 1;

-- ---------------------------------------------------------------------
-- NAV bridge per fund (portfolio side, USD). Grain: fund x quarter.
-- start NAV + purchases + calls paid - distributions received
--   + value change (the plug) = end NAV
-- ---------------------------------------------------------------------
create or replace view mart.v_fund_nav_bridge as
with h as (
    select quarter_key, fund_key,
           sum(reported_nav)    as end_nav,
           sum(contributed_qtd) as calls_paid,
           sum(distributed_qtd) as distributions_received
    from mart.fct_holding_nav_qtr group by all
),
p as (
    select close_quarter_key as quarter_key, fund_key, sum(purchase_price) as purchases
    from mart.fct_deal group by all
),
b as (
    select h.*, coalesce(p.purchases, 0) as purchases,
           coalesce(lag(h.end_nav) over (partition by h.fund_key order by h.quarter_key), 0) as start_nav
    from h left join p using (quarter_key, fund_key)
)
select b.quarter_key, q.quarter_end, b.fund_key, f.fund_name,
       b.start_nav, b.purchases, b.calls_paid, b.distributions_received,
       b.end_nav - b.start_nav - b.purchases - b.calls_paid + b.distributions_received as value_change,
       b.end_nav
from b
join mart.dim_quarter q using (quarter_key)
join core.dim_fund f using (fund_key);

-- ---------------------------------------------------------------------
-- Holding snapshot with attributes. Grain: holding (fund x asset) x quarter.
-- value_change_pct strips out cash flows, so it measures performance,
-- not just "NAV went up because we put more money in".
-- ---------------------------------------------------------------------
create or replace view mart.v_holding_snapshot as
with s as (
    select h.*,
           lag(h.reported_nav) over (partition by h.asset_key order by h.quarter_key) as prior_nav
    from mart.fct_holding_nav_qtr h
)
select s.quarter_key, q.quarter_end, s.fund_key, f.fund_name,
       s.asset_key, a.asset_name, a.asset_type, a.gp_name, a.gp_hq_country, a.vintage_year, a.asset_currency,
       s.reported_nav, s.prior_nav, s.contributed_qtd, s.distributed_qtd, s.unfunded, s.cost_basis,
       s.reported_nav - coalesce(s.prior_nav, 0) - s.contributed_qtd + s.distributed_qtd as value_change,
       round((s.reported_nav - s.prior_nav - s.contributed_qtd + s.distributed_qtd) / nullif(s.prior_nav, 0), 4)
                                                                                         as value_change_pct
from s
join mart.dim_quarter q using (quarter_key)
join core.dim_fund f using (fund_key)
join core.dim_asset a using (asset_key);

-- ---------------------------------------------------------------------
-- NAV roll-forward per statement, in LOCAL currency so FX moves don't
-- look like performance. A big implied return usually means a bad
-- extraction (a misread digit), not a great quarter.
-- Grain: holding x quarter (latest version).
-- ---------------------------------------------------------------------
create or replace view mart.v_nav_rollforward as
with v as (
    select v.fund_key, v.asset_key, d.calendar_date as as_of, v.reported_nav_local as nav,
           v.document_key
    from core.fct_asset_valuation v
    join core.dim_date d on d.date_key = v.as_of_date_key
    where v.is_latest
),
cf as (
    select a.asset_key, d.quarter_end,
           -sum(case when a.amount_local < 0 then a.amount_local else 0 end) as calls,
           sum(case when a.amount_local > 0 then a.amount_local else 0 end)  as dists
    from core.fct_asset_cash_flow a
    join core.dim_date d on d.date_key = a.effective_date_key
    group by all
),
r as (
    select v.*, lag(v.nav) over (partition by v.asset_key order by v.as_of) as prior_nav,
           coalesce(cf.calls, 0) as calls, coalesce(cf.dists, 0) as dists
    from v left join cf on cf.asset_key = v.asset_key and cf.quarter_end = v.as_of
)
select r.fund_key, r.asset_key, a.asset_name, r.as_of, r.prior_nav, r.calls, r.dists, r.nav,
       round((r.nav - r.prior_nav - r.calls + r.dists) / nullif(r.prior_nav, 0), 4) as implied_return,
       doc.sharepoint_url, doc.extraction_method
from r
join core.dim_asset a using (asset_key)
join core.dim_document doc using (document_key);

-- ---------------------------------------------------------------------
-- Statement arrival. Grain: holding x quarter.
-- The notebook compares these dates to a "today" you choose, so you can
-- replay any point in a past close.
-- ---------------------------------------------------------------------
create or replace view mart.v_statement_status as
with s as (
    select v.fund_key, v.asset_key, d.calendar_date                   as quarter_end,
           min(r.calendar_date) filter (where v.version = 1)          as first_received,
           max(r.calendar_date)                                       as last_received,
           max(v.version)                                             as latest_version
    from core.fct_asset_valuation v
    join core.dim_date d on d.date_key = v.as_of_date_key
    join core.dim_date r on r.date_key = v.received_date_key
    group by all
)
select s.fund_key, f.fund_name, s.asset_key, a.asset_name, a.gp_name,
       s.quarter_end, s.first_received, s.last_received, s.latest_version,
       s.latest_version > 1                    as was_restated,
       s.first_received - s.quarter_end        as days_to_receive
from s
join core.dim_fund f on f.fund_key = s.fund_key
join core.dim_asset a on a.asset_key = s.asset_key;

-- ---------------------------------------------------------------------
-- Cash position. Grain: fund x quarter.
--   owed_to_underlying  = unfunded commitments WE must still pay to GPs
--   callable_from_lps   = unfunded commitments OUR LPs must still pay us
--   coverage_ratio      = callable / owed  (below ~1.0 is a red flag;
--                         fees and expenses also draw on LP unfunded)
--   call_rate_qtd       = investment calls this quarter / owed at start
-- ---------------------------------------------------------------------
create or replace view mart.v_cash_position as
with owed as (
    select quarter_key, fund_key, sum(unfunded) as owed_to_underlying,
           sum(contributed_qtd) as asset_calls_qtd
    from mart.fct_holding_nav_qtr group by all
),
j as (
    select p.quarter_key, p.quarter_end, p.fund_key, p.fund_name,
           coalesce(o.owed_to_underlying, 0) as owed_to_underlying,
           coalesce(o.asset_calls_qtd, 0)    as asset_calls_qtd,
           p.unfunded                        as callable_from_lps,
           p.contributions_qtd               as lp_calls_qtd,
           p.distributions_qtd               as lp_distributions_qtd
    from mart.v_fund_performance p
    left join owed o using (quarter_key, fund_key)
)
select *,
       round(callable_from_lps / nullif(owed_to_underlying, 0), 2) as coverage_ratio,
       round(asset_calls_qtd / nullif(lag(owed_to_underlying) over (partition by fund_key order by quarter_key), 0), 4)
                                                                    as call_rate_qtd
from j;

-- ---------------------------------------------------------------------
-- Deal position performance at the latest quarter.
-- Grain: one row per position bought.
-- moic_since_purchase = (distributions received + current NAV)
--                       / (price paid + calls paid since)
-- ---------------------------------------------------------------------
create or replace view mart.v_deal_position_performance as
with latest as (select max(quarter_key) as qk from mart.fct_holding_nav_qtr),
since as (
    select asset_key,
           sum(contributed_qtd) as calls_since,
           sum(distributed_qtd) as distributions_since
    from mart.fct_holding_nav_qtr group by all
),
now as (
    select asset_key, reported_nav as current_nav
    from mart.fct_holding_nav_qtr where quarter_key = (select qk from latest)
)
select p.deal_id, p.deal_type, f.fund_name, a.asset_name, a.asset_type, a.gp_name, a.vintage_year,
       s.seller_name, s.seller_type,
       cd.calendar_date                                          as close_date,
       rd.calendar_date                                          as reference_date,
       year(cd.calendar_date) - a.vintage_year                   as fund_age_at_purchase,
       p.reference_nav_usd, p.purchase_price_usd,
       round(1 - p.purchase_price_usd / nullif(p.reference_nav_usd, 0), 4) as discount_to_nav,
       si.calls_since, si.distributions_since, n.current_nav,
       round((si.distributions_since + n.current_nav)
             / nullif(p.purchase_price_usd + si.calls_since, 0), 3)        as moic_since_purchase,
       round((current_date - cd.calendar_date) / 365.25, 1)                as years_held
from core.fct_deal_position p
join core.dim_fund f       using (fund_key)
join core.dim_asset a      using (asset_key)
join core.dim_seller s     using (seller_key)
join core.dim_date cd      on cd.date_key = p.close_date_key
join core.dim_date rd      on rd.date_key = p.reference_date_key
join since si              using (asset_key)
join now n                 using (asset_key);

-- =====================================================================
-- Tests for the new views (same pattern: rows returned = failures)
-- =====================================================================
create or replace view audit.grain_v_fund_performance as
select fund_key, quarter_key, count(*) as n from mart.v_fund_performance group by all having count(*) > 1;

create or replace view audit.grain_v_holding_snapshot as
select asset_key, quarter_key, count(*) as n from mart.v_holding_snapshot group by all having count(*) > 1;

-- Paid-in in the performance view must equal LP calls in core
create or replace view audit.v_fund_performance_ties as
with v as (select fund_key, paid_in from mart.v_fund_performance
           where quarter_key = (select max(quarter_key) from mart.v_fund_performance)),
     c as (select fund_key, sum(amount) as core_calls from core.fct_lp_cash_flow where amount > 0 group by all)
select * from v join c using (fund_key) where abs(paid_in - core_calls) > 1.00;

-- Every fund gets an IRR, and it's within a believable range
create or replace view audit.irr_sanity as
select f.fund_key, f.fund_name, i.net_irr
from core.dim_fund f left join mart.v_fund_irr i using (fund_key)
where i.net_irr is null or i.net_irr not between -0.5 and 1.0;

-- Possible extraction errors: statement-to-statement moves over 25%
create or replace view audit.nav_rollforward_outliers as
select * from mart.v_nav_rollforward where abs(implied_return) > 0.25;

-- A position can't be bought before its fund existed. In this practice
-- data a few rows fail (a flaw in the dummy-data generator). In real
-- life it means a wrong vintage year in dim_asset or a wrong close date.
create or replace view audit.purchase_before_vintage as
select deal_id, asset_name, vintage_year, close_date, fund_age_at_purchase
from mart.v_deal_position_performance where fund_age_at_purchase < 0;

-- Extend the summary (re-run this file after re-running 05_checks.sql)
create or replace view audit.summary as
          select 'grain'     as family, 'grain_lp_cash_flow'      as check_name, count(*) as failing_rows from audit.grain_lp_cash_flow
union all select 'grain',     'grain_asset_cash_flow',    count(*) from audit.grain_asset_cash_flow
union all select 'grain',     'grain_asset_valuation',    count(*) from audit.grain_asset_valuation
union all select 'grain',     'grain_deal_position',      count(*) from audit.grain_deal_position
union all select 'grain',     'one_latest_valuation',     count(*) from audit.one_latest_valuation
union all select 'grain',     'grain_v_fund_performance', count(*) from audit.grain_v_fund_performance
union all select 'grain',     'grain_v_holding_snapshot', count(*) from audit.grain_v_holding_snapshot
union all select 'integrity', 'orphan_keys',              count(*) from audit.orphan_keys
union all select 'integrity', 'sign_convention',          count(*) from audit.sign_convention
union all select 'integrity', 'bridge_weights',           count(*) from audit.bridge_weights
union all select 'integrity', 'je_balanced',              count(*) from audit.je_balanced
union all select 'integrity', 'unfunded_not_negative',    count(*) from audit.unfunded_not_negative
union all select 'integrity', 'mart_ties_to_core',        count(*) from audit.mart_ties_to_core
union all select 'integrity', 'v_fund_performance_ties',  count(*) from audit.v_fund_performance_ties
union all select 'integrity', 'irr_sanity',               count(*) from audit.irr_sanity
union all select 'quality',   'nav_rollforward_outliers', count(*) from audit.nav_rollforward_outliers
union all select 'quality',   'purchase_before_vintage',  count(*) from audit.purchase_before_vintage
union all select 'recon',     'recon_contributions_gl',   count(*) from audit.recon_contributions_gl
union all select 'recon',     'recon_realized_gain_gl',   count(*) from audit.recon_realized_gain_gl
union all select 'recon',     'recon_investments_fv_gl',  count(*) from audit.recon_investments_fv_gl;

select * from audit.summary order by family, check_name;
