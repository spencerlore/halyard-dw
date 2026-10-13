-- =====================================================================
-- NOTEBOOK 4 · Cash & commitment forecast
-- Who:   CFO, monthly and before any new deal is approved
-- Replaces: the liquidity spreadsheet: "can we cover what the funds we
--           own will call from us, and when do we need to call our LPs?"
-- Two sides:
--   owed_to_underlying  = what WE still owe the funds we bought into
--   callable_from_lps   = what OUR LPs still owe us
-- =====================================================================


-- ── Cell 0 ───────────────────────────────────────────────────────────
use halyard;


-- ── Cell 1 · Where we stand today ────────────────────────────────────
-- coverage_ratio = callable / owed. Below ~1.5x deserves a conversation,
-- since fees and new deals also draw on LP capital.
select fund_name,
       round(owed_to_underlying / 1e6, 1)   as owed_to_underlying_mm,
       round(callable_from_lps / 1e6, 1)    as callable_from_lps_mm,
       coverage_ratio
from mart.v_cash_position
where quarter_key = (select max(quarter_key) from mart.v_cash_position)
order by coverage_ratio;


-- ── Cell 2 · History of both sides (chart: two lines per fund) ───────
select quarter_end, fund_name,
       round(owed_to_underlying / 1e6, 1)  as owed_to_underlying_mm,
       round(callable_from_lps / 1e6, 1)   as callable_from_lps_mm
from mart.v_cash_position
order by fund_name, quarter_end;


-- ── Cell 3 · Call pacing: how fast do underlying funds call? ─────────
-- Average share of the remaining unfunded called per quarter, last 8
-- quarters. This is the main input to the forecast below.
select fund_name,
       round(avg(call_rate_qtd), 4)    as avg_quarterly_call_rate,
       round(max(call_rate_qtd), 4)    as worst_quarter,
       count(*)                        as quarters_used
from mart.v_cash_position
where call_rate_qtd is not null
  and quarter_key > (select max(quarter_key) from mart.v_cash_position) - 20   -- roughly last 8 quarters
group by all
order by fund_name;


-- ── Cell 4 · Next 4 quarters: projected calls in and out ─────────────
-- Simple, explainable model (a judgment call, not a standard):
--   asset calls  = remaining unfunded x average pacing, declining each quarter
--   fees & exp.  = last 4 quarters' run-rate of fee + expense calls
-- Stress it by changing stress_multiplier (e.g. 2.0 = calls twice as fast).
with params as (select 1.0 as stress_multiplier),
pace as (
    select fund_key, avg(call_rate_qtd) as rate
    from mart.v_cash_position
    where call_rate_qtd is not null
      and quarter_key > (select max(quarter_key) from mart.v_cash_position) - 20
    group by all
),
now as (
    select fund_key, fund_name, quarter_end, owed_to_underlying, callable_from_lps
    from mart.v_cash_position
    where quarter_key = (select max(quarter_key) from mart.v_cash_position)
),
fees as (
    select l.fund_key, sum(l.amount) / 4 as per_quarter
    from core.fct_lp_cash_flow l
    join core.dim_cash_flow_type t using (cf_type_key)
    join core.dim_date d on d.date_key = l.effective_date_key
    where t.component in ('mgmt_fee', 'fund_expense')
      and d.quarter_end > (select max(quarter_end) from now) - interval 1 year
    group by all
),
proj as (
    select n.fund_name, k.q as quarters_ahead,
           (n.quarter_end + to_months(3 * k.q))::date as projected_quarter_end,
           n.owed_to_underlying * least(p.rate * (select stress_multiplier from params), 1)
             * pow(1 - least(p.rate * (select stress_multiplier from params), 1), k.q - 1) as asset_calls,
           coalesce(fe.per_quarter, 0) as fees_expenses,
           n.callable_from_lps
    from now n
    join pace p using (fund_key)
    left join fees fe using (fund_key)
    cross join (select unnest(range(1, 5)) as q) k
)
select fund_name, quarters_ahead, last_day(projected_quarter_end) as quarter_end,
       round(asset_calls / 1e6, 2)                    as projected_asset_calls_mm,
       round(fees_expenses / 1e6, 2)                  as projected_fees_mm,
       round((asset_calls + fees_expenses) / 1e6, 2)  as projected_lp_call_mm,
       round(sum(asset_calls + fees_expenses) over (partition by fund_name order by quarters_ahead) / 1e6, 2)
                                                      as cumulative_mm,
       round(callable_from_lps / 1e6, 1)              as callable_today_mm
from proj
order by fund_name, quarters_ahead;


-- ── Cell 5 · Where the calls will come from: largest unfunded holdings
select fund_name, asset_name, gp_name, vintage_year,
       round(unfunded / 1e6, 2) as unfunded_mm,
       round(reported_nav / 1e6, 2) as nav_mm
from mart.v_holding_snapshot
where quarter_key = (select max(quarter_key) from mart.v_holding_snapshot)
  and unfunded > 0
order by unfunded desc
limit 15;


-- ── Cell 6 · LP concentration of what we can still call ──────────────
-- If one LP holds a big share of a fund's callable capital, a late
-- payment from them matters. Top 10 per fund.
select f.fund_name, i.legal_name, i.investor_type,
       round(c.unfunded_commitment / 1e6, 2) as unfunded_mm,
       round(c.unfunded_commitment / sum(c.unfunded_commitment) over (partition by c.fund_key), 3) as share_of_fund_callable
from mart.fct_capital_account_qtr c
join core.dim_fund f using (fund_key)
join core.dim_investor i using (investor_key)
where c.quarter_key = (select max(quarter_key) from mart.fct_capital_account_qtr)
qualify row_number() over (partition by c.fund_key order by c.unfunded_commitment desc) <= 10
order by f.fund_name, unfunded_mm desc;
