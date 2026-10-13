-- =====================================================================
-- NOTEBOOK 1 · Daily data health
-- Who:   you (data engineer), every morning; accounting when a recon fails
-- Replaces: "is the data OK?" guesswork before anyone uses a number
-- How:   one cell per block below. Paste each block into its own
--        MotherDuck notebook cell. Read the comment before you run it.
-- =====================================================================


-- ── Cell 0 · Point the notebook at the warehouse ─────────────────────
-- Use your MotherDuck database name if it isn't "halyard".
use halyard;


-- ── Cell 1 · Health summary: anything failing? ───────────────────────
-- Zero failing_rows = pass. Failures sort to the top.
-- Expected today: 2 recon checks (planted GL problems) and
-- purchase_before_vintage (a known dummy-data flaw).
select family, check_name, failing_rows,
       case when failing_rows = 0 then 'pass' else 'INVESTIGATE' end as status
from audit.summary
order by failing_rows = 0, family, check_name;


-- ── Cell 2 · Freshness: when did each source last deliver? ───────────
-- If a date here stops moving, an ingestion job is broken even if all
-- the checks pass. Checks only test the data that arrived.
select 'GP statements (latest NAV date)' as source, max(d.calendar_date) as latest
  from core.fct_asset_valuation v join core.dim_date d on d.date_key = v.as_of_date_key
union all
select 'GP statements (latest received)', max(d.calendar_date)
  from core.fct_asset_valuation v join core.dim_date d on d.date_key = v.received_date_key
union all
select 'Underlying fund cash flows', max(d.calendar_date)
  from core.fct_asset_cash_flow a join core.dim_date d on d.date_key = a.effective_date_key
union all
select 'LP capital calls / distributions', max(d.calendar_date)
  from core.fct_lp_cash_flow l join core.dim_date d on d.date_key = l.effective_date_key
union all
select 'Sage GL postings', max(d.calendar_date)
  from core.fct_gl_line g join core.dim_date d on d.date_key = g.posting_date_key
order by latest;


-- ── Cell 3 · Realized-gain recon: which entries are missing in Sage? ─
-- Each row is a fund-quarter where warehouse gains != GL gains.
select f.fund_name, r.quarter_end,
       round(r.warehouse, 2) as warehouse, round(r.gl, 2) as sage_gl, round(r.diff, 2) as diff
from audit.recon_realized_gain_gl r
join core.dim_fund f using (fund_key)
order by abs(r.diff) desc;


-- ── Cell 4 · Fair-value recon: restatements vs. everything else ──────
-- Splits each difference into "GP restated after we booked" and
-- "unexplained". Unexplained, constant amounts = a missing entry.
with r as (
    select v.fund_key, d.calendar_date as qe,
           sum(case when is_latest then reported_nav_usd else 0 end)
         - sum(case when version = 1 then reported_nav_usd else 0 end) as restatement_effect
    from core.fct_asset_valuation v
    join core.dim_date d on d.date_key = v.as_of_date_key
    group by all
)
select f.fund_name, x.quarter_end,
       round(x.diff, 2)                                         as total_diff,
       round(coalesce(r.restatement_effect, 0), 2)              as from_restatements,
       round(x.diff - coalesce(r.restatement_effect, 0), 2)     as unexplained
from audit.recon_investments_fv_gl x
left join r on r.fund_key = x.fund_key and r.qe = x.quarter_end
join core.dim_fund f on f.fund_key = x.fund_key
order by abs(unexplained) desc, f.fund_name, x.quarter_end;


-- ── Cell 5 · Review queue: biggest statement-to-statement moves ──────
-- Implied return = (NAV - prior NAV - calls + distributions) / prior NAV,
-- in local currency. Large moves on LLM- or parser-extracted statements
-- are where misread digits hide. Open the PDF and confirm.
select asset_name, as_of, extraction_method,
       round(prior_nav, 0) as prior_nav, round(nav, 0) as nav,
       implied_return, sharepoint_url
from mart.v_nav_rollforward
where as_of = (select max(as_of) from mart.v_nav_rollforward)
order by abs(implied_return) desc
limit 10;


-- ── Cell 6 · Stale holdings: no statement for the latest quarter ─────
-- Any row here means a GP hasn't reported (or extraction failed).
with latest as (select max(quarter_end) as qe from mart.v_statement_status)
select asset_key, fund_name, asset_name, gp_name, max(quarter_end) as last_statement_for   -- asset_key: names aren't unique
from mart.v_statement_status
group by all
having max(quarter_end) < (select qe from latest)
order by last_statement_for;


-- ── Cell 7 · AI extraction share by quarter (governance metric) ──────
-- Compliance will ask: how much of our NAV comes from AI-read documents?
select d.quarter_end,
       count(*) filter (where doc.extraction_method = 'LLM')    as llm_statements,
       count(*)                                                 as all_statements,
       round(sum(v.reported_nav_usd) filter (where doc.extraction_method = 'LLM')
             / sum(v.reported_nav_usd), 3)                      as share_of_nav_llm
from core.fct_asset_valuation v
join core.dim_document doc using (document_key)
join core.dim_date d on d.date_key = v.as_of_date_key
where v.is_latest
group by all
order by d.quarter_end desc
limit 8;


-- ── Cell 8 · Known data-quality issue: purchases before fund vintage ─
-- Fails because of a dummy-data flaw. In production this means a wrong
-- vintage year or close date; fix it at the source, not here.
select * from audit.purchase_before_vintage order by fund_age_at_purchase;
