-- =====================================================================
-- STEP 2 · Conformed dimensions (core schema)
-- Each table: DDL first (the schema contract), then dummy rows.
-- dim_document is built in step 3 because documents are created by events.
-- =====================================================================

-- ---------------------------------------------------------------------
-- dim_date  · one row per calendar day. Role-played by every fact:
--             effective, due, as-of, received, posting, close dates.
-- ---------------------------------------------------------------------
create or replace table core.dim_date (
    date_key        integer primary key,   -- YYYYMMDD
    calendar_date   date not null unique,
    year            integer,
    quarter         integer,
    quarter_label   varchar,               -- 2026-Q2
    quarter_end     date,
    is_quarter_end  boolean
);
insert into core.dim_date
select
    cast(strftime(d, '%Y%m%d') as integer),
    d::date,
    year(d),
    quarter(d),
    year(d) || '-Q' || quarter(d),
    (date_trunc('quarter', d) + interval 3 month - interval 1 day)::date,
    d::date = (date_trunc('quarter', d) + interval 3 month - interval 1 day)::date
from range(date '2015-01-01', date '2028-01-01', interval 1 day) t(d);

-- ---------------------------------------------------------------------
-- dim_fund  · Halyard's own funds
-- ---------------------------------------------------------------------
create or replace table core.dim_fund (
    fund_key              integer primary key,
    fund_id               varchar not null unique,
    fund_name             varchar,
    vintage_year          integer,
    strategy              varchar,     -- LP-stake | GP-led
    base_currency         varchar,
    first_close_date      date,
    investment_period_end date
);
insert into core.dim_fund values
    (1, 'HSF-I',   'Halyard Secondaries Fund I',          2016, 'LP-stake', 'USD', '2016-03-31', '2019-12-31'),
    (2, 'HSF-II',  'Halyard Secondaries Fund II',         2019, 'LP-stake', 'USD', '2019-06-30', '2022-12-31'),
    (3, 'HCV-I',   'Halyard Continuation Opportunities I', 2021, 'GP-led',   'USD', '2021-03-31', '2024-03-31'),
    (4, 'HSF-III', 'Halyard Secondaries Fund III',        2023, 'LP-stake', 'USD', '2023-03-31', '2026-06-30');

-- ---------------------------------------------------------------------
-- dim_investor · Halyard's LPs
-- ---------------------------------------------------------------------
create or replace table core.dim_investor (
    investor_key   integer primary key,
    investor_id    varchar not null unique,
    legal_name     varchar,
    investor_type  varchar,
    domicile       varchar
);
insert into core.dim_investor
with base as (
    select i,
           1 + (hash('lp_type' || i) % 6)::int  as t,
           1 + (hash('lp_name' || i) % 10)::int as n,
           seed.rnd('lp_dom' || i)              as d
    from range(1, 100001) r(i)
    where i <= (select n_lps from seed.build_params)
)
select
    i,
    printf('LP-%04d', i),
    (['Granite','Harbor','Summit','Cedar','Northwind','Bluewater','Ironwood','Meridian','Lakeshore','Redwood'])[n]
      || ' ' ||
    (['Retirement System','University Endowment','Family Office','Fund of Funds','Foundation','Insurance Co.'])[t]
      || ' ' || i,
    (['pension','endowment','family office','fund of funds','foundation','insurance'])[t],
    case when d < 0.75 then 'US' when d < 0.85 then 'CA' when d < 0.93 then 'GB' else 'SG' end
from base;

-- ---------------------------------------------------------------------
-- dim_cash_flow_type · shared by LP and asset cash flow facts.
-- A "junk"-style dimension: flow type, component and behaviour flags.
-- unfunded_effect: how the amount moves unfunded commitment
--   -1 reduces it (calls), +1 restores it (recallable distributions), 0 none
-- ---------------------------------------------------------------------
create or replace table core.dim_cash_flow_type (
    cf_type_key      integer primary key,
    flow_type        varchar,   -- call | distribution
    component        varchar,
    is_recallable    boolean,
    is_fee           boolean,
    unfunded_effect  integer
);
insert into core.dim_cash_flow_type values
    (1, 'call',         'investment',        false, false, -1),
    (2, 'call',         'mgmt_fee',          false, true,  -1),
    (3, 'call',         'fund_expense',      false, false, -1),
    (4, 'distribution', 'return_of_capital', false, false,  0),
    (5, 'distribution', 'realized_gain',     false, false,  0),
    (6, 'distribution', 'recallable_roc',    true,  false,  1);

-- ---------------------------------------------------------------------
-- dim_currency
-- ---------------------------------------------------------------------
create or replace table core.dim_currency (
    currency_key  integer primary key,
    iso_code      varchar not null unique
);
insert into core.dim_currency values (1, 'USD'), (2, 'EUR');

-- ---------------------------------------------------------------------
-- dim_seller · counterparties who sold us positions
-- ---------------------------------------------------------------------
create or replace table core.dim_seller (
    seller_key   integer primary key,
    seller_name  varchar,
    seller_type  varchar     -- LP (stake sale) | GP (led a continuation vehicle)
);
insert into core.dim_seller values
    (1,  'Prairie State Teachers Pension',    'LP'),
    (2,  'Wexford College Endowment',         'LP'),
    (3,  'Calloway Family Office',            'LP'),
    (4,  'Northgate Insurance Group',         'LP'),
    (5,  'Ridgeline Fund of Funds',           'LP'),
    (6,  'Osprey Sovereign Holdings',         'LP'),
    (7,  'Tamsin Foundation',                 'LP'),
    (8,  'Brookvale Municipal Retirement',    'LP'),
    (9,  'Elmstead University',               'LP'),
    (10, 'Corvid Multi-Family Office',        'LP'),
    (11, 'Acme Ventures (GP)',                'GP'),
    (12, 'Larkspur Capital (GP)',             'GP'),
    (13, 'Fennimore Partners (GP)',           'GP'),
    (14, 'Quillon Growth (GP)',               'GP'),
    (15, 'Saltmarsh Ventures (GP)',           'GP');

-- ---------------------------------------------------------------------
-- dim_asset · underlying interests Halyard owns. GP attributes are
-- flattened in (no separate GP table). Type 1: corrections overwrite.
-- Asset mix: ~80% LP interests, ~5% directs, ~15% continuation vehicles.
-- ---------------------------------------------------------------------
create or replace table core.dim_asset (
    asset_key       integer primary key,
    asset_id        varchar not null unique,
    asset_name      varchar,
    asset_type      varchar,     -- LP interest | direct | CV interest
    vintage_year    integer,
    gp_name         varchar,     -- flattened from GP
    gp_hq_country   varchar,     -- flattened from GP
    asset_currency  varchar
);
insert into core.dim_asset
with p as (select n_assets from seed.build_params),
base as (
    select k,
           1 + (hash('gp' || k) % 10)::int as g,
           case when k <= floor((select n_assets from p) * 0.80) then 'LP interest'
                when k <= floor((select n_assets from p) * 0.85) then 'direct'
                else 'CV interest' end  as asset_type
    from range(1, 100001) r(k)
    where k <= (select n_assets from p)
),
gp as (
    select *,
        (['Acme Ventures','Larkspur Capital','Fennimore Partners','Quillon Growth','Saltmarsh Ventures',
          'Brightwater VC','Kestrel Partners','Ostara Capital','Lindqvist Ventures','Maison Vauclair'])[g] as gp_name,
        (['US','US','US','US','US','US','US','DE','NL','FR'])[g]                                   as gp_hq_country
    from base
)
select
    k,
    printf('AST-%04d', k),
    case asset_type
        when 'LP interest' then gp_name || ' Fund ' || (['II','III','IV','V','VI','VII'])[1 + (hash('fn' || k) % 6)::int]
        when 'direct'      then 'Direct co-invest ' || k
        else                    gp_name || ' Continuation Vehicle ' || k
    end,
    asset_type,
    case when asset_type = 'CV interest' then 2010 + (hash('vin' || k) % 7)::int
         else 2008 + (hash('vin' || k) % 14)::int end,
    gp_name,
    gp_hq_country,
    case when gp_hq_country in ('DE','NL','FR') then 'EUR' else 'USD' end
from gp;

-- ---------------------------------------------------------------------
-- dim_portfolio_company · look-through companies
-- ---------------------------------------------------------------------
create or replace table core.dim_portfolio_company (
    company_key   integer primary key,
    company_name  varchar,
    sector        varchar,
    stage         varchar
);
insert into core.dim_portfolio_company
select
    (a - 1) * 10 + b,
    (['Quanta','Lumen','Vector','Nimbus','Parallax','Helio','Cobalt','Atlas','Brightline','Kestrel'])[a]
        || ' ' || (['Labs','AI','Health','Pay','Robotics','Bio','Cloud','Logistics','Energy','Security'])[b],
    (['Software','AI/ML','Healthcare','Fintech','Industrial tech','Life sciences','Software','Supply chain','Climate','Cybersecurity'])[b],
    (['Seed','Series A','Series B','Series C','Growth','Pre-IPO'])[1 + (hash('stg' || a || b) % 6)::int]
from range(1, 11) x(a), range(1, 11) y(b);

-- ---------------------------------------------------------------------
-- bridge_asset_company · many-to-many asset -> company with weights.
-- Weights sum to 1.0 per asset per effective period (tested in step 5).
-- ---------------------------------------------------------------------
create or replace table core.bridge_asset_company (
    asset_key       integer,
    company_key     integer,
    effective_from  date,
    effective_to    date,
    weight          decimal(9,6)     -- share of asset NAV
);
insert into core.bridge_asset_company
with picks as (
    select distinct a.asset_key,
           1 + (hash('pick' || a.asset_key || '-' || j) % 100)::int as company_key
    from core.dim_asset a, range(1, 7) r(j)
    where a.asset_type <> 'direct' or j = 1          -- a direct deal = one company
),
raw as (
    select *, 0.2 + seed.rnd('w' || asset_key || '-' || company_key) as w from picks
),
normed as (
    select asset_key, company_key, round(w / sum(w) over (partition by asset_key), 6) as weight,
           row_number() over (partition by asset_key order by company_key) as rn
    from raw
)
-- push any rounding residue onto the first company so weights sum to exactly 1
select asset_key, company_key, date '2015-01-01', date '9999-12-31',
       weight + case when rn = 1
                     then 1 - sum(weight) over (partition by asset_key) else 0 end
from normed;

-- ---------------------------------------------------------------------
-- dim_gl_account · Sage chart of accounts (simplified).
-- recon_category maps GL accounts onto the same buckets the cash flow
-- facts use. It is the hinge for every GL tie-out in step 5.
-- ---------------------------------------------------------------------
create or replace table core.dim_gl_account (
    account_key     integer primary key,
    account_number  varchar not null unique,
    account_name    varchar,
    account_type    varchar,
    recon_category  varchar
);
insert into core.dim_gl_account values
    (1, '1000', 'Cash',                                    'Asset',     'cash'),
    (2, '1200', 'Investments in funds, at cost',           'Asset',     'investments_cost'),
    (3, '1210', 'Unrealized appreciation on investments',  'Asset',     'investments_unrealized'),
    (4, '3000', 'Partners capital - contributions',        'Equity',    'contributions'),
    (5, '3100', 'Partners capital - distributions',        'Equity',    'distributions'),
    (6, '4000', 'Realized gain on investments',            'Income',    'realized_gain'),
    (7, '4100', 'Net change in unrealized appreciation',   'Income',    'unrealized_change'),
    (8, '5000', 'Management fee expense',                  'Expense',   'mgmt_fees'),
    (9, '5100', 'Fund expenses',                           'Expense',   'fund_expenses');
