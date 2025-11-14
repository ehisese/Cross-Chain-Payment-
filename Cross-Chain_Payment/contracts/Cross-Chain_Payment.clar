;; Cross-Chain Payment Protocol
;; A smart contract for cross-chain payments with oracle-based verification
;; Uses manual timestamp management instead of block-height

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-params (err u103))
(define-constant err-payment-expired (err u104))
(define-constant err-already-verified (err u105))
(define-constant err-not-oracle (err u106))
(define-constant err-invalid-status (err u107))
(define-constant err-insufficient-verifications (err u108))
(define-constant err-payment-not-expired (err u109))

;; Payment Status Constants
(define-constant STATUS-PENDING u1)
(define-constant STATUS-LOCKED u2)
(define-constant STATUS-COMPLETED u3)
(define-constant STATUS-CANCELLED u4)
(define-constant STATUS-REFUNDED u5)

;; Data Variables
(define-data-var payment-nonce uint u0)
(define-data-var protocol-fee-bps uint u100) ;; 1% = 100 basis points
(define-data-var min-oracle-count uint u2)

;; Maps

;; Oracle registry
(define-map oracles
  principal
  {
    is-active: bool,
    reputation-score: uint,
    total-verifications: uint
  }
)

;; Payment records
(define-map payments
  uint ;; payment-id
  {
    sender: principal,
    recipient: principal,
    amount: uint,
    fee-amount: uint,
    target-chain: (string-ascii 32),
    target-address: (string-ascii 128),
    status: uint,
    created-at: uint,
    expires-at: uint,
    required-verifications: uint,
    verification-count: uint
  }
)

;; Track oracle verifications for each payment
(define-map payment-oracle-verifications
  { payment-id: uint, oracle: principal }
  {
    verified: bool,
    tx-hash: (string-ascii 128),
    verified-at: uint
  }
)

;; User payment history
(define-map user-payments
  { user: principal, index: uint }
  uint ;; payment-id
)

(define-map user-payment-count
  principal
  uint
)

;; Protocol statistics
(define-data-var total-payments uint u0)
(define-data-var total-volume uint u0)
(define-data-var completed-payments uint u0)
(define-data-var cancelled-payments uint u0)
(define-data-var total-fees-collected uint u0)

;; Private Helper Functions

(define-private (calculate-fee (amount uint))
  (/ (* amount (var-get protocol-fee-bps)) u10000)
)

(define-private (get-user-payment-count-or-default (user principal))
  (default-to u0 (map-get? user-payment-count user))
)

(define-private (increment-user-payment-count (user principal))
  (let ((current-count (get-user-payment-count-or-default user)))
    (map-set user-payment-count user (+ current-count u1))
    current-count)
)

(define-private (is-payment-expired (payment-id uint) (current-time uint))
  (match (map-get? payments payment-id)
    payment (>= current-time (get expires-at payment))
    false
  )
)

;; Public Functions - Oracle Management

(define-public (register-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set oracles oracle {
      is-active: true,
      reputation-score: u100,
      total-verifications: u0
    }))
  )
)

(define-public (deactivate-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (match (map-get? oracles oracle)
      oracle-data
        (ok (map-set oracles oracle 
          (merge oracle-data { is-active: false })))
      err-not-found
    )
  )
)

(define-public (activate-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (match (map-get? oracles oracle)
      oracle-data
        (ok (map-set oracles oracle 
          (merge oracle-data { is-active: true })))
      err-not-found
    )
  )
)

;; Public Functions - Payment Creation

(define-public (create-payment
  (recipient principal)
  (amount uint)
  (target-chain (string-ascii 32))
  (target-address (string-ascii 128))
  (expiry-duration uint)
  (required-verifications uint))
  (let (
    (payment-id (var-get payment-nonce))
    (fee (calculate-fee amount))
    (total-amount (+ amount fee))
    (sender-index (increment-user-payment-count tx-sender))
    (recipient-index (increment-user-payment-count recipient))
    (current-time (unwrap-panic (get-stacks-block-info? time u0)))
  )
    ;; Validations
    (asserts! (> amount u0) err-invalid-params)
    (asserts! (> expiry-duration u0) err-invalid-params)
    (asserts! (>= required-verifications (var-get min-oracle-count)) err-invalid-params)
    (asserts! (<= required-verifications u10) err-invalid-params)
    
    ;; Transfer funds to contract
    (try! (stx-transfer? total-amount tx-sender (as-contract tx-sender)))
    
    ;; Create payment record
    (map-set payments payment-id {
      sender: tx-sender,
      recipient: recipient,
      amount: amount,
      fee-amount: fee,
      target-chain: target-chain,
      target-address: target-address,
      status: STATUS-LOCKED,
      created-at: current-time,
      expires-at: (+ current-time expiry-duration),
      required-verifications: required-verifications,
      verification-count: u0
    })
    
    ;; Add to user histories
    (map-set user-payments { user: tx-sender, index: sender-index } payment-id)
    (map-set user-payments { user: recipient, index: recipient-index } payment-id)
    
    ;; Update stats
    (var-set payment-nonce (+ payment-id u1))
    (var-set total-payments (+ (var-get total-payments) u1))
    (var-set total-volume (+ (var-get total-volume) amount))
    (var-set total-fees-collected (+ (var-get total-fees-collected) fee))
    
    (ok payment-id)
  )
)

;; Public Functions - Oracle Verification

(define-public (verify-payment
  (payment-id uint)
  (tx-hash (string-ascii 128))
  (current-time uint))
  (let (
    (payment (unwrap! (map-get? payments payment-id) err-not-found))
    (oracle-data (unwrap! (map-get? oracles tx-sender) err-not-oracle))
  )
    ;; Validations
    (asserts! (get is-active oracle-data) err-not-oracle)
    (asserts! (is-eq (get status payment) STATUS-LOCKED) err-invalid-status)
    (asserts! (< current-time (get expires-at payment)) err-payment-expired)
    (asserts! (is-none (map-get? payment-oracle-verifications 
      { payment-id: payment-id, oracle: tx-sender })) err-already-verified)
    
    ;; Record verification
    (map-set payment-oracle-verifications
      { payment-id: payment-id, oracle: tx-sender }
      {
        verified: true,
        tx-hash: tx-hash,
        verified-at: current-time
      }
    )
    
    ;; Update verification count
    (let ((new-count (+ (get verification-count payment) u1)))
      (map-set payments payment-id
        (merge payment { verification-count: new-count }))
      
      ;; Update oracle stats
      (map-set oracles tx-sender
        (merge oracle-data {
          total-verifications: (+ (get total-verifications oracle-data) u1),
          reputation-score: (+ (get reputation-score oracle-data) u10)
        }))
      
      ;; Complete payment if enough verifications
      (if (>= new-count (get required-verifications payment))
        (begin
          (try! (complete-payment-internal payment-id payment))
          (ok true))
        (ok true)
      )
    )
  )
)

(define-private (complete-payment-internal
  (payment-id uint)
  (payment {
    sender: principal,
    recipient: principal,
    amount: uint,
    fee-amount: uint,
    target-chain: (string-ascii 32),
    target-address: (string-ascii 128),
    status: uint,
    created-at: uint,
    expires-at: uint,
    required-verifications: uint,
    verification-count: uint
  }))
  (begin
    ;; Transfer amount to recipient
    (try! (as-contract (stx-transfer? 
      (get amount payment) 
      tx-sender 
      (get recipient payment))))
    
    ;; Update payment status
    (map-set payments payment-id
      (merge payment { status: STATUS-COMPLETED }))
    
    ;; Update stats
    (var-set completed-payments (+ (var-get completed-payments) u1))
    
    (ok true)
  )
)

;; Public Functions - Refunds

(define-public (refund-expired-payment (payment-id uint) (current-time uint))
  (let (
    (payment (unwrap! (map-get? payments payment-id) err-not-found))
  )
    ;; Validations
    (asserts! (is-eq tx-sender (get sender payment)) err-unauthorized)
    (asserts! (is-eq (get status payment) STATUS-LOCKED) err-invalid-status)
    (asserts! (>= current-time (get expires-at payment)) err-payment-not-expired)
    
    ;; Refund amount + fee to sender
    (let ((refund-amount (+ (get amount payment) (get fee-amount payment))))
      (try! (as-contract (stx-transfer? 
        refund-amount 
        tx-sender 
        (get sender payment))))
    )
    
    ;; Update payment status
    (map-set payments payment-id
      (merge payment { status: STATUS-REFUNDED }))
    
    ;; Update stats
    (var-set cancelled-payments (+ (var-get cancelled-payments) u1))
    
    (ok true)
  )
)

(define-public (emergency-refund (payment-id uint))
  (let (
    (payment (unwrap! (map-get? payments payment-id) err-not-found))
  )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-eq (get status payment) STATUS-LOCKED) err-invalid-status)
    
    ;; Refund amount + fee to sender
    (let ((refund-amount (+ (get amount payment) (get fee-amount payment))))
      (try! (as-contract (stx-transfer? 
        refund-amount 
        tx-sender 
        (get sender payment))))
    )
    
    ;; Update payment status
    (map-set payments payment-id
      (merge payment { status: STATUS-CANCELLED }))
    
    (ok true)
  )
)

;; Public Functions - Protocol Management

(define-public (set-protocol-fee (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee-bps u1000) err-invalid-params) ;; Max 10%
    (var-set protocol-fee-bps new-fee-bps)
    (ok true)
  )
)

(define-public (set-min-oracle-count (new-min uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (>= new-min u1) err-invalid-params)
    (asserts! (<= new-min u10) err-invalid-params)
    (var-set min-oracle-count new-min)
    (ok true)
  )
)

(define-public (withdraw-fees (amount uint) (recipient principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (as-contract (stx-transfer? amount tx-sender recipient))
  )
)

;; Read-Only Functions

(define-read-only (get-payment (payment-id uint))
  (map-get? payments payment-id)
)

(define-read-only (get-payment-verification 
  (payment-id uint) 
  (oracle principal))
  (map-get? payment-oracle-verifications 
    { payment-id: payment-id, oracle: oracle })
)

(define-read-only (get-oracle-info (oracle principal))
  (map-get? oracles oracle)
)

(define-read-only (is-oracle-active (oracle principal))
  (match (map-get? oracles oracle)
    oracle-data (get is-active oracle-data)
    false
  )
)

(define-read-only (get-user-payment-by-index 
  (user principal) 
  (index uint))
  (map-get? user-payments { user: user, index: index })
)

(define-read-only (get-user-total-payments (user principal))
  (get-user-payment-count-or-default user)
)

(define-read-only (get-protocol-stats)
  {
    total-payments: (var-get total-payments),
    completed-payments: (var-get completed-payments),
    cancelled-payments: (var-get cancelled-payments),
    total-volume: (var-get total-volume),
    total-fees-collected: (var-get total-fees-collected),
    current-fee-bps: (var-get protocol-fee-bps),
    min-oracle-count: (var-get min-oracle-count),
    next-payment-id: (var-get payment-nonce)
  }
)

(define-read-only (get-payment-details (payment-id uint))
  (match (map-get? payments payment-id)
    payment
      (ok {
        payment-info: payment,
        is-verified: (>= (get verification-count payment) 
                        (get required-verifications payment)),
        verifications-remaining: (if (>= (get verification-count payment) 
                                         (get required-verifications payment))
                                    u0
                                    (- (get required-verifications payment) 
                                       (get verification-count payment)))
      })
    err-not-found
  )
)

(define-read-only (calculate-payment-fee (amount uint))
  (ok (calculate-fee amount))
)