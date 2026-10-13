# Halyard data model

Halyard Partners is a fictional VC secondaries firm used to practise warehouse design. These diagrams come from the original data-model page; GitHub renders them automatically.

- **High-level** = coarse grain: one row per fund, investor or holding per quarter.
- **Low-level** = atomic grain: one row per cash movement, valuation document or journal line.

The build in `/sql` implements the low-level dimensional model as the `core` schema and derives the high-level model as views in `mart`.

## 1a. ERD, high-level (quarterly, coarse)

```mermaid
erDiagram
  FUND ||--o{ COMMITMENT : "raises"
  INVESTOR ||--o{ COMMITMENT : "makes"
  COMMITMENT ||--o{ CAPITAL_ACCOUNT_QTR : "rolls forward"
  FUND ||--o{ SECONDARY_DEAL : "executes"
  SELLER ||--o{ SECONDARY_DEAL : "sells in"
  SECONDARY_DEAL ||--|{ HOLDING : "originates"
  FUND ||--o{ HOLDING : "owns"
  ASSET ||--o{ HOLDING : "held as"
  HOLDING ||--o{ HOLDING_NAV_QTR : "valued each qtr"

  FUND {
    string fund_id PK
    string fund_name
    int vintage_year
    string strategy "LP-stake or GP-led"
    decimal fund_size
    string base_currency
  }
  INVESTOR {
    string investor_id PK
    string investor_name
    string investor_type "pension, endowment, FoF, family office"
  }
  COMMITMENT {
    string commitment_id PK
    string fund_id FK
    string investor_id FK
    decimal commitment_amount
    date close_date
  }
  CAPITAL_ACCOUNT_QTR {
    string commitment_id PK
    date quarter_end PK
    decimal beginning_balance
    decimal contributions
    decimal distributions
    decimal mgmt_fees
    decimal allocated_gain_loss
    decimal ending_balance
    decimal unfunded_commitment
  }
  SELLER {
    string seller_id PK
    string seller_name
    string seller_type "LP or GP"
  }
  SECONDARY_DEAL {
    string deal_id PK
    string fund_id FK
    string seller_id FK
    string deal_type "LP stake or continuation vehicle"
    date reference_date "NAV date price is based on"
    date close_date
    decimal reference_nav
    decimal purchase_price
    decimal unfunded_assumed
  }
  ASSET {
    string asset_id PK
    string asset_name "e.g. Acme Ventures Fund IV"
    string asset_type "LP interest, CV interest, direct"
    string gp_name
    int vintage_year
  }
  HOLDING {
    string holding_id PK
    string fund_id FK
    string asset_id FK
    string deal_id FK
    decimal cost_basis
  }
  HOLDING_NAV_QTR {
    string holding_id PK
    date quarter_end PK
    decimal reported_nav
    decimal contributed_qtd
    decimal distributed_qtd
    decimal unfunded
  }
```

## 1b. ERD, low-level (transaction, atomic)

```mermaid
erDiagram
  FUND ||--o{ COMMITMENT : "raises"
  INVESTOR ||--o{ COMMITMENT : "makes"
  FUND ||--o{ CAPITAL_CALL : "issues"
  CAPITAL_CALL ||--|{ CALL_ALLOCATION : "split by LP"
  COMMITMENT ||--o{ CALL_ALLOCATION : "funds"
  FUND ||--o{ DISTRIBUTION : "declares"
  DISTRIBUTION ||--|{ DIST_ALLOCATION : "split by LP"
  COMMITMENT ||--o{ DIST_ALLOCATION : "receives"
  FUND ||--o{ SECONDARY_DEAL : "buys in"
  SELLER ||--o{ SECONDARY_DEAL : "sells in"
  SECONDARY_DEAL ||--|{ DEAL_POSITION : "contains"
  HOLDING ||--o{ DEAL_POSITION : "built by"
  FUND ||--o{ HOLDING : "owns"
  ASSET ||--o{ HOLDING : "held as"
  GP ||--o{ ASSET : "manages"
  ASSET ||--o{ ASSET_COMPANY_EXPOSURE : "looks through to"
  PORTFOLIO_COMPANY ||--o{ ASSET_COMPANY_EXPOSURE : "held via"
  HOLDING ||--o{ ASSET_CASH_FLOW : "calls and distributes"
  HOLDING ||--o{ ASSET_VALUATION : "valued as of"
  SOURCE_DOCUMENT ||--o{ ASSET_CASH_FLOW : "evidences"
  SOURCE_DOCUMENT ||--o{ ASSET_VALUATION : "evidences"
  FUND ||--o{ JOURNAL_ENTRY : "books"
  JOURNAL_ENTRY ||--|{ JOURNAL_LINE : "has"
  GL_ACCOUNT ||--o{ JOURNAL_LINE : "posted to"

  FUND {
    string fund_id PK
    string fund_name
    int vintage_year
    string strategy
    string base_currency
    date final_close_date
  }
  INVESTOR {
    string investor_id PK
    string legal_name
    string investor_type
    string domicile
  }
  COMMITMENT {
    string commitment_id PK
    string fund_id FK
    string investor_id FK
    decimal commitment_amount
    date admitted_date
  }
  CAPITAL_CALL {
    string call_id PK
    string fund_id FK
    string notice_number
    date notice_date
    date due_date
    decimal total_amount
  }
  CALL_ALLOCATION {
    string call_alloc_id PK
    string call_id FK
    string commitment_id FK
    decimal investment_amount
    decimal mgmt_fee_amount
    decimal fund_expense_amount
  }
  DISTRIBUTION {
    string dist_id PK
    string fund_id FK
    date payment_date
    decimal total_amount
  }
  DIST_ALLOCATION {
    string dist_alloc_id PK
    string dist_id FK
    string commitment_id FK
    decimal return_of_capital
    decimal realized_gain
    decimal carry_withheld
    boolean is_recallable
  }
  SELLER {
    string seller_id PK
    string seller_name
    string seller_type
  }
  SECONDARY_DEAL {
    string deal_id PK
    string fund_id FK
    string seller_id FK
    string deal_type
    date reference_date
    date signing_date
    date close_date
  }
  DEAL_POSITION {
    string deal_position_id PK
    string deal_id FK
    string holding_id FK
    decimal reference_nav
    decimal purchase_price
    decimal unfunded_assumed
    decimal post_reference_adjustment "flows between ref date and close"
  }
  HOLDING {
    string holding_id PK
    string fund_id FK
    string asset_id FK
    string currency
  }
  GP {
    string gp_id PK
    string gp_name
    string hq_country
  }
  ASSET {
    string asset_id PK
    string gp_id FK
    string asset_name
    string asset_type
    int vintage_year
    decimal asset_fund_size
  }
  PORTFOLIO_COMPANY {
    string company_id PK
    string company_name
    string sector
    string stage
  }
  ASSET_COMPANY_EXPOSURE {
    string asset_id PK
    string company_id PK
    date as_of_date PK
    decimal pct_of_asset_nav
  }
  ASSET_CASH_FLOW {
    string asset_cf_id PK
    string holding_id FK
    string document_id FK
    date effective_date
    string flow_type "call, distribution"
    string component "investment, fee, ROC, gain"
    decimal amount_local
  }
  ASSET_VALUATION {
    string valuation_id PK
    string holding_id FK
    string document_id FK
    date as_of_date
    int version "restatements"
    decimal reported_nav_local
  }
  SOURCE_DOCUMENT {
    string document_id PK
    string doc_type "CAS, notice, quarterly letter"
    date received_date
    string sharepoint_url
    string extraction_status
  }
  JOURNAL_ENTRY {
    string je_id PK
    string fund_id FK
    date posting_date
    string je_source "Sage batch id"
  }
  JOURNAL_LINE {
    string je_line_id PK
    string je_id FK
    string account_id FK
    decimal debit
    decimal credit
    string subledger_ref "holding or commitment id"
  }
  GL_ACCOUNT {
    string account_id PK
    string account_number
    string account_name
    string account_type
  }
```

## 3a. Dimensional model, high-level

```mermaid
erDiagram
  DIM_QUARTER ||--o{ FCT_CAPITAL_ACCOUNT_QTR : "quarter_key"
  DIM_FUND ||--o{ FCT_CAPITAL_ACCOUNT_QTR : "fund_key"
  DIM_INVESTOR ||--o{ FCT_CAPITAL_ACCOUNT_QTR : "investor_key"
  DIM_QUARTER ||--o{ FCT_HOLDING_NAV_QTR : "quarter_key"
  DIM_FUND ||--o{ FCT_HOLDING_NAV_QTR : "fund_key"
  DIM_ASSET ||--o{ FCT_HOLDING_NAV_QTR : "asset_key"
  DIM_QUARTER ||--o{ FCT_DEAL : "close_quarter_key"
  DIM_FUND ||--o{ FCT_DEAL : "fund_key"
  DIM_SELLER ||--o{ FCT_DEAL : "seller_key"

  FCT_CAPITAL_ACCOUNT_QTR {
    int quarter_key FK
    int fund_key FK
    int investor_key FK
    decimal commitment_amount "semi-additive"
    decimal beginning_balance "semi-additive"
    decimal contributions "additive"
    decimal distributions "additive"
    decimal mgmt_fees "additive"
    decimal allocated_gain_loss "additive"
    decimal ending_balance "semi-additive"
    decimal unfunded_commitment "semi-additive"
  }
  FCT_HOLDING_NAV_QTR {
    int quarter_key FK
    int fund_key FK
    int asset_key FK
    decimal reported_nav "semi-additive"
    decimal contributed_qtd "additive"
    decimal distributed_qtd "additive"
    decimal unfunded "semi-additive"
    decimal cost_basis "semi-additive"
  }
  FCT_DEAL {
    string deal_id "degenerate"
    int close_quarter_key FK
    int fund_key FK
    int seller_key FK
    string deal_type "degenerate"
    decimal reference_nav "additive"
    decimal purchase_price "additive"
    decimal unfunded_assumed "additive"
  }
  DIM_QUARTER {
    int quarter_key PK
    date quarter_end
    string quarter_label "2026-Q2"
    int fiscal_year
  }
  DIM_FUND {
    int fund_key PK
    string fund_id
    string fund_name
    int vintage_year
    string strategy
  }
  DIM_INVESTOR {
    int investor_key PK
    string investor_id
    string investor_name
    string investor_type
  }
  DIM_ASSET {
    int asset_key PK
    string asset_id
    string asset_name
    string asset_type
    string gp_name
    int vintage_year
  }
  DIM_SELLER {
    int seller_key PK
    string seller_id
    string seller_name
    string seller_type
  }
```

## 3b. Dimensional model, low-level: LP capital activity

```mermaid
erDiagram
  DIM_DATE ||--o{ FCT_LP_CASH_FLOW : "effective / due date"
  DIM_FUND ||--o{ FCT_LP_CASH_FLOW : "fund_key"
  DIM_INVESTOR ||--o{ FCT_LP_CASH_FLOW : "investor_key"
  DIM_CASH_FLOW_TYPE ||--o{ FCT_LP_CASH_FLOW : "cf_type_key"
  DIM_CURRENCY ||--o{ FCT_LP_CASH_FLOW : "currency_key"
  DIM_DATE ||--o{ FCT_COMMITMENT_CHANGE : "effective_date_key"
  DIM_FUND ||--o{ FCT_COMMITMENT_CHANGE : "fund_key"
  DIM_INVESTOR ||--o{ FCT_COMMITMENT_CHANGE : "investor_key"

  FCT_LP_CASH_FLOW {
    int effective_date_key FK
    int due_date_key FK
    int fund_key FK
    int investor_key FK
    int cf_type_key FK
    int currency_key FK
    string commitment_id "degenerate"
    string notice_number "degenerate"
    decimal amount "additive, fund perspective"
  }
  FCT_COMMITMENT_CHANGE {
    int effective_date_key FK
    int fund_key FK
    int investor_key FK
    string commitment_id "degenerate"
    string change_reason "initial, subsequent close, transfer"
    decimal commitment_delta "additive"
  }
  DIM_DATE {
    int date_key PK
    date calendar_date
    date quarter_end
    int fiscal_year
  }
  DIM_FUND {
    int fund_key PK
    string fund_id
    string fund_name
    int vintage_year
    string strategy
    string base_currency
  }
  DIM_INVESTOR {
    int investor_key PK
    string investor_id
    string legal_name
    string investor_type
    string domicile
  }
  DIM_CASH_FLOW_TYPE {
    int cf_type_key PK
    string flow_type "call, distribution"
    string component "investment, fee, expense, ROC, gain, carry"
    boolean is_recallable
    boolean reduces_unfunded
    boolean is_fee
  }
  DIM_CURRENCY {
    int currency_key PK
    string iso_code
  }
```

## 3b. Dimensional model, low-level: portfolio (deals, asset cash flows, valuations)

```mermaid
erDiagram
  DIM_DATE ||--o{ FCT_DEAL_POSITION : "reference / close date"
  DIM_FUND ||--o{ FCT_DEAL_POSITION : "fund_key"
  DIM_ASSET ||--o{ FCT_DEAL_POSITION : "asset_key"
  DIM_SELLER ||--o{ FCT_DEAL_POSITION : "seller_key"
  DIM_DATE ||--o{ FCT_ASSET_CASH_FLOW : "effective / received date"
  DIM_FUND ||--o{ FCT_ASSET_CASH_FLOW : "fund_key"
  DIM_ASSET ||--o{ FCT_ASSET_CASH_FLOW : "asset_key"
  DIM_CASH_FLOW_TYPE ||--o{ FCT_ASSET_CASH_FLOW : "cf_type_key"
  DIM_DOCUMENT ||--o{ FCT_ASSET_CASH_FLOW : "document_key"
  DIM_DATE ||--o{ FCT_ASSET_VALUATION : "as_of / received date"
  DIM_FUND ||--o{ FCT_ASSET_VALUATION : "fund_key"
  DIM_ASSET ||--o{ FCT_ASSET_VALUATION : "asset_key"
  DIM_DOCUMENT ||--o{ FCT_ASSET_VALUATION : "document_key"
  DIM_ASSET ||--o{ BRIDGE_ASSET_COMPANY : "asset_key"
  DIM_PORTFOLIO_COMPANY ||--o{ BRIDGE_ASSET_COMPANY : "company_key"

  FCT_DEAL_POSITION {
    int reference_date_key FK
    int close_date_key FK
    int fund_key FK
    int asset_key FK
    int seller_key FK
    string deal_id "degenerate"
    string deal_type "degenerate"
    decimal reference_nav "additive"
    decimal purchase_price "additive"
    decimal unfunded_assumed "additive"
    decimal post_reference_adjustment "additive"
  }
  FCT_ASSET_CASH_FLOW {
    int effective_date_key FK
    int received_date_key FK
    int fund_key FK
    int asset_key FK
    int cf_type_key FK
    int document_key FK
    int currency_key FK
    decimal amount_local "additive"
    decimal amount_usd "additive"
  }
  FCT_ASSET_VALUATION {
    int as_of_date_key FK
    int received_date_key FK
    int fund_key FK
    int asset_key FK
    int document_key FK
    int currency_key FK
    int version
    boolean is_latest
    decimal reported_nav_local "semi-additive"
    decimal reported_nav_usd "semi-additive"
  }
  DIM_ASSET {
    int asset_key PK
    string asset_id
    string asset_name
    string asset_type
    int vintage_year
    string gp_name "flattened from GP"
    string gp_hq_country "flattened from GP"
  }
  DIM_SELLER {
    int seller_key PK
    string seller_name
    string seller_type
  }
  DIM_DOCUMENT {
    int document_key PK
    string doc_type
    date received_date
    string sharepoint_url
    string extraction_method "manual, parser, LLM"
  }
  BRIDGE_ASSET_COMPANY {
    int asset_key FK
    int company_key FK
    date effective_from
    date effective_to
    decimal weight "share of asset NAV"
  }
  DIM_PORTFOLIO_COMPANY {
    int company_key PK
    string company_name
    string sector
    string stage
  }
```

## 3b. Dimensional model, low-level: general ledger

```mermaid
erDiagram
  DIM_DATE ||--o{ FCT_GL_LINE : "posting_date_key"
  DIM_FUND ||--o{ FCT_GL_LINE : "fund_key"
  DIM_GL_ACCOUNT ||--o{ FCT_GL_LINE : "account_key"

  FCT_GL_LINE {
    int posting_date_key FK
    int fund_key FK
    int account_key FK
    string je_id "degenerate"
    string subledger_ref "holding or commitment id"
    decimal amount "debit positive, credit negative"
  }
  DIM_GL_ACCOUNT {
    int account_key PK
    string account_number
    string account_name
    string account_type
    string recon_category "contributions, distributions, investments at FV"
  }
```
