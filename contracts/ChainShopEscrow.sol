// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/// @title ChainShopEscrow (v3.1 — Escrow + On-Chain Invoice, Hemat Gas & Aman)
/// @notice Kontrak rekber B2B ChainShop berbasis ERC-20 (Mock USDT 6 desimal) dengan pencatatan invoice on-chain.
///         Kontrak HANYA menangani aksi perpindahan dana dan bukti invoice permanen:
///           deposit -> markShipped (invoice on-chain) -> release / releaseWithAcceptance / refund
///         Penerimaan barang oleh buyer memakai tanda tangan EIP-712 (gratis, tanpa gas), lalu seller
///         mengklaim dana lewat `releaseWithAcceptance`. Status perantara lain (pengiriman, retur,
///         timer 3 hari, batas 3x refund) dikelola off-chain oleh backend agar biaya gas minimal.
/// @dev Menggunakan EIP-1153 `ReentrancyGuardTransient`, pola Checks-Effects-Interactions (CEI),
///      serta storage slot packing (`PackedOrder` 3 slot, `gasParams` 1 slot, window & delay 1 slot)
///      dengan tetap mempertahankan 100% kompatibilitas ABI `orders(bytes32)`, `getOrder(bytes32)`, dan seluruh event.
contract ChainShopEscrow is AccessControl, Pausable, ReentrancyGuardTransient, EIP712 {
    using SafeERC20 for IERC20;

    // =========================================================================
    // Type Declarations
    // =========================================================================

    /// @notice Status siklus hidup dana order di escrow (status final bersifat permanen).
    enum Status {
        None,      // 0: order belum ada
        Funded,    // 1: buyer sudah deposit, menunggu seller kirim
        Shipped,   // 2: seller sudah kirim + invoice tercatat di event
        Completed, // 3: dana dilepas ke seller (final)
        Refunded,  // 4: refund setelah dikirim: barang + ongkir ke buyer, estimasi gas ke seller (final)
        Cancelled  // 5: batal sebelum dikirim: seluruh dana kembali ke buyer (final)
    }

    /// @notice Representasi publik order (dipakai return `getOrder` agar kompatibel penuh dengan ABI FE/BE).
    struct Order {
        address buyer;
        address seller;
        uint256 itemsTotal;   // total harga barang (6 desimal)
        uint256 shippingFee;  // ongkos kirim (6 desimal)
        uint256 gasFee;       // estimasi gas transaksi seller (markShipped + klaim dana), 6 desimal
        uint32 itemCount;     // jumlah baris item di invoice
        uint64 fundedAt;      // timestamp saat deposit
        uint64 shipDeadline;  // batas waktu seller mengirim barang
        uint64 shippedAt;     // timestamp saat barang dikirim (0 jika belum)
        Status status;
    }

    /// @dev Layout storage internal ter-pack ke tepat 3 slot (96 byte) untuk menghemat ~66k gas pada `deposit`.
    ///      `status` dan `shippedAt` diletakkan di Slot 2 yang sama agar `markShipped` hanya 1x SSTORE.
    struct PackedOrder {
        // Slot 0 (32 bytes)
        address buyer;       // 20B
        uint96 itemsTotal;   // 12B (maks ~7,9e22 mUSDT)
        // Slot 1 (32 bytes)
        address seller;      // 20B
        uint64 shippingFee;  // 8B  (maks ~1,8e13 mUSDT)
        uint32 itemCount;    // 4B
        // Slot 2 (27 bytes)
        uint64 gasFee;       // 8B  (maks ~1,8e13 mUSDT)
        uint48 fundedAt;     // 6B  (valid s.d. tahun ~8,9 juta)
        uint48 shipDeadline; // 6B
        uint48 shippedAt;    // 6B
        Status status;       // 1B
    }

    /// @notice Satu baris barang pada invoice on-chain (dipancarkan di event `InvoiceRecorded`).
    struct InvoiceItem {
        string name;
        uint256 qty;
        uint256 unitPrice; // 6 desimal
    }

    // =========================================================================
    // Constants
    // =========================================================================

    /// @notice Role arbiter refund (approve refund barang tak sampai), pengatur parameter, dan pause/unpause.
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    /// @notice Role wallet backend/cron untuk auto-release dan auto-refund berdasarkan timer off-chain.
    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");

    /// @notice Typehash EIP-712 yang ditandatangani buyer saat menyetujui penerimaan barang.
    bytes32 public constant ACCEPTANCE_TYPEHASH =
        keccak256("Acceptance(bytes32 orderId,address buyer,address seller,uint256 amount)");

    /// @notice Batas maksimum baris item per invoice (mencegah unbounded loop / out-of-gas DoS).
    uint32 public constant MAX_ITEMS = 50;

    /// @notice Batas maksimum durasi window/delay yang boleh diatur admin.
    uint64 public constant MAX_WINDOW = 90 days;

    /// @notice Batas atas (sanity caps) parameter gas agar tidak bisa disalahgunakan atau overflow.
    uint64 public constant MAX_BASE_GAS_UNITS = 1_000_000;
    uint64 public constant MAX_PER_ITEM_GAS_UNITS = 100_000;
    uint64 public constant MAX_GAS_PRICE_REF_WEI = 1_000 gwei;
    uint64 public constant MAX_MUSDT_PER_ETH = 100_000 * 1e6;

    // =========================================================================
    // Immutables & Storage
    // =========================================================================

    /// @notice Token ERC-20 yang dikunci di escrow (Mock USDT / USDT standar, non-fee-on-transfer).
    IERC20 public immutable token;

    /// @dev Penyimpanan utama seluruh order (ter-pack 3 slot per order).
    mapping(bytes32 => PackedOrder) private _orders;

    // --- Slot Konfigurasi Waktu (24 / 32 bytes ter-pack dalam 1 slot) ---

    /// @notice Batas waktu seller mengirim barang sejak deposit (lewat = bisa dibatalkan via `cancelExpired`).
    uint64 public sellerShipWindow = 3 days;

    /// @notice Pintu darurat: jika tidak ada keputusan selama durasi ini sejak dikirim, seller bisa `claimStale`.
    uint64 public sellerClaimWindow = 30 days;

    /// @notice Guardrail opsional untuk hot wallet `OPERATOR_ROLE`: jeda minimum sejak `shippedAt` sebelum
    ///         operator boleh memanggil `release`/`refund` pada order `Shipped`. Default 0 (kompatibel demo).
    uint64 public operatorShippedDelay;

    // --- Slot Parameter Estimasi Gas (32 / 32 bytes ter-pack dalam 1 slot) ---
    // Rumus: gasFee = (baseGasUnits + perItemGasUnits * itemCount) * gasPriceRefWei * musdtPerEth / 1e18

    uint64 public baseGasUnits;
    uint64 public perItemGasUnits;
    uint64 public gasPriceRefWei;
    uint64 public musdtPerEth;

    // =========================================================================
    // Events
    // =========================================================================

    // --- Order Lifecycle ---
    event Deposited(
        bytes32 indexed orderId,
        address indexed buyer,
        address indexed seller,
        uint256 itemsTotal,
        uint256 shippingFee,
        uint256 gasFee,
        uint256 shipDeadline
    );
    event OrderCancelled(bytes32 indexed orderId, uint256 refundedToBuyer, address indexed by);
    event Shipped(bytes32 indexed orderId, uint256 shippedAt);
    event Released(bytes32 indexed orderId, uint256 paidToSeller, address indexed by);
    event Refunded(bytes32 indexed orderId, uint256 toBuyer, uint256 toSeller, address indexed by);

    // --- On-Chain Invoice ---
    event InvoiceRecorded(
        bytes32 indexed orderId,
        string invoiceId,
        address indexed seller,
        address indexed buyer,
        InvoiceItem[] items,
        uint256 itemsTotal,
        uint256 shippingFee,
        uint256 gasFeeEstimate,
        uint256 totalPaid,
        string courier,
        string trackingNumber,
        uint64 purchasedAt,
        uint64 shippedAt
    );

    // --- Configuration ---
    event GasParamsUpdated(
        uint256 baseGasUnits,
        uint256 perItemGasUnits,
        uint256 gasPriceRefWei,
        uint256 musdtPerEth
    );
    event WindowsUpdated(uint64 sellerShipWindow, uint64 sellerClaimWindow);
    event OperatorDelayUpdated(uint64 operatorShippedDelay);

    // =========================================================================
    // Custom Errors
    // =========================================================================

    error InvalidStatus(Status current);
    error NotAllowed();
    error NotSeller();
    error OrderExists();
    error InvalidInput();
    error DeadlinePassed();
    error DeadlineNotPassed();
    error GasFeeTooHigh(uint256 gasFee, uint256 maxGasFee);
    error InvoiceMismatch();
    error InvalidSignature();

    // =========================================================================
    // Constructor
    // =========================================================================

    /// @notice Mendeploy kontrak escrow dengan token ERC-20, admin utama, operator opsional, dan parameter gas awal.
    /// @dev Hanya `admin_` yang menerima `DEFAULT_ADMIN_ROLE` dan `ADMIN_ROLE` (tidak ada auto-grant ke deployer
    ///      jika `admin_ != msg.sender`). Memvalidasi `token_` benar-benar berupa kontrak (`code.length > 0`).
    constructor(
        address token_,
        address admin_,
        address operator_,
        uint256 baseGasUnits_,
        uint256 perItemGasUnits_,
        uint256 gasPriceRefWei_,
        uint256 musdtPerEth_
    ) EIP712("ChainShopEscrow", "1") {
        if (token_ == address(0) || token_.code.length == 0 || admin_ == address(0)) {
            revert InvalidInput();
        }
        token = IERC20(token_);

        _grantRole(DEFAULT_ADMIN_ROLE, admin_);
        _grantRole(ADMIN_ROLE, admin_);
        if (operator_ != address(0)) {
            _grantRole(OPERATOR_ROLE, operator_);
        }

        _setGasParams(baseGasUnits_, perItemGasUnits_, gasPriceRefWei_, musdtPerEth_);
    }

    // =========================================================================
    // Buyer: Deposit
    // =========================================================================

    /// @notice Buyer menyetor harga barang + ongkir + estimasi gas seller ke escrow (memerlukan `approve` ERC-20).
    /// @param orderId Identitas unik order (bytes32, mis. keccak256 dari UUID backend).
    /// @param seller Alamat wallet penerima pembayaran milik seller.
    /// @param itemsTotal Total harga seluruh barang (6 desimal, maks `type(uint96).max`).
    /// @param shippingFee Ongkos kirim (6 desimal, maks `type(uint64).max`).
    /// @param itemCount Jumlah baris item yang wajib dicocokkan saat `markShipped` (1..MAX_ITEMS).
    /// @param maxGasFee Batas atas estimasi gas yang disetujui buyer di UI (slippage protection).
    function deposit(
        bytes32 orderId,
        address seller,
        uint256 itemsTotal,
        uint256 shippingFee,
        uint32 itemCount,
        uint256 maxGasFee
    ) external whenNotPaused nonReentrant {
        // --- Checks ---
        if (_orders[orderId].status != Status.None) revert OrderExists();
        if (
            orderId == bytes32(0) ||
            seller == address(0) ||
            seller == msg.sender ||
            itemsTotal == 0 ||
            itemsTotal > type(uint96).max ||
            shippingFee > type(uint64).max ||
            itemCount == 0 ||
            itemCount > MAX_ITEMS
        ) revert InvalidInput();

        uint256 gasFee = quoteGasFee(itemCount);
        if (gasFee > type(uint64).max) revert InvalidInput();
        if (gasFee > maxGasFee) revert GasFeeTooHigh(gasFee, maxGasFee);

        uint256 deadline = block.timestamp + sellerShipWindow;
        if (deadline > type(uint48).max) revert InvalidInput();

        // --- Effects ---
        _orders[orderId] = PackedOrder({
            buyer: msg.sender,
            itemsTotal: uint96(itemsTotal),
            seller: seller,
            shippingFee: uint64(shippingFee),
            itemCount: itemCount,
            gasFee: uint64(gasFee),
            fundedAt: uint48(block.timestamp),
            shipDeadline: uint48(deadline),
            shippedAt: 0,
            status: Status.Funded
        });

        // --- Interactions ---
        token.safeTransferFrom(msg.sender, address(this), itemsTotal + shippingFee + gasFee);
        emit Deposited(orderId, msg.sender, seller, itemsTotal, shippingFee, gasFee, deadline);
    }

    // =========================================================================
    // Seller: Shipment & On-Chain Invoice
    // =========================================================================

    /// @notice Seller menandai barang telah dikirim ke kurir dan mencatat bukti invoice secara permanen di event log.
    /// @dev Satu-satunya transaksi seller saat pengiriman; memvalidasi jumlah baris & total harga item
    ///      agar 100% cocok dengan dana yang terkunci di escrow.
    /// @param orderId ID order yang sedang berstatus `Funded`.
    /// @param invoiceId Nomor/ID invoice (tidak boleh kosong).
    /// @param items Daftar baris item invoice yang jumlah & totalnya harus sama dengan `deposit`.
    /// @param courier Nama kurir pengiriman (tidak boleh kosong).
    /// @param trackingNumber Nomor resi pengiriman (tidak boleh kosong).
    function markShipped(
        bytes32 orderId,
        string calldata invoiceId,
        InvoiceItem[] calldata items,
        string calldata courier,
        string calldata trackingNumber
    ) external {
        PackedOrder storage o = _orders[orderId];

        // --- Checks ---
        address seller = o.seller;
        if (msg.sender != seller) revert NotSeller();

        Status currentStatus = o.status;
        if (currentStatus != Status.Funded) revert InvalidStatus(currentStatus);
        if (block.timestamp > o.shipDeadline) revert DeadlinePassed();
        if (bytes(invoiceId).length == 0 || bytes(trackingNumber).length == 0 || bytes(courier).length == 0) {
            revert InvalidInput();
        }

        uint256 itemsTotal = o.itemsTotal;
        _validateInvoiceItems(items, o.itemCount, itemsTotal);

        // --- Effects (Slot 2 saja -> 1x SSTORE) ---
        uint48 shippedAt = uint48(block.timestamp);
        o.status = Status.Shipped;
        o.shippedAt = shippedAt;

        uint256 shippingFee = o.shippingFee;
        uint256 gasFee = o.gasFee;

        // --- Events ---
        emit Shipped(orderId, shippedAt);
        emit InvoiceRecorded(
            orderId,
            invoiceId,
            seller,
            o.buyer,
            items,
            itemsTotal,
            shippingFee,
            gasFee,
            itemsTotal + shippingFee + gasFee,
            courier,
            trackingNumber,
            o.fundedAt,
            shippedAt
        );
    }

    // =========================================================================
    // Settlement: Release & Refund
    // =========================================================================

    /// @notice Melepas seluruh dana (barang + ongkir + estimasi gas) ke seller.
    /// @dev Dapat dipanggil oleh buyer (saat menerima barang), `ADMIN_ROLE`, atau `OPERATOR_ROLE`
    ///      (untuk auto-release backend setelah memenuhi `operatorShippedDelay` bila diaktifkan).
    /// @param orderId ID order berstatus `Shipped`.
    function release(bytes32 orderId) external nonReentrant {
        PackedOrder storage o = _orders[orderId];

        // --- Checks ---
        if (o.status != Status.Shipped) revert InvalidStatus(o.status);

        if (msg.sender != o.buyer && !hasRole(ADMIN_ROLE, msg.sender)) {
            if (!hasRole(OPERATOR_ROLE, msg.sender)) revert NotAllowed();
            _enforceOperatorShippedDelay(o.shippedAt);
        }

        // --- Effects & Interactions ---
        _release(orderId, o);
    }

    /// @notice Seller (atau operator/admin) mencairkan dana menggunakan tanda tangan persetujuan EIP-712 buyer.
    /// @dev Buyer tidak membayar gas sama sekali. Tanda tangan diverifikasi terhadap `(orderId, buyer, seller, amount)`
    ///      serta domain EIP-712 kontrak ini (mendukung EOA dan smart contract wallet EIP-1271).
    /// @param orderId ID order berstatus `Shipped`.
    /// @param signature Tanda tangan EIP-712 `Acceptance` milik `buyer` order tersebut.
    function releaseWithAcceptance(bytes32 orderId, bytes calldata signature) external nonReentrant {
        PackedOrder storage o = _orders[orderId];

        // --- Checks ---
        if (o.status != Status.Shipped) revert InvalidStatus(o.status);
        if (msg.sender != o.seller && !_isOperatorOrAdmin(msg.sender)) revert NotAllowed();
        if (!SignatureChecker.isValidSignatureNow(o.buyer, _acceptanceDigest(orderId, o), signature)) {
            revert InvalidSignature();
        }

        // --- Effects & Interactions ---
        _release(orderId, o);
    }

    /// @notice Mengembalikan dana ke buyer sesuai fase order.
    /// @dev - Saat `Funded`: status menjadi `Cancelled`, 100% dana (termasuk estimasi gas) kembali ke buyer.
    ///      - Saat `Shipped`: status menjadi `Refunded`, `itemsTotal + shippingFee` ke buyer dan `gasFee` ke seller.
    ///      Boleh dipanggil oleh seller order tersebut, `ADMIN_ROLE`, atau `OPERATOR_ROLE`
    ///      (khusus operator pada `Shipped` tunduk pada `operatorShippedDelay` bila > 0).
    /// @param orderId ID order berstatus `Funded` atau `Shipped`.
    function refund(bytes32 orderId) external nonReentrant {
        PackedOrder storage o = _orders[orderId];

        // --- Checks ---
        bool isSeller = msg.sender == o.seller;
        bool isAdmin = hasRole(ADMIN_ROLE, msg.sender);
        bool isOperator = !isAdmin && hasRole(OPERATOR_ROLE, msg.sender);
        if (!isSeller && !isAdmin && !isOperator) revert NotAllowed();

        Status currentStatus = o.status;
        if (currentStatus == Status.Funded) {
            // --- Effects & Interactions ---
            _cancel(orderId, o);
        } else if (currentStatus == Status.Shipped) {
            if (!isSeller && !isAdmin) {
                _enforceOperatorShippedDelay(o.shippedAt);
            }
            // --- Effects & Interactions ---
            _refund(orderId, o);
        } else {
            revert InvalidStatus(currentStatus);
        }
    }

    // =========================================================================
    // Emergency Escape Hatches (Independen dari Backend)
    // =========================================================================

    /// @notice Pintu darurat buyer: jika seller tidak mengirim sebelum `shipDeadline`, siapa saja bisa membatalkan
    ///         order dan mengembalikan 100% dana ke buyer tanpa menunggu backend.
    /// @param orderId ID order berstatus `Funded` yang telah melewati `shipDeadline`.
    function cancelExpired(bytes32 orderId) external nonReentrant {
        PackedOrder storage o = _orders[orderId];

        // --- Checks ---
        if (o.status != Status.Funded) revert InvalidStatus(o.status);
        if (block.timestamp <= o.shipDeadline) revert DeadlineNotPassed();

        // --- Effects & Interactions ---
        _cancel(orderId, o);
    }

    /// @notice Pintu darurat seller: jika tidak ada keputusan selama `sellerClaimWindow` sejak dikirim,
    ///         seller dapat mengklaim seluruh dana secara mandiri.
    /// @param orderId ID order berstatus `Shipped` milik seller yang telah melewati `shippedAt + sellerClaimWindow`.
    function claimStale(bytes32 orderId) external nonReentrant {
        PackedOrder storage o = _orders[orderId];

        // --- Checks ---
        if (msg.sender != o.seller) revert NotSeller();
        if (o.status != Status.Shipped) revert InvalidStatus(o.status);
        if (block.timestamp <= uint256(o.shippedAt) + sellerClaimWindow) revert DeadlineNotPassed();

        // --- Effects & Interactions ---
        _release(orderId, o);
    }

    // =========================================================================
    // Admin Configuration (`ADMIN_ROLE`)
    // =========================================================================

    /// @notice Memperbarui parameter rumus estimasi gas untuk order baru (tidak mengubah order yang sudah ada).
    function setGasParams(
        uint256 baseGasUnits_,
        uint256 perItemGasUnits_,
        uint256 gasPriceRefWei_,
        uint256 musdtPerEth_
    ) external onlyRole(ADMIN_ROLE) {
        _setGasParams(baseGasUnits_, perItemGasUnits_, gasPriceRefWei_, musdtPerEth_);
    }

    /// @notice Mengatur durasi `sellerShipWindow` dan `sellerClaimWindow` (1 detik .. `MAX_WINDOW`).
    function setWindows(uint64 sellerShip, uint64 sellerClaim) external onlyRole(ADMIN_ROLE) {
        if (sellerShip == 0 || sellerClaim == 0 || sellerShip > MAX_WINDOW || sellerClaim > MAX_WINDOW) {
            revert InvalidInput();
        }
        sellerShipWindow = sellerShip;
        sellerClaimWindow = sellerClaim;
        emit WindowsUpdated(sellerShip, sellerClaim);
    }

    /// @notice Mengatur jeda minimum on-chain (`0 .. MAX_WINDOW`) sebelum `OPERATOR_ROLE` boleh
    ///         mengeksekusi `release`/`refund` pada order berstatus `Shipped`.
    /// @dev Set `0` untuk menonaktifkan delay (mis. mode demo), atau mis. `1 days` di production.
    function setOperatorDelay(uint64 delay) external onlyRole(ADMIN_ROLE) {
        if (delay > MAX_WINDOW) revert InvalidInput();
        operatorShippedDelay = delay;
        emit OperatorDelayUpdated(delay);
    }

    /// @notice Menjeda `deposit` baru saja; order yang sudah berjalan tetap bisa dikirim, dicairkan, atau di-refund.
    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
    }

    /// @notice Membuka kembali `deposit` baru setelah dijeda.
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }

    // =========================================================================
    // View Functions
    // =========================================================================

    /// @notice Menghitung estimasi biaya gas seller (mUSDT, 6 desimal) untuk `itemCount` baris barang.
    /// @dev Membaca keempat parameter gas dari 1 storage slot.
    function quoteGasFee(uint32 itemCount) public view returns (uint256) {
        uint256 units = uint256(baseGasUnits) + uint256(perItemGasUnits) * uint256(itemCount);
        return (units * uint256(gasPriceRefWei) * uint256(musdtPerEth)) / 1e18;
    }

    /// @notice Getter kompatibel ABI dengan `mapping(bytes32 => Order) public orders` (dipakai Nethereum backend).
    function orders(bytes32 orderId)
        external
        view
        returns (
            address buyer,
            address seller,
            uint256 itemsTotal,
            uint256 shippingFee,
            uint256 gasFee,
            uint32 itemCount,
            uint64 fundedAt,
            uint64 shipDeadline,
            uint64 shippedAt,
            Status status
        )
    {
        PackedOrder memory p = _orders[orderId];
        return (
            p.buyer,
            p.seller,
            p.itemsTotal,
            p.shippingFee,
            p.gasFee,
            p.itemCount,
            p.fundedAt,
            p.shipDeadline,
            p.shippedAt,
            p.status
        );
    }

    /// @notice Mengembalikan seluruh detail order sebagai struct `Order`.
    function getOrder(bytes32 orderId) external view returns (Order memory) {
        return _toOrder(_orders[orderId]);
    }

    /// @notice Mengecek apakah `account` memiliki `OPERATOR_ROLE` atau `ADMIN_ROLE`.
    function isOperatorOrAdmin(address account) external view returns (bool) {
        return _isOperatorOrAdmin(account);
    }

    /// @notice Mengembalikan digest EIP-712 yang harus ditandatangani buyer untuk menyetujui pelepasan dana order ini.
    function acceptanceDigest(bytes32 orderId) external view returns (bytes32) {
        return _acceptanceDigest(orderId, _orders[orderId]);
    }

    /// @notice Memverifikasi tanda tangan EIP-712 buyer (hanya bernilai `true` jika status order `Shipped` dan valid).
    /// @dev Dipakai backend sebelum menyimpan tanda tangan buyer ke database.
    function isValidAcceptance(bytes32 orderId, bytes calldata signature) external view returns (bool) {
        PackedOrder storage o = _orders[orderId];
        if (o.status != Status.Shipped) return false;
        return SignatureChecker.isValidSignatureNow(o.buyer, _acceptanceDigest(orderId, o), signature);
    }

    // =========================================================================
    // Private Helpers
    // =========================================================================

    function _toOrder(PackedOrder memory p) private pure returns (Order memory) {
        return Order({
            buyer: p.buyer,
            seller: p.seller,
            itemsTotal: p.itemsTotal,
            shippingFee: p.shippingFee,
            gasFee: p.gasFee,
            itemCount: p.itemCount,
            fundedAt: p.fundedAt,
            shipDeadline: p.shipDeadline,
            shippedAt: p.shippedAt,
            status: p.status
        });
    }

    function _isOperatorOrAdmin(address account) private view returns (bool) {
        return hasRole(OPERATOR_ROLE, account) || hasRole(ADMIN_ROLE, account);
    }

    function _enforceOperatorShippedDelay(uint48 shippedAt) private view {
        uint64 delay = operatorShippedDelay;
        if (delay > 0 && block.timestamp < uint256(shippedAt) + delay) {
            revert DeadlineNotPassed();
        }
    }

    function _validateInvoiceItems(
        InvoiceItem[] calldata items,
        uint32 expectedCount,
        uint256 expectedTotal
    ) private pure {
        uint256 len = items.length;
        if (len != expectedCount) revert InvoiceMismatch();

        uint256 sum;
        for (uint256 i; i < len; ) {
            InvoiceItem calldata item = items[i];
            if (item.qty == 0 || bytes(item.name).length == 0) revert InvoiceMismatch();
            sum += item.qty * item.unitPrice;
            unchecked {
                ++i;
            }
        }
        if (sum != expectedTotal) revert InvoiceMismatch();
    }

    function _acceptanceDigest(bytes32 orderId, PackedOrder storage o) private view returns (bytes32) {
        uint256 amount = uint256(o.itemsTotal) + uint256(o.shippingFee) + uint256(o.gasFee);
        return _hashTypedDataV4(keccak256(abi.encode(ACCEPTANCE_TYPEHASH, orderId, o.buyer, o.seller, amount)));
    }

    function _cancel(bytes32 orderId, PackedOrder storage o) private {
        uint256 amount = uint256(o.itemsTotal) + uint256(o.shippingFee) + uint256(o.gasFee);
        o.status = Status.Cancelled;
        token.safeTransfer(o.buyer, amount);
        emit OrderCancelled(orderId, amount, msg.sender);
    }

    function _release(bytes32 orderId, PackedOrder storage o) private {
        uint256 amount = uint256(o.itemsTotal) + uint256(o.shippingFee) + uint256(o.gasFee);
        o.status = Status.Completed;
        token.safeTransfer(o.seller, amount);
        emit Released(orderId, amount, msg.sender);
    }

    function _refund(bytes32 orderId, PackedOrder storage o) private {
        uint256 toBuyer = uint256(o.itemsTotal) + uint256(o.shippingFee);
        uint256 toSeller = o.gasFee;
        o.status = Status.Refunded;
        token.safeTransfer(o.buyer, toBuyer);
        if (toSeller > 0) token.safeTransfer(o.seller, toSeller);
        emit Refunded(orderId, toBuyer, toSeller, msg.sender);
    }

    function _setGasParams(
        uint256 baseGasUnits_,
        uint256 perItemGasUnits_,
        uint256 gasPriceRefWei_,
        uint256 musdtPerEth_
    ) private {
        if (
            baseGasUnits_ == 0 ||
            baseGasUnits_ > MAX_BASE_GAS_UNITS ||
            perItemGasUnits_ > MAX_PER_ITEM_GAS_UNITS ||
            gasPriceRefWei_ == 0 ||
            gasPriceRefWei_ > MAX_GAS_PRICE_REF_WEI ||
            musdtPerEth_ == 0 ||
            musdtPerEth_ > MAX_MUSDT_PER_ETH
        ) revert InvalidInput();

        baseGasUnits = uint64(baseGasUnits_);
        perItemGasUnits = uint64(perItemGasUnits_);
        gasPriceRefWei = uint64(gasPriceRefWei_);
        musdtPerEth = uint64(musdtPerEth_);
        emit GasParamsUpdated(baseGasUnits_, perItemGasUnits_, gasPriceRefWei_, musdtPerEth_);
    }
}
