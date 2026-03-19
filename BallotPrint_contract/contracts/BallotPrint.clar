;; title: BallotPrint
;; version: 1.0.0
;; summary: Voting-pattern fingerprint and democratic engagement tracker
;; description: BallotPrint analyzes voting-pattern consistency,
;;   participation frequency, and democratic engagement depth per address.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-PROPOSAL-NOT-FOUND   (err u101))
(define-constant ERR-ALREADY-VOTED        (err u102))
(define-constant ERR-PROPOSAL-CLOSED      (err u103))
(define-constant ERR-PROPOSAL-ACTIVE      (err u104))
(define-constant ERR-INVALID-CHOICE       (err u105))
(define-constant ERR-NOT-REGISTERED       (err u106))
(define-constant ERR-ALREADY-REGISTERED   (err u107))
(define-constant ERR-ZERO-DURATION        (err u108))

;; Vote choices
(define-constant VOTE-FOR     u1)
(define-constant VOTE-AGAINST u2)
(define-constant VOTE-ABSTAIN u3)

;; Engagement-score weights (must sum to 100)
(define-constant WEIGHT-PARTICIPATION u50)
(define-constant WEIGHT-CONSISTENCY   u30)
(define-constant WEIGHT-RECENCY       u20)

;; Minimum proposals-seen before consistency score is meaningful
(define-constant MIN-VOTES-FOR-CONSISTENCY u3)

;; Recency decay: score drops 1 point per RECENCY-DECAY-UNIT blocks
(define-constant RECENCY-DECAY-UNIT u100)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var proposal-nonce uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Voter registry - address must opt-in before voting
(define-map voter-registry
  principal
  {
    registered-at-block : uint,
    is-active           : bool
  }
)

;; Proposal storage
(define-map proposals
  uint  ;; proposal-id
  {
    title           : (string-ascii 128),
    description     : (string-ascii 512),
    proposer        : principal,
    start-block     : uint,
    end-block       : uint,
    votes-for       : uint,
    votes-against   : uint,
    votes-abstain   : uint,
    is-finalized    : bool
  }
)

;; Per-voter ballot record for each proposal
(define-map ballots
  { voter: principal, proposal-id: uint }
  {
    choice      : uint,   ;; 1=FOR  2=AGAINST  3=ABSTAIN
    cast-block  : uint
  }
)

;; Aggregated voting fingerprint per voter
(define-map voter-fingerprint
  principal
  {
    total-votes      : uint,
    votes-for        : uint,
    votes-against    : uint,
    votes-abstain    : uint,
    first-vote-block : uint,
    last-vote-block  : uint,
    ;; majority-matches: times the voter sided with the winning outcome
    ;; (credited lazily via claim-majority-match after finalization)
    majority-matches : uint,
    ;; proposals-seen: finalized proposals the voter participated in
    ;; (incremented via claim-majority-match)
    proposals-seen   : uint
  }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

;; True when a proposal is currently open for voting
(define-private (is-open
    (p {
      title: (string-ascii 128), description: (string-ascii 512),
      proposer: principal, start-block: uint, end-block: uint,
      votes-for: uint, votes-against: uint, votes-abstain: uint,
      is-finalized: bool
    }))
  (and
    (>= stacks-block-height (get start-block p))
    (<= stacks-block-height (get end-block p))
    (not (get is-finalized p))
  )
)

;; Return the winning choice (u1/u2/u3) or u0 on tie / no votes
(define-private (majority-choice
    (p {
      title: (string-ascii 128), description: (string-ascii 512),
      proposer: principal, start-block: uint, end-block: uint,
      votes-for: uint, votes-against: uint, votes-abstain: uint,
      is-finalized: bool
    }))
  (let (
    (vf (get votes-for p))
    (va (get votes-against p))
    (vb (get votes-abstain p))
  )
    (if (and (>= vf va) (>= vf vb) (> vf u0))
      VOTE-FOR
      (if (and (> va vf) (>= va vb))
        VOTE-AGAINST
        (if (and (> vb vf) (> vb va))
          VOTE-ABSTAIN
          u0
        )
      )
    )
  )
)

;; Safe integer division - returns u0 when denominator is zero
(define-private (safe-div (n uint) (d uint))
  (if (is-eq d u0) u0 (/ n d))
)

;; Clamp value to [0, 100]
(define-private (clamp-100 (v uint))
  (if (> v u100) u100 v)
)

;; ============================================================
;; PUBLIC - VOTER REGISTRATION
;; ============================================================

;; Register the calling address as a voter.
;; Must be called once before casting any ballot or creating proposals.
(define-public (register-voter)
  (let ((caller tx-sender))
    (asserts! (is-none (map-get? voter-registry caller)) ERR-ALREADY-REGISTERED)
    (map-set voter-registry caller
      {
        registered-at-block : stacks-block-height,
        is-active           : true
      }
    )
    (map-set voter-fingerprint caller
      {
        total-votes      : u0,
        votes-for        : u0,
        votes-against    : u0,
        votes-abstain    : u0,
        first-vote-block : u0,
        last-vote-block  : u0,
        majority-matches : u0,
        proposals-seen   : u0
      }
    )
    (ok true)
  )
)

;; Deactivate the calling voter's own registration
(define-public (deactivate-voter)
  (let (
    (caller tx-sender)
    (reg    (unwrap! (map-get? voter-registry caller) ERR-NOT-REGISTERED))
  )
    (map-set voter-registry caller (merge reg { is-active: false }))
    (ok true)
  )
)

;; Reactivate a previously deactivated registration
(define-public (reactivate-voter)
  (let (
    (caller tx-sender)
    (reg    (unwrap! (map-get? voter-registry caller) ERR-NOT-REGISTERED))
  )
    (map-set voter-registry caller (merge reg { is-active: true }))
    (ok true)
  )
)

;; ============================================================
;; PUBLIC - PROPOSAL MANAGEMENT
;; ============================================================

;; Create a new proposal. Any registered active voter may do this.
;; duration is measured in Stacks blocks.
(define-public (create-proposal
    (title       (string-ascii 128))
    (description (string-ascii 512))
    (duration    uint)
  )
  (let (
    (caller tx-sender)
    (reg    (unwrap! (map-get? voter-registry caller) ERR-NOT-REGISTERED))
    (new-id (+ (var-get proposal-nonce) u1))
  )
    (asserts! (get is-active reg) ERR-NOT-REGISTERED)
    (asserts! (> duration u0)     ERR-ZERO-DURATION)
    (var-set proposal-nonce new-id)
    (map-set proposals new-id
      {
        title         : title,
        description   : description,
        proposer      : caller,
        start-block   : stacks-block-height,
        end-block     : (+ stacks-block-height duration),
        votes-for     : u0,
        votes-against : u0,
        votes-abstain : u0,
        is-finalized  : false
      }
    )
    (ok new-id)
  )
)

;; ============================================================
;; PUBLIC - VOTING
;; ============================================================

;; Cast a ballot on an open proposal.
;; choice must be: 1 (FOR), 2 (AGAINST), or 3 (ABSTAIN)
(define-public (cast-vote (proposal-id uint) (choice uint))
  (let (
    (caller   tx-sender)
    (reg      (unwrap! (map-get? voter-registry caller)   ERR-NOT-REGISTERED))
    (proposal (unwrap! (map-get? proposals proposal-id)   ERR-PROPOSAL-NOT-FOUND))
    (fp       (unwrap! (map-get? voter-fingerprint caller) ERR-NOT-REGISTERED))
  )
    ;; Guards
    (asserts! (get is-active reg) ERR-NOT-REGISTERED)
    (asserts! (is-none (map-get? ballots { voter: caller, proposal-id: proposal-id }))
              ERR-ALREADY-VOTED)
    (asserts! (is-open proposal) ERR-PROPOSAL-CLOSED)
    (asserts! (or (is-eq choice VOTE-FOR)
                  (is-eq choice VOTE-AGAINST)
                  (is-eq choice VOTE-ABSTAIN))
              ERR-INVALID-CHOICE)

    ;; Record the ballot
    (map-set ballots
      { voter: caller, proposal-id: proposal-id }
      { choice: choice, cast-block: stacks-block-height }
    )

    ;; Update proposal tallies
    (map-set proposals proposal-id
      (merge proposal
        {
          votes-for     : (if (is-eq choice VOTE-FOR)
                            (+ (get votes-for proposal) u1)
                            (get votes-for proposal)),
          votes-against : (if (is-eq choice VOTE-AGAINST)
                            (+ (get votes-against proposal) u1)
                            (get votes-against proposal)),
          votes-abstain : (if (is-eq choice VOTE-ABSTAIN)
                            (+ (get votes-abstain proposal) u1)
                            (get votes-abstain proposal))
        }
      )
    )

    ;; Update voter fingerprint
    (map-set voter-fingerprint caller
      (merge fp
        {
          total-votes   : (+ (get total-votes fp) u1),
          votes-for     : (if (is-eq choice VOTE-FOR)
                            (+ (get votes-for fp) u1)
                            (get votes-for fp)),
          votes-against : (if (is-eq choice VOTE-AGAINST)
                            (+ (get votes-against fp) u1)
                            (get votes-against fp)),
          votes-abstain : (if (is-eq choice VOTE-ABSTAIN)
                            (+ (get votes-abstain fp) u1)
                            (get votes-abstain fp)),
          first-vote-block : (if (is-eq (get total-votes fp) u0)
                               stacks-block-height
                               (get first-vote-block fp)),
          last-vote-block  : stacks-block-height
        }
      )
    )
    (ok true)
  )
)

;; ============================================================
;; PUBLIC - FINALIZATION
;; ============================================================

;; Close a proposal whose voting window has ended.
;; Anyone may call this to lock in the result.
(define-public (finalize-proposal (proposal-id uint))
  (let (
    (proposal (unwrap! (map-get? proposals proposal-id) ERR-PROPOSAL-NOT-FOUND))
  )
    (asserts! (> stacks-block-height (get end-block proposal)) ERR-PROPOSAL-ACTIVE)
    (asserts! (not (get is-finalized proposal))                ERR-PROPOSAL-CLOSED)
    (map-set proposals proposal-id (merge proposal { is-finalized: true }))
    (ok true)
  )
)

;; Voters call this after a proposal is finalized to record whether
;; they voted with the majority. This updates their consistency
;; tracking (majority-matches) and proposals-seen counters.
;; Returns (ok true) if the voter matched the majority, (ok false) otherwise.
(define-public (claim-majority-match (proposal-id uint))
  (let (
    (caller   tx-sender)
    (proposal (unwrap! (map-get? proposals proposal-id) ERR-PROPOSAL-NOT-FOUND))
    (ballot   (unwrap! (map-get? ballots { voter: caller, proposal-id: proposal-id })
                       ERR-NOT-REGISTERED))
    (fp       (unwrap! (map-get? voter-fingerprint caller) ERR-NOT-REGISTERED))
    (winner   (majority-choice proposal))
    (matched  (and (not (is-eq winner u0))
                   (is-eq (get choice ballot) winner)))
  )
    (asserts! (get is-finalized proposal) ERR-PROPOSAL-ACTIVE)
    (map-set voter-fingerprint caller
      (merge fp
        {
          majority-matches : (if matched
                               (+ (get majority-matches fp) u1)
                               (get majority-matches fp)),
          proposals-seen   : (+ (get proposals-seen fp) u1)
        }
      )
    )
    (ok matched)
  )
)

;; ============================================================
;; PUBLIC - ADMIN
;; ============================================================

;; Contract owner can force-finalize a proposal immediately
(define-public (admin-finalize-proposal (proposal-id uint))
  (let (
    (proposal (unwrap! (map-get? proposals proposal-id) ERR-PROPOSAL-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (not (get is-finalized proposal)) ERR-PROPOSAL-CLOSED)
    (map-set proposals proposal-id (merge proposal { is-finalized: true }))
    (ok true)
  )
)

;; ============================================================
;; READ-ONLY - PROPOSALS
;; ============================================================

(define-read-only (get-proposal (proposal-id uint))
  (map-get? proposals proposal-id)
)

(define-read-only (get-latest-proposal-id)
  (var-get proposal-nonce)
)

(define-read-only (get-ballot (voter principal) (proposal-id uint))
  (map-get? ballots { voter: voter, proposal-id: proposal-id })
)

;; Returns vote totals, majority outcome, and finalization status
(define-read-only (get-proposal-analytics (proposal-id uint))
  (match (map-get? proposals proposal-id)
    p (some {
        total-votes     : (+ (+ (get votes-for p) (get votes-against p)) (get votes-abstain p)),
        votes-for       : (get votes-for p),
        votes-against   : (get votes-against p),
        votes-abstain   : (get votes-abstain p),
        majority-choice : (majority-choice p),
        is-finalized    : (get is-finalized p)
      })
    none
  )
)

;; ============================================================
;; READ-ONLY - VOTER DATA
;; ============================================================

(define-read-only (get-voter-registry (voter principal))
  (map-get? voter-registry voter)
)

(define-read-only (get-voter-fingerprint (voter principal))
  (map-get? voter-fingerprint voter)
)

;; ============================================================
;; READ-ONLY - ENGAGEMENT SCORES
;; ============================================================

;; Participation frequency score (0-100)
;; = (total-votes / proposals-seen) * 100
;; Measures how often a voter shows up when eligible
(define-read-only (get-participation-score (voter principal))
  (match (map-get? voter-fingerprint voter)
    fp
      (let (
        (seen  (get proposals-seen fp))
        (voted (get total-votes fp))
      )
        (if (is-eq seen u0)
          u0
          (clamp-100 (safe-div (* voted u100) seen))
        )
      )
    u0
  )
)

;; Voting-pattern consistency score (0-100)
;; = (majority-matches / proposals-seen) * 100
;; Measures how often the voter aligns with winning outcomes.
;; Returns 0 until at least MIN-VOTES-FOR-CONSISTENCY proposals seen.
(define-read-only (get-consistency-score (voter principal))
  (match (map-get? voter-fingerprint voter)
    fp
      (let (
        (seen    (get proposals-seen fp))
        (matches (get majority-matches fp))
      )
        (if (< seen MIN-VOTES-FOR-CONSISTENCY)
          u0
          (clamp-100 (safe-div (* matches u100) seen))
        )
      )
    u0
  )
)

;; Recency score (0-100)
;; Score starts at 100 and decays by 1 point per RECENCY-DECAY-UNIT
;; blocks since the voter last cast a ballot.
;; Reaches 0 after 10,000 blocks of inactivity.
(define-read-only (get-recency-score (voter principal))
  (match (map-get? voter-fingerprint voter)
    fp
      (if (is-eq (get total-votes fp) u0)
        u0
        (let (
          (last  (get last-vote-block fp))
          (delta (if (>= stacks-block-height last)
                   (- stacks-block-height last)
                   u0))
          (decay (safe-div delta RECENCY-DECAY-UNIT))
        )
          (if (>= decay u100) u0 (- u100 decay))
        )
      )
    u0
  )
)

;; Democratic Engagement Depth (DED) composite score (0-100)
;;
;; DED = (participation * WEIGHT-PARTICIPATION
;;       + consistency   * WEIGHT-CONSISTENCY
;;       + recency       * WEIGHT-RECENCY)
;;       / 100
;;
;; Higher scores indicate a consistently active, aligned voter.
(define-read-only (get-engagement-depth (voter principal))
  (let (
    (p-score (get-participation-score voter))
    (c-score (get-consistency-score   voter))
    (r-score (get-recency-score       voter))
  )
    (clamp-100
      (safe-div
        (+
          (* p-score WEIGHT-PARTICIPATION)
          (* c-score WEIGHT-CONSISTENCY)
          (* r-score WEIGHT-RECENCY)
        )
        u100
      )
    )
  )
)

;; Full ballot-print for a voter: all component scores and the
;; composite Democratic Engagement Depth in a single call
(define-read-only (get-full-ballot-print (voter principal))
  {
    participation-score : (get-participation-score voter),
    consistency-score   : (get-consistency-score   voter),
    recency-score       : (get-recency-score        voter),
    engagement-depth    : (get-engagement-depth     voter)
  }
)
