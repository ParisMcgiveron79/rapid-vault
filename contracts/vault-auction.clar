;; vault-auction
;; Auction engine handling bids and settlements for vault

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-auction-ended (err u103))
(define-constant err-auction-active (err u104))
(define-constant err-insufficient-bid (err u105))
(define-constant err-unauthorized (err u106))
(define-constant err-auction-not-ended (err u107))
(define-constant err-already-settled (err u108))
(define-constant err-no-bids (err u109))
(define-constant err-invalid-params (err u110))
(define-constant err-transfer-failed (err u111))

;; Data Variables
(define-data-var auction-counter uint u0)
(define-data-var platform-fee-percentage uint u250) ;; 2.5% (basis points)

;; Data Maps
(define-map auctions
  uint
  {
    creator: principal,
    reserve-price: uint,
    start-block: uint,
    end-block: uint,
    settled: bool,
    winning-bid: uint,
    winning-bidder: (optional principal),
    total-bids: uint,
    vault-id: uint
  }
)

(define-map bids
  { auction-id: uint, bidder: principal }
  {
    amount: uint,
    timestamp: uint,
    withdrawn: bool
  }
)

(define-map user-bid-count
  { auction-id: uint, bidder: principal }
  uint
)

(define-map auction-bid-history
  { auction-id: uint, index: uint }
  {
    bidder: principal,
    amount: uint,
    block-height: uint
  }
)

;; Read-only functions
(define-read-only (get-auction (auction-id uint))
  (map-get? auctions auction-id)
)

(define-read-only (get-bid (auction-id uint) (bidder principal))
  (map-get? bids { auction-id: auction-id, bidder: bidder })
)

(define-read-only (get-auction-counter)
  (var-get auction-counter)
)

(define-read-only (get-platform-fee-percentage)
  (var-get platform-fee-percentage)
)

(define-read-only (is-auction-active (auction-id uint))
  (match (map-get? auctions auction-id)
    auction (and 
              (>= stacks-block-height (get start-block auction))
              (< stacks-block-height (get end-block auction))
              (not (get settled auction))
            )
    false
  )
)

(define-read-only (is-auction-ended (auction-id uint))
  (match (map-get? auctions auction-id)
    auction (>= stacks-block-height (get end-block auction))
    false
  )
)

(define-read-only (get-winning-bid (auction-id uint))
  (match (map-get? auctions auction-id)
    auction (ok {
      winning-bid: (get winning-bid auction),
      winning-bidder: (get winning-bidder auction)
    })
    err-not-found
  )
)

(define-read-only (calculate-platform-fee (amount uint))
  (/ (* amount (var-get platform-fee-percentage)) u10000)
)

(define-read-only (get-bid-history (auction-id uint) (index uint))
  (map-get? auction-bid-history { auction-id: auction-id, index: index })
)

(define-read-only (get-user-total-bids (auction-id uint) (bidder principal))
  (default-to u0 (map-get? user-bid-count { auction-id: auction-id, bidder: bidder }))
)

;; Public functions
(define-public (create-auction (reserve-price uint) (duration uint) (vault-id uint))
  (let
    (
      (auction-id (+ (var-get auction-counter) u1))
      (start-block stacks-block-height)
      (end-block (+ stacks-block-height duration))
    )
    (asserts! (> duration u0) err-invalid-params)
    (asserts! (> reserve-price u0) err-invalid-params)
    
    (map-set auctions auction-id {
      creator: tx-sender,
      reserve-price: reserve-price,
      start-block: start-block,
      end-block: end-block,
      settled: false,
      winning-bid: u0,
      winning-bidder: none,
      total-bids: u0,
      vault-id: vault-id
    })
    
    (var-set auction-counter auction-id)
    (ok auction-id)
  )
)

(define-public (place-bid (auction-id uint) (bid-amount uint))
  (let
    (
      (auction (unwrap! (map-get? auctions auction-id) err-not-found))
      (current-bid (get winning-bid auction))
      (bid-count (get total-bids auction))
      (user-bids (get-user-total-bids auction-id tx-sender))
    )
    (asserts! (is-auction-active auction-id) err-auction-ended)
    (asserts! (>= bid-amount (get reserve-price auction)) err-insufficient-bid)
    (asserts! (> bid-amount current-bid) err-insufficient-bid)
    
    ;; Store the bid
    (map-set bids
      { auction-id: auction-id, bidder: tx-sender }
      {
        amount: bid-amount,
        timestamp: stacks-block-height,
        withdrawn: false
      }
    )
    
    ;; Update auction
    (map-set auctions auction-id
      (merge auction {
        winning-bid: bid-amount,
        winning-bidder: (some tx-sender),
        total-bids: (+ bid-count u1)
      })
    )
    
    ;; Record bid history
    (map-set auction-bid-history
      { auction-id: auction-id, index: bid-count }
      {
        bidder: tx-sender,
        amount: bid-amount,
        block-height: stacks-block-height
      }
    )
    
    ;; Update user bid count
    (map-set user-bid-count
      { auction-id: auction-id, bidder: tx-sender }
      (+ user-bids u1)
    )
    
    (ok true)
  )
)

(define-public (settle-auction (auction-id uint))
  (let
    (
      (auction (unwrap! (map-get? auctions auction-id) err-not-found))
      (winning-amount (get winning-bid auction))
      (platform-fee (calculate-platform-fee winning-amount))
      (creator-amount (- winning-amount platform-fee))
    )
    (asserts! (is-auction-ended auction-id) err-auction-not-ended)
    (asserts! (not (get settled auction)) err-already-settled)
    (asserts! (> winning-amount u0) err-no-bids)
    
    ;; Mark as settled
    (map-set auctions auction-id
      (merge auction { settled: true })
    )
    
    (ok {
      winner: (get winning-bidder auction),
      amount: winning-amount,
      platform-fee: platform-fee,
      creator-payout: creator-amount
    })
  )
)

(define-public (withdraw-losing-bid (auction-id uint))
  (let
    (
      (auction (unwrap! (map-get? auctions auction-id) err-not-found))
      (bid-info (unwrap! (map-get? bids { auction-id: auction-id, bidder: tx-sender }) err-not-found))
      (winning-bidder (get winning-bidder auction))
    )
    (asserts! (is-auction-ended auction-id) err-auction-not-ended)
    (asserts! (not (get withdrawn bid-info)) err-already-settled)
    (asserts! (not (is-eq (some tx-sender) winning-bidder)) err-unauthorized)
    
    ;; Mark as withdrawn
    (map-set bids
      { auction-id: auction-id, bidder: tx-sender }
      (merge bid-info { withdrawn: true })
    )
    
    (ok (get amount bid-info))
  )
)

(define-public (cancel-auction (auction-id uint))
  (let
    (
      (auction (unwrap! (map-get? auctions auction-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get creator auction)) err-owner-only)
    (asserts! (not (is-auction-ended auction-id)) err-auction-ended)
    (asserts! (is-eq (get total-bids auction) u0) err-auction-active)
    
    ;; Mark as settled to prevent further bids
    (map-set auctions auction-id
      (merge auction { settled: true })
    )
    
    (ok true)
  )
)

(define-public (update-platform-fee (new-fee uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee u1000) err-invalid-params) ;; Max 10%
    (var-set platform-fee-percentage new-fee)
    (ok true)
  )
)

(define-public (extend-auction (auction-id uint) (additional-blocks uint))
  (let
    (
      (auction (unwrap! (map-get? auctions auction-id) err-not-found))
      (new-end-block (+ (get end-block auction) additional-blocks))
    )
    (asserts! (is-eq tx-sender (get creator auction)) err-owner-only)
    (asserts! (is-auction-active auction-id) err-auction-ended)
    (asserts! (> additional-blocks u0) err-invalid-params)
    
    (map-set auctions auction-id
      (merge auction { end-block: new-end-block })
    )
    
    (ok new-end-block)
  )
)

;; title: vault-auction
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

