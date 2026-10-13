# Design decisions

A running log of decisions for the Halyard practice warehouse. Add new entries at the bottom with a date.

## 2026-10 · Data model

- Build atomic (low-grain) facts as the source of truth; derive the quarterly (high-grain) model from them as views.
- Compute IRR, TVPI, DPI and discount to NAV from cash flows and NAV at query time. Never store them as summable facts.
- Every asset-side fact carries a `document_key` linking to its source document (lineage) from day one.
- Start dimensions as Type 1 (overwrite). Upgrade to Type 2 only when a report needs attribute history. *(Judgment call.)*
- Defer the look-through bridge and a deal-pipeline accumulating snapshot until there's a repeated business need. *(Judgment call.)*
- Valuations are versioned (`version`, `is_latest`) so GP restatements keep history.

## 2026-10 · Build

- Layers: `seed` (generated stand-in for raw), `core`, `mart`, `audit`. These names describe the practice build; for production, use either dbt naming (`raw` → `staging` → `marts`) or medallion (bronze/silver/gold), and don't mix them. *(Judgment call; depends on platform.)*
- Sign convention: amounts are signed from the Halyard fund's perspective (+ = cash into the fund).
- Foreign keys are tested in `audit`, not enforced.
- Dummy data is generated with hash-based deterministic "random" values so every build produces identical numbers.
- Deviation from the original model: `fct_deal_position` carries `_usd` columns; `seed.fx_rate` holds quarterly FX.
- Two GL problems are planted on purpose for reconciliation practice (see README).

## 2026-10 · Notebooks

- Metric logic lives in warehouse views (`sql/07_notebook_views.sql`), not in notebook cells, so notebooks, Power BI and AI agents share one definition.
- Notebooks are MotherDuck SQL notebooks. The `.sql` files in this repo are the source of truth; MotherDuck copies are working copies.
- Net IRR uses a grid search over rates (DuckDB has no XIRR); verified against a Python bisection to 4 decimal places.
- Cash forecast uses average pacing over the last 8 quarters with a stress multiplier. *(Judgment call, not a standard.)*
- Default GP concentration limit in portfolio monitoring is 12%. *(Placeholder; set from the LPA / IC guidelines.)*

## Open items

- Choose the production platform (MotherDuck vs. Microsoft Fabric vs. other) after mapping real sources.
- Compliance review (SOC 2, data residency, access) before any real data goes into a cloud warehouse.
