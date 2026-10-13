-- =====================================================================
-- STEP 4 · High-level (quarterly) dimensional model, DERIVED from core
--
-- These are views, so they always reflect core and can't drift from it.
-- At Halyard's size that costs nothing. Switch to tables (or dbt
-- incremental models) only if a query gets slow.
--
-- Dimensions are conformed: the marts reuse core.dim_fund,
-- core.dim_investor, core.dim_asset and core.dim_seller as-is. The only
-- new dimension is dim_quarter, a roll-up of dim_date.
-- =====================================================================

-- ---------------------------------------------------------------------
-- dim_quarter · roll-up of dim_date (quarter_key = YYYYQ, e.g. 20262)
-- ---------------------------------------------------------------------
create or replace view mart.dim_quarter as
select distinct
    year * 10 + quarter  as quarter_key,
    quarter_end,
    quarter_label,
    year                 as fiscal_year
from core.dim_date;

-- ---------------------------------------------------------------------
-- fct_capital_account_qtr  · periodic snapshot
-- Grain: one row per LP commitment per quarter-end.
-- Amounts here are shown the way a capital account statement shows them
-- (contributions and distributions as positive numbers).
--
-- Caveat: in real life ending_balance and allocated_gain_loss come from
-- the fund accounting allocation (Sage / fund admin). Here we stand in
-- for that by allocating fund NAV pro rata by commitment. Step 5 checks
-- the parts that CAN be derived (contributions, distributions).
-- ---------------------------------------------------------------------
create or replace view mart.fct_capital_account_qtr as
with q as (
    select quarter_key, quarter_end from mart.dim_quarter
    where quarter_end <= (select data_cutoff from seed.build_params)
),
grid as (   -- every commitment x every quarter since its fund's first close
    select distinct c.fund_key, c.investor_key, c.commitment_id, q.quarter_key, q.quarter_end
    from core.fct_commitment_change c
    join core.dim_fund f using (fund_key)
    join q on q.quarter_end >= f.first_close_date
),
commitment as (
    select g.commitment_id, g.quarter_end, sum(c.commitment_delta) as commitment_amount
    from grid g
    join core.fct_commitment_change c on c.commitment_id = g.commitment_id
    join core.dim_date d on d.date_key = c.effective_date_key and d.calendar_date <= g.quarter_end
    group by all
),
flows as (
    select l.commitment_id, d.quarter_end,
           sum(case when t.flow_type = 'call' then l.amount else 0 end)          as contributions,
           -sum(case when t.flow_type = 'distribution' then l.amount else 0 end) as distributions,
           sum(case when t.is_fee then l.amount else 0 end)                      as mgmt_fees,
           sum(t.unfunded_effect * abs(l.amount))                                as unfunded_move
    from core.fct_lp_cash_flow l
    join core.dim_cash_flow_type t using (cf_type_key)
    join core.dim_date d on d.date_key = l.effective_date_key
    group by all
),
fund_nav as (   -- latest known NAV, summed across holdings for ONE date (semi-additive)
    select v.fund_key, d.calendar_date as quarter_end, sum(v.reported_nav_usd) as fund_nav
    from core.fct_asset_valuation v
    join core.dim_date d on d.date_key = v.as_of_date_key
    where v.is_latest
    group by all
),
assembled as (
    select g.*, c.commitment_amount,
           sum(c.commitment_amount) over (partition by g.fund_key, g.quarter_end) as fund_commitment,
           coalesce(fl.contributions, 0)  as contributions,
           coalesce(fl.distributions, 0)  as distributions,
           coalesce(fl.mgmt_fees, 0)      as mgmt_fees,
           coalesce(fl.unfunded_move, 0)  as unfunded_move,
           coalesce(n.fund_nav, 0)        as fund_nav
    from grid g
    join commitment c using (commitment_id, quarter_end)
    left join flows fl using (commitment_id, quarter_end)
    left join fund_nav n on n.fund_key = g.fund_key and n.quarter_end = g.quarter_end
),
balances as (
    select *,
           round(fund_nav::double * commitment_amount::double / fund_commitment::double, 2)::decimal(18,2) as ending_balance
    from assembled
)
select
    quarter_key,
    fund_key,
    investor_key,
    commitment_id,                                                             -- degenerate
    commitment_amount,                                                         -- semi-additive
    coalesce(lag(ending_balance) over w, 0)                                    as beginning_balance,  -- semi-additive
    contributions,                                                             -- additive
    distributions,                                                             -- additive
    mgmt_fees,                                                                 -- additive (memo: included in contributions)
    ending_balance - coalesce(lag(ending_balance) over w, 0)
        - contributions + distributions                                        as allocated_gain_loss, -- additive
    ending_balance,                                                            -- semi-additive
    commitment_amount + sum(unfunded_move) over (w rows between unbounded preceding and current row)
                                                                               as unfunded_commitment  -- semi-additive
from balances
window w as (partition by commitment_id order by quarter_end);

-- ---------------------------------------------------------------------
-- fct_holding_nav_qtr  · periodic snapshot
-- Grain: one row per fund per asset per quarter-end (latest NAV version).
-- ---------------------------------------------------------------------
create or replace view mart.fct_holding_nav_qtr as
with nav as (
    select v.fund_key, v.asset_key, d.calendar_date as quarter_end, d.year * 10 + d.quarter as quarter_key,
           v.reported_nav_local, v.reported_nav_usd
    from core.fct_asset_valuation v
    join core.dim_date d on d.date_key = v.as_of_date_key
    where v.is_latest
),
cf as (
    select a.asset_key, d.quarter_end,
           -sum(case when t.flow_type = 'call' then a.amount_usd else 0 end)                     as contributed_qtd,
           sum(case when t.flow_type = 'distribution' then a.amount_usd else 0 end)              as distributed_qtd,
           -sum(case when t.component = 'investment' then a.amount_local else 0 end)            as called_local,  -- fees don't draw unfunded here
           sum(case when t.component = 'return_of_capital' then a.amount_usd else 0 end)         as roc_usd
    from core.fct_asset_cash_flow a
    join core.dim_cash_flow_type t using (cf_type_key)
    join core.dim_date d on d.date_key = a.effective_date_key
    group by all
),
buy as (
    select p.asset_key, d.quarter_end, p.purchase_price_usd, p.unfunded_assumed
    from core.fct_deal_position p join core.dim_date d on d.date_key = p.close_date_key
)
select
    n.quarter_key,
    n.fund_key,
    n.asset_key,
    n.reported_nav_usd                                                         as reported_nav,     -- semi-additive
    coalesce(cf.contributed_qtd, 0)                                            as contributed_qtd,  -- additive
    coalesce(cf.distributed_qtd, 0)                                            as distributed_qtd,  -- additive
    -- unfunded is tracked in local currency, shown in USD at this quarter's rate
    round((max(b.unfunded_assumed) over w_all - sum(coalesce(cf.called_local, 0)) over w_cum)
          * n.reported_nav_usd / nullif(n.reported_nav_local, 0), 2)           as unfunded,         -- semi-additive
    sum(coalesce(b.purchase_price_usd, 0) + coalesce(cf.contributed_qtd, 0) - coalesce(cf.roc_usd, 0))
        over w_cum                                                             as cost_basis        -- semi-additive
from nav n
left join cf  on cf.asset_key = n.asset_key and cf.quarter_end = n.quarter_end
left join buy b on b.asset_key = n.asset_key and b.quarter_end = n.quarter_end
window w_cum as (partition by n.asset_key order by n.quarter_end rows between unbounded preceding and current row),
       w_all as (partition by n.asset_key);

-- ---------------------------------------------------------------------
-- fct_deal  · transaction fact
-- Grain: one row per closed secondary deal (positions rolled up, in USD
-- so currencies aren't mixed in a sum).
-- ---------------------------------------------------------------------
create or replace view mart.fct_deal as
select
    p.deal_id,                                                  -- degenerate
    d.year * 10 + d.quarter                as close_quarter_key,
    p.fund_key,
    p.seller_key,
    p.deal_type,                                                -- degenerate
    count(*)                               as position_count,
    sum(p.reference_nav_usd)               as reference_nav,
    sum(p.purchase_price_usd)              as purchase_price,
    sum(round(p.unfunded_assumed * p.purchase_price_usd / nullif(p.purchase_price, 0), 2)) as unfunded_assumed
from core.fct_deal_position p
join core.dim_date d on d.date_key = p.close_date_key
group by all;
