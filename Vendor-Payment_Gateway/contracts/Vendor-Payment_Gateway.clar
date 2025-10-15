;; Vendor Payment Gateway Smart Contract
;; A decentralized payment gateway for processing vendor payments

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-insufficient-funds (err u104))
(define-constant err-invalid-amount (err u105))
(define-constant err-payment-already-processed (err u106))
(define-constant err-payment-cancelled (err u107))
(define-constant err-invalid-status (err u108))
(define-constant err-vendor-not-active (err u109))

;; Data Variables
(define-data-var payment-nonce uint u0)
(define-data-var platform-fee-percentage uint u250) ;; 2.5% (represented as basis points)

;; Payment Status Constants
(define-constant status-pending u1)
(define-constant status-completed u2)
(define-constant status-cancelled u3)
(define-constant status-refunded u4)

;; Data Maps

;; Vendor Registry
(define-map vendors
    principal
    {
        active: bool,
        total-received: uint,
        total-transactions: uint,
        registered-at: uint
    }
)

;; Payment Records
(define-map payments
    uint ;; payment-id
    {
        vendor: principal,
        customer: principal,
        amount: uint,
        platform-fee: uint,
        status: uint,
        created-at: uint,
        completed-at: (optional uint),
        metadata: (string-ascii 256)
    }
)

;; Customer Payment History
(define-map customer-payments
    {customer: principal, nonce: uint}
    uint ;; payment-id
)

;; Vendor Payment History
(define-map vendor-payments
    {vendor: principal, nonce: uint}
    uint ;; payment-id
)

;; Escrow balances for pending payments
(define-map escrow-balances
    uint ;; payment-id
    uint ;; amount held in escrow
)

;; Read-only functions

(define-read-only (get-vendor (vendor principal))
    (map-get? vendors vendor)
)

(define-read-only (get-payment (payment-id uint))
    (map-get? payments payment-id)
)

(define-read-only (get-escrow-balance (payment-id uint))
    (default-to u0 (map-get? escrow-balances payment-id))
)

(define-read-only (get-platform-fee-percentage)
    (var-get platform-fee-percentage)
)

(define-read-only (get-payment-nonce)
    (var-get payment-nonce)
)

(define-read-only (calculate-platform-fee (amount uint))
    (/ (* amount (var-get platform-fee-percentage)) u10000)
)

(define-read-only (is-vendor-active (vendor principal))
    (match (map-get? vendors vendor)
        vendor-data (get active vendor-data)
        false
    )
)

;; Private functions

(define-private (increment-nonce)
    (let ((current-nonce (var-get payment-nonce)))
        (var-set payment-nonce (+ current-nonce u1))
        current-nonce
    )
)

;; Public functions

;; Register a new vendor
(define-public (register-vendor)
    (let ((vendor tx-sender))
        (match (map-get? vendors vendor)
            existing-vendor err-already-exists
            (begin
                (map-set vendors vendor {
                    active: true,
                    total-received: u0,
                    total-transactions: u0,
                    registered-at: (increment-nonce)
                })
                (ok true)
            )
        )
    )
)

;; Deactivate vendor (only owner)
(define-public (deactivate-vendor (vendor principal))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (match (map-get? vendors vendor)
            vendor-data
                (begin
                    (map-set vendors vendor (merge vendor-data {active: false}))
                    (ok true)
                )
            err-not-found
        )
    )
)

;; Activate vendor (only owner)
(define-public (activate-vendor (vendor principal))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (match (map-get? vendors vendor)
            vendor-data
                (begin
                    (map-set vendors vendor (merge vendor-data {active: true}))
                    (ok true)
                )
            err-not-found
        )
    )
)

;; Create a payment (customer initiates)
(define-public (create-payment (vendor principal) (amount uint) (metadata (string-ascii 256)))
    (let (
        (customer tx-sender)
        (payment-id (increment-nonce))
        (platform-fee (calculate-platform-fee amount))
        (total-amount (+ amount platform-fee))
    )
        (asserts! (> amount u0) err-invalid-amount)
        (asserts! (is-vendor-active vendor) err-vendor-not-active)
        
        ;; Transfer funds to contract (escrow)
        (try! (stx-transfer? total-amount customer (as-contract tx-sender)))
        
        ;; Store escrow balance
        (map-set escrow-balances payment-id total-amount)
        
        ;; Create payment record
        (map-set payments payment-id {
            vendor: vendor,
            customer: customer,
            amount: amount,
            platform-fee: platform-fee,
            status: status-pending,
            created-at: payment-id,
            completed-at: none,
            metadata: metadata
        })
        
        (ok payment-id)
    )
)

;; Complete payment (vendor or contract owner can complete)
(define-public (complete-payment (payment-id uint))
    (let (
        (payment (unwrap! (map-get? payments payment-id) err-not-found))
        (vendor (get vendor payment))
        (amount (get amount payment))
        (platform-fee (get platform-fee payment))
        (escrow-amount (unwrap! (map-get? escrow-balances payment-id) err-not-found))
    )
        (asserts! (or (is-eq tx-sender vendor) (is-eq tx-sender contract-owner)) err-unauthorized)
        (asserts! (is-eq (get status payment) status-pending) err-invalid-status)
        
        ;; Transfer amount to vendor
        (try! (as-contract (stx-transfer? amount tx-sender vendor)))
        
        ;; Transfer platform fee to contract owner
        (try! (as-contract (stx-transfer? platform-fee tx-sender contract-owner)))
        
        ;; Clear escrow
        (map-delete escrow-balances payment-id)
        
        ;; Update payment status
        (map-set payments payment-id (merge payment {
            status: status-completed,
            completed-at: (some (increment-nonce))
        }))
        
        ;; Update vendor stats
        (match (map-get? vendors vendor)
            vendor-data
                (map-set vendors vendor {
                    active: (get active vendor-data),
                    total-received: (+ (get total-received vendor-data) amount),
                    total-transactions: (+ (get total-transactions vendor-data) u1),
                    registered-at: (get registered-at vendor-data)
                })
            true
        )
        
        (ok true)
    )
)

;; Cancel payment (only customer or contract owner before completion)
(define-public (cancel-payment (payment-id uint))
    (let (
        (payment (unwrap! (map-get? payments payment-id) err-not-found))
        (customer (get customer payment))
        (amount (get amount payment))
        (platform-fee (get platform-fee payment))
        (total-amount (+ amount platform-fee))
    )
        (asserts! (or (is-eq tx-sender customer) (is-eq tx-sender contract-owner)) err-unauthorized)
        (asserts! (is-eq (get status payment) status-pending) err-invalid-status)
        
        ;; Refund to customer
        (try! (as-contract (stx-transfer? total-amount tx-sender customer)))
        
        ;; Clear escrow
        (map-delete escrow-balances payment-id)
        
        ;; Update payment status
        (map-set payments payment-id (merge payment {
            status: status-cancelled,
            completed-at: (some (increment-nonce))
        }))
        
        (ok true)
    )
)

;; Refund payment (only vendor or contract owner after completion)
(define-public (refund-payment (payment-id uint))
    (let (
        (payment (unwrap! (map-get? payments payment-id) err-not-found))
        (vendor (get vendor payment))
        (customer (get customer payment))
        (amount (get amount payment))
        (platform-fee (get platform-fee payment))
    )
        (asserts! (or (is-eq tx-sender vendor) (is-eq tx-sender contract-owner)) err-unauthorized)
        (asserts! (is-eq (get status payment) status-completed) err-invalid-status)
        
        ;; Vendor refunds to customer
        (try! (stx-transfer? amount vendor customer))
        
        ;; Contract owner refunds platform fee
        (try! (stx-transfer? platform-fee contract-owner customer))
        
        ;; Update payment status
        (map-set payments payment-id (merge payment {
            status: status-refunded,
            completed-at: (some (increment-nonce))
        }))
        
        ;; Update vendor stats
        (match (map-get? vendors vendor)
            vendor-data
                (map-set vendors vendor {
                    active: (get active vendor-data),
                    total-received: (- (get total-received vendor-data) amount),
                    total-transactions: (get total-transactions vendor-data),
                    registered-at: (get registered-at vendor-data)
                })
            true
        )
        
        (ok true)
    )
)

;; Update platform fee (only owner)
(define-public (set-platform-fee (new-fee uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (<= new-fee u1000) err-invalid-amount) ;; Max 10%
        (var-set platform-fee-percentage new-fee)
        (ok true)
    )
)