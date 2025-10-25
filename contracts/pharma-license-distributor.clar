;; Pharma License Distributor Contract
;; Manages pharmaceutical IP licenses, usage tracking, royalty calculations, escrow, and compliance

;; Error constants
(define-constant ERR_UNAUTHORIZED (err u100))
(define-constant ERR_NOT_FOUND (err u101))
(define-constant ERR_ALREADY_EXISTS (err u102))
(define-constant ERR_INVALID (err u103))
(define-constant ERR_INSUFFICIENT_FUNDS (err u104))
(define-constant ERR_NOT_ALLOWED (err u105))

;; Data counters
(define-data-var ip-count uint u0)
(define-data-var license-count uint u0)
(define-data-var usage-report-count uint u0)

;; Admin (deployer) for privileged ops
(define-constant contract-admin tx-sender)

;; Structures and maps

;; Registered IP assets (patents/know-how)
(define-map ip-assets
  { ip-id: uint }
  {
    owner: principal,
    title: (string-ascii 100),
    description: (string-ascii 300),
    territory: (string-ascii 100),
    usage-unit: (string-ascii 50),    ;; e.g., "batch", "unit"
    base-royalty-per-unit: uint,      ;; in micro-STX per unit
    is-active: bool
  }
)

;; Licenses issued to manufacturers
(define-map licenses
  { license-id: uint }
  {
    ip-id: uint,
    licensor: principal,
    licensee: principal,
    start-height: uint,
    end-height: uint,
    unit-cap: (optional uint),
    territory: (string-ascii 100),
    royalty-per-unit: uint,     ;; can override base
    is-active: bool,
    total-reported: uint,
    total-paid: uint
  }
)

;; Usage reports from licensees
(define-map usage-reports
  { report-id: uint }
  {
    license-id: uint,
    units: uint,
    report-height: uint,
    notes: (string-ascii 200)
  }
)

;; Royalty escrow per license epoch (simple cumulative)
(define-map royalty-escrow
  { license-id: uint }
  {
    amount: uint,
    last-update-height: uint,
    locked: bool
  }
)

;; Read-only helpers
(define-read-only (get-ip (ip-id uint)) (map-get? ip-assets { ip-id: ip-id }))
(define-read-only (get-license (license-id uint)) (map-get? licenses { license-id: license-id }))
(define-read-only (get-escrow (license-id uint)) (map-get? royalty-escrow { license-id: license-id }))
(define-read-only (get-usage-report (report-id uint)) (map-get? usage-reports { report-id: report-id }))

(define-read-only (get-ip-count) (ok (var-get ip-count)))
(define-read-only (get-license-count) (ok (var-get license-count)))
(define-read-only (get-usage-report-count) (ok (var-get usage-report-count)))

(define-read-only (is-license-active (license-id uint) (h uint))
  (match (get-license license-id)
    lic (ok (and (get is-active lic)
                 (>= h (get start-height lic))
                 (<= h (get end-height lic))))
    (err ERR_NOT_FOUND)
  )
)

;; Public functions

;; Register a new IP asset
(define-public (register-ip
  (title (string-ascii 100))
  (description (string-ascii 300))
  (territory (string-ascii 100))
  (usage-unit (string-ascii 50))
  (base-royalty-per-unit uint)
)
  (let ((new-id (+ (var-get ip-count) u1)))
    (asserts! (> base-royalty-per-unit u0) ERR_INVALID)
    (map-set ip-assets { ip-id: new-id }
      { owner: tx-sender,
        title: title,
        description: description,
        territory: territory,
        usage-unit: usage-unit,
        base-royalty-per-unit: base-royalty-per-unit,
        is-active: true })
    (var-set ip-count new-id)
    (ok new-id)
  )
)

;; Issue a license to a manufacturer
(define-public (issue-license
  (ip-id uint)
  (licensee principal)
  (start-height uint)
  (end-height uint)
  (unit-cap (optional uint))
  (territory (string-ascii 100))
  (royalty-per-unit (optional uint))
)
  (let (
        (ip (unwrap! (get-ip ip-id) ERR_NOT_FOUND))
        (new-lic-id (+ (var-get license-count) u1))
        (rpu (default-to (get base-royalty-per-unit ip) royalty-per-unit))
      )
    (asserts! (get is-active ip) ERR_INVALID)
    (asserts! (is-eq tx-sender (get owner ip)) ERR_UNAUTHORIZED)
    (asserts! (< start-height end-height) ERR_INVALID)
    (asserts! (> rpu u0) ERR_INVALID)
    (map-set licenses { license-id: new-lic-id }
      { ip-id: ip-id,
        licensor: (get owner ip),
        licensee: licensee,
        start-height: start-height,
        end-height: end-height,
        unit-cap: unit-cap,
        territory: territory,
        royalty-per-unit: rpu,
        is-active: true,
        total-reported: u0,
        total-paid: u0 })
    (map-set royalty-escrow { license-id: new-lic-id }
      { amount: u0, last-update-height: stacks-block-height, locked: false })
    (var-set license-count new-lic-id)
    (ok new-lic-id)
  )
)

;; Report usage by licensee; accumulates owed royalties in escrow
(define-public (report-usage
  (license-id uint)
  (units uint)
  (notes (string-ascii 200))
)
  (let (
        (lic (unwrap! (get-license license-id) ERR_NOT_FOUND))
        (esc (unwrap! (get-escrow license-id) ERR_NOT_FOUND))
        (new-report-id (+ (var-get usage-report-count) u1))
      )
    (asserts! (is-eq tx-sender (get licensee lic)) ERR_UNAUTHORIZED)
    (asserts! (>= units u1) ERR_INVALID)
    (asserts! (is-ok (is-license-active license-id stacks-block-height)) ERR_INVALID)
    (match (get unit-cap lic)
      cap (asserts! (<= (+ (get total-reported lic) units) cap) ERR_NOT_ALLOWED)
      true)
    ;; record usage report
    (map-set usage-reports { report-id: new-report-id }
      { license-id: license-id, units: units, report-height: stacks-block-height, notes: notes })
    (var-set usage-report-count new-report-id)
    ;; update license totals and escrow
    (map-set licenses { license-id: license-id }
      (merge lic { total-reported: (+ (get total-reported lic) units) }))
    (let ((owed (* units (get royalty-per-unit lic))))
      (map-set royalty-escrow { license-id: license-id }
        (merge esc { amount: (+ (get amount esc) owed), last-update-height: stacks-block-height }))
    )
    (ok new-report-id)
  )
)

;; Deposit royalties by licensee into escrow
(define-public (deposit-royalties (license-id uint) (amount uint))
  (let ((lic (unwrap! (get-license license-id) ERR_NOT_FOUND))
        (esc (unwrap! (get-escrow license-id) ERR_NOT_FOUND)))
    (asserts! (is-eq tx-sender (get licensee lic)) ERR_UNAUTHORIZED)
    (asserts! (> amount u0) ERR_INVALID)
    (asserts! (not (get locked esc)) ERR_NOT_ALLOWED)
    (unwrap! (stx-transfer? amount tx-sender (as-contract tx-sender)) ERR_INSUFFICIENT_FUNDS)
    (map-set royalty-escrow { license-id: license-id }
      (merge esc { amount: (+ (get amount esc) amount), last-update-height: stacks-block-height }))
    (ok true)
  )
)

;; Release payment to licensor by licensor (after reconciliation)
(define-public (release-payment (license-id uint) (amount uint))
  (let ((lic (unwrap! (get-license license-id) ERR_NOT_FOUND))
        (esc (unwrap! (get-escrow license-id) ERR_NOT_FOUND)))
    (asserts! (is-eq tx-sender (get licensor lic)) ERR_UNAUTHORIZED)
    (asserts! (> amount u0) ERR_INVALID)
    (asserts! (<= amount (get amount esc)) ERR_INSUFFICIENT_FUNDS)
    (unwrap! (as-contract (stx-transfer? amount tx-sender (get licensor lic))) ERR_INSUFFICIENT_FUNDS)
    (map-set royalty-escrow { license-id: license-id }
      (merge esc { amount: (- (get amount esc) amount), last-update-height: stacks-block-height }))
    (map-set licenses { license-id: license-id }
      (merge lic { total-paid: (+ (get total-paid lic) amount) }))
    (ok true)
  )
)

;; Toggle license active state by licensor
(define-public (toggle-license (license-id uint) (new-state bool))
  (let ((lic (unwrap! (get-license license-id) ERR_NOT_FOUND)))
    (asserts! (is-eq tx-sender (get licensor lic)) ERR_UNAUTHORIZED)
    (map-set licenses { license-id: license-id }
      (merge lic { is-active: new-state }))
    (ok true)
  )
)

;; Admin can update IP base royalty and territory
(define-public (update-ip-terms
  (ip-id uint)
  (new-territory (string-ascii 100))
  (new-base-royalty uint)
)
  (let ((ip (unwrap! (get-ip ip-id) ERR_NOT_FOUND)))
    (asserts! (is-eq tx-sender (get owner ip)) ERR_UNAUTHORIZED)
    (asserts! (> new-base-royalty u0) ERR_INVALID)
    (map-set ip-assets { ip-id: ip-id }
      (merge ip { territory: new-territory, base-royalty-per-unit: new-base-royalty }))
    (ok true)
  )
)

;; Close an IP asset (no new licenses)
(define-public (close-ip (ip-id uint))
  (let ((ip (unwrap! (get-ip ip-id) ERR_NOT_FOUND)))
    (asserts! (is-eq tx-sender (get owner ip)) ERR_UNAUTHORIZED)
    (map-set ip-assets { ip-id: ip-id } (merge ip { is-active: false }))
    (ok true)
  )
)

;; Read-only royalty due for a license
(define-read-only (get-royalty-due (license-id uint))
  (match (get-escrow license-id)
    esc (ok (get amount esc))
    (err ERR_NOT_FOUND)
  )
)

;; title: pharma-license-distributor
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

