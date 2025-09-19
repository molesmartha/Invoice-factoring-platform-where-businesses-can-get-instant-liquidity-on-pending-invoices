;; Invoice Factoring Platform Smart Contract
;; Allows businesses to get instant liquidity on pending invoices

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-amount (err u103))
(define-constant err-insufficient-funds (err u104))
(define-constant err-invoice-expired (err u105))
(define-constant err-invoice-already-factored (err u106))
(define-constant err-invoice-already-paid (err u107))
(define-constant err-invalid-fee-rate (err u108))
(define-constant err-factor-not-found (err u109))
(define-constant err-invalid-status (err u110))

;; Data Variables
(define-data-var next-invoice-id uint u1)
(define-data-var platform-fee-rate uint u250) ;; 2.5% (250 basis points)
(define-data-var min-factoring-amount uint u1000) ;; Minimum 1000 STX
(define-data-var max-factoring-amount uint u1000000) ;; Maximum 1M STX

;; Data Maps
(define-map invoices 
    uint 
    {
        business: principal,
        debtor: principal,
        amount: uint,
        due-date: uint, ;; Using timestamp instead of block height
        description: (string-ascii 256),
        status: (string-ascii 20), ;; "pending", "factored", "paid", "defaulted"
        factor: (optional principal),
        factored-amount: uint,
        factored-date: uint,
        created-at: uint
    }
)

(define-map business-profiles
    principal
    {
        name: (string-ascii 100),
        credit-score: uint, ;; 1-1000 scale
        total-invoices: uint,
        total-factored: uint,
        default-count: uint,
        is-verified: bool
    }
)

(define-map factor-profiles
    principal
    {
        name: (string-ascii 100),
        available-capital: uint,
        total-factored: uint,
        success-rate: uint, ;; Percentage * 100 (e.g., 9500 = 95%)
        min-factor-amount: uint,
        max-factor-amount: uint,
        fee-rate: uint ;; Basis points (e.g., 500 = 5%)
    }
)

(define-map business-factor-relationships
    {business: principal, factor: principal}
    {
        total-factored: uint,
        successful-transactions: uint,
        last-transaction: uint,
        trust-score: uint ;; 1-100 scale
    }
)

;; Read-only functions
(define-read-only (get-invoice (invoice-id uint))
    (map-get? invoices invoice-id)
)

(define-read-only (get-business-profile (business principal))
    (map-get? business-profiles business)
)

(define-read-only (get-factor-profile (factor principal))
    (map-get? factor-profiles factor)
)

(define-read-only (get-platform-fee-rate)
    (var-get platform-fee-rate)
)

(define-read-only (calculate-factoring-fee (amount uint) (fee-rate uint))
    (/ (* amount fee-rate) u10000)
)

(define-read-only (calculate-net-advance (amount uint) (factor-fee-rate uint))
    (let (
        (factor-fee (calculate-factoring-fee amount factor-fee-rate))
        (platform-fee (calculate-factoring-fee amount (var-get platform-fee-rate)))
    )
    (- amount (+ factor-fee platform-fee)))
)

(define-read-only (get-invoice-risk-score (invoice-id uint))
    (match (map-get? invoices invoice-id)
        invoice-data 
        (let (
            (business (get business invoice-data))
            (amount (get amount invoice-data))
        )
        (match (map-get? business-profiles business)
            business-profile
            (let (
                (credit-score (get credit-score business-profile))
                (default-rate (if (> (get total-invoices business-profile) u0)
                    (/ (* (get default-count business-profile) u100) (get total-invoices business-profile))
                    u0))
                (amount-risk (if (> amount u100000) u20 u0))
            )
            (some (+ (- u100 (/ credit-score u10)) default-rate amount-risk)))
            none))
        none)
)

;; Public functions

;; Register as a business
(define-public (register-business (name (string-ascii 100)))
    (begin
        (map-set business-profiles tx-sender {
            name: name,
            credit-score: u500, ;; Starting credit score
            total-invoices: u0,
            total-factored: u0,
            default-count: u0,
            is-verified: false
        })
        (ok true)
    )
)

;; Register as a factor (liquidity provider)
(define-public (register-factor 
    (name (string-ascii 100)) 
    (min-amount uint) 
    (max-amount uint) 
    (fee-rate uint))
    (begin
        (asserts! (<= fee-rate u2000) err-invalid-fee-rate) ;; Max 20% fee
        (map-set factor-profiles tx-sender {
            name: name,
            available-capital: u0,
            total-factored: u0,
            success-rate: u10000, ;; 100% starting
            min-factor-amount: min-amount,
            max-factor-amount: max-amount,
            fee-rate: fee-rate
        })
        (ok true)
    )
)

;; Create an invoice
(define-public (create-invoice 
    (debtor principal) 
    (amount uint) 
    (due-date uint) 
    (description (string-ascii 256)))
    (let (
        (invoice-id (var-get next-invoice-id))
        (current-time (unwrap-panic (get-stacks-tip)))
    )
    (begin
        (asserts! (> amount u0) err-invalid-amount)
        (asserts! (>= amount (var-get min-factoring-amount)) err-invalid-amount)
        (asserts! (<= amount (var-get max-factoring-amount)) err-invalid-amount)
        (asserts! (> due-date current-time) err-invoice-expired)
        
        (map-set invoices invoice-id {
            business: tx-sender,
            debtor: debtor,
            amount: amount,
            due-date: due-date,
            description: description,
            status: "pending",
            factor: none,
            factored-amount: u0,
            factored-date: u0,
            created-at: current-time
        })
        
        ;; Update business profile
        (match (map-get? business-profiles tx-sender)
            business-profile
            (map-set business-profiles tx-sender 
                (merge business-profile {total-invoices: (+ (get total-invoices business-profile) u1)}))
            ;; Auto-register if not exists
            (map-set business-profiles tx-sender {
                name: "Unregistered Business",
                credit-score: u300,
                total-invoices: u1,
                total-factored: u0,
                default-count: u0,
                is-verified: false
            }))
        
        (var-set next-invoice-id (+ invoice-id u1))
        (ok invoice-id)
    ))
)

;; Factor an invoice (provide liquidity)
(define-public (factor-invoice (invoice-id uint))
    (let (
        (invoice-data (unwrap! (map-get? invoices invoice-id) err-not-found))
        (factor-profile (unwrap! (map-get? factor-profiles tx-sender) err-factor-not-found))
        (current-time (unwrap-panic (get-stacks-tip)))
    )
    (begin
        (asserts! (is-eq (get status invoice-data) "pending") err-invalid-status)
        (asserts! (> (get due-date invoice-data) current-time) err-invoice-expired)
        (asserts! (>= (get amount invoice-data) (get min-factor-amount factor-profile)) err-invalid-amount)
        (asserts! (<= (get amount invoice-data) (get max-factor-amount factor-profile)) err-invalid-amount)
        (asserts! (>= (get available-capital factor-profile) (get amount invoice-data)) err-insufficient-funds)
        
        (let (
            (invoice-amount (get amount invoice-data))
            (factor-fee-rate (get fee-rate factor-profile))
            (net-advance (calculate-net-advance invoice-amount factor-fee-rate))
            (business (get business invoice-data))
        )
        
        ;; Transfer advance to business
        (try! (stx-transfer? net-advance tx-sender business))
        
        ;; Update invoice
        (map-set invoices invoice-id 
            (merge invoice-data {
                status: "factored",
                factor: (some tx-sender),
                factored-amount: net-advance,
                factored-date: current-time
            }))
        
        ;; Update factor profile
        (map-set factor-profiles tx-sender
            (merge factor-profile {
                available-capital: (- (get available-capital factor-profile) invoice-amount),
                total-factored: (+ (get total-factored factor-profile) invoice-amount)
            }))
        
        ;; Update business profile
        (match (map-get? business-profiles business)
            business-profile
            (map-set business-profiles business 
                (merge business-profile {
                    total-factored: (+ (get total-factored business-profile) net-advance)
                }))
            true) ;; Skip if business profile doesn't exist
        
        ;; Update relationship
        (let (
            (relationship-key {business: business, factor: tx-sender})
        )
        (match (map-get? business-factor-relationships relationship-key)
            existing-rel
            (map-set business-factor-relationships relationship-key
                (merge existing-rel {
                    total-factored: (+ (get total-factored existing-rel) net-advance),
                    last-transaction: current-time
                }))
            (map-set business-factor-relationships relationship-key {
                total-factored: net-advance,
                successful-transactions: u0,
                last-transaction: current-time,
                trust-score: u50
            })))
        
        (ok net-advance)
        )))
)

;; Pay invoice (by debtor)
(define-public (pay-invoice (invoice-id uint))
    (let (
        (invoice-data (unwrap! (map-get? invoices invoice-id) err-not-found))
    )
    (begin
        (asserts! (is-eq tx-sender (get debtor invoice-data)) err-unauthorized)
        (asserts! (is-eq (get status invoice-data) "factored") err-invalid-status)
        
        (let (
            (invoice-amount (get amount invoice-data))
            (factor (unwrap! (get factor invoice-data) err-factor-not-found))
            (platform-fee (calculate-factoring-fee invoice-amount (var-get platform-fee-rate)))
        )
        
        ;; Transfer payment to factor
        (try! (stx-transfer? (- invoice-amount platform-fee) tx-sender factor))
        
        ;; Transfer platform fee to contract owner
        (try! (stx-transfer? platform-fee tx-sender contract-owner))
        
        ;; Update invoice status
        (map-set invoices invoice-id 
            (merge invoice-data {status: "paid"}))
        
        ;; Update factor's available capital
        (match (map-get? factor-profiles factor)
            factor-profile
            (map-set factor-profiles factor
                (merge factor-profile {
                    available-capital: (+ (get available-capital factor-profile) invoice-amount)
                }))
            true)
        
        ;; Update business-factor relationship
        (let (
            (relationship-key {business: (get business invoice-data), factor: factor})
        )
        (match (map-get? business-factor-relationships relationship-key)
            existing-rel
            (map-set business-factor-relationships relationship-key
                (merge existing-rel {
                    successful-transactions: (+ (get successful-transactions existing-rel) u1)
                }))
            true))
        
        (ok true)
        )))
)

;; Deposit capital (for factors)
(define-public (deposit-capital (amount uint))
    (let (
        (factor-profile (unwrap! (map-get? factor-profiles tx-sender) err-factor-not-found))
    )
    (begin
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        (map-set factor-profiles tx-sender
            (merge factor-profile {
                available-capital: (+ (get available-capital factor-profile) amount)
            }))
        
        (ok true)
    ))
)

;; Withdraw capital (for factors)
(define-public (withdraw-capital (amount uint))
    (let (
        (factor-profile (unwrap! (map-get? factor-profiles tx-sender) err-factor-not-found))
    )
    (begin
        (asserts! (<= amount (get available-capital factor-profile)) err-insufficient-funds)
        
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        
        (map-set factor-profiles tx-sender
            (merge factor-profile {
                available-capital: (- (get available-capital factor-profile) amount)
            }))
        
        (ok true)
    ))
)

;; Admin functions

;; Update platform fee rate (owner only)
(define-public (set-platform-fee-rate (new-rate uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (<= new-rate u1000) err-invalid-fee-rate) ;; Max 10%
        (var-set platform-fee-rate new-rate)
        (ok true)
    )
)

;; Mark invoice as defaulted (owner only)
(define-public (mark-invoice-defaulted (invoice-id uint))
    (let (
        (invoice-data (unwrap! (map-get? invoices invoice-id) err-not-found))
    )
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (is-eq (get status invoice-data) "factored") err-invalid-status)
        
        ;; Update invoice status
        (map-set invoices invoice-id 
            (merge invoice-data {status: "defaulted"}))
        
        ;; Update business default count
        (let (
            (business (get business invoice-data))
        )
        (match (map-get? business-profiles business)
            business-profile
            (map-set business-profiles business 
                (merge business-profile {
                    default-count: (+ (get default-count business-profile) u1),
                    credit-score: (if (> (get credit-score business-profile) u50) 
                        (- (get credit-score business-profile) u50) 
                        u0)
                }))
            true))
        
        (ok true)
    ))
)

;; Helper function to get current timestamp (mock implementation)
(define-read-only (get-stacks-tip)
    ;; In a real implementation, this would return current timestamp
    ;; For testing purposes, we'll use a mock value
    (some u1000000)
)