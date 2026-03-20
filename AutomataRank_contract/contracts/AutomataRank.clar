;; AutomataRank
;; Profiles trading-bot operator performance, strategy legitimacy, and market-impact footprint.
;; Operators register bots, submit trade reports, and earn scores based on accuracy,
;; volume, legitimacy signals, and market-impact metrics.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-ALREADY-REGISTERED   (err u101))
(define-constant ERR-NOT-REGISTERED       (err u102))
(define-constant ERR-BOT-NOT-FOUND        (err u103))
(define-constant ERR-UNAUTHORIZED          (err u104))
(define-constant ERR-INVALID-PARAM         (err u105))
(define-constant ERR-BOT-SUSPENDED         (err u106))
(define-constant ERR-REPORT-NOT-FOUND      (err u107))
(define-constant ERR-ALREADY-REVIEWED      (err u108))
(define-constant ERR-ZERO-AMOUNT           (err u109))
(define-constant ERR-SCORE-OVERFLOW        (err u110))
(define-constant ERR-COOLDOWN-ACTIVE       (err u111))

;; Score component weights (basis points, sum = 10000)
(define-constant WEIGHT-ACCURACY       u3000) ;; 30%
(define-constant WEIGHT-VOLUME         u2000) ;; 20%
(define-constant WEIGHT-LEGITIMACY     u3000) ;; 30%
(define-constant WEIGHT-IMPACT         u2000) ;; 20%

;; Rank thresholds (composite score out of 10000)
(define-constant RANK-NOVICE      u0)
(define-constant RANK-BRONZE      u2000)
(define-constant RANK-SILVER      u4000)
(define-constant RANK-GOLD        u6000)
(define-constant RANK-PLATINUM    u8000)
(define-constant RANK-ELITE       u9500)

;; Misc limits
(define-constant MAX-BOTS-PER-OPERATOR   u10)
(define-constant REPORT-COOLDOWN-BLOCKS  u144)  ;; ~1 day on Stacks
(define-constant MAX-STRATEGY-LEN        u64)
(define-constant MAX-BOT-NAME-LEN        u32)
(define-constant LEGITIMACY-PENALTY-WASH u500)  ;; points deducted for wash-trade flag
(define-constant LEGITIMACY-PENALTY-SPAM u300)  ;; points deducted for spam flag
(define-constant MAX-SCORE               u10000)

;; ============================================================
;; DATA MAPS & VARS
;; ============================================================

;; Global counters
(define-data-var next-bot-id    uint u1)
(define-data-var next-report-id uint u1)
(define-data-var total-operators uint u0)
(define-data-var total-bots      uint u0)
(define-data-var total-reports   uint u0)

;; Operator registry
(define-map operators
  { address: principal }
  {
    registered-at:  uint,   ;; stacks-block-height at registration
    bot-count:      uint,
    reputation:     uint,   ;; 0-10000 aggregate operator reputation
    suspended:      bool,
    total-volume:   uint,   ;; cumulative STX-equivalent volume (micro-STX)
    report-count:   uint
  }
)

;; Bot registry  (keyed by bot-id)
(define-map bots
  { bot-id: uint }
  {
    operator:         principal,
    name:             (string-ascii 32),
    strategy:         (string-ascii 64),
    registered-at:    uint,
    active:           bool,
    suspended:        bool,
    ;; Score components (0-10000 each)
    accuracy-score:   uint,
    volume-score:     uint,
    legitimacy-score: uint,
    impact-score:     uint,
    composite-score:  uint,
    ;; Counters
    trade-count:      uint,
    win-count:        uint,
    total-volume:     uint,  ;; micro-STX
    last-report-block: uint,
    ;; Legitimacy flags
    wash-trade-flags: uint,
    spam-flags:       uint,
    manual-flags:     uint
  }
)

;; Reverse lookup: operator -> list of bot-ids (stored per slot index)
(define-map operator-bots
  { operator: principal, slot: uint }
  { bot-id: uint }
)

;; Trade reports submitted by operators
(define-map trade-reports
  { report-id: uint }
  {
    bot-id:         uint,
    operator:       principal,
    submitted-at:   uint,
    ;; Trade metrics
    trades-executed: uint,
    trades-won:      uint,
    volume:          uint,   ;; micro-STX
    avg-slippage-bp: uint,   ;; average slippage in basis points
    max-drawdown-bp: uint,   ;; max drawdown in basis points
    ;; Market-impact metrics
    price-impact-bp: uint,   ;; estimated price impact in basis points
    spread-capture-bp: uint, ;; spread captured in basis points
    ;; Legitimacy signals
    unique-counterparties: uint,
    self-trade-count:      uint,
    ;; Review state
    reviewed:       bool,
    review-score:   uint,  ;; auditor-assigned legitimacy score 0-100
    reviewer:       (optional principal)
  }
)

;; Auditor whitelist
(define-map auditors
  { address: principal }
  { active: bool, reviews-done: uint }
)

;; Global leaderboard slot (rank -> bot-id); maintained off-chain but
;; we store the top-10 on-chain for transparency
(define-map leaderboard
  { slot: uint }  ;; 1-10
  { bot-id: uint, composite-score: uint }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-auditor (addr principal))
  (match (map-get? auditors { address: addr })
    entry (get active entry)
    false
  )
)

(define-private (operator-exists (addr principal))
  (is-some (map-get? operators { address: addr }))
)

(define-private (bot-exists (bot-id uint))
  (is-some (map-get? bots { bot-id: bot-id }))
)

(define-private (clamp-score (raw uint))
  (if (> raw MAX-SCORE) MAX-SCORE raw)
)

;; Calculate accuracy score from win rate (wins/trades * 10000)
(define-private (calc-accuracy-score (wins uint) (trades uint))
  (if (is-eq trades u0)
    u0
    (clamp-score (/ (* wins u10000) trades))
  )
)

;; Map volume (micro-STX) to a 0-10000 score using log-like stepped scale
(define-private (calc-volume-score (vol uint))
  (if (>= vol u100000000000)  ;; >= 100k STX
    u10000
    (if (>= vol u10000000000) ;; >= 10k STX
      u8000
      (if (>= vol u1000000000) ;; >= 1k STX
        u6000
        (if (>= vol u100000000) ;; >= 100 STX
          u4000
          (if (>= vol u10000000) ;; >= 10 STX
            u2000
            (if (>= vol u1000000) ;; >= 1 STX
              u1000
              u0
            )
          )
        )
      )
    )
  )
)

;; Calculate legitimacy score penalising self-trades and flags
(define-private (calc-legitimacy-score
    (unique-cps uint)
    (self-trades uint)
    (total-trades uint)
    (wash-flags uint)
    (spam-flags uint))
  (let (
    ;; Base: ratio of unique counterparties to trades (proxy for genuine activity)
    (base-score
      (if (is-eq total-trades u0)
        u5000
        (clamp-score (/ (* unique-cps u10000) total-trades))
      )
    )
    ;; Self-trade penalty: proportional to self-trade ratio
    (self-trade-penalty
      (if (is-eq total-trades u0)
        u0
        (/ (* self-trades u10000) total-trades)
      )
    )
    ;; Flag penalties
    (wash-penalty (* wash-flags LEGITIMACY-PENALTY-WASH))
    (spam-penalty  (* spam-flags LEGITIMACY-PENALTY-SPAM))
    (raw-score
      (if (> (+ self-trade-penalty (+ wash-penalty spam-penalty)) base-score)
        u0
        (- base-score (+ self-trade-penalty (+ wash-penalty spam-penalty)))
      )
    )
  )
    (clamp-score raw-score)
  )
)

;; Calculate market-impact score: lower impact is better
;; price-impact-bp and avg-slippage-bp penalise the score
(define-private (calc-impact-score (price-impact-bp uint) (slippage-bp uint) (spread-bp uint))
  (let (
    ;; Start from max; deduct for impact and slippage, reward for spread capture
    (penalty (+ price-impact-bp slippage-bp))
    (reward  (/ spread-bp u2))
    (raw-score
      (if (> penalty (+ MAX-SCORE reward))
        u0
        (clamp-score (+ (- MAX-SCORE penalty) reward))
      )
    )
  )
    raw-score
  )
)

;; Weighted composite score
(define-private (calc-composite
    (acc uint) (vol uint) (leg uint) (imp uint))
  (clamp-score
    (/
      (+
        (* acc WEIGHT-ACCURACY)
        (+ (* vol WEIGHT-VOLUME)
          (+ (* leg WEIGHT-LEGITIMACY)
             (* imp WEIGHT-IMPACT)
          )
        )
      )
      u10000
    )
  )
)

;; Determine rank label index from composite score
(define-private (score-to-rank-index (score uint))
  (if (>= score RANK-ELITE)     u5
    (if (>= score RANK-PLATINUM) u4
      (if (>= score RANK-GOLD)   u3
        (if (>= score RANK-SILVER) u2
          (if (>= score RANK-BRONZE) u1
            u0
          )
        )
      )
    )
  )
)

;; Update the on-chain leaderboard slot if the new score qualifies
(define-private (try-update-leaderboard (bot-id uint) (new-score uint))
  (let (
    (slot10 (map-get? leaderboard { slot: u10 }))
    (min-score (match slot10 s (get composite-score s) u0))
  )
    (if (> new-score min-score)
      ;; Naive insertion at slot 10 - a full sort would require iteration
      ;; off-chain indexers re-sort; on-chain we at least record the candidate
      (map-set leaderboard { slot: u10 } { bot-id: bot-id, composite-score: new-score })
      false
    )
  )
)

;; Recompute and persist all scores for a bot after a report is applied
(define-private (refresh-bot-scores (bot-id uint))
  (match (map-get? bots { bot-id: bot-id })
    bot
    (let (
      (acc (calc-accuracy-score (get win-count bot) (get trade-count bot)))
      (vol (calc-volume-score (get total-volume bot)))
      (leg (calc-legitimacy-score
              (get trade-count bot)   ;; use trade-count as proxy for unique-cps accumulated
              u0
              (get trade-count bot)
              (get wash-trade-flags bot)
              (get spam-flags bot)
            )
          )
      (imp (calc-impact-score u0 u0 u0)) ;; default until report review
      (comp (calc-composite acc vol leg imp))
    )
      (map-set bots { bot-id: bot-id }
        (merge bot {
          accuracy-score:   acc,
          volume-score:     vol,
          legitimacy-score: leg,
          impact-score:     imp,
          composite-score:  comp
        })
      )
      (try-update-leaderboard bot-id comp)
      true
    )
    false
  )
)

;; ============================================================
;; OPERATOR FUNCTIONS
;; ============================================================

;; Register as an operator
(define-public (register-operator)
  (begin
    (asserts! (not (operator-exists tx-sender)) ERR-ALREADY-REGISTERED)
    (map-set operators { address: tx-sender }
      {
        registered-at: stacks-block-height,
        bot-count:     u0,
        reputation:    u5000,
        suspended:     false,
        total-volume:  u0,
        report-count:  u0
      }
    )
    (var-set total-operators (+ (var-get total-operators) u1))
    (ok true)
  )
)

;; Register a trading bot under the calling operator
(define-public (register-bot
    (name (string-ascii 32))
    (strategy (string-ascii 64)))
  (let (
    (op (unwrap! (map-get? operators { address: tx-sender }) ERR-NOT-REGISTERED))
    (bot-id (var-get next-bot-id))
    (slot (get bot-count op))
  )
    (asserts! (not (get suspended op)) ERR-BOT-SUSPENDED)
    (asserts! (< slot MAX-BOTS-PER-OPERATOR) ERR-INVALID-PARAM)
    (asserts! (> (len name) u0) ERR-INVALID-PARAM)
    (asserts! (> (len strategy) u0) ERR-INVALID-PARAM)

    (map-set bots { bot-id: bot-id }
      {
        operator:          tx-sender,
        name:              name,
        strategy:          strategy,
        registered-at:     stacks-block-height,
        active:            true,
        suspended:         false,
        accuracy-score:    u0,
        volume-score:      u0,
        legitimacy-score:  u5000,
        impact-score:      u5000,
        composite-score:   u0,
        trade-count:       u0,
        win-count:         u0,
        total-volume:      u0,
        last-report-block: u0,
        wash-trade-flags:  u0,
        spam-flags:        u0,
        manual-flags:      u0
      }
    )
    (map-set operator-bots { operator: tx-sender, slot: slot }
      { bot-id: bot-id }
    )
    (map-set operators { address: tx-sender }
      (merge op { bot-count: (+ slot u1) })
    )
    (var-set next-bot-id  (+ bot-id u1))
    (var-set total-bots   (+ (var-get total-bots) u1))
    (ok bot-id)
  )
)

;; Deactivate / reactivate a bot
(define-public (set-bot-active (bot-id uint) (active bool))
  (let (
    (bot (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get operator bot)) ERR-UNAUTHORIZED)
    (asserts! (not (get suspended bot)) ERR-BOT-SUSPENDED)
    (map-set bots { bot-id: bot-id } (merge bot { active: active }))
    (ok true)
  )
)

;; Submit a trade-activity report for a bot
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
    (self-trade-count  uint))
  (let (
    (bot (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
    (op  (unwrap! (map-get? operators { address: tx-sender }) ERR-NOT-REGISTERED))
    (report-id (var-get next-report-id))
    (now stacks-block-height)
  )
    (asserts! (is-eq tx-sender (get operator bot)) ERR-UNAUTHORIZED)
    (asserts! (not (get suspended bot)) ERR-BOT-SUSPENDED)
    (asserts! (not (get suspended op))  ERR-BOT-SUSPENDED)
    (asserts! (get active bot) ERR-INVALID-PARAM)
    (asserts! (> trades-executed u0) ERR-ZERO-AMOUNT)
    (asserts! (<= trades-won trades-executed) ERR-INVALID-PARAM)
    (asserts! (<= self-trade-count trades-executed) ERR-INVALID-PARAM)
    ;; Enforce cooldown between reports
    (asserts!
      (or
        (is-eq (get last-report-block bot) u0)
        (>= (- now (get last-report-block bot)) REPORT-COOLDOWN-BLOCKS)
      )
      ERR-COOLDOWN-ACTIVE
    )

    ;; Persist report
    (map-set trade-reports { report-id: report-id }
      {
        bot-id:               bot-id,
        operator:             tx-sender,
        submitted-at:         now,
        trades-executed:      trades-executed,
        trades-won:           trades-won,
        volume:               volume,
        avg-slippage-bp:      avg-slippage-bp,
        max-drawdown-bp:      max-drawdown-bp,
        price-impact-bp:      price-impact-bp,
        spread-capture-bp:    spread-capture-bp,
        unique-counterparties: unique-cps,
        self-trade-count:     self-trade-count,
        reviewed:             false,
        review-score:         u0,
        reviewer:             none
      }
    )

    ;; Accumulate bot stats
    (let (
      (new-trade-count (+ (get trade-count bot) trades-executed))
      (new-win-count   (+ (get win-count bot)   trades-won))
      (new-volume      (+ (get total-volume bot) volume))
      ;; Detect suspicious self-trade ratio (>50%) -> auto-flag
      (self-ratio (if (is-eq trades-executed u0) u0 (/ (* self-trade-count u100) trades-executed)))
      (new-wash-flags (if (> self-ratio u50) (+ (get wash-trade-flags bot) u1) (get wash-trade-flags bot)))
    )
      (map-set bots { bot-id: bot-id }
        (merge bot {
          trade-count:       new-trade-count,
          win-count:         new-win-count,
          total-volume:      new-volume,
          last-report-block: now,
          wash-trade-flags:  new-wash-flags
        })
      )
      ;; Update operator totals
      (map-set operators { address: tx-sender }
        (merge op {
          total-volume: (+ (get total-volume op) volume),
          report-count: (+ (get report-count op) u1)
        })
      )
      ;; Recalculate scores
      (refresh-bot-scores bot-id)
    )

    (var-set next-report-id (+ report-id u1))
    (var-set total-reports  (+ (var-get total-reports) u1))
    (ok report-id)
  )
)

;; ============================================================
;; AUDITOR FUNCTIONS
;; ============================================================

;; Auditor reviews a submitted report and assigns a legitimacy score
(define-public (review-report
    (report-id    uint)
    (review-score uint)   ;; 0-100
    (wash-trade   bool)
    (spam         bool))
  (let (
    (report (unwrap! (map-get? trade-reports { report-id: report-id }) ERR-REPORT-NOT-FOUND))
    (auditor-entry (unwrap! (map-get? auditors { address: tx-sender }) ERR-UNAUTHORIZED))
  )
    (asserts! (get active auditor-entry) ERR-UNAUTHORIZED)
    (asserts! (not (get reviewed report)) ERR-ALREADY-REVIEWED)
    (asserts! (<= review-score u100) ERR-INVALID-PARAM)

    (let (
      (bot-id (get bot-id report))
      (bot    (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
    )
      ;; Apply flags from auditor
      (let (
        (new-wash (if wash-trade (+ (get wash-trade-flags bot) u1) (get wash-trade-flags bot)))
        (new-spam  (if spam       (+ (get spam-flags bot) u1)       (get spam-flags bot)))
      )
        (map-set bots { bot-id: bot-id }
          (merge bot {
            wash-trade-flags: new-wash,
            spam-flags:       new-spam
          })
        )
      )
      ;; Update impact score from report data using auditor-validated numbers
      (let (
        (bot-updated (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
        (acc (calc-accuracy-score (get win-count bot-updated) (get trade-count bot-updated)))
        (vol (calc-volume-score (get total-volume bot-updated)))
        (leg (calc-legitimacy-score
                (get unique-counterparties report)
                (get self-trade-count report)
                (get trades-executed report)
                (get wash-trade-flags bot-updated)
                (get spam-flags bot-updated)
              )
            )
        (imp (calc-impact-score
                (get price-impact-bp report)
                (get avg-slippage-bp report)
                (get spread-capture-bp report)
              )
            )
        (comp (calc-composite acc vol leg imp))
      )
        (map-set bots { bot-id: bot-id }
          (merge bot-updated {
            accuracy-score:   acc,
            volume-score:     vol,
            legitimacy-score: leg,
            impact-score:     imp,
            composite-score:  comp
          })
        )
        (try-update-leaderboard bot-id comp)
      )
      ;; Mark report reviewed
      (map-set trade-reports { report-id: report-id }
        (merge report {
          reviewed:     true,
          review-score: review-score,
          reviewer:     (some tx-sender)
        })
      )
      ;; Credit auditor
      (map-set auditors { address: tx-sender }
        (merge auditor-entry { reviews-done: (+ (get reviews-done auditor-entry) u1) })
      )
      (ok true)
    )
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

(define-public (add-auditor (addr principal))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set auditors { address: addr } { active: true, reviews-done: u0 })
    (ok true)
  )
)

(define-public (remove-auditor (addr principal))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (match (map-get? auditors { address: addr })
      entry (begin
        (map-set auditors { address: addr } (merge entry { active: false }))
        (ok true)
      )
      ERR-UNAUTHORIZED
    )
  )
)

(define-public (suspend-operator (addr principal))
  (let (
    (op (unwrap! (map-get? operators { address: addr }) ERR-NOT-REGISTERED))
  )
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set operators { address: addr } (merge op { suspended: true }))
    (ok true)
  )
)

(define-public (unsuspend-operator (addr principal))
  (let (
    (op (unwrap! (map-get? operators { address: addr }) ERR-NOT-REGISTERED))
  )
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set operators { address: addr } (merge op { suspended: false }))
    (ok true)
  )
)

(define-public (suspend-bot (bot-id uint))
  (let (
    (bot (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
  )
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set bots { bot-id: bot-id } (merge bot { suspended: true, active: false }))
    (ok true)
  )
)

(define-public (unsuspend-bot (bot-id uint))
  (let (
    (bot (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
  )
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set bots { bot-id: bot-id } (merge bot { suspended: false }))
    (ok true)
  )
)

;; Manually apply a flag to a bot (owner or auditor)
(define-public (manual-flag-bot (bot-id uint))
  (let (
    (bot (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
  )
    (asserts! (or (is-owner) (is-auditor tx-sender)) ERR-UNAUTHORIZED)
    (map-set bots { bot-id: bot-id }
      (merge bot { manual-flags: (+ (get manual-flags bot) u1) })
    )
    (refresh-bot-scores bot-id)
    (ok true)
  )
)

;; Owner can update a specific leaderboard slot manually (e.g. after off-chain sort)
(define-public (set-leaderboard-slot (slot uint) (bot-id uint))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (and (>= slot u1) (<= slot u10)) ERR-INVALID-PARAM)
    (asserts! (bot-exists bot-id) ERR-BOT-NOT-FOUND)
    (let (
      (bot (unwrap! (map-get? bots { bot-id: bot-id }) ERR-BOT-NOT-FOUND))
    )
      (map-set leaderboard { slot: slot }
        { bot-id: bot-id, composite-score: (get composite-score bot) }
      )
      (ok true)
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-operator (addr principal))
  (map-get? operators { address: addr })
)

(define-read-only (get-bot (bot-id uint))
  (map-get? bots { bot-id: bot-id })
)

(define-read-only (get-trade-report (report-id uint))
  (map-get? trade-reports { report-id: report-id })
)

(define-read-only (get-leaderboard-slot (slot uint))
  (map-get? leaderboard { slot: slot })
)

(define-read-only (get-operator-bot-id (operator principal) (slot uint))
  (map-get? operator-bots { operator: operator, slot: slot })
)

(define-read-only (get-auditor (addr principal))
  (map-get? auditors { address: addr })
)

(define-read-only (get-global-stats)
  {
    total-operators: (var-get total-operators),
    total-bots:      (var-get total-bots),
    total-reports:   (var-get total-reports),
    next-bot-id:     (var-get next-bot-id),
    next-report-id:  (var-get next-report-id)
  }
)

;; Return composite score for a bot
(define-read-only (get-bot-score (bot-id uint))
  (match (map-get? bots { bot-id: bot-id })
    bot (ok (get composite-score bot))
    ERR-BOT-NOT-FOUND
  )
)

;; Return rank index (0=Novice, 1=Bronze, 2=Silver, 3=Gold, 4=Platinum, 5=Elite)
(define-read-only (get-bot-rank (bot-id uint))
  (match (map-get? bots { bot-id: bot-id })
    bot (ok (score-to-rank-index (get composite-score bot)))
    ERR-BOT-NOT-FOUND
  )
)

;; Return detailed score breakdown for a bot
(define-read-only (get-score-breakdown (bot-id uint))
  (match (map-get? bots { bot-id: bot-id })
    bot (ok {
      accuracy-score:   (get accuracy-score bot),
      volume-score:     (get volume-score bot),
      legitimacy-score: (get legitimacy-score bot),
      impact-score:     (get impact-score bot),
      composite-score:  (get composite-score bot),
      rank-index:       (score-to-rank-index (get composite-score bot))
    })
    ERR-BOT-NOT-FOUND
  )
)

;; Check if an operator is in cooldown for a specific bot
(define-read-only (is-in-cooldown (bot-id uint))
  (match (map-get? bots { bot-id: bot-id })
    bot
    (if (is-eq (get last-report-block bot) u0)
      false
      (< (- stacks-block-height (get last-report-block bot)) REPORT-COOLDOWN-BLOCKS)
    )
    false
  )
)

;; Compute what the next composite score would be for a hypothetical report
(define-read-only (simulate-score
    (bot-id          uint)
    (trades-executed uint)
    (trades-won      uint)
    (volume          uint)
    (price-impact-bp uint)
    (avg-slippage-bp uint)
    (spread-bp       uint)
    (unique-cps      uint)
    (self-trades     uint))
  (match (map-get? bots { bot-id: bot-id })
    bot
    (let (
      (new-trades (+ (get trade-count bot) trades-executed))
      (new-wins   (+ (get win-count bot) trades-won))
      (new-vol    (+ (get total-volume bot) volume))
      (acc (calc-accuracy-score new-wins new-trades))
      (vol (calc-volume-score new-vol))
      (leg (calc-legitimacy-score unique-cps self-trades trades-executed
              (get wash-trade-flags bot) (get spam-flags bot)))
      (imp (calc-impact-score price-impact-bp avg-slippage-bp spread-bp))
    )
      (ok (calc-composite acc vol leg imp))
    )
    ERR-BOT-NOT-FOUND
  )
)
