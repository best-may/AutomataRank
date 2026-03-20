# AutomataRank

AutomataRank is a Clarity smart contract deployed on the Stacks blockchain that profiles trading-bot operator performance, strategy legitimacy, and market-impact footprint. Operators register their bots, submit periodic trade-activity reports, and earn composite scores derived from four weighted dimensions: accuracy, volume, legitimacy, and market impact. An auditor network reviews submitted reports to validate legitimacy signals, and the top-performing bots are recorded on-chain in a transparent leaderboard.

---

## Table of Contents

- [Features](#features)
- [Architecture Overview](#architecture-overview)
- [Scoring System](#scoring-system)
  - [Score Components](#score-components)
  - [Rank Tiers](#rank-tiers)
- [Error Codes](#error-codes)
- [Contract Functions](#contract-functions)
  - [Operator Functions](#operator-functions)
  - [Auditor Functions](#auditor-functions)
  - [Admin Functions](#admin-functions)
  - [Read-Only Functions](#read-only-functions)
- [Data Structures](#data-structures)
- [Constants and Limits](#constants-and-limits)
- [Installation](#installation)
- [Deployment](#deployment)
- [Usage Examples](#usage-examples)

---

## Features

- **Operator registration** — Any Stacks principal can register as an operator and manage up to 10 trading bots.
- **Bot registry** — Each bot records a name, strategy label, trade statistics, and multi-dimensional score breakdown.
- **Trade-report submission** — Operators submit periodic trade-activity reports carrying execution metrics, volume figures, slippage data, market-impact estimates, and counterparty diversity signals.
- **Cooldown enforcement** — Reports are rate-limited to one per bot per approximately 144 blocks (~1 day), preventing score gaming through high-frequency submissions.
- **Automated legitimacy detection** — If a report shows a self-trade ratio exceeding 50%, the contract automatically increments the bot's wash-trade flag counter.
- **Auditor review pipeline** — Whitelisted auditors examine submitted reports, assign a legitimacy score, and apply wash-trade or spam flags that directly feed into recalculated scores.
- **Composite scoring** — Four score components are weighted and combined into a single 0–10000 composite score that determines rank tier.
- **On-chain leaderboard** — The top 10 bots by composite score are stored on-chain; the owner can update slots after an off-chain sort, and the contract automatically attempts to insert any new candidate at slot 10.
- **Suspension controls** — The contract owner can suspend or unsuspend individual operators or bots.
- **Score simulation** — A read-only function lets callers preview the composite score a bot would receive from a hypothetical report without committing any state change.

---

## Architecture Overview

```
CONTRACT-OWNER
     |
     +-- add-auditor / remove-auditor
     +-- suspend / unsuspend operator or bot
     +-- set-leaderboard-slot

OPERATOR
     |
     +-- register-operator
     +-- register-bot (up to 10 per operator)
     +-- set-bot-active
     +-- submit-trade-report  -----> auto wash-trade detection
                                      |
                                      v
                               refresh-bot-scores
                                      |
                                      v
                               try-update-leaderboard

AUDITOR
     |
     +-- review-report -----> apply flags
                               |
                               v
                        recompute all score components
                               |
                               v
                        try-update-leaderboard
```

---

## Scoring System

### Score Components

All four components produce a value in the range 0–10000. The composite score is a weighted sum divided by 10000.

| Component | Weight | Basis |
|---|---|---|
| Accuracy | 30% (3000 bp) | Win rate: `(wins / trades) * 10000` |
| Volume | 20% (2000 bp) | Stepped scale mapped from cumulative micro-STX volume |
| Legitimacy | 30% (3000 bp) | Counterparty diversity minus self-trade and flag penalties |
| Market Impact | 20% (2000 bp) | `MAX_SCORE - price_impact - slippage + (spread_capture / 2)` |

**Volume score scale**

| Cumulative Volume | Score |
|---|---|
| >= 100,000 STX | 10000 |
| >= 10,000 STX | 8000 |
| >= 1,000 STX | 6000 |
| >= 100 STX | 4000 |
| >= 10 STX | 2000 |
| >= 1 STX | 1000 |
| < 1 STX | 0 |

**Legitimacy penalties**

| Flag Type | Points Deducted Per Flag |
|---|---|
| Wash-trade flag | 500 |
| Spam flag | 300 |

### Rank Tiers

| Rank | Minimum Composite Score |
|---|---|
| Novice | 0 |
| Bronze | 2000 |
| Silver | 4000 |
| Gold | 6000 |
| Platinum | 8000 |
| Elite | 9500 |

`get-bot-rank` returns the rank as a numeric index: 0 = Novice, 1 = Bronze, 2 = Silver, 3 = Gold, 4 = Platinum, 5 = Elite.

---

## Error Codes

| Constant | Code | Meaning |
|---|---|---|
| ERR-NOT-OWNER | u100 | Caller is not the contract owner |
| ERR-ALREADY-REGISTERED | u101 | Operator address already registered |
| ERR-NOT-REGISTERED | u102 | Caller has not registered as an operator |
| ERR-BOT-NOT-FOUND | u103 | Supplied bot-id does not exist |
| ERR-UNAUTHORIZED | u104 | Caller lacks permission for this action |
| ERR-INVALID-PARAM | u105 | A parameter value is out of range or malformed |
| ERR-BOT-SUSPENDED | u106 | Operation blocked because the bot or operator is suspended |
| ERR-REPORT-NOT-FOUND | u107 | Supplied report-id does not exist |
| ERR-ALREADY-REVIEWED | u108 | Report has already been reviewed by an auditor |
| ERR-ZERO-AMOUNT | u109 | A required numeric parameter is zero |
| ERR-SCORE-OVERFLOW | u110 | Intermediate score calculation would overflow |
| ERR-COOLDOWN-ACTIVE | u111 | Report cooldown period has not elapsed for this bot |

---

## Contract Functions

### Operator Functions

---

#### `register-operator`

```clarity
(define-public (register-operator))
```

Registers the transaction sender as an operator. No arguments are required. The operator is initialized with a reputation of 5000 (neutral), `suspended: false`, and zero counters.

**Returns:** `(ok true)`

**Errors:** `ERR-ALREADY-REGISTERED` if the caller is already registered.

---

#### `register-bot`

```clarity
(define-public (register-bot (name (string-ascii 32)) (strategy (string-ascii 64))))
```

Registers a new trading bot under the calling operator.

| Parameter | Type | Description |
|---|---|---|
| `name` | string-ascii 32 | Human-readable bot name, must be non-empty |
| `strategy` | string-ascii 64 | Description of the trading strategy, must be non-empty |

The bot is assigned the next available bot-id and stored in the `bots` map. A slot entry is added in `operator-bots` for reverse lookup. Initial legitimacy and impact scores are set to 5000 (neutral); all other scores start at 0.

**Returns:** `(ok uint)` — the newly assigned bot-id.

**Errors:** `ERR-NOT-REGISTERED`, `ERR-BOT-SUSPENDED` (operator suspended), `ERR-INVALID-PARAM` (slot limit of 10 reached or empty strings).

---

#### `set-bot-active`

```clarity
(define-public (set-bot-active (bot-id uint) (active bool)))
```

Activates or deactivates a bot. Only the bot's registered operator may call this function. A suspended bot cannot be toggled.

| Parameter | Type | Description |
|---|---|---|
| `bot-id` | uint | The target bot's identifier |
| `active` | bool | `true` to activate, `false` to deactivate |

**Returns:** `(ok true)`

**Errors:** `ERR-BOT-NOT-FOUND`, `ERR-UNAUTHORIZED`, `ERR-BOT-SUSPENDED`.

---

#### `submit-trade-report`

```clarity
(define-public (submit-trade-report
    (bot-id            uint)
    (trades-executed   uint)
    (trades-won        uint)
    (volume            uint)
    (avg-slippage-bp   uint)
    (max-drawdown-bp   uint)
    (price-impact-bp   uint)
    (spread-capture-bp uint)
    (unique-cps        uint)
    (self-trade-count  uint)))
```

Submits a trade-activity report for a bot. The report is persisted and the bot's cumulative statistics are updated immediately. If the self-trade ratio (`self-trade-count / trades-executed`) exceeds 50%, a wash-trade flag is automatically added. Bot scores are recalculated and the leaderboard update is attempted.

| Parameter | Type | Description |
|---|---|---|
| `bot-id` | uint | Target bot identifier |
| `trades-executed` | uint | Total number of trades in this reporting period (must be > 0) |
| `trades-won` | uint | Number of profitable trades (must be <= `trades-executed`) |
| `volume` | uint | Cumulative trade volume for the period, in micro-STX |
| `avg-slippage-bp` | uint | Average slippage in basis points |
| `max-drawdown-bp` | uint | Maximum drawdown in basis points |
| `price-impact-bp` | uint | Estimated price impact in basis points |
| `spread-capture-bp` | uint | Spread captured in basis points |
| `unique-cps` | uint | Number of unique counterparties observed |
| `self-trade-count` | uint | Number of trades against the operator's own addresses (must be <= `trades-executed`) |

**Returns:** `(ok uint)` — the newly assigned report-id.

**Errors:** `ERR-BOT-NOT-FOUND`, `ERR-NOT-REGISTERED`, `ERR-UNAUTHORIZED`, `ERR-BOT-SUSPENDED`, `ERR-INVALID-PARAM`, `ERR-ZERO-AMOUNT`, `ERR-COOLDOWN-ACTIVE`.

---

### Auditor Functions

---

#### `review-report`

```clarity
(define-public (review-report
    (report-id    uint)
    (review-score uint)
    (wash-trade   bool)
    (spam         bool)))
```

Allows a whitelisted, active auditor to review a previously submitted trade report. The auditor assigns a legitimacy score and may flag the report as a wash-trade or spam operation. Flags are applied to the associated bot, and all four score components are fully recomputed using the validated report metrics (including actual price-impact, slippage, and spread figures from the report). The leaderboard update is attempted with the resulting composite score.

| Parameter | Type | Description |
|---|---|---|
| `report-id` | uint | The report to review |
| `review-score` | uint | Auditor-assigned legitimacy score from 0 to 100 |
| `wash-trade` | bool | `true` to increment the bot's wash-trade flag counter |
| `spam` | bool | `true` to increment the bot's spam flag counter |

**Returns:** `(ok true)`

**Errors:** `ERR-REPORT-NOT-FOUND`, `ERR-UNAUTHORIZED` (caller not an active auditor), `ERR-ALREADY-REVIEWED`, `ERR-INVALID-PARAM` (review-score > 100), `ERR-BOT-NOT-FOUND`.

---

### Admin Functions

---

#### `add-auditor`

```clarity
(define-public (add-auditor (addr principal)))
```

Adds a principal to the auditor whitelist with `active: true` and a `reviews-done` counter of 0. Owner-only.

| Parameter | Type | Description |
|---|---|---|
| `addr` | principal | The address to grant auditor status |

**Returns:** `(ok true)`

**Errors:** `ERR-NOT-OWNER`.

---

#### `remove-auditor`

```clarity
(define-public (remove-auditor (addr principal)))
```

Sets the auditor's `active` flag to `false`, preventing future reviews. The auditor record and review history are preserved. Owner-only.

| Parameter | Type | Description |
|---|---|---|
| `addr` | principal | The auditor address to deactivate |

**Returns:** `(ok true)`

**Errors:** `ERR-NOT-OWNER`, `ERR-UNAUTHORIZED` (address not found in auditor map).

---

#### `suspend-operator`

```clarity
(define-public (suspend-operator (addr principal)))
```

Suspends an operator, blocking all further bot registrations and report submissions from that address. Owner-only.

| Parameter | Type | Description |
|---|---|---|
| `addr` | principal | Operator address to suspend |

**Returns:** `(ok true)`

**Errors:** `ERR-NOT-OWNER`, `ERR-NOT-REGISTERED`.

---

#### `unsuspend-operator`

```clarity
(define-public (unsuspend-operator (addr principal)))
```

Lifts a suspension from an operator. Owner-only.

| Parameter | Type | Description |
|---|---|---|
| `addr` | principal | Operator address to reinstate |

**Returns:** `(ok true)`

**Errors:** `ERR-NOT-OWNER`, `ERR-NOT-REGISTERED`.

---

#### `suspend-bot`

```clarity
(define-public (suspend-bot (bot-id uint)))
```

Suspends a bot and simultaneously deactivates it. Owner-only.

| Parameter | Type | Description |
|---|---|---|
| `bot-id` | uint | Target bot identifier |

**Returns:** `(ok true)`

**Errors:** `ERR-NOT-OWNER`, `ERR-BOT-NOT-FOUND`.

---

#### `unsuspend-bot`

```clarity
(define-public (unsuspend-bot (bot-id uint)))
```

Lifts a suspension from a bot. The bot's `active` state is not automatically restored; the operator must call `set-bot-active` afterward if desired. Owner-only.

| Parameter | Type | Description |
|---|---|---|
| `bot-id` | uint | Target bot identifier |

**Returns:** `(ok true)`

**Errors:** `ERR-NOT-OWNER`, `ERR-BOT-NOT-FOUND`.

---

#### `manual-flag-bot`

```clarity
(define-public (manual-flag-bot (bot-id uint)))
```

Increments the `manual-flags` counter on a bot and triggers a score refresh. May be called by the contract owner or any active auditor.

| Parameter | Type | Description |
|---|---|---|
| `bot-id` | uint | Target bot identifier |

**Returns:** `(ok true)`

**Errors:** `ERR-BOT-NOT-FOUND`, `ERR-UNAUTHORIZED`.

---

#### `set-leaderboard-slot`

```clarity
(define-public (set-leaderboard-slot (slot uint) (bot-id uint)))
```

Directly assigns a bot to a leaderboard slot using the bot's current composite score. Intended for use by the owner after an off-chain sort has determined the correct ranking. Owner-only.

| Parameter | Type | Description |
|---|---|---|
| `slot` | uint | Leaderboard position, must be between 1 and 10 inclusive |
| `bot-id` | uint | The bot to place at that slot |

**Returns:** `(ok true)`

**Errors:** `ERR-NOT-OWNER`, `ERR-INVALID-PARAM`, `ERR-BOT-NOT-FOUND`.

---

### Read-Only Functions

---

#### `get-operator`

```clarity
(define-read-only (get-operator (addr principal)))
```

Returns the full operator record or `none` if not registered.

---

#### `get-bot`

```clarity
(define-read-only (get-bot (bot-id uint)))
```

Returns the full bot record including all score components, counters, and flags, or `none` if the bot-id does not exist.

---

#### `get-trade-report`

```clarity
(define-read-only (get-trade-report (report-id uint)))
```

Returns the full trade report record or `none` if not found.

---

#### `get-leaderboard-slot`

```clarity
(define-read-only (get-leaderboard-slot (slot uint)))
```

Returns the `{ bot-id, composite-score }` tuple at the given leaderboard slot, or `none` if the slot is empty.

---

#### `get-operator-bot-id`

```clarity
(define-read-only (get-operator-bot-id (operator principal) (slot uint)))
```

Returns the `{ bot-id }` record for the given operator at the given slot index (0-based), or `none`.

---

#### `get-auditor`

```clarity
(define-read-only (get-auditor (addr principal)))
```

Returns the auditor record `{ active, reviews-done }` or `none` if the address is not in the whitelist.

---

#### `get-global-stats`

```clarity
(define-read-only (get-global-stats))
```

Returns a tuple of global counters:

```clarity
{
  total-operators: uint,
  total-bots:      uint,
  total-reports:   uint,
  next-bot-id:     uint,
  next-report-id:  uint
}
```

---

#### `get-bot-score`

```clarity
(define-read-only (get-bot-score (bot-id uint)))
```

Returns `(ok uint)` containing the composite score (0–10000), or `ERR-BOT-NOT-FOUND`.

---

#### `get-bot-rank`

```clarity
(define-read-only (get-bot-rank (bot-id uint)))
```

Returns `(ok uint)` with a rank index from 0 to 5 corresponding to Novice through Elite, or `ERR-BOT-NOT-FOUND`.

---

#### `get-score-breakdown`

```clarity
(define-read-only (get-score-breakdown (bot-id uint)))
```

Returns `(ok { accuracy-score, volume-score, legitimacy-score, impact-score, composite-score, rank-index })` or `ERR-BOT-NOT-FOUND`.

---

#### `is-in-cooldown`

```clarity
(define-read-only (is-in-cooldown (bot-id uint)))
```

Returns `true` if the bot's last report was submitted fewer than 144 blocks ago, `false` otherwise. Returns `false` for unknown bot-ids.

---

#### `simulate-score`

```clarity
(define-read-only (simulate-score
    (bot-id          uint)
    (trades-executed uint)
    (trades-won      uint)
    (volume          uint)
    (price-impact-bp uint)
    (avg-slippage-bp uint)
    (spread-bp       uint)
    (unique-cps      uint)
    (self-trades     uint)))
```

Simulates what the composite score would be if the given hypothetical trade report were submitted and reviewed for the specified bot. No state is modified. Returns `(ok uint)` with the projected composite score, or `ERR-BOT-NOT-FOUND`.

| Parameter | Type | Description |
|---|---|---|
| `bot-id` | uint | The bot to simulate against |
| `trades-executed` | uint | Hypothetical number of trades |
| `trades-won` | uint | Hypothetical winning trades |
| `volume` | uint | Hypothetical volume in micro-STX |
| `price-impact-bp` | uint | Hypothetical price impact in basis points |
| `avg-slippage-bp` | uint | Hypothetical average slippage in basis points |
| `spread-bp` | uint | Hypothetical spread capture in basis points |
| `unique-cps` | uint | Hypothetical unique counterparty count |
| `self-trades` | uint | Hypothetical self-trade count |

---

## Data Structures

### operators map

Key: `{ address: principal }`

| Field | Type | Description |
|---|---|---|
| `registered-at` | uint | Block height at registration |
| `bot-count` | uint | Number of bots registered (max 10) |
| `reputation` | uint | Aggregate operator reputation 0–10000 |
| `suspended` | bool | Whether the operator is currently suspended |
| `total-volume` | uint | Cumulative volume across all bots in micro-STX |
| `report-count` | uint | Total reports submitted across all bots |

### bots map

Key: `{ bot-id: uint }`

| Field | Type | Description |
|---|---|---|
| `operator` | principal | Owning operator address |
| `name` | string-ascii 32 | Bot name |
| `strategy` | string-ascii 64 | Strategy description |
| `registered-at` | uint | Block height at registration |
| `active` | bool | Operational status |
| `suspended` | bool | Suspension status |
| `accuracy-score` | uint | 0–10000 |
| `volume-score` | uint | 0–10000 |
| `legitimacy-score` | uint | 0–10000 |
| `impact-score` | uint | 0–10000 |
| `composite-score` | uint | 0–10000 weighted composite |
| `trade-count` | uint | Lifetime trades executed |
| `win-count` | uint | Lifetime winning trades |
| `total-volume` | uint | Lifetime volume in micro-STX |
| `last-report-block` | uint | Block height of last report submission |
| `wash-trade-flags` | uint | Accumulated wash-trade flags |
| `spam-flags` | uint | Accumulated spam flags |
| `manual-flags` | uint | Accumulated manual flags |

### trade-reports map

Key: `{ report-id: uint }`

| Field | Type | Description |
|---|---|---|
| `bot-id` | uint | Associated bot |
| `operator` | principal | Submitting operator |
| `submitted-at` | uint | Block height at submission |
| `trades-executed` | uint | Trades in the period |
| `trades-won` | uint | Winning trades |
| `volume` | uint | Volume in micro-STX |
| `avg-slippage-bp` | uint | Average slippage in basis points |
| `max-drawdown-bp` | uint | Maximum drawdown in basis points |
| `price-impact-bp` | uint | Estimated price impact in basis points |
| `spread-capture-bp` | uint | Spread captured in basis points |
| `unique-counterparties` | uint | Number of distinct counterparties |
| `self-trade-count` | uint | Trades against operator's own addresses |
| `reviewed` | bool | Whether an auditor has reviewed this report |
| `review-score` | uint | Auditor-assigned legitimacy score 0–100 |
| `reviewer` | optional principal | Auditor who reviewed the report |

### leaderboard map

Key: `{ slot: uint }` (slots 1–10)

| Field | Type | Description |
|---|---|---|
| `bot-id` | uint | Bot occupying this leaderboard slot |
| `composite-score` | uint | Score at the time of insertion |

---

## Constants and Limits

| Constant | Value | Meaning |
|---|---|---|
| `MAX-BOTS-PER-OPERATOR` | 10 | Maximum bots a single operator may register |
| `REPORT-COOLDOWN-BLOCKS` | 144 | Minimum blocks between reports per bot (~1 day) |
| `MAX-STRATEGY-LEN` | 64 | Maximum strategy string length |
| `MAX-BOT-NAME-LEN` | 32 | Maximum bot name string length |
| `MAX-SCORE` | 10000 | Upper bound for any score component |
| `LEGITIMACY-PENALTY-WASH` | 500 | Legitimacy points deducted per wash-trade flag |
| `LEGITIMACY-PENALTY-SPAM` | 300 | Legitimacy points deducted per spam flag |
| `WEIGHT-ACCURACY` | 3000 | 30% weight for accuracy in composite |
| `WEIGHT-VOLUME` | 2000 | 20% weight for volume in composite |
| `WEIGHT-LEGITIMACY` | 3000 | 30% weight for legitimacy in composite |
| `WEIGHT-IMPACT` | 2000 | 20% weight for market impact in composite |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) version 2.x or later
- [Node.js](https://nodejs.org/) 18+ (optional, for off-chain tooling)
- A Stacks wallet and the [Stacks CLI](https://docs.hiro.so/stacks-cli) (for mainnet/testnet deployment)

### Install Clarinet

**macOS via Homebrew:**

```bash
brew install clarinet
```

**Linux / macOS via install script:**

```bash
curl -sSfL https://get.clarinet.dev | sh
```

**Verify installation:**

```bash
clarinet --version
```

### Clone the repository

```bash
git clone https://github.com/your-org/automata-rank.git
cd automata-rank
```

### Initialize Clarinet project (if starting fresh)

```bash
clarinet new automata-rank
cd automata-rank
```

Copy `automatarank.clar` into the `contracts/` directory and register it in `Clarinet.toml`:

```toml
[contracts.automata-rank]
path = "contracts/automatarank.clar"
clarity_version = 2
epoch = "3.0"
```

### Run checks

```bash
clarinet check
```

### Run the test suite

```bash
clarinet test
```

### Launch the interactive console

```bash
clarinet console
```

---

## Deployment

### Testnet deployment

1. Generate or import a testnet wallet:

```bash
stx make_keychain -t
```

2. Fund the address using the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

3. Deploy the contract:

```bash
clarinet deployments apply --testnet --secret-key <your-private-key>
```

Alternatively, using the Stacks CLI directly:

```bash
stx deploy_contract automatarank.clar AutomataRank 2000 0 <private-key> -t
```

The `tx-sender` at deployment time becomes the immutable `CONTRACT-OWNER`.

### Mainnet deployment

1. Ensure the deploying address holds sufficient STX to cover the contract deployment fee.

2. Run a final check:

```bash
clarinet check
```

3. Deploy:

```bash
clarinet deployments apply --mainnet --secret-key <your-private-key>
```

4. Record the deployed contract identifier in the format `<deployer-address>.automata-rank` for use in all subsequent contract calls.

### Post-deployment setup

After deployment, the owner should add at least one auditor before operators begin submitting reports:

```bash
# In the Clarinet console or via a signed transaction:
(contract-call? .automata-rank add-auditor 'SP_AUDITOR_ADDRESS)
```

---

## Usage Examples

The following examples use the Clarinet console (`clarinet console`) against the local devnet.

### Register an operator

```clarity
(contract-call? .automata-rank register-operator)
```

### Register a bot

```clarity
(contract-call? .automata-rank register-bot "AlphaBot-v1" "momentum-breakout-stx-usda")
```

Returns `(ok u1)` where `u1` is the new bot-id.

### Submit a trade report

```clarity
(contract-call? .automata-rank submit-trade-report
  u1       ;; bot-id
  u200     ;; trades-executed
  u130     ;; trades-won
  u5000000000  ;; volume: 5000 STX in micro-STX
  u15      ;; avg-slippage-bp
  u250     ;; max-drawdown-bp
  u10      ;; price-impact-bp
  u8       ;; spread-capture-bp
  u190     ;; unique-counterparties
  u2       ;; self-trade-count
)
```

### Query score breakdown

```clarity
(contract-call? .automata-rank get-score-breakdown u1)
```

### Simulate a prospective report

```clarity
(contract-call? .automata-rank simulate-score
  u1 u50 u40 u1000000000 u5 u10 u4 u48 u1)
```

### Check cooldown status

```clarity
(contract-call? .automata-rank is-in-cooldown u1)
```

### Review a report as auditor

```clarity
(contract-call? .automata-rank review-report u1 u88 false false)
```

### View the leaderboard

```clarity
(contract-call? .automata-rank get-leaderboard-slot u1)
(contract-call? .automata-rank get-leaderboard-slot u2)
;; ... up to slot u10
```

---

## License

This project is released under the MIT License. See `LICENSE` for details.