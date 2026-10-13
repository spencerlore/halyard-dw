-- =====================================================================
-- STEP 3 · Atomic fact tables (core schema) + dim_document
--
-- Order matters: the asset side is generated first, because Halyard
-- calls capital from its LPs to pay for what it buys and for what the
-- underlying GPs call. That makes the dummy data internally consistent:
-- LP contributions really do equal purchases + asset calls + fees.
--
--   3a  seed plans: FX, deal positions, quarterly simulation
--   3b  dim_document (every asset-side fact points at a source PDF)
--   3c  fct_deal_position
--   3d  fct_asset_cash_flow
--   3e  fct_asset_valuation   (versioned: restatements keep history)
--   3f  fct_commitment_change
--   3g  fct_lp_cash_flow
--   3h  fct_gl_line           (with two deliberate problems to find)
-- =====================================================================


-- =====================================================================
-- 3a · Seed plans (scratch, not part of the model)
-- =====================================================================

-- Quarterly FX rates. Flows convert at their quarter's rate, NAV at its
-- as-of quarter's rate.
create or replace table seed.fx_rate as
with q as (select distinct quarter_end from core.dim_date)
select quarter_end, 'USD' as currency, 1.0::decimal(10,4) as rate_to_usd from q
union all
select quarter_end, 'EUR', round(1.04 + 0.16 * seed.rnd('fx' || quarter_end), 4)::decimal(10,4) from q;

-- Which fund buys which asset, grouped into deals.
-- LP-stake deals bundle 3 positions; continuation vehicles are 1 asset each.
create or replace table seed.deal_positions as
with a as (
    select asset_key, asset_id, asset_type, asset_currency, vintage_year,
           row_number() over (partition by asset_type = 'CV interest' order by asset_key) as rn,
           count(*)    over (partition by asset_type = 'CV interest')                     as cnt
    from core.dim_asset
),
f as (
    select *, case when asset_type = 'CV interest' then 3
                   when rn <= cnt * 0.35 then 1
                   when rn <= cnt * 0.75 then 2
                   else 4 end as fund_key
    from a
),
s as (
    select *,
           case when fund_key = 3 then row_number() over (partition by fund_key order by asset_key)
                else (row_number() over (partition by fund_key order by asset_key) - 1) // 3 + 1
           end as deal_seq
    from f
),
n as (select *, max(deal_seq) over (partition by fund_key) as n_deals from s),
d as (
    select n.*, fu.fund_id,
           printf('%s-D%03d', fu.fund_id, deal_seq)                    as deal_id,
           case when fund_key = 3 then 'GP-led CV' else 'LP stake' end               as deal_type,
           (fu.first_close_date
              + cast(((deal_seq - 0.5) / n_deals) * (fu.investment_period_end - fu.first_close_date) as int)
           )::date                                                                   as close_date
    from n join core.dim_fund fu using (fund_key)
),
econ as (
    select d.*,
           (date_trunc('quarter', close_date - interval 90 day) - interval 1 day)::date as reference_date,
           case when deal_type = 'GP-led CV' then 11 + (hash(deal_id) % 5)::int
                else 1 + (hash(deal_id) % 10)::int end                                  as seller_key,
           round(seed.rnd_between('nav' || asset_key, 4e6, 30e6), -3)::decimal(18,2)     as reference_nav,
           case when deal_type = 'GP-led CV' then seed.rnd_between('disc' || asset_key, 0.00, 0.08)
                else seed.rnd_between('disc' || asset_key, 0.05, 0.25) end              as discount
    from d
)
select econ.*,
       round(reference_nav * (1 - discount), 2)::decimal(18,2)                         as purchase_price,
       case when asset_type = 'direct' then 0
            else round(reference_nav * seed.rnd_between('unf' || asset_key, 0.05, 0.30), 2) end::decimal(18,2)
                                                                                         as unfunded_assumed,
       round(reference_nav * seed.rnd_between('adj' || asset_key, -0.03, 0.02), 2)::decimal(18,2)
                                                                                         as post_reference_adjustment,
       fx.rate_to_usd                                                                    as close_fx
from econ
join seed.fx_rate fx on fx.quarter_end = seed.qe(econ.close_date) and fx.currency = econ.asset_currency;

-- Quarterly simulation per holding: underlying GP calls, distributions,
-- and NAV. age 0 = the quarter we closed; flows start the next quarter.
create or replace table seed.holding_qtr as
with q as (
    select distinct quarter_end from core.dim_date
    where quarter_end <= (select data_cutoff from seed.build_params)
),
hq as (
    select p.*, q.quarter_end,
           row_number() over (partition by p.asset_key order by q.quarter_end) - 1 as age
    from seed.deal_positions p
    join q on q.quarter_end >= seed.qe(p.close_date)
),
flows as (
    select hq.*,
        -- at most 6 calls of up to 15% each, so calls never exceed the unfunded we assumed
        case when asset_type = 'direct' or age = 0 or age > 6 then 0
             else round(unfunded_assumed * seed.rnd_between('ci' || asset_key || '-' || age, 0, 0.15), 2)
        end                                                                     as call_inv,
        case when asset_type = 'direct' or age = 0 or age > 20 then 0
             else round(reference_nav * 0.004, 2) end                           as call_fee,
        case when age > 0
              and seed.rnd('dp' || asset_key || '-' || age)
                  < least(0.05 + 0.03 * age + 0.015 * (year(quarter_end) - vintage_year), 0.80)
             then round(reference_nav * seed.rnd_between('da' || asset_key || '-' || age, 0.01, 0.06), 2)
             else 0 end                                                         as dist_total,
        seed.rnd_between('rs'  || asset_key || '-' || age, 0.3, 0.8)            as roc_share,
        case when age = 0 then ln(1 + post_reference_adjustment / reference_nav)
             else seed.rnd_between('ret' || asset_key || '-' || age, -0.05, 0.075) end as log_ret
    from hq
)
select flows.*,
       round(dist_total * roc_share, 2)                         as dist_roc,
       dist_total - round(dist_total * roc_share, 2)            as dist_gain,
       greatest(0, round(
            reference_nav * exp(sum(log_ret) over w)
          + sum(call_inv + call_fee) over w
          - sum(dist_total) over w, 2))::decimal(18,2)          as nav_local,
       fx.rate_to_usd                                           as qtr_fx
from flows
join seed.fx_rate fx on fx.quarter_end = flows.quarter_end and fx.currency = flows.asset_currency
window w as (partition by asset_key order by age rows between unbounded preceding and current row);

-- Valuation events: version 1 when the capital account statement arrives
-- 45-95 days after quarter-end; ~5% get restated (version 2) later.
create or replace table seed.valuations as
with v1 as (
    select fund_key, asset_key, asset_id, asset_currency, quarter_end as as_of_date, 1 as version,
           (quarter_end + cast(seed.rnd_between('rcv' || asset_key || quarter_end, 45, 95) as int))::date as received_date,
           nav_local, qtr_fx
    from seed.holding_qtr
),
v2 as (
    select fund_key, asset_key, asset_id, asset_currency, as_of_date, 2,
           (received_date + cast(seed.rnd_between('rcv2' || asset_key || as_of_date, 60, 120) as int))::date,
           round(nav_local * (1 + seed.rnd_between('rsv' || asset_key || as_of_date, -0.06, 0.04)), 2)::decimal(18,2),
           qtr_fx
    from v1
    where seed.rnd('restate' || asset_key || as_of_date) < 0.05
      and as_of_date < (select data_cutoff from seed.build_params) - interval 3 month
)
select *, 'VAL|' || asset_id || '|' || as_of_date || '|v' || version as document_id
from (select * from v1 union all select * from v2);

-- Asset cash flow events (one notice per call or distribution).
create or replace table seed.asset_cf_events as
select fund_key, asset_key, asset_id, asset_currency, quarter_end, qtr_fx,
       'call' as flow_type, call_inv, call_fee, 0::decimal(18,2) as dist_roc, 0::decimal(18,2) as dist_gain,
       (quarter_end - cast(seed.rnd_between('ced' || asset_key || quarter_end, 5, 80) as int))::date as effective_date
from seed.holding_qtr where call_inv + call_fee > 0
union all
select fund_key, asset_key, asset_id, asset_currency, quarter_end, qtr_fx,
       'distribution', 0, 0, dist_roc, dist_gain,
       (quarter_end - cast(seed.rnd_between('ded' || asset_key || quarter_end, 5, 60) as int))::date
from seed.holding_qtr where dist_total > 0;


-- =====================================================================
-- 3b · dim_document  (lineage: every asset-side fact cites a document)
-- =====================================================================
create or replace table core.dim_document (
    document_key       integer primary key,
    document_id        varchar not null unique,  -- natural key from the source
    doc_type           varchar,
    received_date      date,
    sharepoint_url     varchar,
    extraction_method  varchar                    -- manual | parser | LLM
);
insert into core.dim_document
with docs as (
    select document_id, 'capital account statement' as doc_type, received_date, asset_id, as_of_date as doc_date
    from seed.valuations
    union all
    select 'ACF|' || asset_id || '|' || quarter_end || '|' || flow_type,
           case flow_type when 'call' then 'capital call notice' else 'distribution notice' end,
           case flow_type when 'call' then effective_date - 10 else effective_date + 3 end,
           asset_id, effective_date
    from seed.asset_cf_events
    union all
    select distinct 'DEAL|' || deal_id, 'purchase and sale agreement', close_date, 'deals', close_date
    from seed.deal_positions
)
select
    row_number() over (order by document_id),
    document_id,
    doc_type,
    received_date,
    'https://example.sharepoint.com/sites/halyard/Portfolio/' || asset_id || '/' || year(doc_date) || '/'
        || replace(doc_type, ' ', '_') || '_' || strftime(doc_date, '%Y%m%d') || '.pdf',
    case when seed.rnd('ext' || document_id) < 0.5 then 'manual'
         when seed.rnd('ext' || document_id) < 0.8 then 'parser'
         else 'LLM' end
from docs;


-- =====================================================================
-- 3c · fct_deal_position
-- Grain: one row per asset acquired in a secondary deal.
-- These are deal TERMS (not cash flows), so amounts are positive.
-- Discount to NAV is deliberately NOT stored: it's a ratio.
-- =====================================================================
create or replace table core.fct_deal_position (
    reference_date_key         integer,
    close_date_key             integer,
    fund_key                   integer,
    asset_key                  integer,
    seller_key                 integer,
    currency_key               integer,
    document_key               integer,
    deal_id                    varchar,     -- degenerate dimension
    deal_type                  varchar,     -- degenerate dimension
    reference_nav              decimal(18,2),
    purchase_price             decimal(18,2),
    unfunded_assumed           decimal(18,2),
    post_reference_adjustment  decimal(18,2),
    reference_nav_usd          decimal(18,2),
    purchase_price_usd         decimal(18,2)
);
insert into core.fct_deal_position
select seed.dk(p.reference_date), seed.dk(p.close_date), p.fund_key, p.asset_key, p.seller_key,
       c.currency_key, doc.document_key, p.deal_id, p.deal_type,
       p.reference_nav, p.purchase_price, p.unfunded_assumed, p.post_reference_adjustment,
       round(p.reference_nav  * p.close_fx, 2),
       round(p.purchase_price * p.close_fx, 2)
from seed.deal_positions p
join core.dim_currency c   on c.iso_code = p.asset_currency
join core.dim_document doc on doc.document_id = 'DEAL|' || p.deal_id;


-- =====================================================================
-- 3d · fct_asset_cash_flow
-- Grain: one row per holding per underlying-GP notice per component.
-- Sign: calls we pay are negative, distributions we receive positive.
-- =====================================================================
create or replace table core.fct_asset_cash_flow (
    effective_date_key  integer,
    received_date_key   integer,
    fund_key            integer,
    asset_key           integer,
    cf_type_key         integer,
    document_key        integer,
    currency_key        integer,
    amount_local        decimal(18,2),
    amount_usd          decimal(18,2)
);
insert into core.fct_asset_cash_flow
with comp as (
    select e.*, x.cf_type_key, x.amount_local
    from seed.asset_cf_events e,
    lateral (values (1, -e.call_inv), (2, -e.call_fee), (4, e.dist_roc), (5, e.dist_gain)) x(cf_type_key, amount_local)
    where x.amount_local <> 0
)
select seed.dk(comp.effective_date), seed.dk(doc.received_date), comp.fund_key, comp.asset_key,
       comp.cf_type_key, doc.document_key, c.currency_key,
       comp.amount_local, round(comp.amount_local * comp.qtr_fx, 2)
from comp
join core.dim_currency c   on c.iso_code = comp.asset_currency
join core.dim_document doc on doc.document_id = 'ACF|' || comp.asset_id || '|' || comp.quarter_end || '|' || comp.flow_type;


-- =====================================================================
-- 3e · fct_asset_valuation
-- Grain: one row per holding per as-of date per version.
-- NAV is SEMI-ADDITIVE: sum across assets/funds for one date, never
-- across dates. Report with is_latest = true unless asking "what did we
-- know on date X" (then filter on received_date_key instead).
-- =====================================================================
create or replace table core.fct_asset_valuation (
    as_of_date_key       integer,
    received_date_key    integer,
    fund_key             integer,
    asset_key            integer,
    document_key         integer,
    currency_key         integer,
    version              integer,
    is_latest            boolean,
    reported_nav_local   decimal(18,2),
    reported_nav_usd     decimal(18,2)
);
insert into core.fct_asset_valuation
select seed.dk(v.as_of_date), seed.dk(v.received_date), v.fund_key, v.asset_key,
       doc.document_key, c.currency_key, v.version,
       v.version = max(v.version) over (partition by v.asset_key, v.as_of_date),
       v.nav_local, round(v.nav_local * v.qtr_fx, 2)
from seed.valuations v
join core.dim_currency c   on c.iso_code = v.asset_currency
join core.dim_document doc on doc.document_id = v.document_id;


-- =====================================================================
-- 3f · fct_commitment_change
-- Grain: one row per LP commitment per change event.
-- Commitment is a FACT (it's summed and it changes), not a dim attribute.
-- =====================================================================
create or replace table core.fct_commitment_change (
    effective_date_key  integer,
    fund_key            integer,
    investor_key        integer,
    currency_key        integer,
    commitment_id       varchar,     -- degenerate dimension
    change_reason       varchar,     -- initial | upsize
    commitment_delta    decimal(18,2)
);
insert into core.fct_commitment_change
with pairs as (
    select f.fund_key, f.fund_id, f.first_close_date, i.investor_key, i.investor_id,
           -- scaled so fund size keeps pace with the number of assets when you change build_params
           round(seed.rnd_between('cmt' || f.fund_key || '-' || i.investor_key, 0.75e6, 15e6)
                 * (p.n_assets / 60.0) / (p.n_lps / 120.0), -5)::decimal(18,2) as amt
    from core.dim_fund f cross join core.dim_investor i cross join seed.build_params p
    where seed.rnd('in' || f.fund_key || '-' || i.investor_key) < 0.45
)
select seed.dk(first_close_date), fund_key, investor_key, 1, fund_id || '-' || investor_id, 'initial', amt
from pairs
union all
select seed.dk(first_close_date + 180), fund_key, investor_key, 1, fund_id || '-' || investor_id, 'upsize',
       round(amt * seed.rnd_between('up' || fund_key || '-' || investor_key, 0.1, 0.5), -5)
from pairs
where seed.rnd('upz' || fund_key || '-' || investor_key) < 0.10;


-- =====================================================================
-- 3g · fct_lp_cash_flow
-- Grain: one row per LP commitment per notice per component.
-- Sign: calls are + (cash into the fund), distributions are -.
-- Each quarter the fund calls what it needs (purchases + asset calls +
-- fees + expenses) and passes through what the assets distributed,
-- allocated pro rata by commitment. Rounding to cents per LP is real
-- life: fund totals and LP sums can differ by a few cents.
-- =====================================================================
create or replace table core.fct_lp_cash_flow (
    effective_date_key  integer,
    due_date_key        integer,
    fund_key            integer,
    investor_key        integer,
    cf_type_key         integer,
    currency_key        integer,
    commitment_id       varchar,     -- degenerate dimension
    notice_number       varchar,     -- degenerate dimension
    amount              decimal(18,2)
);
insert into core.fct_lp_cash_flow
with q as (
    select f.fund_key, f.fund_id, f.first_close_date, d.quarter_end
    from core.dim_fund f
    join (select distinct quarter_end from core.dim_date) d
      on d.quarter_end >= f.first_close_date
     and d.quarter_end <= (select data_cutoff from seed.build_params)
),
lp_commit as (   -- each LP's commitment as of each quarter-end
    select q.fund_key, q.quarter_end, cc.investor_key, cc.commitment_id, sum(cc.commitment_delta) as lp_commitment
    from q
    join core.fct_commitment_change cc on cc.fund_key = q.fund_key
    join core.dim_date dd on dd.date_key = cc.effective_date_key and dd.calendar_date <= q.quarter_end
    group by all
),
fund_commit as (
    select fund_key, quarter_end, sum(lp_commitment) as fund_commitment from lp_commit group by all
),
purchases as (
    select fund_key, d.quarter_end, sum(purchase_price_usd) as purchases
    from core.fct_deal_position p join core.dim_date d on d.date_key = p.close_date_key group by all
),
asset_flows as (
    select a.fund_key, d.quarter_end,
           -sum(case when t.flow_type = 'call' then amount_usd end)                   as asset_calls,
           sum(case when t.component = 'return_of_capital' then amount_usd end)       as asset_roc,
           sum(case when t.component = 'realized_gain' then amount_usd end)           as asset_gain
    from core.fct_asset_cash_flow a
    join core.dim_cash_flow_type t using (cf_type_key)
    join core.dim_date d on d.date_key = a.effective_date_key
    group by all
),
needs as (
    select q.*, fc.fund_commitment,
           coalesce(p.purchases, 0) + coalesce(af.asset_calls, 0)                    as investment_need,
           round(fc.fund_commitment * case when q.quarter_end < q.first_close_date + interval 5 year
                                           then 0.0125 else 0.0075 end / 4, 2)        as mgmt_fee,
           round(fc.fund_commitment * 0.0002, 2)                                      as fund_expense,
           coalesce(af.asset_roc, 0)                                                  as roc,
           coalesce(af.asset_gain, 0)                                                 as gain,
           q.quarter_end < q.first_close_date + interval 3 year                       as recallable_window
    from q
    join fund_commit fc using (fund_key, quarter_end)
    left join purchases p   using (fund_key, quarter_end)
    left join asset_flows af using (fund_key, quarter_end)
),
components as (
    select n.*, x.cf_type_key, x.fund_amount
    from needs n,
    lateral (values
        (1,  n.investment_need),
        (2,  n.mgmt_fee),
        (3,  n.fund_expense),
        (4, -(n.roc - case when n.recallable_window then round(n.roc * 0.25, 2) else 0 end)),
        (6, -(case when n.recallable_window then round(n.roc * 0.25, 2) else 0 end)),
        (5, -n.gain)
    ) x(cf_type_key, fund_amount)
    where x.fund_amount <> 0
)
select
    seed.dk(case when c.cf_type_key <= 3 then c.quarter_end - 45 else c.quarter_end - 2 end),
    seed.dk(case when c.cf_type_key <= 3 then c.quarter_end - 35 else c.quarter_end - 2 end),
    c.fund_key, l.investor_key, c.cf_type_key, 1, l.commitment_id,
    c.fund_id || case when c.cf_type_key <= 3 then '-CN-' else '-DN-' end
              || year(c.quarter_end) || 'Q' || quarter(c.quarter_end),
    round(c.fund_amount * l.lp_commitment / c.fund_commitment, 2)
from components c
join lp_commit l using (fund_key, quarter_end);


-- =====================================================================
-- 3h · fct_gl_line  (what Sage would hold)
-- Grain: one row per journal entry line. Debits +, credits -.
-- Booked from the activity above, with TWO realistic problems planted:
--   1. One large asset distribution was never booked in the GL.
--   2. Unrealized appreciation is booked from the FIRST NAV received.
--      When a GP later restates, nobody re-books it.
-- Step 5's tie-outs should find both. Don't peek; let the checks do it.
-- =====================================================================
create or replace table core.fct_gl_line (
    posting_date_key  integer,
    fund_key          integer,
    account_key       integer,
    currency_key      integer,
    je_id             varchar,     -- degenerate dimension
    je_line_no        integer,
    subledger_ref     varchar,     -- holding or commitment id
    amount            decimal(18,2)
);
insert into core.fct_gl_line
with
lp_calls as (   -- one JE per call notice: cash in, contributions, and fee/expense payments
    select l.fund_key, l.notice_number as grp, l.effective_date_key as dk,
           sum(amount) as total,
           sum(case when cf_type_key = 2 then amount else 0 end) as fees,
           sum(case when cf_type_key = 3 then amount else 0 end) as expenses
    from core.fct_lp_cash_flow l where cf_type_key in (1, 2, 3) group by all
),
lp_dists as (
    select fund_key, notice_number as grp, effective_date_key as dk, sum(amount) as total
    from core.fct_lp_cash_flow where cf_type_key in (4, 5, 6) group by all
),
holding_ref as (
    select a.asset_key, f.fund_key, f.fund_id || '-' || a.asset_id as ref
    from seed.deal_positions p join core.dim_asset a using (asset_key) join core.dim_fund f on f.fund_key = p.fund_key
),
missed as (     -- planted problem 1: the biggest 2025 realized gain never made it to Sage
    select a.document_key
    from core.fct_asset_cash_flow a join core.dim_date d on d.date_key = a.effective_date_key
    where a.cf_type_key = 5 and d.year = 2025
    order by a.amount_usd desc limit 1
),
asset_cf as (
    select a.*, h.ref
    from core.fct_asset_cash_flow a join holding_ref h using (asset_key)
    where a.document_key not in (select document_key from missed)
),
cost as (       -- warehouse cost basis per holding per quarter-end (USD)
    select h.fund_key, h.asset_key, h.ref, hq.quarter_end,
           sum(coalesce(dp.purchase_price_usd, 0) + coalesce(cf.cost_move, 0))
               over (partition by h.asset_key order by hq.quarter_end) as cost_usd
    from seed.holding_qtr hq
    join holding_ref h using (asset_key)
    left join (select asset_key, d.quarter_end, purchase_price_usd
               from core.fct_deal_position p join core.dim_date d on d.date_key = p.close_date_key) dp
           on dp.asset_key = hq.asset_key and dp.quarter_end = hq.quarter_end
    left join (select asset_key, d.quarter_end,
                      sum(case when cf_type_key in (1, 2) then -amount_usd
                               when cf_type_key = 4 then -amount_usd else 0 end) as cost_move
               from core.fct_asset_cash_flow a join core.dim_date d on d.date_key = a.effective_date_key
               group by all) cf
           on cf.asset_key = hq.asset_key and cf.quarter_end = hq.quarter_end
),
unreal as (     -- planted problem 2: booked from version 1 NAV only
    select c.*, v.reported_nav_usd - c.cost_usd as unreal_bal
    from cost c
    join core.fct_asset_valuation v
      on v.asset_key = c.asset_key and v.as_of_date_key = seed.dk(c.quarter_end) and v.version = 1
),
lines as (
    -- LP calls
    select fund_key, dk, 'CALL|' || grp as je, null as ref, '1000' as acct,  total              as amt from lp_calls
    union all select fund_key, dk, 'CALL|' || grp, null, '3000', -(total - fees - expenses)        from lp_calls
    union all select fund_key, dk, 'CALL|' || grp, null, '3000', -(fees + expenses)               from lp_calls
    union all select fund_key, dk, 'FEE|'  || grp, null, '5000',  fees                            from lp_calls where fees <> 0
    union all select fund_key, dk, 'FEE|'  || grp, null, '1000', -fees                            from lp_calls where fees <> 0
    union all select fund_key, dk, 'EXP|'  || grp, null, '5100',  expenses                        from lp_calls where expenses <> 0
    union all select fund_key, dk, 'EXP|'  || grp, null, '1000', -expenses                        from lp_calls where expenses <> 0
    -- LP distributions (amounts are negative in the fact)
    union all select fund_key, dk, 'DIST|' || grp, null, '3100', -total                           from lp_dists
    union all select fund_key, dk, 'DIST|' || grp, null, '1000',  total                           from lp_dists
    -- Purchases
    union all select p.fund_key, p.close_date_key, 'BUY|' || p.deal_id || '|' || p.asset_key, h.ref, '1200',  p.purchase_price_usd
              from core.fct_deal_position p join holding_ref h using (asset_key)
    union all select p.fund_key, p.close_date_key, 'BUY|' || p.deal_id || '|' || p.asset_key, h.ref, '1000', -p.purchase_price_usd
              from core.fct_deal_position p join holding_ref h using (asset_key)
    -- Asset calls (investment + underlying fees capitalised to cost)
    union all select fund_key, effective_date_key, 'ACF|' || document_key, ref, '1200', -amount_usd from asset_cf where cf_type_key in (1, 2)
    union all select fund_key, effective_date_key, 'ACF|' || document_key, ref, '1000',  amount_usd from asset_cf where cf_type_key in (1, 2)
    -- Asset distributions: ROC reduces cost, gain is income
    union all select fund_key, effective_date_key, 'ACF|' || document_key, ref, '1000',  amount_usd from asset_cf where cf_type_key in (4, 5)
    union all select fund_key, effective_date_key, 'ACF|' || document_key, ref, '1200', -amount_usd from asset_cf where cf_type_key = 4
    union all select fund_key, effective_date_key, 'ACF|' || document_key, ref, '4000', -amount_usd from asset_cf where cf_type_key = 5
    -- Quarterly unrealized appreciation true-up per holding
    union all select fund_key, seed.dk(quarter_end), 'UNR|' || ref || '|' || quarter_end, ref, '1210',
                     unreal_bal - coalesce(lag(unreal_bal) over (partition by asset_key order by quarter_end), 0) from unreal
    union all select fund_key, seed.dk(quarter_end), 'UNR|' || ref || '|' || quarter_end, ref, '4100',
                     -(unreal_bal - coalesce(lag(unreal_bal) over (partition by asset_key order by quarter_end), 0)) from unreal
),
numbered as (
    select l.*, printf('JE-%07d', dense_rank() over (order by dk, je)) as je_id,
           row_number() over (partition by je order by acct) as je_line_no
    from lines l
    where amt <> 0
)
select n.dk, n.fund_key, g.account_key, 1, n.je_id, n.je_line_no, n.ref, n.amt
from numbered n
join core.dim_gl_account g on g.account_number = n.acct;

-- Seed tables stay in place so you can inspect how the data was made.
-- In a real warehouse, nothing outside the build would read them.
