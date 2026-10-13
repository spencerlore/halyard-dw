-- =====================================================================
-- NOTEBOOK 6 · Deal pricing history
-- Who:   investment team, when pricing a new secondary and writing the
--        IC memo
-- Replaces: digging through old deal files to answer "what did we pay
--           last time, and did it work out?"
-- Terms:
--   discount_to_nav     = 1 - price paid / reported NAV at the reference date
--   moic_since_purchase = (cash received + current NAV) / (price + calls paid)
-- Always use WEIGHTED discounts for anything that goes in a memo.
-- =====================================================================


-- ── Cell 0 ───────────────────────────────────────────────────────────
use halyard;


-- ── Cell 1 · Discount by deal type (weighted vs. simple) ─────────────
select deal_type,
       count(*)                                                          as positions,
       round(sum(purchase_price_usd) / 1e6, 1)                           as invested_mm,
       round(1 - sum(purchase_price_usd) / sum(reference_nav_usd), 4)    as weighted_discount,
       round(avg(discount_to_nav), 4)                                    as simple_avg_discount,
       round(sum(distributions_since + current_nav) / sum(purchase_price_usd + calls_since), 3) as moic_since_purchase
from mart.v_deal_position_performance
group by all;


-- ── Cell 2 · Pricing curve: discount by fund age at purchase ─────────
-- Older funds usually trade at bigger discounts (less upside, more
-- uncertainty about the tail). Rows with negative age are excluded:
-- see audit.purchase_before_vintage.
select case when fund_age_at_purchase between 0 and 3  then '0-3 yrs'
            when fund_age_at_purchase between 4 and 6  then '4-6 yrs'
            when fund_age_at_purchase between 7 and 9  then '7-9 yrs'
            else '10+ yrs' end                                           as fund_age,
       count(*)                                                          as positions,
       round(1 - sum(purchase_price_usd) / sum(reference_nav_usd), 4)    as weighted_discount,
       round(sum(distributions_since + current_nav) / sum(purchase_price_usd + calls_since), 3) as moic_since_purchase
from mart.v_deal_position_performance
where deal_type = 'LP stake' and fund_age_at_purchase >= 0
group by all
order by min(fund_age_at_purchase);


-- ── Cell 3 · By GP: what we paid and how it went ─────────────────────
select gp_name,
       count(*)                                                          as positions,
       round(sum(purchase_price_usd) / 1e6, 1)                           as invested_mm,
       round(1 - sum(purchase_price_usd) / sum(reference_nav_usd), 4)    as weighted_discount,
       round(sum(distributions_since + current_nav) / sum(purchase_price_usd + calls_since), 3) as moic_since_purchase
from mart.v_deal_position_performance
group by all
order by invested_mm desc;


-- ── Cell 4 · Did bigger discounts pay off? ───────────────────────────
-- A bigger discount should mean a higher multiple. If it doesn't, the
-- discount was pricing in real problems with those funds.
select case when discount_to_nav < 0.05 then 'a) under 5%'
            when discount_to_nav < 0.10 then 'b) 5-10%'
            when discount_to_nav < 0.15 then 'c) 10-15%'
            when discount_to_nav < 0.20 then 'd) 15-20%'
            else 'e) 20%+' end                                           as discount_bucket,
       count(*)                                                          as positions,
       round(sum(distributions_since + current_nav) / sum(purchase_price_usd + calls_since), 3) as moic_since_purchase,
       round(avg(years_held), 1)                                         as avg_years_held
from mart.v_deal_position_performance
group by all
order by discount_bucket;


-- ── Cell 5 · Who sold to us ──────────────────────────────────────────
-- Repeat sellers and their pricing. Useful context for sourcing.
select seller_name, seller_type,
       count(distinct deal_id)                                           as deals,
       round(sum(purchase_price_usd) / 1e6, 1)                           as bought_mm,
       round(1 - sum(purchase_price_usd) / sum(reference_nav_usd), 4)    as weighted_discount
from mart.v_deal_position_performance
group by all
order by bought_mm desc;


-- ── Cell 6 · Comps for an IC memo ────────────────────────────────────
-- Set gp_name (and optionally the age range) to pull comparable past
-- positions for a new deal you're pricing.
with params as (select 'Kestrel Partners' as gp_name, 0 as min_age, 20 as max_age)
select deal_id, close_date, asset_name, asset_type, vintage_year, fund_age_at_purchase,
       round(reference_nav_usd / 1e6, 2)   as ref_nav_mm,
       round(purchase_price_usd / 1e6, 2)  as price_mm,
       discount_to_nav,
       moic_since_purchase, years_held
from mart.v_deal_position_performance
where gp_name = (select gp_name from params)
  and fund_age_at_purchase between (select min_age from params) and (select max_age from params)
order by close_date desc;
