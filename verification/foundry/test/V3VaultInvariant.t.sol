// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

import "lend/V3Vault.sol";
import "lend/InterestRateModel.sol";
import "lend/transformers/LeverageTransformer.sol";
import "lend/transformers/AutoCompound.sol";

contract InvERC20 is ERC20 {
    uint8 private _dec;
    constructor(string memory n, string memory s, uint8 dec_) ERC20(n, s) { _dec = dec_; }
    function decimals() public view override returns (uint8) { return _dec; }
    function mint(address to, uint256 amt) external { _mint(to, amt); }
}

contract InvNPM {
    address public WETH9;
    address public factory;

    struct Pos {
        address owner;
        address approved;
        address token0;
        address token1;
        uint128 liquidity;
        uint128 owed0;
        uint128 owed1;
    }

    mapping(uint256 => Pos) public pos;

    constructor(address _weth) {
        WETH9 = _weth;
        factory = address(0xFAC7);
    }

    function mintPos(uint256 tokenId, address to, address t0, address t1, uint128 liq) external {
        pos[tokenId] = Pos(to, address(0), t0, t1, liq, 0, 0);
    }

    function ownerOf(uint256 tokenId) external view returns (address) {
        return pos[tokenId].owner;
    }

    function approve(address to, uint256 tokenId) external {
        require(pos[tokenId].owner == msg.sender, "NOT_OWNER");
        pos[tokenId].approved = to;
    }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes calldata data) external {
        Pos storage p = pos[tokenId];
        require(p.owner == from, "NOT_OWNER");
        require(msg.sender == from || p.approved == msg.sender, "NOT_APPROVED");
        p.owner = to;
        p.approved = address(0);
        if (to.code.length > 0) {
            bytes4 ret = IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, data);
            require(ret == IERC721Receiver.onERC721Received.selector, "BAD_RECEIVER");
        }
    }

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address t0,
            address t1,
            uint24 fee,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 fg0,
            uint256 fg1,
            uint128 owed0,
            uint128 owed1
        )
    {
        Pos memory p = pos[tokenId];
        nonce = 0;
        operator = p.approved;
        t0 = p.token0;
        t1 = p.token1;
        fee = 3000;
        tickLower = -60;
        tickUpper = 60;
        liquidity = p.liquidity;
        fg0 = 0;
        fg1 = 0;
        owed0 = p.owed0;
        owed1 = p.owed1;
    }

    function decreaseLiquidity(INonfungiblePositionManager.DecreaseLiquidityParams calldata params)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        Pos storage p = pos[params.tokenId];
        require(msg.sender == p.owner || msg.sender == p.approved, "NOT_AUTH");
        require(params.liquidity <= p.liquidity, "LIQ_UNDERFLOW");
        p.liquidity -= params.liquidity;
        amount0 = params.liquidity;
        amount1 = params.liquidity;
        p.owed0 += uint128(amount0);
        p.owed1 += uint128(amount1);
    }

    function collect(INonfungiblePositionManager.CollectParams calldata params)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        Pos storage p = pos[params.tokenId];
        require(msg.sender == p.owner || msg.sender == p.approved, "NOT_AUTH");
        amount0 = params.amount0Max < p.owed0 ? params.amount0Max : p.owed0;
        amount1 = params.amount1Max < p.owed1 ? params.amount1Max : p.owed1;
        p.owed0 -= uint128(amount0);
        p.owed1 -= uint128(amount1);
        if (amount0 > 0) InvERC20(p.token0).mint(params.recipient, amount0);
        if (amount1 > 0) InvERC20(p.token1).mint(params.recipient, amount1);
    }

    function increaseLiquidity(INonfungiblePositionManager.IncreaseLiquidityParams calldata params)
        external
        returns (uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        Pos storage p = pos[params.tokenId];
        amount0 = params.amount0Desired;
        amount1 = params.amount1Desired;
        require(amount0 >= params.amount0Min && amount1 >= params.amount1Min, "SLIPPAGE");
        if (amount0 > 0) SafeERC20.safeTransferFrom(IERC20(p.token0), msg.sender, address(this), amount0);
        if (amount1 > 0) SafeERC20.safeTransferFrom(IERC20(p.token1), msg.sender, address(this), amount1);
        uint128 addLiq = uint128((amount0 + amount1) > type(uint128).max ? 1 : (amount0 + amount1));
        if (addLiq == 0) addLiq = 1;
        p.liquidity += addLiq;
        liquidity = addLiq;
    }
}

contract InvOracle {
    InvNPM public npm;
    mapping(uint256 => uint256) public fullValues;
    mapping(uint256 => uint256) public feeValues;

    constructor(InvNPM _npm) { npm = _npm; }

    function setValue(uint256 tokenId, uint256 fullVal, uint256 feeVal) external {
        require(feeVal <= fullVal, "FEE_GT_FULL");
        fullValues[tokenId] = fullVal;
        feeValues[tokenId] = feeVal;
    }

    function getValue(uint256 tokenId, address)
        external
        view
        returns (uint256 value, uint256 feeValue, uint256, uint256)
    {
        value = fullValues[tokenId];
        feeValue = feeValues[tokenId];
    }

    function getLiquidityAndFees(uint256 tokenId)
        external
        view
        returns (uint128 liquidity, uint128 fees0, uint128 fees1)
    {
        (,,,,,,, liquidity,,,,) = npm.positions(tokenId);
        uint256 fv = feeValues[tokenId];
        fees0 = uint128(fv / 2);
        fees1 = uint128(fv - fv / 2);
    }
}

/// @notice Realistic AutoRange-style whitelisted transformer: replaces `oldTokenId` with a fresh
///         `newTokenId` (possibly on a different collateral pair) while leaving `oldTokenId` in vault.
contract InvAutoRangeTransformer {
    InvNPM public npm;
    address public vault;

    constructor(InvNPM _npm, address _vault) {
        npm = _npm;
        vault = _vault;
    }

    function replacePosition(uint256 newTokenId) external {
        npm.safeTransferFrom(address(this), vault, newTokenId, "");
    }
}

/// @notice Stateful handler driving realistic multi-actor sequences against unmodified `V3Vault.sol`.
contract V3VaultHandler is Test {
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q96 = 2 ** 96;

    V3Vault public vault;
    InvERC20 public asset;
    InvNPM public npm;
    InvOracle public oracle;
    InvAutoRangeTransformer public transformer;
    LeverageTransformer public levTransformer;

    address[4] public actors;
    address public liquidator = address(0x1100);
    address[3] public colTokens;

    uint256 public nextTokenId = 1;
    uint256[] public allTokenIds;

    // Ghost metrics to verify non-trivial state exploration
    uint256 public callsDeposit;
    uint256 public callsMint;
    uint256 public callsWithdraw;
    uint256 public callsRedeem;
    uint256 public callsCreate;
    uint256 public callsBorrow;
    uint256 public callsRepay;
    uint256 public callsRepayExact;
    uint256 public callsRemove;
    uint256 public callsLiquidate;
    uint256 public callsBadDebtLiquidate;
    uint256 public callsTransformReplace;
    uint256 public callsWithdrawReserves;
    uint256 public callsWarp;
    uint256 public callsPriceMove;
    uint256 public callsDecreaseLiq;
    uint256 public callsLeverageUp;
    uint256 public callsLeverageDown;
    uint256 public callsAdminMutate;
    uint256 public callsBankRun;
    bool public totalLossHaltReached;
    uint256 public unexpectedReverts;
    bytes4 public lastUnexpectedSelector;

    function _selector(bytes memory err) internal pure returns (bytes4 sel) {
        if (err.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(err, 32))
        }
    }

    function _recordIfUnexpected(bytes memory err, bool expected) internal {
        if (!expected) {
            unexpectedReverts++;
            lastUnexpectedSelector = _selector(err);
        }
    }

    constructor(
        V3Vault _vault,
        InvERC20 _asset,
        InvNPM _npm,
        InvOracle _oracle,
        InvAutoRangeTransformer _transformer,
        LeverageTransformer _levTransformer,
        address[3] memory _colTokens
    ) {
        vault = _vault;
        asset = _asset;
        npm = _npm;
        oracle = _oracle;
        transformer = _transformer;
        levTransformer = _levTransformer;
        colTokens = _colTokens;

        actors[0] = address(0xA11CE);
        actors[1] = address(0xB0B);
        actors[2] = address(0xCA401);
        actors[3] = address(0xDA7E);
    }

    function addSeedTokenId(uint256 tid) external {
        allTokenIds.push(tid);
        if (tid >= nextTokenId) nextTokenId = tid + 1;
    }

    function allTokenIdsLength() external view returns (uint256) {
        return allTokenIds.length;
    }

    function _pair(uint8 pairSeed) internal view returns (address t0, address t1) {
        uint8 p = pairSeed % 3;
        if (p == 0) return (colTokens[0], colTokens[1]);
        if (p == 1) return (colTokens[1], colTokens[2]);
        return (colTokens[0], colTokens[2]);
    }

    function handler_deposit(uint8 actorSeed, uint64 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        address actor = actors[actorSeed % 4];
        uint256 maxDep = vault.maxDeposit(actor);
        if (maxDep == 0) return;
        uint256 amt = bound(uint256(amtRaw), 1, maxDep > 1_000_000 ? 1_000_000 : maxDep);

        asset.mint(actor, amt);
        vm.startPrank(actor);
        asset.approve(address(vault), amt);
        // Tolerate expected daily/global limit reverts on day rollover; flag any unexpected revert/panic.
        try vault.deposit(amt, actor) {
            callsDeposit++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.GlobalLendLimit.selector
                    || s == Constants.DailyLendIncreaseLimit.selector
                    || s == Constants.AmountError.selector
            );
        }
        vm.stopPrank();
    }

    function handler_mint(uint8 actorSeed, uint64 shRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        address actor = actors[actorSeed % 4];
        uint256 maxM = vault.maxMint(actor);
        if (maxM == 0) return;
        uint256 sh = bound(uint256(shRaw), 1, maxM > 1_000_000 ? 1_000_000 : maxM);
        uint256 needed = vault.previewMint(sh);
        if (needed == 0) return;

        asset.mint(actor, needed);
        vm.startPrank(actor);
        asset.approve(address(vault), needed);
        try vault.mint(sh, actor) {
            callsMint++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.GlobalLendLimit.selector
                    || s == Constants.DailyLendIncreaseLimit.selector
                    || s == Constants.AmountError.selector
            );
        }
        vm.stopPrank();
    }

    function handler_withdraw(uint8 actorSeed, uint64 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        address actor = actors[actorSeed % 4];
        uint256 maxW = vault.maxWithdraw(actor);
        if (maxW == 0) return;
        uint256 amt = bound(uint256(amtRaw), 1, maxW);

        vm.prank(actor);
        try vault.withdraw(amt, actor, actor) {
            callsWithdraw++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.InsufficientLiquidity.selector || s == Constants.AmountError.selector
            );
        }
    }

    function handler_redeem(uint8 actorSeed, uint64 shRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        address actor = actors[actorSeed % 4];
        uint256 maxR = vault.maxRedeem(actor);
        if (maxR == 0) return;
        uint256 sh = bound(uint256(shRaw), 1, maxR);

        vm.prank(actor);
        try vault.redeem(sh, actor, actor) {
            callsRedeem++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.InsufficientLiquidity.selector || s == Constants.AmountError.selector
            );
        }
    }

    function handler_create(uint8 actorSeed, uint8 pairSeed, uint32 valRaw) external {
        if (allTokenIds.length >= 24) return; // keep O(N) invariant loops fast
        address actor = actors[actorSeed % 4];
        (address t0, address t1) = _pair(pairSeed);
        uint256 tid = nextTokenId++;
        uint256 fullVal = bound(uint256(valRaw), 1_000, 200_000);
        uint256 feeVal = fullVal / 5; // 20% fees, 80% principal

        npm.mintPos(tid, actor, t0, t1, 10_000);
        oracle.setValue(tid, fullVal, feeVal);

        vm.startPrank(actor);
        npm.approve(address(vault), tid);
        vault.create(tid, actor);
        vm.stopPrank();

        allTokenIds.push(tid);
        callsCreate++;
    }

    function handler_borrow(uint8 loanSeed, uint32 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;

        (uint256 curDebt,, uint256 colVal,,) = vault.loanInfo(tid);
        uint256 maxBuf = colVal * vault.BORROW_SAFETY_BUFFER_X32() / Q32;
        if (maxBuf <= curDebt) return;

        uint256 headroom = maxBuf - curDebt;
        uint256 cash = vault.totalAssets();
        if (cash == 0) return;
        uint256 cap = headroom < cash ? headroom : cash;
        uint256 minReq = curDebt == 0 ? vault.minLoanSize() : 1;
        if (cap < minReq) return;

        uint256 amt = bound(uint256(amtRaw), minReq, cap);
        vm.prank(owner);
        try vault.borrow(tid, amt) {
            callsBorrow++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.CollateralFail.selector
                    || s == Constants.CollateralValueLimit.selector
                    || s == Constants.GlobalDebtLimit.selector
                    || s == Constants.DailyDebtIncreaseLimit.selector
                    || s == Constants.InsufficientLiquidity.selector
                    || s == Constants.MinLoanSize.selector
                    || s == Constants.AmountError.selector
            );
        }
    }

    function handler_repay(uint8 loanSeed, uint32 amtRaw, bool isShare) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        uint256 curSh = vault.loans(tid);
        if (curSh == 0) return;

        address payer = vault.ownerOf(tid);
        if (payer == address(0)) return;

        (uint256 curDebt,,,,) = vault.loanInfo(tid);
        uint256 amt = isShare
            ? bound(uint256(amtRaw), 1, curSh)
            : bound(uint256(amtRaw), 1, curDebt + 10);

        asset.mint(payer, curDebt + 100);
        vm.startPrank(payer);
        asset.approve(address(vault), curDebt + 100);
        try vault.repay(tid, amt, isShare) {
            callsRepay++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.NoSharesRepayed.selector
                    || s == Constants.MinLoanSize.selector
                    || s == Constants.AmountError.selector
            );
        }
        vm.stopPrank();
    }

    function handler_repayExactAndClose(uint8 loanSeed) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        if (vault.loans(tid) == 0) return;

        address payer = vault.ownerOf(tid);
        if (payer == address(0)) return;

        (uint256 exactDebt,,,,) = vault.loanInfo(tid);
        asset.mint(payer, exactDebt);
        vm.startPrank(payer);
        asset.approve(address(vault), exactDebt);
        vault.repay(tid, exactDebt, false);
        vm.stopPrank();

        // Live stateful assertion of Lean's `repay_exactDebt_always_closes_loan`!
        assertEq(vault.loans(tid), 0, "exactDebt repay must always close loan to 0 shares");
        callsRepayExact++;
    }

    function handler_remove(uint8 loanSeed) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0) || vault.loans(tid) != 0) return;

        vm.prank(owner);
        vault.remove(tid, owner, "");
        callsRemove++;
    }

    function handler_warpTime(uint24 dtRaw) external {
        uint256 dt = bound(uint256(dtRaw), 1, 14 days);
        vm.warp(block.timestamp + dt);
        callsWarp++;
    }

    function handler_moveOraclePrice(uint8 loanSeed, uint8 pctRaw) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        if (vault.ownerOf(tid) == address(0)) return;

        uint256 oldVal = oracle.fullValues(tid);
        if (oldVal == 0) oldVal = 10_000;
        // Move price between 10% and 140% (induces healthy, partial-liq, AND bad-debt socialization states!)
        uint256 pct = bound(uint256(pctRaw), 10, 140);
        uint256 newVal = oldVal * pct / 100;
        if (newVal < 100) newVal = 100;
        if (newVal > 500_000) newVal = 500_000;
        oracle.setValue(tid, newVal, newVal / 5);
        callsPriceMove++;
    }

    function handler_liquidate(uint8 loanSeed) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        if (vault.loans(tid) == 0) return;

        (uint256 debt,,, uint256 liqCost, uint256 liqVal) = vault.loanInfo(tid);
        if (liqVal == 0) return;

        if (liqCost > 0) {
            asset.mint(liquidator, liqCost);
            vm.prank(liquidator);
            asset.approve(address(vault), liqCost);
        }
        vm.prank(liquidator);
        try vault.liquidate(IVault.LiquidateParams(tid, 0, 0, liquidator, "", block.timestamp + 100)) {
            callsLiquidate++;
            if (liqCost < debt) {
                callsBadDebtLiquidate++;
                if (vault.lastLendExchangeRateX96() == 0) {
                    totalLossHaltReached = true;
                }
            }
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.NotLiquidatable.selector
                    || s == Constants.InsufficientLiquidity.selector
                    || s == Constants.CollateralFail.selector
            );
        }
    }

    function handler_decreaseLiquidityAndCollect(uint8 loanSeed, uint16 liqRaw) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;
        (,,,,,,, uint128 curLiq,,,,) = npm.positions(tid);
        if (curLiq < 10) return;
        uint128 dec = uint128(bound(uint256(liqRaw), 1, curLiq / 4));
        vm.prank(owner);
        try vault.decreaseLiquidityAndCollect(
            IVault.DecreaseLiquidityAndCollectParams({
                tokenId: tid,
                liquidity: dec,
                amount0Min: 0,
                amount1Min: 0,
                feeAmount0: 0,
                feeAmount1: 0,
                deadline: block.timestamp + 100,
                recipient: owner
            })
        ) {
            callsDecreaseLiq++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.CollateralFail.selector
                    || s == Constants.CollateralValueLimit.selector
                    || s == Constants.NoLiquidity.selector
                    || s == Constants.NeedsRepay.selector
            );
        }
    }

    function handler_transformReplace(uint8 loanSeed, uint8 pairSeed) external {
        if (allTokenIds.length == 0 || allTokenIds.length >= 24) return;
        uint256 oldTid = allTokenIds[loanSeed % allTokenIds.length];
        address owner = vault.ownerOf(oldTid);
        if (owner == address(0) || vault.loans(oldTid) == 0) return;

        (address t0, address t1) = _pair(pairSeed);
        uint256 newTid = nextTokenId++;
        uint256 val = oracle.fullValues(oldTid);
        npm.mintPos(newTid, address(transformer), t0, t1, 10_000);
        oracle.setValue(newTid, val, val / 5);

        vm.prank(owner);
        try vault.transform(
            oldTid,
            address(transformer),
            abi.encodeCall(InvAutoRangeTransformer.replacePosition, (newTid))
        ) {
            allTokenIds.push(newTid);
            callsTransformReplace++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.CollateralFail.selector
                    || s == Constants.CollateralValueLimit.selector
                    || s == Constants.TransformFailed.selector
            );
        }
    }

    function handler_withdrawReserves(uint32 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        (,, uint256 bal, uint256 reserves,, uint256 lendRate) = vault.vaultInfo();
        uint256 protected = Math.mulDiv(vault.totalSupply(), lendRate, Q96, Math.Rounding.Up)
            * vault.reserveProtectionFactorX32() / Q32;
        if (reserves <= protected) return;
        uint256 unprot = reserves - protected;
        uint256 avail = bal < unprot ? bal : unprot;
        if (avail == 0) return;
        uint256 amt = bound(uint256(amtRaw), 1, avail);

        try vault.withdrawReserves(amt, address(this)) {
            callsWithdrawReserves++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(err, s == Constants.InsufficientLiquidity.selector);
        }
    }

    /// @notice Stateful action: real `LeverageTransformer.leverageUp()` inside `V3Vault.transform()`.
    function handler_leverageUp(uint8 loanSeed, uint32 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;
        (,, address t0, address t1,,,,,,,,) = npm.positions(tid);
        // Only run when vault.asset is token0 or token1 (no external router swap needed)
        if (t0 != address(asset) && t1 != address(asset)) return;

        (uint256 curDebt,, uint256 colVal,,) = vault.loanInfo(tid);
        if (colVal <= curDebt) return;
        uint256 headroom = colVal - curDebt;
        uint256 cash = vault.totalAssets();
        if (cash == 0) return;
        uint256 cap = headroom < cash ? headroom : cash;
        uint256 minReq = curDebt == 0 ? vault.minLoanSize() : 1;
        if (cap < minReq) return;

        uint256 amt = bound(uint256(amtRaw), minReq, cap);
        LeverageTransformer.LeverageUpParams memory params = LeverageTransformer.LeverageUpParams({
            tokenId: tid,
            borrowAmount: amt,
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: "",
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: "",
            amountAddMin0: 0,
            amountAddMin1: 0,
            recipient: owner,
            deadline: block.timestamp + 100
        });
        vm.prank(owner);
        try vault.transform(tid, address(levTransformer), abi.encodeCall(LeverageTransformer.leverageUp, (params))) {
            callsLeverageUp++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.CollateralFail.selector
                    || s == Constants.CollateralValueLimit.selector
                    || s == Constants.GlobalDebtLimit.selector
                    || s == Constants.DailyDebtIncreaseLimit.selector
                    || s == Constants.InsufficientLiquidity.selector
                    || s == Constants.MinLoanSize.selector
                    || s == Constants.TransformFailed.selector
                    || s == Constants.AmountError.selector
            );
        }
    }

    /// @notice Adversarial action: real `LeverageTransformer.leverageDown()` inside `V3Vault.transform()`
    ///         collecting liquidity directly into `vault.repay()`.
    function handler_leverageDown(uint8 loanSeed, uint16 liqRaw) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[loanSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0) || vault.loans(tid) == 0) return;
        (,, address t0, address t1,,,, uint128 curLiq,,,,) = npm.positions(tid);
        if ((t0 != address(asset) && t1 != address(asset)) || curLiq < 20) return;

        uint128 dec = uint128(bound(uint256(liqRaw), 10, curLiq / 2));
        LeverageTransformer.LeverageDownParams memory params = LeverageTransformer.LeverageDownParams({
            tokenId: tid,
            liquidity: dec,
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            feeAmount0: type(uint128).max,
            feeAmount1: type(uint128).max,
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: "",
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: "",
            recipient: owner,
            deadline: block.timestamp + 100
        });
        vm.prank(owner);
        try vault.transform(tid, address(levTransformer), abi.encodeCall(LeverageTransformer.leverageDown, (params))) {
            callsLeverageDown++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.CollateralFail.selector
                    || s == Constants.CollateralValueLimit.selector
                    || s == Constants.TransformFailed.selector
                    || s == Constants.NoLiquidity.selector
                    || s == Constants.NeedsRepay.selector
                    || s == Constants.NoSharesRepayed.selector
                    || s == Constants.MinLoanSize.selector
                    || s == Constants.AmountError.selector
            );
        }
    }

    /// @notice Adversarial action: mid-flight admin mutations of collateral factors, collateral value caps,
    ///         reserve factor, and minLoanSize interleaved with live user activity!
    function handler_adminMutateConfig(uint8 tokSeed, uint8 cfPctRaw, uint8 capModeRaw, uint8 rfPctRaw) external {
        address tok = colTokens[tokSeed % 3];
        uint32 cfX32 = uint32(Q32 * bound(uint256(cfPctRaw), 40, 88) / 100);
        uint32 capFactor = capModeRaw % 3 == 0
            ? type(uint32).max
            : (capModeRaw % 3 == 1 ? uint32(Q32 / 2) : uint32(Q32 / 4));
        vault.setTokenConfig(tok, cfX32, capFactor);

        // Keep reserveFactor >= 5% (production regime) to verify solvency under realistic RF changes
        uint32 rfX32 = uint32(Q32 * bound(uint256(rfPctRaw), 5, 50) / 100);
        vault.setReserveFactor(rfX32);
        callsAdminMutate++;
    }

    /// @notice Adversarial action: bank-run stress where all lenders race to withdraw maximum available cash,
    ///         driving utilization toward 100%!
    function handler_bankRunWithdraw() external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        bool anyWithdrew;
        for (uint256 i = 0; i < 4; i++) {
            address actor = actors[i];
            uint256 maxW = vault.maxWithdraw(actor);
            if (maxW > 0) {
                vm.prank(actor);
                try vault.withdraw(maxW, actor, actor) {
                    anyWithdrew = true;
                } catch (bytes memory err) {
                    bytes4 s = _selector(err);
                    _recordIfUnexpected(
                        err,
                        s == Constants.InsufficientLiquidity.selector || s == Constants.AmountError.selector
                    );
                }
            }
        }
        if (anyWithdrew) callsBankRun++;
    }
}

contract V3VaultInvariantTest is Test {
    struct FuzzSelector {
        address addr;
        bytes4[] selectors;
    }

    address[] private _targetContracts;
    FuzzSelector[] private _targetSelectors;

    function targetContracts() public view returns (address[] memory) { return _targetContracts; }
    function targetSelectors() public view returns (FuzzSelector[] memory) { return _targetSelectors; }
    function targetContract(address c) internal { _targetContracts.push(c); }
    function targetSelector(FuzzSelector memory s) internal { _targetSelectors.push(s); }
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q64 = 2 ** 64;
    uint256 constant Q96 = 2 ** 96;

    InvERC20 asset;
    InvERC20 tA;
    InvERC20 tB;
    InvERC20 tC;
    InvNPM npm;
    InvOracle oracle;
    InterestRateModel irm;
    V3Vault vault;
    InvAutoRangeTransformer transformer;
    LeverageTransformer levTransformer;
    V3VaultHandler handler;

    function setUp() public {
        vm.warp(1 days);
        asset = new InvERC20("USDC", "USDC", 6);
        tA = asset; // Make tA == vault.asset so real LeverageTransformer works without external swaps!
        tB = new InvERC20("WBTC", "WBTC", 8);
        tC = new InvERC20("DAI", "DAI", 18);

        npm = new InvNPM(address(tA));
        oracle = new InvOracle(npm);
        irm = new InterestRateModel(Q64 * 2 / 100, Q64 * 15 / 100, Q64 * 150 / 100, Q64 * 80 / 100);

        vault = new V3Vault(
            "Revert Lend",
            "rlUSDC",
            address(asset),
            INonfungiblePositionManager(address(npm)),
            irm,
            IV3Oracle(address(oracle)),
            IPermit2(address(0))
        );

        transformer = new InvAutoRangeTransformer(npm, address(vault));
        vault.setTransformer(address(transformer), true);

        levTransformer = new LeverageTransformer(
            INonfungiblePositionManager(address(npm)),
            address(0),
            address(0)
        );
        levTransformer.setVault(address(vault));
        vault.setTransformer(address(levTransformer), true);

        // Production-realistic config: 10% reserveFactor, 1% reserveProtection, 3 collateral tokens
        vault.setReserveFactor(uint32(Q32 / 10));
        vault.setReserveProtectionFactor(uint32(Q32 / 100));
        vault.setTokenConfig(address(tA), uint32(Q32 * 80 / 100), type(uint32).max);
        vault.setTokenConfig(address(tB), uint32(Q32 * 75 / 100), type(uint32).max);
        vault.setTokenConfig(address(tC), uint32(Q32 * 70 / 100), type(uint32).max);
        vault.setLimits(100, 10_000_000, 10_000_000, 2_000_000, 2_000_000);

        // Seed initial protocol liquidity from alice + 2 live collateral positions (on (tA,tB) & (tA,tC))
        // so every sequence immediately hammers leverageUp, leverageDown, liquidate, transform & bankRun!
        address seedLender = address(0xA11CE);
        asset.mint(seedLender, 500_000);
        vm.startPrank(seedLender);
        asset.approve(address(vault), 500_000);
        vault.deposit(500_000, seedLender);
        vm.stopPrank();

        address seedBob = address(0xB0B);
        npm.mintPos(1, seedBob, address(tA), address(tB), 50_000);
        oracle.setValue(1, 100_000, 20_000);
        vm.startPrank(seedBob);
        npm.approve(address(vault), 1);
        vault.create(1, seedBob);
        vault.borrow(1, 40_000);
        vm.stopPrank();

        address seedCarol = address(0xCA401);
        npm.mintPos(2, seedCarol, address(tA), address(tC), 50_000);
        oracle.setValue(2, 100_000, 20_000);
        vm.startPrank(seedCarol);
        npm.approve(address(vault), 2);
        vault.create(2, seedCarol);
        vault.borrow(2, 40_000);
        vm.stopPrank();

        address[3] memory toks = [address(tA), address(tB), address(tC)];
        handler = new V3VaultHandler(vault, asset, npm, oracle, transformer, levTransformer, toks);
        handler.addSeedTokenId(1);
        handler.addSeedTokenId(2);
        // Transfer vault ownership to handler so handler_withdrawReserves & handler_adminMutateConfig can run
        vault.transferOwnership(address(handler));
        vm.prank(address(handler));
        vault.acceptOwnership();

        targetContract(address(handler));
        bytes4[] memory sels = new bytes4[](19);
        sels[0] = handler.handler_deposit.selector;
        sels[1] = handler.handler_mint.selector;
        sels[2] = handler.handler_withdraw.selector;
        sels[3] = handler.handler_redeem.selector;
        sels[4] = handler.handler_create.selector;
        sels[5] = handler.handler_borrow.selector;
        sels[6] = handler.handler_repay.selector;
        sels[7] = handler.handler_repayExactAndClose.selector;
        sels[8] = handler.handler_remove.selector;
        sels[9] = handler.handler_warpTime.selector;
        sels[10] = handler.handler_moveOraclePrice.selector;
        sels[11] = handler.handler_liquidate.selector;
        sels[12] = handler.handler_transformReplace.selector;
        sels[13] = handler.handler_withdrawReserves.selector;
        sels[14] = handler.handler_decreaseLiquidityAndCollect.selector;
        sels[15] = handler.handler_leverageUp.selector;
        sels[16] = handler.handler_leverageDown.selector;
        sels[17] = handler.handler_adminMutateConfig.selector;
        sels[18] = handler.handler_bankRunWithdraw.selector;
        targetSelector(FuzzSelector(address(handler), sels));
    }

    /// @notice INVARIANT 1: Exact vault solvency (`balance + debt_up >= lent_down`, the exact ERC-4626
    ///         redemption liability, and within 1 wei of `lent_up`) holds after EVERY tx.
    function invariant_solvency() public {
        (uint256 debt, uint256 lentDown, uint256 bal,, uint256 debtRate, uint256 lendRate) = vault.vaultInfo();
        uint256 lentUp = Math.mulDiv(vault.totalSupply(), lendRate, Q96, Math.Rounding.Up);
        assertGe(bal + debt, lentDown, "SOLVENCY VIOLATED: balance + debt < lentDown");
        assertGe(bal + debt + 1, lentUp, "SOLVENCY VIOLATED: balance + debt + 1 < lentUp");
        assertGt(debtRate, 0, "debtExchangeRateX96 must stay positive");
    }

    /// @notice INVARIANT 2: Global `debtSharesTotal` equals exact sum of all individual `loans[id].debtShares`.
    function invariant_globalDebtSharesConservation() public {
        uint256 sumShares;
        uint256 n = handler.allTokenIdsLength();
        for (uint256 i = 0; i < n; i++) {
            sumShares += vault.loans(handler.allTokenIds(i));
        }
        assertEq(sumShares, vault.debtSharesTotal(), "global debtSharesTotal drift!");
    }

    /// @notice INVARIANT 3: Every token's `tokenConfigs[T].totalDebtShares` equals exact sum of loans using `T`.
    function invariant_perTokenDebtSharesConservation() public {
        uint256 sumA;
        uint256 sumB;
        uint256 sumC;
        uint256 n = handler.allTokenIdsLength();
        for (uint256 i = 0; i < n; i++) {
            uint256 tid = handler.allTokenIds(i);
            uint256 sh = vault.loans(tid);
            if (sh == 0) continue;
            (,, address t0, address t1,,,,,,,,) = npm.positions(tid);
            if (t0 == address(tA) || t1 == address(tA)) sumA += sh;
            if (t0 == address(tB) || t1 == address(tB)) sumB += sh;
            if (t0 == address(tC) || t1 == address(tC)) sumC += sh;
        }
        (,, uint192 cfgA) = vault.tokenConfigs(address(tA));
        (,, uint192 cfgB) = vault.tokenConfigs(address(tB));
        (,, uint192 cfgC) = vault.tokenConfigs(address(tC));
        assertEq(sumA, uint256(cfgA), "tA totalDebtShares drift!");
        assertEq(sumB, uint256(cfgB), "tB totalDebtShares drift!");
        assertEq(sumC, uint256(cfgC), "tC totalDebtShares drift!");
    }

    /// @notice INVARIANT 4: Enumerable ownership (`ownedTokens`, `loanCount`, `loanAtIndex`, `ownerOf`)
    ///         remains a strict duplicate-free bijection for every actor.
    function invariant_ownershipBijectionAndNoDuplicates() public {
        uint256 totalListed;
        for (uint256 a = 0; a < 4; a++) {
            address u = handler.actors(a);
            uint256 cnt = vault.loanCount(u);
            totalListed += cnt;
            for (uint256 i = 0; i < cnt; i++) {
                uint256 tid = vault.loanAtIndex(u, i);
                assertEq(vault.ownerOf(tid), u, "indexed token ownerOf mismatch");
                for (uint256 j = i + 1; j < cnt; j++) {
                    assertTrue(tid != vault.loanAtIndex(u, j), "duplicate tokenId in ownedTokens!");
                }
            }
        }
        // Count every tokenId owned by any actor via ownerOf; must match totalListed!
        uint256 totalOwned;
        uint256 n = handler.allTokenIdsLength();
        for (uint256 i = 0; i < n; i++) {
            if (vault.ownerOf(handler.allTokenIds(i)) != address(0)) {
                totalOwned++;
            }
        }
        assertEq(totalListed, totalOwned, "ownedTokens count != ownerOf count");
    }

    /// @notice INVARIANT 5: Debt rate never drops below Q96; lend rate stays strictly positive unless
    ///         a 100% bad-debt liquidation wiped out all lent assets (terminal fail-closed halt).
    function invariant_exchangeRatesPositive() public {
        assertGe(vault.lastDebtExchangeRateX96(), Q96, "debt rate dropped below Q96");
        if (vault.lastLendExchangeRateX96() == 0) {
            assertTrue(
                handler.totalLossHaltReached() && handler.callsBadDebtLiquidate() > 0,
                "lend exchange rate hit 0 outside bad-debt socialization"
            );
        }
    }

    /// @notice INVARIANT 6: ERC-20 share supply equals exact sum of actor share balances.
    function invariant_totalSupplyMatchesBalances() public {
        uint256 sumBal;
        for (uint256 a = 0; a < 4; a++) {
            sumBal += vault.balanceOf(handler.actors(a));
        }
        assertEq(sumBal, vault.totalSupply(), "ERC20 totalSupply != sum(balanceOf)");
    }

    /// @notice INVARIANT 7: Every indebted loan's NFT is held by `V3Vault` and has a non-zero `ownerOf`.
    function invariant_indebtedNFTsHeldByVault() public {
        uint256 n = handler.allTokenIdsLength();
        for (uint256 i = 0; i < n; i++) {
            uint256 tid = handler.allTokenIds(i);
            if (vault.loans(tid) > 0) {
                assertEq(npm.ownerOf(tid), address(vault), "indebted NFT not held by vault!");
                assertTrue(vault.ownerOf(tid) != address(0), "indebted NFT has zero ownerOf!");
            }
        }
    }

    /// @notice INVARIANT 8: Real `LeverageTransformer` holds ZERO stranded token dust after every tx.
    function invariant_leverageTransformerZeroDust() public {
        assertEq(asset.balanceOf(address(levTransformer)), 0, "LeverageTransformer stranded asset!");
        assertEq(tB.balanceOf(address(levTransformer)), 0, "LeverageTransformer stranded tB!");
        assertEq(tC.balanceOf(address(levTransformer)), 0, "LeverageTransformer stranded tC!");
    }

    /// @notice INVARIANT 9: No handler ever hit an unexpected revert or Solidity panic.
    function invariant_noUnexpectedReverts() public {
        assertEq(
            handler.unexpectedReverts(),
            0,
            "unexpected revert in handler (inspect lastUnexpectedSelector)"
        );
    }

    /// @notice Logs executed mutation counts at the end of a sequence (visible with `-vv`).
    function afterInvariant() public view {
        console2.log("dep/mint/wdr:", handler.callsDeposit(), handler.callsMint(), handler.callsWithdraw());
        console2.log("red/crt/bor:", handler.callsRedeem(), handler.callsCreate(), handler.callsBorrow());
        console2.log("rep/repEx/rem:", handler.callsRepay(), handler.callsRepayExact(), handler.callsRemove());
        console2.log("liq/badLiq/xform:", handler.callsLiquidate(), handler.callsBadDebtLiquidate(), handler.callsTransformReplace());
        console2.log("levUp/levDn/adm:", handler.callsLeverageUp(), handler.callsLeverageDown(), handler.callsAdminMutate());
        console2.log("bankRun/decLiq/warp:", handler.callsBankRun(), handler.callsDecreaseLiq(), handler.callsWarp());
    }
}

/// @notice Strict mainnet-USDT-style ERC-20: void returns (no bool!) AND reverts on non-zero -> non-zero approve!
contract MockUSDTQuirk {
    uint8 public constant decimals = 6;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;

    function mint(address to, uint256 amt) external {
        balanceOf[to] += amt;
        totalSupply += amt;
    }

    // Mainnet USDT quirk #1: NO bool return value!
    // Mainnet USDT quirk #2: reverts if changing non-zero allowance to non-zero!
    function approve(address spender, uint256 value) external {
        require(value == 0 || allowance[msg.sender][spender] == 0, "USDT_APPROVE_NONZERO");
        allowance[msg.sender][spender] = value;
    }

    function transfer(address to, uint256 value) external {
        require(balanceOf[msg.sender] >= value, "USDT_BAL");
        balanceOf[msg.sender] -= value;
        balanceOf[to] += value;
    }

    function transferFrom(address from, address to, uint256 value) external {
        require(balanceOf[from] >= value, "USDT_BAL");
        require(allowance[from][msg.sender] >= value, "USDT_ALLOW");
        allowance[from][msg.sender] -= value;
        balanceOf[from] -= value;
        balanceOf[to] += value;
    }
}

/// @notice Integration test verifying unmodified `V3Vault`, `LeverageTransformer`, and `AutoCompound`
///         against strict mainnet-USDT quirks (void returns + non-zero->non-zero approve revert).
contract V3VaultUSDTQuirkTest is Test {
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q64 = 2 ** 64;

    function test_v3vault_leverageTransformer_autoCompound_usdtQuirkSafe() public {
        vm.warp(1 days);
        MockUSDTQuirk usdt = new MockUSDTQuirk();
        InvERC20 weth = new InvERC20("WETH", "WETH", 18);
        InvNPM npm = new InvNPM(address(weth));
        InvOracle oracle = new InvOracle(npm);
        InterestRateModel irm = new InterestRateModel(Q64 * 2 / 100, Q64 * 15 / 100, Q64 * 150 / 100, Q64 * 80 / 100);

        V3Vault vault = new V3Vault(
            "Revert Lend USDT",
            "rlUSDT",
            address(usdt),
            INonfungiblePositionManager(address(npm)),
            irm,
            IV3Oracle(address(oracle)),
            IPermit2(address(0))
        );
        LeverageTransformer lev = new LeverageTransformer(
            INonfungiblePositionManager(address(npm)), address(0), address(0)
        );
        lev.setVault(address(vault));
        vault.setTransformer(address(lev), true);
        vault.setTokenConfig(address(usdt), uint32(Q32 * 80 / 100), type(uint32).max);
        vault.setTokenConfig(address(weth), uint32(Q32 * 80 / 100), type(uint32).max);
        vault.setLimits(100, 10_000_000, 10_000_000, 5_000_000, 5_000_000);

        address alice = address(0xA11CE);
        address bob = address(0xB0B);

        // 1. Deposit & withdraw with USDT (void transferFrom/transfer)
        usdt.mint(alice, 1_000_000);
        vm.startPrank(alice);
        usdt.approve(address(vault), 1_000_000);
        vault.deposit(1_000_000, alice);
        vault.withdraw(100_000, alice, alice);
        vm.stopPrank();

        // 2. Create, borrow, LeverageTransformer.leverageUp + leverageDown (tests safeIncreaseAllowance + safeApprove(0)!)
        npm.mintPos(1, bob, address(usdt), address(weth), 50_000);
        oracle.setValue(1, 200_000, 20_000);
        vm.startPrank(bob);
        npm.approve(address(vault), 1);
        vault.create(1, bob);
        vault.borrow(1, 50_000);

        LeverageTransformer.LeverageUpParams memory upP = LeverageTransformer.LeverageUpParams(
            1, 20_000, 0, 0, "", 0, 0, "", 0, 0, bob, block.timestamp + 100
        );
        vault.transform(1, address(lev), abi.encodeCall(LeverageTransformer.leverageUp, (upP)));
        // Run leverageUp a SECOND time to prove allowances were properly reset to 0 for USDT!
        vault.transform(1, address(lev), abi.encodeCall(LeverageTransformer.leverageUp, (upP)));

        LeverageTransformer.LeverageDownParams memory dnP = LeverageTransformer.LeverageDownParams(
            1, 10_000, 0, 0, type(uint128).max, type(uint128).max, 0, 0, "", 0, 0, "", bob, block.timestamp + 100
        );
        vault.transform(1, address(lev), abi.encodeCall(LeverageTransformer.leverageDown, (dnP)));
        vm.stopPrank();

        // 3. AutoCompound._checkApprovals with USDT (tests initial max approve + repeated execute without re-approving!)
        AutoCompound ac = new AutoCompound(
            INonfungiblePositionManager(address(npm)), address(this), address(this), 60, 100
        );
        npm.mintPos(2, address(this), address(usdt), address(weth), 10_000);
        npm.approve(address(ac), 2);
        npm.decreaseLiquidity(INonfungiblePositionManager.DecreaseLiquidityParams(2, 1000, 0, 0, block.timestamp + 100));
        ac.execute(AutoCompound.ExecuteParams(2, true, 0, block.timestamp + 100));
        // Second execute must NOT revert on USDT approve(nonZero -> nonZero)!
        npm.decreaseLiquidity(INonfungiblePositionManager.DecreaseLiquidityParams(2, 1000, 0, 0, block.timestamp + 100));
        ac.execute(AutoCompound.ExecuteParams(2, true, 0, block.timestamp + 100));

        assertGt(ac.positionBalances(0, address(usdt)), 0, "AutoCompound collected USDT fees cleanly across 2 runs");
        assertEq(usdt.balanceOf(address(lev)), 0, "LeverageTransformer holds 0 USDT dust");
    }
}
