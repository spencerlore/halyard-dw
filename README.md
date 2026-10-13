# Halyard practice data warehouse

A practice data warehouse for **Halyard Partners**, a fictional VC secondaries firm. It's used to learn and prototype the warehouse design for Nimble: dimensional modeling, data quality checks, GL reconciliation, and the SQL notebooks a secondaries firm needs.

> **All data here is generated and fictional.** Never commit real LP, portfolio or accounting data, or any credentials (for example a MotherDuck token), to this repository.

## Repository layout

```
sql/          Build scripts, run in order (01 → 07; 06 is exploration only)
notebooks/    MotherDuck SQL notebooks, one "── Cell N ──" block per cell
docs/         Data model diagrams and design decisions
scripts/      Helper scripts (rebuild the warehouse locally)
```

| File | What it does |
|---|---|
| `sql/01_setup.sql` | Schemas (`seed`, `core`, `mart`, `audit`), helper macros, build parameters |
| `sql/02_dimensions.sql` | Conformed dimensions (fund, investor, asset, date, cash flow type, GL account, ...) |
| `sql/03_facts.sql` | Atomic fact tables + `dim_document`; generates the dummy data |
| `sql/04_marts.sql` | Quarterly marts derived from `core` (views) |
| `sql/05_checks.sql` | Data quality and GL reconciliation checks (`audit` schema) |
| `sql/06_explore.sql` | Example queries; creates nothing |
| `sql/07_notebook_views.sql` | Gold views used by the notebooks, plus their tests. Run after 05 |

## Layers

| Schema | Medallion equivalent | Purpose |
|---|---|---|
| `seed` | bronze (stand-in) | Scratch tables that generate dummy data. In production, replaced by raw source data |
| `core` | silver | Conformed dimensions and atomic facts. The source of truth |
| `mart` | gold | Quarterly facts and metric views. What BI tools and AI agents read |
| `audit` | (tests) | One view per check; zero rows = pass. `audit.summary` lists them all |

## Conventions

- Amounts are signed from the **Halyard fund's perspective**: positive = cash into the fund.
- Surrogate keys are `<thing>_key`; business identifiers are `<thing>_id`.
- Date keys are integers `YYYYMMDD` pointing at `core.dim_date`.
- Foreign keys are **tested, not enforced** (same as cloud warehouses).
- Metrics (TVPI, DPI, IRR, discount to NAV) are computed in views from additive parts and never stored as summable facts.

## Build locally (DuckDB)

Requires the DuckDB CLI (`winget install DuckDB.cli`).

```powershell
.\scripts\build.ps1            # creates halyard.duckdb from scratch
duckdb -ui halyard.duckdb      # open the notebook UI
```

Then run `select * from audit.summary order by failing_rows desc;`. Expected failures are listed below.

## Load into MotherDuck

Upload the local `halyard.duckdb` as a MotherDuck database (check MotherDuck's docs for the current upload command), or run the `sql/` files in order inside a MotherDuck notebook after `use halyard;`. MotherDuck has no notebook import, so paste each `── Cell N ──` block from `notebooks/` into its own cell.

## Expected check failures (by design)

| Check | Why it fails |
|---|---|
| `recon_realized_gain_gl` | Planted: one 2025 distribution was never booked in the GL |
| `recon_investments_fv_gl` | Planted: GL unrealized gains booked from first-reported NAV; GP restatements were never re-booked |
| `purchase_before_vintage` | Dummy-data flaw: 7 positions bought before their fund's vintage year |

Also note: asset names aren't unique (43 names across 60 holdings), so always group by `asset_key`.

## Notebooks

| Notebook | Audience | Replaces |
|---|---|---|
| `nb1_daily_data_health` | Data engineer, daily | "Is the data OK?" checks |
| `nb2_quarter_end_close` | Accounting, during close | The missing-statements spreadsheet |
| `nb3_fund_performance_pack` | CFO, partners, IR | Quarterly LP report numbers |
| `nb4_cash_commitment_forecast` | CFO | The liquidity spreadsheet |
| `nb5_portfolio_monitoring` | Investment team | The weekly portfolio review |
| `nb6_deal_pricing_history` | Investment team | Digging through old deal files |

More detail: [`docs/data-model.md`](docs/data-model.md) and [`docs/decisions.md`](docs/decisions.md).
