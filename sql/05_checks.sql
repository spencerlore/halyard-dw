-- =====================================================================
-- STEP 5 · Data quality and reconciliation checks (audit schema)
--
-- Pattern: every check is a view that returns the FAILING rows.
-- Zero rows = pass. audit.summary counts failures for all checks.
-- (This is exactly how dbt tests work, so it carries straight over.)
--
-- Three families:
--   grain     - is the declared grain really unique?
--   integrity - do keys resolve, signs follow the convention, weights add up?
--   recon     - does the warehouse tie to the GL (Sage)?
-- =====================================================================

-- ---------- grain ----------------------------------------------------
create or replace view audit.grain_lp_cash_flow as
select commitment_id, notice_number, cf_type_key, count(*) as n
from core.fct_lp_cash_flow group by all having count(*) > 1;

create or replace view audit.grain_asset_cash_flow as
select document_key, asset_key, cf_type_key, count(*) as n
from core.fct_asset_cash_flow group by all having count(*) > 1;

create or replace view audit.grain_asset_valuation as
select asset_key, as_of_date_key, version, count(*) as n
from core.fct_asset_valuation group by all having count(*) > 1;

create or replace view audit.grain_deal_position as
select deal_id, asset_key, count(*) as n
from core.fct_deal_position group by all having count(*) > 1;

-- exactly one latest version per holding per as-of date
create or replace view audit.one_latest_valuation as
select asset_key, as_of_date_key, count(*) filter (where is_latest) as latest_rows
from core.fct_asset_valuation group by all
having count(*) filter (where is_latest) <> 1;

-- ---------- integrity ------------------------------------------------
-- Orphan keys: a fact row whose key doesn't exist in its dimension.
create or replace view audit.orphan_keys as
select 'fct_lp_cash_flow.investor_key' as fk, investor_key::varchar as val from core.fct_lp_cash_flow
    where investor_key not in (select investor_key from core.dim_investor)
union all select 'fct_lp_cash_flow.fund_key', fund_key::varchar from core.fct_lp_cash_flow
    where fund_key not in (select fund_key from core.dim_fund)
union all select 'fct_lp_cash_flow.effective_date_key', effective_date_key::varchar from core.fct_lp_cash_flow
    where effective_date_key not in (select date_key from core.dim_date)
union all select 'fct_asset_cash_flow.asset_key', asset_key::varchar from core.fct_asset_cash_flow
    where asset_key not in (select asset_key from core.dim_asset)
union all select 'fct_asset_cash_flow.document_key', document_key::varchar from core.fct_asset_cash_flow
    where document_key not in (select document_key from core.dim_document)
union all select 'fct_asset_valuation.document_key', document_key::varchar from core.fct_asset_valuation
    where document_key not in (select document_key from core.dim_document)
union all select 'fct_asset_valuation.received_date_key', received_date_key::varchar from core.fct_asset_valuation
    where received_date_key not in (select date_key from core.dim_date)
union all select 'fct_deal_position.seller_key', seller_key::varchar from core.fct_deal_position
    where seller_key not in (select seller_key from core.dim_seller)
union all select 'fct_gl_line.account_key', account_key::varchar from core.fct_gl_line
    where account_key not in (select account_key from core.dim_gl_account)
union all select 'bridge_asset_company.company_key', company_key::varchar from core.bridge_asset_company
    where company_key not in (select company_key from core.dim_portfolio_company);

-- Sign convention (fund perspective): LP calls +, LP distributions -,
-- asset calls -, asset distributions +.
create or replace view audit.sign_convention as
select 'lp' as side, t.flow_type, l.amount
from core.fct_lp_cash_flow l join core.dim_cash_flow_type t using (cf_type_key)
where (t.flow_type = 'call' and l.amount <= 0) or (t.flow_type = 'distribution' and l.amount >= 0)
union all
select 'asset', t.flow_type, a.amount_usd
from core.fct_asset_cash_flow a join core.dim_cash_flow_type t using (cf_type_key)
where (t.flow_type = 'call' and a.amount_usd >= 0) or (t.flow_type = 'distribution' and a.amount_usd <= 0);

-- Look-through weights must sum to 100% per asset
create or replace view audit.bridge_weights as
select asset_key, sum(weight) as total_weight
from core.bridge_asset_company group by all having sum(weight) <> 1;

-- Every journal entry balances (debits = credits)
create or replace view audit.je_balanced as
select je_id, sum(amount) as imbalance
from core.fct_gl_line group by all having sum(amount) <> 0;

-- An LP can't be called beyond its commitment
create or replace view audit.unfunded_not_negative as
select * from mart.fct_capital_account_qtr where unfunded_commitment < 0;

-- The quarterly mart must equal the atomic facts it was built from
create or replace view audit.mart_ties_to_core as
with m as (select fund_key, sum(contributions) as mart_contrib, sum(distributions) as mart_dist
           from mart.fct_capital_account_qtr group by all),
     c as (select fund_key, sum(amount) filter (where amount > 0) as core_contrib,
                  -sum(amount) filter (where amount < 0) as core_dist
           from core.fct_lp_cash_flow group by all)
select * from m join c using (fund_key)
where mart_contrib <> core_contrib or mart_dist <> core_dist;

-- ---------- reconciliation to the GL ---------------------------------
-- Tolerance of $1.00 absorbs per-LP rounding; anything bigger is real.

-- Contributions: LP call allocations vs. GL 3000 (credit balance)
create or replace view audit.recon_contributions_gl as
with wh as (
    select l.fund_key, d.quarter_end, sum(l.amount) as warehouse
    from core.fct_lp_cash_flow l
    join core.dim_cash_flow_type t using (cf_type_key)
    join core.dim_date d on d.date_key = l.effective_date_key
    where t.flow_type = 'call' group by all
),
gl as (
    select g.fund_key, d.quarter_end, -sum(g.amount) as gl
    from core.fct_gl_line g
    join core.dim_gl_account a using (account_key)
    join core.dim_date d on d.date_key = g.posting_date_key
    where a.recon_category = 'contributions' group by all
)
select fund_key, quarter_end, warehouse, gl, warehouse - gl as diff
from wh full join gl using (fund_key, quarter_end)
where abs(coalesce(warehouse, 0) - coalesce(gl, 0)) > 1.00;

-- Realized gains: asset distributions of gain vs. GL 4000
create or replace view audit.recon_realized_gain_gl as
with wh as (
    select a.fund_key, d.quarter_end, sum(a.amount_usd) as warehouse
    from core.fct_asset_cash_flow a
    join core.dim_cash_flow_type t using (cf_type_key)
    join core.dim_date d on d.date_key = a.effective_date_key
    where t.component = 'realized_gain' group by all
),
gl as (
    select g.fund_key, d.quarter_end, -sum(g.amount) as gl
    from core.fct_gl_line g
    join core.dim_gl_account a using (account_key)
    join core.dim_date d on d.date_key = g.posting_date_key
    where a.recon_category = 'realized_gain' group by all
)
select fund_key, quarter_end, warehouse, gl, warehouse - gl as diff
from wh full join gl using (fund_key, quarter_end)
where abs(coalesce(warehouse, 0) - coalesce(gl, 0)) > 1.00;

-- Investments at fair value: latest NAV vs. GL (1200 cost + 1210 unrealized)
-- GL side is a BALANCE, so it's cumulative up to each quarter-end.
create or replace view audit.recon_investments_fv_gl as
with wh as (
    select v.fund_key, d.calendar_date as quarter_end, sum(v.reported_nav_usd) as warehouse
    from core.fct_asset_valuation v
    join core.dim_date d on d.date_key = v.as_of_date_key
    where v.is_latest group by all
),
gl_moves as (
    select g.fund_key, d.quarter_end, sum(g.amount) as moved
    from core.fct_gl_line g
    join core.dim_gl_account a using (account_key)
    join core.dim_date d on d.date_key = g.posting_date_key
    where a.recon_category in ('investments_cost', 'investments_unrealized') group by all
),
gl as (
    select fund_key, quarter_end,
           sum(moved) over (partition by fund_key order by quarter_end) as gl
    from gl_moves
)
select fund_key, quarter_end, warehouse, gl, warehouse - gl as diff
from wh join gl using (fund_key, quarter_end)
where abs(warehouse - gl) > 1.00;

-- ---------- summary --------------------------------------------------
create or replace view audit.summary as
          select 'grain'     as family, 'grain_lp_cash_flow'      as check_name, count(*) as failing_rows from audit.grain_lp_cash_flow
union all select 'grain',     'grain_asset_cash_flow',   count(*) from audit.grain_asset_cash_flow
union all select 'grain',     'grain_asset_valuation',   count(*) from audit.grain_asset_valuation
union all select 'grain',     'grain_deal_position',     count(*) from audit.grain_deal_position
union all select 'grain',     'one_latest_valuation',    count(*) from audit.one_latest_valuation
union all select 'integrity', 'orphan_keys',             count(*) from audit.orphan_keys
union all select 'integrity', 'sign_convention',         count(*) from audit.sign_convention
union all select 'integrity', 'bridge_weights',          count(*) from audit.bridge_weights
union all select 'integrity', 'je_balanced',             count(*) from audit.je_balanced
union all select 'integrity', 'unfunded_not_negative',   count(*) from audit.unfunded_not_negative
union all select 'integrity', 'mart_ties_to_core',       count(*) from audit.mart_ties_to_core
union all select 'recon',     'recon_contributions_gl',  count(*) from audit.recon_contributions_gl
union all select 'recon',     'recon_realized_gain_gl',  count(*) from audit.recon_realized_gain_gl
union all select 'recon',     'recon_investments_fv_gl', count(*) from audit.recon_investments_fv_gl;

select * from audit.summary order by family, check_name;
