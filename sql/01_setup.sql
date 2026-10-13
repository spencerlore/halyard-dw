-- =====================================================================
-- STEP 1 · Schemas, helpers and build parameters
-- Halyard Secondaries practice warehouse (DuckDB 1.5.x)
--
-- Layers:
--   seed  -> scratch tables used only to GENERATE dummy data.
--            In real life this is replaced by your sources (Sage, CRM,
--            SharePoint extractions). Nothing downstream should read it
--            except the core build.
--   core  -> the low-level dimensional model: conformed dimensions and
--            atomic fact tables. This is the source of truth.
--   mart  -> the high-level dimensional model: quarterly facts DERIVED
--            from core, so they can never drift from the detail.
--   audit -> data quality and reconciliation checks, one view per check.
--
-- Conventions used everywhere:
--   * Amounts are signed from the HALYARD FUND's perspective:
--       positive = cash INTO the fund, negative = cash OUT of the fund.
--     So an LP capital call is +, an LP distribution is -,
--     a call we pay to an underlying GP is -, a distribution we receive is +.
--   * Surrogate keys are integers named <thing>_key; natural/business
--     ids are strings named <thing>_id.
--   * Date keys are integers in YYYYMMDD form, pointing at core.dim_date.
--   * Foreign keys are NOT declared as constraints (same as Snowflake /
--     BigQuery, where they are not enforced). They are TESTED in step 5.
-- =====================================================================

create schema if not exists seed;
create schema if not exists core;
create schema if not exists mart;
create schema if not exists audit;

-- Deterministic pseudo-random numbers.
-- random() gives different data on every run; hashing a label gives the
-- same "random" value every time, so your numbers match mine and reruns
-- are reproducible.
create or replace macro seed.rnd(label) as
    (hash(label::varchar) % 1000000)::double / 1000000.0;          -- [0, 1)

create or replace macro seed.rnd_between(label, lo, hi) as
    lo + (hi - lo) * seed.rnd(label);

-- Date helpers: quarter-end of a date, and the YYYYMMDD key into dim_date.
create or replace macro seed.qe(d) as
    (date_trunc('quarter', d) + interval 3 month - interval 1 day)::date;

create or replace macro seed.dk(d) as
    cast(strftime(d, '%Y%m%d') as integer);

-- Build knobs. Change these and rerun steps 2-5 to see the model at scale.
create or replace table seed.build_params as
select
    120                 as n_lps,             -- Halyard's own investors
    60                  as n_assets,          -- underlying fund interests owned
    date '2026-06-30'   as data_cutoff;       -- last quarter-end with data
