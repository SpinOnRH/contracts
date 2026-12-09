// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

interface IThinPoolsV4 {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct ModifyLiquidityParams {
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        bytes32 salt;
    }

    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
}

interface IThinPoolsV3 {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function createAndInitializePoolIfNecessary(address token0, address token1, uint24 fee, uint160 sqrtPriceX96)
        external
        payable
        returns (address pool);
    function mint(MintParams calldata params) external payable returns (uint256, uint128, uint256, uint256);
}

interface IThinPoolsUp {
    struct MintParams {
        address token0;
        address token1;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
        uint160 sqrtPriceX96;
    }

    function mint(MintParams calldata params) external payable returns (uint256, uint128, uint256, uint256);
}

interface IThinPoolsWeth {
    function deposit() external payable;
}

/// A plain token for a pool with little in it.
contract ThinPoolsToken {
    uint8 public constant decimals = 18;
    uint256 public constant totalSupply = 1_000_000 ether;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor() {
        balanceOf[msg.sender] = totalSupply;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/**
 * Pools with little in them, made on a fork of Robinhood Chain: a buy of 0.1 ETH through one of
 * them fills for about 0.02 ETH, and the pool takes no more. Each is a new pool (a pool key or a
 * token that no pool has), so no live pool changes.
 */
abstract contract ThinPools is Test {
    IThinPoolsV4 constant THIN_V4 = IThinPoolsV4(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    IThinPoolsV3 constant THIN_V3 = IThinPoolsV3(0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3);
    IThinPoolsUp constant THIN_UP = IThinPoolsUp(0x07F44c47743A2f36414A82b9F558ECFCf0EEdCEf);
    address constant THIN_WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant THIN_USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;

    /// The V4 pools' key: a fee no live pool of these pairs has, and no hook.
    uint24 constant THIN_V4_FEE = 1234;
    int24 constant THIN_V4_SPACING = 60;
    uint24 constant THIN_V3_FEE = 3000;

    /// 3,000 USDG (6 decimals) for 1 ETH or 1 token (18 decimals): sqrt(3,000e6 / 1e18) * 2^96, and the range around it.
    uint160 constant THIN_USDG_PRICE = 4339505179874779489431521;
    int24 constant THIN_USDG_LOW = -196_800;
    int24 constant THIN_USDG_HIGH = -195_600;
    uint160 constant THIN_PRICE_ONE = 2 ** 96;

    /// Native ETH / USDG on V4, with about 0.02 ETH of USDG to buy.
    function _thinV4EthUsdg() internal {
        deal(THIN_USDG, address(this), 1_000e6);
        _thinV4(THIN_USDG, THIN_USDG_PRICE, THIN_USDG_LOW, THIN_USDG_HIGH, 4e13);
    }

    /// Native ETH / a new token on V4 at a price of 1, with about 0.02 ETH of the token to buy.
    function _thinV4EthToken() internal returns (address token) {
        token = address(new ThinPoolsToken());
        _thinV4(token, THIN_PRICE_ONE, -600, 600, 0.68 ether);
    }

    function _thinV4(address token, uint160 price, int24 low, int24 high, uint128 liquidity) private {
        vm.deal(address(this), address(this).balance + 1 ether);
        IThinPoolsV4.PoolKey memory key = IThinPoolsV4.PoolKey(address(0), token, THIN_V4_FEE, THIN_V4_SPACING, address(0));
        THIN_V4.initialize(key, price);
        THIN_V4.unlock(abi.encode(key, low, high, liquidity));
    }

    /// The V4 pool manager's call back: adds the liquidity and pays what it owes.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(THIN_V4), "not the pool manager");
        (IThinPoolsV4.PoolKey memory key, int24 low, int24 high, uint128 liquidity) =
            abi.decode(data, (IThinPoolsV4.PoolKey, int24, int24, uint128));
        (int256 delta,) = THIN_V4.modifyLiquidity(
            key, IThinPoolsV4.ModifyLiquidityParams(low, high, int256(uint256(liquidity)), bytes32(0)), ""
        );
        _thinSettle(key.currency0, int128(delta >> 128));
        _thinSettle(key.currency1, int128(delta));
        return "";
    }

    function _thinSettle(address currency, int128 amount) private {
        if (amount >= 0) return;
        uint256 owed = uint256(uint128(-amount));
        if (currency == address(0)) {
            THIN_V4.settle{value: owed}();
            return;
        }
        THIN_V4.sync(currency);
        _thinCall(currency, abi.encodeWithSignature("transfer(address,uint256)", address(THIN_V4), owed));
        THIN_V4.settle();
    }

    /// Wrapped ETH / a new token on V3 at a price of 1, with about 0.02 of each in a narrow range; and that
    /// token / USDG on V3 over the full range, at 3,000 USDG a token. A path through both ends in USDG.
    function _thinV3ViaToUsdg() internal returns (address via) {
        via = address(new ThinPoolsToken());
        vm.deal(address(this), address(this).balance + 1 ether);
        IThinPoolsWeth(THIN_WETH).deposit{value: 1 ether}();
        deal(THIN_USDG, address(this), 100_000e6);
        _thinCall(via, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));
        _thinCall(THIN_WETH, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));
        _thinCall(THIN_USDG, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));

        (address a0, address a1) = via < THIN_WETH ? (via, THIN_WETH) : (THIN_WETH, via);
        THIN_V3.createAndInitializePoolIfNecessary(a0, a1, THIN_V3_FEE, THIN_PRICE_ONE);
        THIN_V3.mint(IThinPoolsV3.MintParams(a0, a1, THIN_V3_FEE, -600, 600, 0.02 ether, 0.02 ether, 0, 0, address(this), block.timestamp));

        bool viaFirst = via < THIN_USDG;
        uint160 price = viaFirst ? THIN_USDG_PRICE : uint160((uint256(1) << 192) / THIN_USDG_PRICE);
        (address b0, address b1, uint256 amount0, uint256 amount1) =
            viaFirst ? (via, THIN_USDG, uint256(10 ether), uint256(30_000e6)) : (THIN_USDG, via, uint256(30_000e6), uint256(10 ether));
        THIN_V3.createAndInitializePoolIfNecessary(b0, b1, THIN_V3_FEE, price);
        THIN_V3.mint(IThinPoolsV3.MintParams(b0, b1, THIN_V3_FEE, -887_220, 887_220, amount0, amount1, 0, 0, address(this), block.timestamp));
    }

    /// The range around 3,000 USDG a token, and what goes in it, for a pool of `token` (18 decimals) and USDG.
    function _thinUsdgRange(address token)
        private
        pure
        returns (address t0, address t1, uint160 price, int24 low, int24 high, uint256 amount0, uint256 amount1)
    {
        return token < THIN_USDG
            ? (token, THIN_USDG, THIN_USDG_PRICE, THIN_USDG_LOW, THIN_USDG_HIGH, uint256(0.02 ether), uint256(60e6))
            : (
                THIN_USDG,
                token,
                uint160((uint256(1) << 192) / THIN_USDG_PRICE),
                -THIN_USDG_HIGH,
                -THIN_USDG_LOW,
                uint256(60e6),
                uint256(0.02 ether)
            );
    }

    /// A new token / USDG on V3 at 3,000 USDG a token, with about 60 USDG of the token to buy in a narrow
    /// range. A buy through the live wrapped ETH / USDG pool and then this one brings more USDG than it takes.
    function _thinV3UsdgToken() internal returns (address token) {
        token = address(new ThinPoolsToken());
        deal(THIN_USDG, address(this), 1_000e6);
        _thinCall(token, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));
        _thinCall(THIN_USDG, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));
        (address t0, address t1, uint160 price, int24 low, int24 high, uint256 amount0, uint256 amount1) = _thinUsdgRange(token);
        THIN_V3.createAndInitializePoolIfNecessary(t0, t1, THIN_V3_FEE, price);
        THIN_V3.mint(IThinPoolsV3.MintParams(t0, t1, THIN_V3_FEE, low, high, amount0, amount1, 0, 0, address(this), block.timestamp));
    }

    /// The same on UP's concentrated pools (tick spacing 200).
    function _thinUpUsdgToken() internal returns (address token) {
        token = address(new ThinPoolsToken());
        deal(THIN_USDG, address(this), 1_000e6);
        _thinCall(token, abi.encodeWithSignature("approve(address,uint256)", address(THIN_UP), type(uint256).max));
        _thinCall(THIN_USDG, abi.encodeWithSignature("approve(address,uint256)", address(THIN_UP), type(uint256).max));
        (address t0, address t1, uint160 price, int24 low, int24 high, uint256 amount0, uint256 amount1) = _thinUsdgRange(token);
        THIN_UP.mint(IThinPoolsUp.MintParams(t0, t1, 200, low, high, amount0, amount1, 0, 0, address(this), block.timestamp, price));
    }

    /// Wrapped ETH / a new token on V3 at a price of 1 over the full range, with 0.9 of each; and that token /
    /// USDG on V3 with about 0.02 of the token's worth of USDG to buy in a narrow range. A buy of 0.1 ETH
    /// through both: the first pool takes all of it, and the second takes about a quarter of what came.
    function _thinV3ViaThenThinUsdg() internal returns (address via) {
        via = address(new ThinPoolsToken());
        vm.deal(address(this), address(this).balance + 1 ether);
        IThinPoolsWeth(THIN_WETH).deposit{value: 1 ether}();
        deal(THIN_USDG, address(this), 1_000e6);
        _thinCall(via, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));
        _thinCall(THIN_WETH, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));
        _thinCall(THIN_USDG, abi.encodeWithSignature("approve(address,uint256)", address(THIN_V3), type(uint256).max));

        (address a0, address a1) = via < THIN_WETH ? (via, THIN_WETH) : (THIN_WETH, via);
        THIN_V3.createAndInitializePoolIfNecessary(a0, a1, THIN_V3_FEE, THIN_PRICE_ONE);
        THIN_V3.mint(
            IThinPoolsV3.MintParams(a0, a1, THIN_V3_FEE, -887_220, 887_220, 0.9 ether, 0.9 ether, 0, 0, address(this), block.timestamp)
        );

        (address t0, address t1, uint160 price, int24 low, int24 high, uint256 amount0, uint256 amount1) = _thinUsdgRange(via);
        THIN_V3.createAndInitializePoolIfNecessary(t0, t1, THIN_V3_FEE, price);
        THIN_V3.mint(IThinPoolsV3.MintParams(t0, t1, THIN_V3_FEE, low, high, amount0, amount1, 0, 0, address(this), block.timestamp));
    }

    /// Wrapped ETH / a new token on UP's concentrated pools at a price of 1, with about 0.02 of each in a narrow range.
    function _thinUpWethToken(int24 tickSpacing) internal returns (address token) {
        token = address(new ThinPoolsToken());
        vm.deal(address(this), address(this).balance + 1 ether);
        IThinPoolsWeth(THIN_WETH).deposit{value: 1 ether}();
        _thinCall(token, abi.encodeWithSignature("approve(address,uint256)", address(THIN_UP), type(uint256).max));
        _thinCall(THIN_WETH, abi.encodeWithSignature("approve(address,uint256)", address(THIN_UP), type(uint256).max));
        (address t0, address t1) = token < THIN_WETH ? (token, THIN_WETH) : (THIN_WETH, token);
        THIN_UP.mint(
            IThinPoolsUp.MintParams(
                t0, t1, tickSpacing, -600, 600, 0.02 ether, 0.02 ether, 0, 0, address(this), block.timestamp, THIN_PRICE_ONE
            )
        );
    }

    function _thinCall(address target, bytes memory data) private {
        (bool ok,) = target.call(data);
        require(ok, "a thin pool's token call failed");
    }
}
