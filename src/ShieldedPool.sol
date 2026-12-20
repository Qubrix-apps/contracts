// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IPoseidonT3, IPoseidonT4} from "./interfaces/IPoseidon.sol";
import {MerkleTreeWithHistory} from "./MerkleTreeWithHistory.sol";
import {UniswapV3Adapter} from "./UniswapV3Adapter.sol";
import {ISpendVerifier, IPositionVerifier} from "./interfaces/IVerifiers.sol";
import {INonfungiblePositionManager} from "./interfaces/INonfungiblePositionManager.sol";
import {ISwapRouter} from "./interfaces/ISwapRouter.sol";

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
}

/// Pool shielded + posisi LP Uniswap V3 privat di banyak pool.
/// - Note hanya berisi token dasar (mis. WETH & USDG). Posisi dibuka di pool terdaftar yang berpasangan dengan
///   token dasar; kontrak menukar (zap) token dasar ke dua token pool dan menukar balik hasilnya.
/// - Note (commitment) di Merkle tree, nullifier set, verifikasi Groth16 (spend & position).
/// - Tidak ada mapping alamat -> saldo/posisi; posisi hanya `tokenId -> positionCommitment`.
/// - Siapa pun bisa memanggil (langsung atau via relayer). Relayer hanya menerima `fee` yang terikat
///   di proof lewat actionHash = keccak(chainId, kontrak, aksi, parameter, relayer, fee, deadline) mod p.
/// Admin (owner, disarankan multisig) HANYA bisa: pause deposit / open+increase, dan mengatur cap deposit & TVL.
/// Admin tidak bisa memblokir withdraw, transfer, decrease, collect, atau close, dan tidak bisa mengubah fee.
contract ShieldedPool is MerkleTreeWithHistory, UniswapV3Adapter, ReentrancyGuard, Ownable2Step {
    using SafeERC20 for IERC20;

    struct Proof {
        uint256[2] a;
        uint256[2][2] b;
        uint256[2] c;
    }

    struct SpendArgs {
        Proof proof;
        uint256 root;
        address token;
        uint256[2] nullifiers;
        uint256[2] outCommitments;
    }

    /// extAmount > 0 = deposit dari msg.sender, < 0 = withdraw ke recipient. fee (token yang sama) ke relayer.
    struct ExtData {
        int256 extAmount;
        address recipient;
        address relayer;
        uint256 fee;
        uint256 deadline;
        bytes[2] encryptedOutputs;
    }

    struct PositionProof {
        Proof proof;
        uint256 tokenId;
        uint256 newPositionCommitment;
        uint256 outOwnerHash;
    }

    /// Zap masuk: `in0 + in1 + fee` tokenIn diambil dari satu note. in0 dipakai untuk sisi token0, in1 untuk
    /// token1; bila token sisi itu bukan tokenIn, bagian itu ditukar lewat path0/path1 (minimal swapMin0/1).
    /// Sisa mint: token dasar langsung jadi note; token non-dasar ditukar balik ke tokenIn lewat refundPath.
    struct ZapIn {
        address tokenIn;
        uint256 in0;
        uint256 in1;
        bytes path0;
        bytes path1;
        uint256 swapMin0;
        uint256 swapMin1;
        uint256 amount0Min;
        uint256 amount1Min;
        bytes refundPath0;
        bytes refundPath1;
        /// batas slippage swap balik sisa non-dasar, relatif terhadap kurs swap masuk (bps, maks 1000)
        uint16 refundSlippageBps;
    }

    struct OpenParams {
        uint256 poolId;
        int24 tickLower;
        int24 tickUpper;
        ZapIn zap;
        uint256 positionOwnerHash;
        uint256 refundOwnerHash;
        address relayer;
        uint256 fee;
        uint256 deadline;
        bytes[2] encryptedOutputs;
    }

    struct IncreaseParams {
        ZapIn zap;
        address relayer;
        uint256 fee;
        uint256 deadline;
        bytes[2] encryptedOutputs;
    }

    /// action: DECREASE (liquidity > 0), COLLECT (liquidity = 0), CLOSE (liquidity = seluruh likuiditas).
    /// Hasil token0/token1: bila path0/path1 diisi, ditukar ke tokenOut (minimal swapMin0/1); bila kosong, token
    /// itu (harus token dasar) jadi note apa adanya. Fee relayer dipotong dari hasil dalam feeToken.
    struct ModifyParams {
        uint8 action;
        uint128 liquidity;
        uint256 amount0Min;
        uint256 amount1Min;
        address tokenOut;
        bytes path0;
        bytes path1;
        uint256 swapMin0;
        uint256 swapMin1;
        address feeToken;
        /// darurat: token non-dasar tanpa path dikirim ke alamat ini (bila rute swap mati); 0 = tidak dipakai
        address rawRecipient;
        address relayer;
        uint256 fee;
        uint256 deadline;
    }

    struct PoolInfo {
        address token0;
        address token1;
        uint24 fee;
        bool enabled;
    }

    uint8 public constant ACTION_TRANSACT = 1;
    uint8 public constant ACTION_OPEN = 2;
    uint8 public constant ACTION_INCREASE = 3;
    uint8 public constant ACTION_DECREASE = 4;
    uint8 public constant ACTION_COLLECT = 5;
    uint8 public constant ACTION_CLOSE = 6;
    /// transact dengan ETH native: deposit dibungkus jadi WETH, withdraw dibuka jadi ETH
    uint8 public constant ACTION_TRANSACT_ETH = 7;
    uint256 public constant MAX_FEE_BPS = 2000;
    /// leaf terakhir tree dicadangkan untuk exit (withdraw / decrease / collect / close). Tanpa ini, tree penuh
    /// membuat withdraw ikut gagal karena setiap spend menyisipkan note kembalian.
    uint32 public constant EXIT_RESERVE = 2 ** 16;
    uint16 public constant MAX_REFUND_SLIPPAGE_BPS = 1000;
    uint256 internal constant MAX_AMOUNT = 2 ** 248;

    IPoseidonT4 public immutable poseidonT4;
    ISpendVerifier public immutable spendVerifier;
    IPositionVerifier public immutable positionVerifier;
    address public immutable feeRecipient;
    uint256 public immutable feeBps;

    mapping(address => bool) public supportedToken;
    mapping(uint256 => bool) public nullifierSpent;
    mapping(uint256 => uint256) public positions; // tokenId -> positionCommitment
    mapping(uint256 => uint256) public positionPool; // tokenId -> poolId
    PoolInfo[] internal _pools;

    // ---- pengaman awal (guarded launch)
    bool public depositsPaused;
    bool public openPaused;
    /// maksimum per deposit (0 = tanpa batas)
    mapping(address => uint256) public depositCap;
    /// maksimum saldo token di kontrak setelah deposit (0 = tanpa batas)
    mapping(address => uint256) public tvlCap;

    event NewCommitment(uint256 indexed commitment, uint32 index, bytes encryptedOutput);
    event NewNullifier(uint256 indexed nullifier);
    /// Note yang dibuat kontrak dari hasil aksi (refund / decrease / collect / close). Jumlahnya memang publik di Uniswap.
    event ActionNote(uint256 indexed commitment, address token, uint256 amount, uint256 ownerHash);
    event PositionCommitted(uint256 indexed tokenId, uint256 positionCommitment);
    event PositionClosed(uint256 indexed tokenId);
    event FeeTaken(uint256 indexed tokenId, uint256 gross0, uint256 gross1, uint256 fee0, uint256 fee1);
    event Paused(bool deposits, bool open);
    event WethSet(address weth);
    event PoolAdded(uint256 indexed poolId, address token0, address token1, uint24 fee);
    event PoolEnabled(uint256 indexed poolId, bool enabled);

    /// token yang boleh dipakai sebagai ETH native (harus token0/token1); 0 = nonaktif
    address public weth;
    event CapsSet(address indexed token, uint256 depositCap, uint256 tvlCap);

    error UnsupportedToken();
    error Expired();
    error UnknownRoot();
    error NullifierSpent();
    error InvalidProof();
    error InvalidAmount();
    error InvalidRecipient();
    error InvalidAction();
    error UnknownPosition();
    error DepositsPaused();
    error OpenPaused();
    error CapExceeded();
    error InvalidValue();
    error EthTransferFailed();
    error UnknownPool();
    error TreeReserved();

    constructor(
        IPoseidonT3 _poseidonT3,
        IPoseidonT4 _poseidonT4,
        ISpendVerifier _spendVerifier,
        IPositionVerifier _positionVerifier,
        INonfungiblePositionManager _npm,
        ISwapRouter _router,
        address _baseA,
        address _baseB,
        address _feeRecipient,
        uint256 _feeBps
    ) MerkleTreeWithHistory(_poseidonT3) UniswapV3Adapter(_npm, _router) Ownable(msg.sender) {
        require(_feeBps <= MAX_FEE_BPS && _feeRecipient != address(0), "fee");
        poseidonT4 = _poseidonT4;
        spendVerifier = _spendVerifier;
        positionVerifier = _positionVerifier;
        feeRecipient = _feeRecipient;
        feeBps = _feeBps;
        // token dasar: satu-satunya token yang boleh ada di note
        supportedToken[_baseA] = true;
        supportedToken[_baseB] = true;
    }

    // ------------------------------------------------------------------ transact

    function transact(SpendArgs calldata s, ExtData calldata e) external nonReentrant {
        _checkDeadline(e.deadline);
        if (!supportedToken[s.token]) revert UnsupportedToken();

        if (e.extAmount >= 0) _checkCapacity();
        _spend(s, toPublicAmount(e.extAmount, e.fee), transactHash(s.token, e));

        if (e.extAmount > 0) {
            _checkDeposit(s.token, uint256(e.extAmount));
            IERC20(s.token).safeTransferFrom(msg.sender, address(this), uint256(e.extAmount));
        } else if (e.extAmount < 0) {
            if (e.recipient == address(0)) revert InvalidRecipient();
            IERC20(s.token).safeTransfer(e.recipient, uint256(-e.extAmount));
        }
        _payRelayer(s.token, e.relayer, e.fee);

        _commit(s.outCommitments[0], e.encryptedOutputs[0]);
        _commit(s.outCommitments[1], e.encryptedOutputs[1]);
    }

    /// Sama dengan transact, tetapi sisi publik memakai ETH native: deposit = msg.value dibungkus jadi
    /// WETH, withdraw = WETH dibuka lalu ETH dikirim ke recipient. Fee relayer tetap dalam WETH.
    function transactETH(SpendArgs calldata s, ExtData calldata e) external payable nonReentrant {
        _checkDeadline(e.deadline);
        address w = weth;
        if (w == address(0) || s.token != w) revert UnsupportedToken();
        if (e.extAmount >= 0) _checkCapacity();

        _spend(s, toPublicAmount(e.extAmount, e.fee), transactETHHash(e));
        // CEI: note dicatat sebelum panggilan eksternal (penerima ETH bisa berupa kontrak)
        _commit(s.outCommitments[0], e.encryptedOutputs[0]);
        _commit(s.outCommitments[1], e.encryptedOutputs[1]);

        if (e.extAmount > 0) {
            if (msg.value != uint256(e.extAmount)) revert InvalidValue();
            _checkDeposit(w, msg.value);
            IWETH(w).deposit{value: msg.value}();
        } else {
            if (msg.value != 0) revert InvalidValue();
        }
        _payRelayer(w, e.relayer, e.fee);
        if (e.extAmount < 0) {
            if (e.recipient == address(0)) revert InvalidRecipient();
            uint256 out = uint256(-e.extAmount);
            IWETH(w).withdraw(out);
            (bool ok,) = e.recipient.call{value: out}("");
            if (!ok) revert EthTransferFailed();
        }
    }

    /// hanya WETH yang boleh mengirim ETH ke kontrak (saat unwrap)
    receive() external payable {
        if (msg.sender != weth) revert InvalidValue();
    }

    // ------------------------------------------------------------------ posisi

    function openPosition(SpendArgs calldata s, OpenParams calldata p) external nonReentrant returns (uint256 tokenId) {
        if (openPaused) revert OpenPaused();
        _checkDeadline(p.deadline);
        _checkCapacity();
        PoolKey memory k = _enabledPool(p.poolId);
        _spendZap(s, p.zap, p.fee, openHash(p));

        (uint256 a0, uint256 a1) = _zapIn(k, p.zap);
        uint256 used0;
        uint256 used1;
        (tokenId, used0, used1) =
            _mint(k, p.tickLower, p.tickUpper, a0, a1, p.zap.amount0Min, p.zap.amount1Min, p.deadline);

        uint256 pc = poseidonT3.hash([tokenId, p.positionOwnerHash]);
        positions[tokenId] = pc;
        positionPool[tokenId] = p.poolId;
        emit PositionCommitted(tokenId, pc);

        _payRelayer(p.zap.tokenIn, p.relayer, p.fee);
        _commit(s.outCommitments[0], p.encryptedOutputs[0]);
        _commit(s.outCommitments[1], p.encryptedOutputs[1]);
        _refund(k.token0, a0 - used0, p.zap, p.zap.in0, a0, p.zap.refundPath0, p.refundOwnerHash);
        _refund(k.token1, a1 - used1, p.zap, p.zap.in1, a1, p.zap.refundPath1, p.refundOwnerHash);
    }

    function increasePosition(PositionProof calldata pp, SpendArgs calldata s, IncreaseParams calldata q)
        external
        nonReentrant
    {
        if (openPaused) revert OpenPaused();
        _checkDeadline(q.deadline);
        _checkCapacity();
        uint256 h = increaseHash(pp.tokenId, q);
        _verifyPosition(pp, h);
        PoolKey memory k = _enabledPool(positionPool[pp.tokenId]);
        _spendZap(s, q.zap, q.fee, h);

        // CEI: commitment posisi diganti sebelum panggilan eksternal
        positions[pp.tokenId] = pp.newPositionCommitment;
        emit PositionCommitted(pp.tokenId, pp.newPositionCommitment);

        (uint256 a0, uint256 a1) = _zapIn(k, q.zap);
        (uint256 used0, uint256 used1) =
            _increase(k, pp.tokenId, a0, a1, q.zap.amount0Min, q.zap.amount1Min, q.deadline);

        _payRelayer(q.zap.tokenIn, q.relayer, q.fee);
        _commit(s.outCommitments[0], q.encryptedOutputs[0]);
        _commit(s.outCommitments[1], q.encryptedOutputs[1]);
        _refund(k.token0, a0 - used0, q.zap, q.zap.in0, a0, q.zap.refundPath0, pp.outOwnerHash);
        _refund(k.token1, a1 - used1, q.zap, q.zap.in1, a1, q.zap.refundPath1, pp.outOwnerHash);
    }

    function modifyPosition(PositionProof calldata pp, ModifyParams calldata m) external nonReentrant {
        _checkDeadline(m.deadline);
        if (m.action == ACTION_DECREASE) {
            if (m.liquidity == 0) revert InvalidAction();
        } else if (m.action == ACTION_COLLECT) {
            if (m.liquidity != 0) revert InvalidAction();
        } else if (m.action != ACTION_CLOSE) {
            revert InvalidAction();
        }
        if (m.tokenOut != address(0) && !supportedToken[m.tokenOut]) revert UnsupportedToken();

        _verifyPosition(pp, modifyHash(pp.tokenId, m));
        // pool tetap bisa ditarik walau dinonaktifkan: admin tidak bisa mengunci dana
        PoolKey memory k = _poolKey(positionPool[pp.tokenId]);

        // CEI: state posisi diubah sebelum panggilan eksternal ke NPM
        bool closing = m.action == ACTION_CLOSE;
        if (closing) {
            delete positions[pp.tokenId];
            emit PositionClosed(pp.tokenId);
        } else {
            positions[pp.tokenId] = pp.newPositionCommitment;
            emit PositionCommitted(pp.tokenId, pp.newPositionCommitment);
        }

        (uint256 p0, uint256 p1) = _decrease(pp.tokenId, m.liquidity, m.amount0Min, m.amount1Min, m.deadline);
        (uint256 c0, uint256 c1) = _collect(pp.tokenId);
        (uint256 n0, uint256 n1) = _takePlatformFee(k, pp.tokenId, c0, c1, p0, p1);
        if (closing) _burn(pp.tokenId); // revert bila likuiditas belum nol

        // hasil per sisi: ditukar ke tokenOut, atau tetap (wajib token dasar)
        (address t0, uint256 o0) = _zapOut(k.token0, n0, m.tokenOut, m.path0, m.swapMin0, m.rawRecipient);
        (address t1, uint256 o1) = _zapOut(k.token1, n1, m.tokenOut, m.path1, m.swapMin1, m.rawRecipient);
        if (t0 == t1) {
            o0 += o1;
            o1 = 0;
        }

        // fee relayer dari hasil dalam feeToken
        if (m.fee > 0) {
            if (m.feeToken == t0 && o0 >= m.fee) o0 -= m.fee;
            else if (m.feeToken == t1 && o1 >= m.fee) o1 -= m.fee;
            else revert InvalidAmount();
            _payRelayer(m.feeToken, m.relayer, m.fee);
        }

        _commitOwned(t0, o0, pp.outOwnerHash);
        _commitOwned(t1, o1, pp.outOwnerHash);
    }

    // ------------------------------------------------------------------ admin (terbatas)

    function setPaused(bool deposits, bool open) external onlyOwner {
        depositsPaused = deposits;
        openPaused = open;
        emit Paused(deposits, open);
    }

    /// Sekali saja: setelah aktif, admin tidak bisa mematikan / mengganti jalur ETH native.
    function setWeth(address w) external onlyOwner {
        if (weth != address(0) || !supportedToken[w]) revert UnsupportedToken();
        weth = w;
        emit WethSet(w);
    }

    /// Daftarkan pool Uniswap V3 yang boleh dipakai; minimal satu tokennya token dasar.
    function addPool(address tokenA, address tokenB, uint24 fee) external onlyOwner returns (uint256 poolId) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        if (t0 == address(0) || t0 == t1 || !(supportedToken[t0] || supportedToken[t1])) revert UnsupportedToken();
        poolId = _pools.length;
        _pools.push(PoolInfo(t0, t1, fee, true));
        emit PoolAdded(poolId, t0, t1, fee);
    }

    /// Hanya menghentikan open/increase; decrease/collect/close tetap jalan.
    function setPoolEnabled(uint256 poolId, bool enabled) external onlyOwner {
        if (poolId >= _pools.length) revert UnknownPool();
        _pools[poolId].enabled = enabled;
        emit PoolEnabled(poolId, enabled);
    }

    function poolCount() external view returns (uint256) {
        return _pools.length;
    }

    function pools(uint256 poolId) external view returns (PoolInfo memory) {
        if (poolId >= _pools.length) revert UnknownPool();
        return _pools[poolId];
    }

    function setCaps(address token, uint256 perDeposit, uint256 tvl) external onlyOwner {
        if (!supportedToken[token]) revert UnsupportedToken();
        depositCap[token] = perDeposit;
        tvlCap[token] = tvl;
        emit CapsSet(token, perDeposit, tvl);
    }

    // ------------------------------------------------------------------ hash aksi (dipakai klien)

    function transactHash(address token, ExtData calldata e) public view returns (uint256) {
        return _toField(
            abi.encode(
                block.chainid,
                address(this),
                ACTION_TRANSACT,
                token,
                e.extAmount,
                e.recipient,
                e.relayer,
                e.fee,
                e.deadline,
                keccak256(abi.encode(e.encryptedOutputs))
            )
        );
    }

    function transactETHHash(ExtData calldata e) public view returns (uint256) {
        return _toField(
            abi.encode(
                block.chainid,
                address(this),
                ACTION_TRANSACT_ETH,
                weth,
                e.extAmount,
                e.recipient,
                e.relayer,
                e.fee,
                e.deadline,
                keccak256(abi.encode(e.encryptedOutputs))
            )
        );
    }

    function openHash(OpenParams calldata p) public view returns (uint256) {
        return _toField(abi.encode(block.chainid, address(this), ACTION_OPEN, p));
    }

    function increaseHash(uint256 tokenId, IncreaseParams calldata q) public view returns (uint256) {
        return _toField(abi.encode(block.chainid, address(this), ACTION_INCREASE, tokenId, q));
    }

    function modifyHash(uint256 tokenId, ModifyParams calldata m) public view returns (uint256) {
        return _toField(abi.encode(block.chainid, address(this), m.action, tokenId, m));
    }

    /// publicAmount di field: extAmount - fee, negatif dikodekan p - x.
    function toPublicAmount(int256 extAmount, uint256 fee) public pure returns (uint256) {
        if (fee >= MAX_AMOUNT || extAmount >= int256(MAX_AMOUNT) || extAmount <= -int256(MAX_AMOUNT)) {
            revert InvalidAmount();
        }
        int256 p = extAmount - int256(fee);
        return p >= 0 ? uint256(p) : FIELD_SIZE - uint256(-p);
    }

    /// commitment note = Poseidon(token, amount, ownerHash) — sama dengan circuit.
    function noteCommitment(address token, uint256 amount, uint256 ownerHash) public view returns (uint256) {
        return poseidonT4.hash([uint256(uint160(token)), amount, ownerHash]);
    }

    // ------------------------------------------------------------------ internal

    function _toField(bytes memory data) private pure returns (uint256) {
        return uint256(keccak256(data)) % FIELD_SIZE;
    }

    function _checkDeposit(address token, uint256 amount) private view {
        if (depositsPaused) revert DepositsPaused();
        uint256 cap = depositCap[token];
        if (cap != 0 && amount > cap) revert CapExceeded();
        uint256 tvl = tvlCap[token];
        if (tvl != 0 && IERC20(token).balanceOf(address(this)) + amount > tvl) revert CapExceeded();
    }

    function _checkDeadline(uint256 deadline) private view {
        if (block.timestamp > deadline) revert Expired();
    }

    function _spend(SpendArgs calldata s, uint256 publicAmount, uint256 actionHash) internal {
        if (!isKnownRoot(s.root)) revert UnknownRoot();
        if (s.nullifiers[0] == s.nullifiers[1]) revert NullifierSpent();
        for (uint256 i = 0; i < 2; i++) {
            if (nullifierSpent[s.nullifiers[i]]) revert NullifierSpent();
        }
        uint256[8] memory pub = [
            s.root,
            publicAmount,
            uint256(uint160(s.token)),
            actionHash,
            s.nullifiers[0],
            s.nullifiers[1],
            s.outCommitments[0],
            s.outCommitments[1]
        ];
        if (!spendVerifier.verifyProof(s.proof.a, s.proof.b, s.proof.c, pub)) revert InvalidProof();
        for (uint256 i = 0; i < 2; i++) {
            nullifierSpent[s.nullifiers[i]] = true;
            emit NewNullifier(s.nullifiers[i]);
        }
    }

    function _verifyPosition(PositionProof calldata pp, uint256 actionHash) internal view {
        uint256 cur = positions[pp.tokenId];
        if (cur == 0) revert UnknownPosition();
        // commitment baru harus berbeda agar proof yang sama tidak bisa diputar ulang
        if (pp.newPositionCommitment == cur) revert InvalidProof();
        uint256[5] memory pub = [pp.tokenId, cur, pp.newPositionCommitment, pp.outOwnerHash, actionHash];
        if (!positionVerifier.verifyProof(pp.proof.a, pp.proof.b, pp.proof.c, pub)) revert InvalidProof();
    }

    /// Platform fee hanya dari fee trading (collected - principal), bukan dari modal.
    function _takePlatformFee(PoolKey memory k, uint256 tokenId, uint256 c0, uint256 c1, uint256 p0, uint256 p1)
        internal
        returns (uint256 net0, uint256 net1)
    {
        uint256 g0 = c0 - p0;
        uint256 g1 = c1 - p1;
        uint256 f0 = g0 * feeBps / 10_000;
        uint256 f1 = g1 * feeBps / 10_000;
        if (f0 > 0) IERC20(k.token0).safeTransfer(feeRecipient, f0);
        if (f1 > 0) IERC20(k.token1).safeTransfer(feeRecipient, f1);
        if (g0 > 0 || g1 > 0) emit FeeTaken(tokenId, g0, g1, f0, f1);
        return (c0 - f0, c1 - f1);
    }

    function _payRelayer(address token, address relayer, uint256 fee) private {
        if (fee == 0) return;
        if (relayer == address(0)) revert InvalidRecipient();
        IERC20(token).safeTransfer(relayer, fee);
    }

    function _commit(uint256 commitment, bytes memory encryptedOutput) internal {
        uint32 index = _insert(commitment);
        emit NewCommitment(commitment, index, encryptedOutput);
    }

    function _poolKey(uint256 poolId) private view returns (PoolKey memory) {
        if (poolId >= _pools.length) revert UnknownPool();
        PoolInfo storage i = _pools[poolId];
        return PoolKey(i.token0, i.token1, i.fee);
    }

    function _enabledPool(uint256 poolId) private view returns (PoolKey memory) {
        if (poolId >= _pools.length || !_pools[poolId].enabled) revert UnknownPool();
        return _poolKey(poolId);
    }

    /// satu spend dari note tokenIn untuk in0 + in1 (+ fee relayer)
    function _spendZap(SpendArgs calldata s, ZapIn calldata z, uint256 fee, uint256 h) private {
        if (s.token != z.tokenIn || !supportedToken[z.tokenIn]) revert UnsupportedToken();
        // cast ke int256 membungkus diam-diam untuk nilai >= 2^255: batasi dulu
        if (z.in0 + z.in1 >= MAX_AMOUNT || z.refundSlippageBps > MAX_REFUND_SLIPPAGE_BPS) revert InvalidAmount();
        _spend(s, toPublicAmount(-int256(z.in0 + z.in1), fee), h);
    }

    /// tokenIn -> jumlah token0 / token1 untuk mint
    function _zapIn(PoolKey memory k, ZapIn calldata z) private returns (uint256 a0, uint256 a1) {
        a0 = k.token0 == z.tokenIn ? z.in0 : _swap(z.path0, z.tokenIn, k.token0, z.in0, z.swapMin0);
        a1 = k.token1 == z.tokenIn ? z.in1 : _swap(z.path1, z.tokenIn, k.token1, z.in1, z.swapMin1);
    }

    /// sisa mint: token dasar jadi note; selain itu ditukar balik ke tokenIn dengan batas dari kurs swap masuk
    /// (sisa × in / acquired × (1 − refundSlippageBps)), jadi swap balik tidak bisa di-sandwich habis-habisan.
    function _refund(
        address token,
        uint256 amount,
        ZapIn calldata z,
        uint256 sideIn,
        uint256 sideAcquired,
        bytes calldata path,
        uint256 ownerHash
    ) private {
        if (amount == 0) return;
        if (supportedToken[token]) return _commitOwned(token, amount, ownerHash);
        uint256 minBack = sideAcquired == 0 ? 0 : Math.mulDiv(amount, sideIn * (10_000 - z.refundSlippageBps), sideAcquired * 10_000);
        _commitOwned(z.tokenIn, _swap(path, token, z.tokenIn, amount, minBack), ownerHash);
    }

    function _zapOut(address token, uint256 amount, address tokenOut, bytes calldata path, uint256 minOut, address rawRecipient)
        private
        returns (address, uint256)
    {
        if (path.length > 0) return (tokenOut, _swap(path, token, tokenOut, amount, minOut));
        if (supportedToken[token]) return (token, amount);
        // jalur darurat: rute swap mati -> token non-dasar dikirim ke alamat yang terikat di proof
        if (rawRecipient == address(0)) revert UnsupportedToken();
        if (amount > 0) IERC20(token).safeTransfer(rawRecipient, amount);
        return (token, 0);
    }

    /// deposit / open / increase / transfer tidak boleh memakai leaf cadangan exit (lihat EXIT_RESERVE)
    function _checkCapacity() private view {
        if (nextIndex + 4 > uint32(2) ** LEVELS - EXIT_RESERVE) revert TreeReserved();
    }

    function _commitOwned(address token, uint256 amount, uint256 ownerHash) private {
        if (amount == 0) return;
        uint256 cm = noteCommitment(token, amount, ownerHash);
        _commit(cm, "");
        emit ActionNote(cm, token, amount, ownerHash);
    }
}
