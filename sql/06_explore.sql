-- =====================================================================
-- STEP 6 · Query the warehouse
-- Run these one at a time. Each one teaches a modeling point.
-- =====================================================================

-- 6.1 · What's in here? Row counts by layer.
select schema_name, table_name, estimated_size as approx_rows
from duckdb_tables()
where schema_name in ('core', 'mart', 'audit')
order by schema_name, table_name;

-- 6.2 · Fund performance at the latest quarter, from the LP's point of view.
-- DPI = distributed / paid-in, RVPI = NAV / paid-in, TVPI = DPI + RVPI.
-- Ratios are computed from additive components, never stored and summed.
with latest as (select max(quarter_key) as qk from mart.fct_capital_account_qtr),
cum as (
    select fund_key, sum(contributions) as paid_in, sum(distributions) as distributed
    from mart.fct_capital_account_qtr group by all
),
nav as (   -- semi-additive: one quarter only
    select fund_key, sum(ending_balance) as nav, sum(commitment_amount) as committed,
           sum(unfunded_commitment) as unfunded
    from mart.fct_capital_account_qtr where quarter_key = (select qk from latest) group by all
)
select f.fund_name, f.vintage_year,
       round(committed / 1e6, 1)                     as committed_mm,
       round(paid_in / 1e6, 1)                       as paid_in_mm,
       round(unfunded / 1e6, 1)                      as unfunded_mm,
       round(distributed / paid_in, 2)               as dpi,
       round(nav / paid_in, 2)                       as rvpi,
       round((distributed + nav) / paid_in, 2)       as tvpi
from cum join nav using (fund_key) join core.dim_fund f using (fund_key)
order by f.vintage_year;

-- 6.3 · Discount to NAV: the right and the wrong way.
-- Averaging per-position ratios over-weights small positions.
-- Weighted discount = 1 - SUM(price) / SUM(NAV).
select deal_type,
       round(avg(1 - purchase_price_usd / reference_nav_usd), 4)           as wrong_simple_avg,
       round(1 - sum(purchase_price_usd) / sum(reference_nav_usd), 4)      as right_weighted
from core.fct_deal_position
group by all;

-- 6.4 · The semi-additive trap. Summing NAV across quarters is meaningless.
select
    sum(reported_nav)                                                          as wrong_sum_all_quarters,
    sum(reported_nav) filter (where quarter_key = (select max(quarter_key) from mart.fct_holding_nav_qtr))
                                                                               as right_latest_quarter
from mart.fct_holding_nav_qtr;

-- 6.5 · Unfunded commitment by LP type at the latest quarter.
-- This is the "how much can we still call" number for cash planning.
select i.investor_type,
       count(distinct c.investor_key)               as lps,
       round(sum(c.unfunded_commitment) / 1e6, 1)   as unfunded_mm
from mart.fct_capital_account_qtr c
join core.dim_investor i using (investor_key)
where c.quarter_key = (select max(quarter_key) from mart.fct_capital_account_qtr)
group by all order by unfunded_mm desc;

-- 6.6 · Look-through exposure by sector (latest NAV x bridge weights).
-- Bridge tables multiply rows. Weights keep the total equal to NAV;
-- check that the last line matches 6.4's right_latest_quarter.
select pc.sector,
       round(sum(h.reported_nav * b.weight) / 1e6, 1) as exposure_mm
from mart.fct_holding_nav_qtr h
join core.bridge_asset_company b using (asset_key)
join core.dim_portfolio_company pc using (company_key)
where h.quarter_key = (select max(quarter_key) from mart.fct_holding_nav_qtr)
group by rollup (pc.sector)
order by pc.sector nulls last;

-- 6.7 · "What did we know, and when?" Restated NAVs.
-- Same as-of date, two versions, different received dates.
select a.asset_name, d_asof.calendar_date as as_of, v.version,
       d_rcv.calendar_date as received, v.reported_nav_usd, v.is_latest,
       doc.extraction_method, doc.sharepoint_url
from core.fct_asset_valuation v
join core.dim_asset a using (asset_key)
join core.dim_date d_asof on d_asof.date_key = v.as_of_date_key       -- dim_date role 1: as-of
join core.dim_date d_rcv  on d_rcv.date_key  = v.received_date_key    -- dim_date role 2: received
join core.dim_document doc using (document_key)
where (v.asset_key, v.as_of_date_key) in
      (select asset_key, as_of_date_key from core.fct_asset_valuation where version = 2)
order by a.asset_name, as_of, v.version
limit 10;

-- 6.8 · Fund NAV as reported vs. as known on a given day (bitemporal-lite).
-- Change the date to see the Q4 2025 NAV move as statements arrive.
select f.fund_name,
       sum(v.reported_nav_usd) filter (where v.is_latest)                            as nav_latest,
       sum(v.reported_nav_usd) filter (where v.version = 1)                          as nav_first_reported,
       count(*) filter (where d_rcv.calendar_date <= date '2026-03-01' and v.version = 1)
                                                                                       as statements_in_by_mar1,
       count(*) filter (where v.version = 1)                                         as statements_expected
from core.fct_asset_valuation v
join core.dim_fund f using (fund_key)
join core.dim_date d_rcv on d_rcv.date_key = v.received_date_key
where v.as_of_date_key = 20251231
group by all order by 1;

-- 6.9 · Investigate a failed check: drill from the recon down to documents.
-- Start with the summary, then the failing fund-quarter, then the rows.
select * from audit.summary where failing_rows > 0;
select * from audit.recon_realized_gain_gl;

select a.asset_name, d.calendar_date as effective, t.component, cf.amount_usd,
       doc.document_id, doc.sharepoint_url,
       exists (select 1 from core.fct_gl_line g where g.je_id in
                 (select je_id from core.fct_gl_line where subledger_ref like '%' || a.asset_id)
               and g.posting_date_key = cf.effective_date_key
               and g.account_key = 6)               as booked_in_gl
from core.fct_asset_cash_flow cf
join core.dim_asset a using (asset_key)
join core.dim_cash_flow_type t using (cf_type_key)
join core.dim_date d on d.date_key = cf.effective_date_key
join core.dim_document doc using (document_key)
where t.component = 'realized_gain'
  and cf.fund_key = (select fund_key from audit.recon_realized_gain_gl limit 1)
  and d.quarter_end = (select quarter_end from audit.recon_realized_gain_gl limit 1)
order by booked_in_gl, cf.amount_usd desc;
