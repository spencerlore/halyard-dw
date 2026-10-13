-- =====================================================================
-- NOTEBOOK 5 · Portfolio monitoring
-- Who:   investment team, weekly review and before IC meetings
-- Replaces: the manual portfolio review deck: exposures, concentration,
--           and which holdings need attention
-- All NAV figures are USD at the latest quarter-end with data.
-- =====================================================================


-- ── Cell 0 ───────────────────────────────────────────────────────────
use halyard;


-- ── Cell 1 · Portfolio at a glance ───────────────────────────────────
-- value_change strips out cash flows: it's performance, not just
-- "NAV rose because we invested more".
select quarter_end,
       count(*)                                   as holdings,
       round(sum(reported_nav) / 1e6, 1)          as nav_mm,
       round(sum(value_change) / 1e6, 2)          as value_change_qtd_mm,
       round(sum(value_change) / nullif(sum(prior_nav), 0), 4) as value_change_pct
from mart.v_holding_snapshot
where quarter_key = (select max(quarter_key) from mart.v_holding_snapshot)
group by all;


-- ── Cell 2 · Exposure by GP, with a concentration limit ──────────────
-- Set limit_pct to your firm's policy (check the LPA / IC guidelines).
with params as (select 0.12 as limit_pct)
select gp_name,
       count(*)                                                  as holdings,
       round(sum(reported_nav) / 1e6, 1)                         as nav_mm,
       round(sum(reported_nav) / sum(sum(reported_nav)) over (), 3) as share_of_nav,
       case when sum(reported_nav) / sum(sum(reported_nav)) over () > (select limit_pct from params)
            then 'OVER LIMIT' else '' end                        as flag
from mart.v_holding_snapshot
where quarter_key = (select max(quarter_key) from mart.v_holding_snapshot)
group by all
order by nav_mm desc;


-- ── Cell 3 · Exposure by vintage year (chart: bar) ───────────────────
-- Secondaries buyers diversify across vintages; a cluster is a risk.
select vintage_year,
       count(*)                                                  as holdings,
       round(sum(reported_nav) / 1e6, 1)                         as nav_mm,
       round(sum(reported_nav) / sum(sum(reported_nav)) over (), 3) as share_of_nav
from mart.v_holding_snapshot
where quarter_key = (select max(quarter_key) from mart.v_holding_snapshot)
group by all
order by vintage_year;


-- ── Cell 4 · Currency exposure ───────────────────────────────────────
-- EUR NAV moves with the exchange rate even if the funds don't.
select asset_currency,
       count(*)                                                  as holdings,
       round(sum(reported_nav) / 1e6, 1)                         as nav_usd_mm,
       round(sum(reported_nav) / sum(sum(reported_nav)) over (), 3) as share_of_nav
from mart.v_holding_snapshot
where quarter_key = (select max(quarter_key) from mart.v_holding_snapshot)
group by all;


-- ── Cell 5 · Look-through sector exposure ────────────────────────────
-- Uses the bridge weights; the TOTAL row must equal Cell 1's NAV.
select coalesce(pc.sector, 'TOTAL')                  as sector,
       round(sum(h.reported_nav * b.weight) / 1e6, 1) as exposure_mm
from mart.v_holding_snapshot h
join core.bridge_asset_company b using (asset_key)
join core.dim_portfolio_company pc using (company_key)
where h.quarter_key = (select max(quarter_key) from mart.v_holding_snapshot)
group by rollup (pc.sector)
order by sector = 'TOTAL', exposure_mm desc;


-- ── Cell 6 · Biggest movers this quarter (top and bottom 8) ──────────
with m as (
    select fund_name, asset_name, gp_name, round(reported_nav / 1e6, 2) as nav_mm, value_change_pct
    from mart.v_holding_snapshot
    where quarter_key = (select max(quarter_key) from mart.v_holding_snapshot)
      and value_change_pct is not null
)
(select 'top' as side, * from m order by value_change_pct desc limit 8)
union all
(select 'bottom', * from m order by value_change_pct asc limit 8)
order by side desc, value_change_pct desc;


-- ── Cell 7 · Watchlist: down 3 quarters in a row, or >5% in one ──────
with recent as (
    select *, row_number() over (partition by asset_key order by quarter_key desc) as n
    from mart.v_holding_snapshot
    where value_change_pct is not null
)
select asset_key, fund_name, asset_name, gp_name,          -- group by asset_key: names aren't unique
       round(max(reported_nav) filter (where n = 1) / 1e6, 2)  as nav_mm,
       list(value_change_pct order by quarter_key)             as last_3_quarters,
       case when count(*) filter (where value_change_pct < 0) = 3 then '3 straight declines'
            else 'down >5% last quarter' end                   as reason
from recent
where n <= 3
group by all
having count(*) filter (where value_change_pct < 0) = 3
    or min(value_change_pct) filter (where n = 1) < -0.05
order by reason, nav_mm desc;
