// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

import "lend/V3Vault.sol";
import "lend/InterestRateModel.sol";

contract MockERC20 is ERC20 {
    uint8 private _dec;
    constructor(uint8 dec_) ERC20("Mock", "MCK") { _dec = dec_; }
    function decimals() public view override returns (uint8) { return _dec; }
    function mint(address to, uint256 amt) external { _mint(to, amt); }
    function burnAll(address from) external { _burn(from, balanceOf(from)); }
}

contract MockNPM {
    mapping(uint256 => address) public owners;
    mapping(uint256 => address) public approved;
    mapping(uint256 => address) public tok0;
    mapping(uint256 => address) public tok1;

    function factory() external pure returns (address) { return address(0); }

    function mintPos(uint256 tokenId, address to, address t0, address t1) external {
        owners[tokenId] = to;
        tok0[tokenId] = t0;
        tok1[tokenId] = t1;
    }

    function ownerOf(uint256 tokenId) external view returns (address) { return owners[tokenId]; }

    function approve(address to, uint256 tokenId) external {
        require(owners[tokenId] == msg.sender, "NOT_OWNER");
        approved[tokenId] = to;
    }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes calldata data) external {
        require(owners[tokenId] == from, "NOT_OWNER");
        require(msg.sender == from || approved[tokenId] == msg.sender, "NOT_APPROVED");
        owners[tokenId] = to;
        approved[tokenId] = address(0);
        if (to.code.length > 0) {
            bytes4 ret = IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, data);
            require(ret == IERC721Receiver.onERC721Received.selector, "BAD_RECEIVER");
        }
    }

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96,
            address,
            address t0,
            address t1,
            uint24 fee,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256,
            uint256,
            uint128,
            uint128
        )
    {
        t0 = tok0[tokenId];
        t1 = tok1[tokenId];
        fee = 3000;
        tickLower = -60;
        tickUpper = 60;
        liquidity = 1000;
    }
}

contract MockV3Oracle {
    uint256 public value = 10_000;
    function setValue(uint256 v) external { value = v; }
    function getValue(uint256, address) external view returns (uint256, uint256, uint256, uint256) {
        return (value, 0, 0, 0);
    }
}

/// @notice Minimal whitelisted transformer that borrows inside transform() mode.
contract MockBorrowTransformer {
    V3Vault public vault;
    constructor(V3Vault _vault) { vault = _vault; }
    function borrowInTransform(uint256 tokenId, uint256 assets) external {
        vault.borrow(tokenId, assets);
    }
}

/// @notice Minimal whitelisted transformer that replaces oldTokenId with newTokenId and
///         transfers oldTokenId back out to `recipient` using the approval granted by V3Vault.transform().
contract MockReplaceTransformer {
    MockNPM public npm;
    address public vault;

    constructor(MockNPM _npm, address _vault) {
        npm = _npm;
        vault = _vault;
    }

    function replaceAndReturnOld(uint256 oldTokenId, uint256 newTokenId, address recipient) external {
        // Send newTokenId into vault (triggers onERC721Received replacement branch)
        npm.safeTransferFrom(address(this), vault, newTokenId, "");
        // Move oldTokenId out of vault to recipient (authorized via transform()'s approve(transformer, oldTokenId))
        npm.safeTransferFrom(vault, recipient, oldTokenId, "");
    }
}

/// @notice Thin harness exposing V3Vault internal pure/view/accounting functions
///         without modifying src/V3Vault.sol.
contract V3VaultHarness is V3Vault {
    MockV3Oracle public mockOracle;

    constructor(
        address _asset,
        INonfungiblePositionManager _npm,
        IInterestRateModel _irm,
        MockV3Oracle _oracle
    )
        V3Vault(
            "Revert Lend Mock",
            "rlMCK",
            _asset,
            _npm,
            _irm,
            IV3Oracle(address(_oracle)),
            IPermit2(address(0))
        )
    {
        mockOracle = _oracle;
    }

    function exposed_calculateLiquidation(uint256 debt, uint256 fullValue, uint256 collateralValue)
        external
        pure
        returns (uint256 liquidationValue, uint256 liquidatorCost, uint256 reserveCost)
    {
        return _calculateLiquidation(debt, fullValue, collateralValue);
    }

    function exposed_convertToShares(uint256 amount, uint256 rateX96, bool up)
        external
        pure
        returns (uint256)
    {
        return _convertToShares(amount, rateX96, up ? Math.Rounding.Up : Math.Rounding.Down);
    }

    function exposed_convertToAssets(uint256 shares, uint256 rateX96, bool up)
        external
        pure
        returns (uint256)
    {
        return _convertToAssets(shares, rateX96, up ? Math.Rounding.Up : Math.Rounding.Down);
    }

    function exposed_calculateGlobalInterest()
        external
        view
        returns (uint256 newDebtRateX96, uint256 newLendRateX96)
    {
        return _calculateGlobalInterest();
    }

    function exposed_handleReserveLiquidation(
        uint256 reserveCost,
        uint256 debtRateX96,
        uint256 lendRateX96
    ) external returns (uint256 missing, uint256 updatedLendRateX96) {
        missing = _handleReserveLiquidation(reserveCost, debtRateX96, lendRateX96);
        updatedLendRateX96 = lastLendExchangeRateX96;
    }

    function setAccountingState(
        uint256 _debtSharesTotal,
        uint256 _totalSupply,
        uint256 _lastDebtRateX96,
        uint256 _lastLendRateX96,
        uint64 _lastUpdate,
        uint32 _reserveFactorX32
    ) external {
        debtSharesTotal = _debtSharesTotal;
        uint256 curSupply = totalSupply();
        if (curSupply > 0) _burn(address(this), curSupply);
        if (_totalSupply > 0) _mint(address(this), _totalSupply);
        lastDebtExchangeRateX96 = _lastDebtRateX96;
        lastLendExchangeRateX96 = _lastLendRateX96;
        lastExchangeRateUpdate = _lastUpdate;
        reserveFactorX32 = _reserveFactorX32;
    }
}

contract V3VaultLeanDiffTest is Test {
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q64 = 2 ** 64;
    uint256 constant Q96 = 2 ** 96;
    uint256 constant YEAR_SECS = 31557600;

    string constant LEAN_CLI = "../.lake/build/bin/v3vault-cli";

    MockERC20 asset;
    MockNPM npm;
    InterestRateModel irm;
    MockV3Oracle mockOracle;
    V3VaultHarness vault;

    uint256 baseYr = Q64 * 2 / 100;       // 2%
    uint256 multYr = Q64 * 15 / 100;      // 15%
    uint256 jumpYr = Q64 * 150 / 100;     // 150%
    uint256 kink = Q64 * 80 / 100;        // 80%

    function setUp() public {
        asset = new MockERC20(6);
        npm = new MockNPM();
        irm = new InterestRateModel(baseYr, multYr, jumpYr, kink);
        mockOracle = new MockV3Oracle();
        vault = new V3VaultHarness(address(asset), INonfungiblePositionManager(address(npm)), irm, mockOracle);
    }

    /// @notice Differential fuzz: Solidity `_calculateLiquidation` vs Lean 4 `calculateLiquidation`
    ///         on arbitrary unhealthy loans (and verifies zero reverts!).
    function testFuzz_diff_calculateLiquidation(uint96 debtRaw, uint96 fullValueRaw, uint32 cfRaw) public {
        uint256 debt = bound(uint256(debtRaw), 1, 1e24);
        uint256 cfX32 = bound(uint256(cfRaw), 0, vault.MAX_COLLATERAL_FACTOR_X32());
        // Bound fullValue so that collateralValue = floor(fullValue * cf / Q32) < debt
        uint256 maxUnhealthyFV = cfX32 == 0 ? 1e24 : Math.mulDiv(debt, Q32, cfX32);
        uint256 fullValue = bound(uint256(fullValueRaw), 0, maxUnhealthyFV);
        uint256 collateralValue = Math.mulDiv(fullValue, cfX32, Q32);
        vm.assume(collateralValue < debt);

        (uint256 solVal, uint256 solCost, uint256 solRes) =
            vault.exposed_calculateLiquidation(debt, fullValue, collateralValue);

        string[] memory cmd = new string[](5);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-liq";
        cmd[2] = vm.toString(debt);
        cmd[3] = vm.toString(fullValue);
        cmd[4] = vm.toString(collateralValue);
        (uint256 leanVal, uint256 leanCost, uint256 leanRes) =
            abi.decode(vm.ffi(cmd), (uint256, uint256, uint256));

        assertEq(solVal, leanVal, "liquidationValue mismatch");
        assertEq(solCost, leanCost, "liquidatorCost mismatch");
        assertEq(solRes, leanRes, "reserveCost mismatch");
        // Cross-check Lean-proved properties on Solidity outputs too
        assertEq(solCost + solRes, debt, "cost conservation");
        assertLe(solVal, fullValue, "liquidationValue <= fullValue");
    }

    /// @notice Differential fuzz: Solidity `InterestRateModel.getRatesPerSecondX64` vs Lean 4.
    function testFuzz_diff_interestRateModel(uint96 cashRaw, uint96 debtRaw) public {
        uint256 cash = uint256(cashRaw);
        uint256 debt = uint256(debtRaw);

        (uint256 solBr, uint256 solSr) = irm.getRatesPerSecondX64(cash, debt);

        string[] memory cmd = new string[](8);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-irm";
        cmd[2] = vm.toString(baseYr);
        cmd[3] = vm.toString(multYr);
        cmd[4] = vm.toString(jumpYr);
        cmd[5] = vm.toString(kink);
        cmd[6] = vm.toString(cash);
        cmd[7] = vm.toString(debt);
        (uint256 leanBr, uint256 leanSr) = abi.decode(vm.ffi(cmd), (uint256, uint256));

        assertEq(solBr, leanBr, "borrowRateX64 mismatch");
        assertEq(solSr, leanSr, "supplyRateX64 mismatch");
        assertLe(solSr, solBr, "supplyRate <= borrowRate");
    }

    /// @notice Differential fuzz: Solidity `_convertToShares`/`_convertToAssets` (Down & Up) vs Lean 4.
    function testFuzz_diff_conversions(uint128 amountRaw, uint128 rateRaw) public {
        uint256 amount = uint256(amountRaw);
        uint256 rateX96 = bound(uint256(rateRaw), Q96 / 1000, Q96 * 1000);

        uint256 solSD = vault.exposed_convertToShares(amount, rateX96, false);
        uint256 solSU = vault.exposed_convertToShares(amount, rateX96, true);
        uint256 solAD = vault.exposed_convertToAssets(amount, rateX96, false);
        uint256 solAU = vault.exposed_convertToAssets(amount, rateX96, true);

        string[] memory cmd = new string[](4);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-conv";
        cmd[2] = vm.toString(amount);
        cmd[3] = vm.toString(rateX96);
        (uint256 leanSD, uint256 leanSU, uint256 leanAD, uint256 leanAU) =
            abi.decode(vm.ffi(cmd), (uint256, uint256, uint256, uint256));

        assertEq(solSD, leanSD, "convertToSharesDown mismatch");
        assertEq(solSU, leanSU, "convertToSharesUp mismatch");
        assertEq(solAD, leanAD, "convertToAssetsDown mismatch");
        assertEq(solAU, leanAU, "convertToAssetsUp mismatch");
    }

    /// @notice Differential fuzz: Solidity `_calculateGlobalInterest` vs Lean 4 `calculateGlobalInterest`.
    function testFuzz_diff_calculateGlobalInterest(
        uint64 balRaw,
        uint64 dshRaw,
        uint32 rfRaw,
        uint32 dtRaw
    ) public {
        uint256 bal = uint256(balRaw);
        uint256 dsh = uint256(dshRaw);
        uint32 rf = uint32(bound(uint256(rfRaw), 0, Q32));
        uint256 dt = bound(uint256(dtRaw), 0, 5 * YEAR_SECS);
        uint256 oldDebtRate = Q96 + Q96 / 10;
        uint256 oldLendRate = Q96 + Q96 / 20;
        uint64 lastUpd = 1000;

        asset.burnAll(address(vault));
        if (bal > 0) asset.mint(address(vault), bal);
        vault.setAccountingState(dsh, dsh + bal, oldDebtRate, oldLendRate, lastUpd, rf);
        vm.warp(uint256(lastUpd) + dt);

        (uint256 solDebtRate, uint256 solLendRate) = vault.exposed_calculateGlobalInterest();

        string[] memory cmd = new string[](13);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-accrue";
        cmd[2] = vm.toString(baseYr);
        cmd[3] = vm.toString(multYr);
        cmd[4] = vm.toString(jumpYr);
        cmd[5] = vm.toString(kink);
        cmd[6] = vm.toString(bal);
        cmd[7] = vm.toString(dsh);
        cmd[8] = vm.toString(oldDebtRate);
        cmd[9] = vm.toString(oldLendRate);
        cmd[10] = vm.toString(uint256(rf));
        cmd[11] = vm.toString(uint256(lastUpd));
        cmd[12] = vm.toString(uint256(lastUpd) + dt);
        (uint256 leanDebtRate, uint256 leanLendRate) = abi.decode(vm.ffi(cmd), (uint256, uint256));

        assertEq(solDebtRate, leanDebtRate, "newDebtExchangeRateX96 mismatch");
        assertEq(solLendRate, leanLendRate, "newLendExchangeRateX96 mismatch");
    }

    /// @notice Fuzz-verifies Lean's `repay_exactDebt_always_closes_loan` on REAL V3Vault:
    ///         For arbitrary borrow amounts, positive `minLoanSize`, and elapsed interest accrual
    ///         periods, calling `repay(tokenId, loanInfo(tokenId).debt, false)` ALWAYS closes the
    ///         loan to 0 shares without leaving dust or reverting on `MinLoanSize`.
    function testFuzz_v3vault_repayExactDebtAlwaysClosesLoan(
        uint64 borrowRaw,
        uint32 dtRaw,
        uint16 minLoanRaw
    ) public {
        address lender = address(0x1E1D);
        address borrower = address(0xB040);
        address t0 = address(0x1001);
        address t1 = address(0x1002);

        vm.warp(1 days);
        mockOracle.setValue(10_000_000);
        uint32 cfX32 = uint32(Q32 * 80 / 100);
        vault.setTokenConfig(t0, cfX32, type(uint32).max);
        vault.setTokenConfig(t1, cfX32, type(uint32).max);

        uint256 minLoan = bound(uint256(minLoanRaw), 1, 10_000);
        uint256 borrowAmt = bound(uint256(borrowRaw), minLoan, 5_000_000);
        uint256 dt = bound(uint256(dtRaw), 0, 3 * YEAR_SECS);
        vault.setLimits(minLoan, 20_000_000, 20_000_000, 20_000_000, 20_000_000);

        asset.mint(lender, 10_000_000);
        vm.startPrank(lender);
        asset.approve(address(vault), 10_000_000);
        vault.deposit(10_000_000, lender);
        vm.stopPrank();

        npm.mintPos(77, borrower, t0, t1);
        vm.startPrank(borrower);
        npm.approve(address(vault), 77);
        vault.create(77, borrower);
        vault.borrow(77, borrowAmt);

        // Accrue interest over arbitrary dt
        vm.warp(block.timestamp + dt);
        (uint256 exactDebt,,,,) = vault.loanInfo(77);
        assertGe(exactDebt, borrowAmt);

        // Repay exact reported debt in assets (isShare = false)
        asset.mint(borrower, exactDebt);
        asset.approve(address(vault), exactDebt);
        (uint256 repaidAssets, uint256 repaidShares) = vault.repay(77, exactDebt, false);

        assertEq(repaidAssets, exactDebt, "exact debt repaid");
        assertGt(repaidShares, 0);
        assertEq(vault.loans(77), 0, "loan closed completely (0 dust shares)");
        assertEq(vault.debtSharesTotal(), 0, "global debtSharesTotal == 0");

        // Position can now be cleanly removed (proves debtShares == 0)
        vault.remove(77, borrower, "");
        assertEq(npm.ownerOf(77), borrower);
        vm.stopPrank();
    }

    /// @notice Fuzz-verifies Lean's `removeToken_preserves_ownership` swap-and-pop bijectivity on
    ///         REAL V3Vault across arbitrary removal permutations of 6 positions.
    function testFuzz_v3vault_removeTokenSwapAndPopBijectivity(uint256 seed) public {
        address user = address(0xBEEF);
        address t0 = address(0x1001);
        address t1 = address(0x1002);

        uint256 n = 6;
        uint256[] memory remaining = new uint256[](n);
        vm.startPrank(user);
        for (uint256 i = 0; i < n; i++) {
            uint256 tid = 101 + i;
            remaining[i] = tid;
            npm.mintPos(tid, user, t0, t1);
            npm.approve(address(vault), tid);
            vault.create(tid, user);
        }

        uint256 remLen = n;
        for (uint256 step = 0; step < n; step++) {
            uint256 pick = uint256(keccak256(abi.encode(seed, step))) % remLen;
            uint256 removedTid = remaining[pick];
            // Mirror removal from our reference set
            remaining[pick] = remaining[remLen - 1];
            remLen--;

            vault.remove(removedTid, user, "");

            // Verify removed token is unowned
            assertEq(vault.ownerOf(removedTid), address(0), "removed token owner cleared");
            assertEq(vault.loanCount(user), remLen, "loanCount matches remaining");

            // Verify exact bijection & no duplicates between vault.loanAtIndex and remaining[0..remLen)
            for (uint256 j = 0; j < remLen; j++) {
                uint256 atJ = vault.loanAtIndex(user, j);
                assertEq(vault.ownerOf(atJ), user, "every indexed token owned by user");
                assertTrue(atJ != removedTid, "removed token not in ownedTokens");
                // No duplicates in vault.ownedTokens
                for (uint256 k = j + 1; k < remLen; k++) {
                    assertTrue(atJ != vault.loanAtIndex(user, k), "ownedTokens has no duplicates");
                }
                // Appears in reference remaining set
                bool found = false;
                for (uint256 m = 0; m < remLen; m++) {
                    if (remaining[m] == atJ) {
                        found = true;
                        break;
                    }
                }
                assertTrue(found, "indexed token belongs to expected remaining set");
            }
        }
        assertEq(vault.loanCount(user), 0, "all tokens removed cleanly");
        vm.stopPrank();
    }

    /// @notice Verifies Lean's `updateAndCheckCollateral_decrease_never_reverts` on `V3Vault.sol`:
    ///         Decreasing debt via `repay()` always succeeds even when `collateralValueLimitFactorX32 == 0`.
    function test_v3vault_repaySucceedsWithZeroCollateralValueLimit() public {
        address lender = address(0x1E1D);
        address borrower = address(0xB040);
        address t0 = address(0x1001);
        address t1 = address(0x1002);

        vm.warp(1 days);
        mockOracle.setValue(10_000);
        uint32 cfX32 = uint32(Q32 * 80 / 100);
        vault.setTokenConfig(t0, cfX32, type(uint32).max);
        vault.setTokenConfig(t1, cfX32, type(uint32).max);
        vault.setLimits(0, 100_000, 100_000, 100_000, 100_000);

        asset.mint(lender, 10_000);
        vm.startPrank(lender);
        asset.approve(address(vault), 10_000);
        vault.deposit(10_000, lender);
        vm.stopPrank();

        npm.mintPos(10, borrower, t0, t1);
        vm.startPrank(borrower);
        npm.approve(address(vault), 10);
        vault.create(10, borrower);
        vault.borrow(10, 5_000);
        vm.stopPrank();

        // Decreasing debt via repay() never reverts on CollateralValueLimit even when cap == 0
        vault.setTokenConfig(t0, cfX32, 0);
        asset.mint(borrower, 5_000);
        vm.startPrank(borrower);
        asset.approve(address(vault), 5_000);
        vault.repay(10, 5_000, false);
        assertEq(vault.loans(10), 0, "repay succeeded even with collateralValueLimitFactorX32 == 0");
        vm.stopPrank();
    }

    /// @notice Fuzz-verifies Lean's `dailyDebtLimit_repay_then_sameDay_reborrow_succeeds` on REAL V3Vault:
    ///         After crossing a day boundary, repaying `repayAmt` resets the daily debt limit first and
    ///         credits `repayAmt`, so immediately re-borrowing `repayAmt` on the same day NEVER reverts
    ///         on `DailyDebtIncreaseLimit`!
    function testFuzz_v3vault_repayThenSameDayReborrowSucceeds(uint32 repayRaw, uint8 daysSkipRaw) public {
        address lender = address(0x1E1D);
        address borrower = address(0xB040);
        address t0 = address(0x1001);
        address t1 = address(0x1002);

        vm.warp(1 days);
        mockOracle.setValue(10_000_000);
        uint32 cfX32 = uint32(Q32 * 80 / 100);
        vault.setTokenConfig(t0, cfX32, type(uint32).max);
        vault.setTokenConfig(t1, cfX32, type(uint32).max);
        vault.setLimits(0, 10_000_000, 10_000_000, 10_000_000, 5_000_000);

        asset.mint(lender, 5_000_000);
        vm.startPrank(lender);
        asset.approve(address(vault), 5_000_000);
        vault.deposit(5_000_000, lender);
        vm.stopPrank();

        npm.mintPos(88, borrower, t0, t1);
        vm.startPrank(borrower);
        npm.approve(address(vault), 88);
        vault.create(88, borrower);
        // Borrow 2,000,000 on Day 1
        vault.borrow(88, 2_000_000);
        vm.stopPrank();

        // Lower dailyDebtIncreaseLimitMin to 100 (smaller than repayAmt!) and advance daysSkip >= 1 day
        vault.setLimits(0, 10_000_000, 10_000_000, 10_000_000, 100);
        uint256 daysSkip = bound(uint256(daysSkipRaw), 1, 30);
        vm.warp(block.timestamp + daysSkip * 1 days);

        uint256 repayAmt = bound(uint256(repayRaw), 1_000, 1_500_000);
        asset.mint(borrower, repayAmt);
        vm.startPrank(borrower);
        asset.approve(address(vault), repayAmt);
        (uint256 repaidAssets,) = vault.repay(88, repayAmt, false);
        // Immediately re-borrowing `repaidAssets` on the same day MUST succeed!
        vault.borrow(88, repaidAssets);
        vm.stopPrank();
    }

    /// @notice Verifies Lean's `emergencyAdmin_strictly_isolated_to_setLimits` on REAL `V3Vault.sol`:
    ///         `emergencyAdmin` CAN call `setLimits` and CANNOT call any `onlyOwner` function.
    function test_v3vault_emergencyAdminStrictlyIsolatedToSetLimits() public {
        address ea = address(0xEA01);
        vault.setEmergencyAdmin(ea);

        vm.startPrank(ea);
        // Allowed: setLimits
        vault.setLimits(0, 1000, 1000, 100, 100);

        // Prohibited: every onlyOwner function reverts
        vm.expectRevert("Ownable: caller is not the owner");
        vault.withdrawReserves(0, ea);

        vm.expectRevert("Ownable: caller is not the owner");
        vault.setTransformer(address(0x1234), true);

        vm.expectRevert("Ownable: caller is not the owner");
        vault.setReserveFactor(uint32(Q32 / 10));

        vm.expectRevert("Ownable: caller is not the owner");
        vault.setReserveProtectionFactor(uint32(Q32 / 10));

        vm.expectRevert("Ownable: caller is not the owner");
        vault.setTokenConfig(address(0x1001), uint32(Q32 / 2), type(uint32).max);

        vm.expectRevert("Ownable: caller is not the owner");
        vault.setEmergencyAdmin(address(0x9999));
        vm.stopPrank();
    }

    /// @notice Fuzz-verifies Lean's `accrue_exact_interest_inequality_of_reserveFactor` &
    ///         `accrue_preserves_solvency_from_rate_deltas` on REAL `V3Vault._calculateGlobalInterest`:
    ///         With reserveFactor >= 10%, reserves >= 1 wei, and debt >= 10 wei, accrual NEVER drifts
    ///         into insolvency across arbitrary elapsed time!
    function testFuzz_v3vault_accrueWithReserveFactorPreservesSolvency(
        uint64 balRaw,
        uint64 dshRaw,
        uint32 dtRaw,
        uint32 rfRaw
    ) public {
        uint256 bal = uint256(balRaw);
        uint256 dsh = bound(uint256(dshRaw), 10, 1e15);
        uint256 dt = bound(uint256(dtRaw), 1, 5 * YEAR_SECS);
        uint32 rf = uint32(bound(uint256(rfRaw), Q32 / 10, type(uint32).max));

        uint256 oldDebtRate = Q96 + Q96 / 7;
        uint256 oldLendRate = Q96 + Q96 / 13;
        uint256 debtBefore = vault.exposed_convertToAssets(dsh, oldDebtRate, true);
        // Choose totalSupply so reserves = bal + debtBefore - lentBefore >= 1
        uint256 maxLent = bal + debtBefore - 1;
        uint256 totSupply = vault.exposed_convertToShares(maxLent, oldLendRate, false);
        uint256 lentBefore = vault.exposed_convertToAssets(totSupply, oldLendRate, true);
        vm.assume(bal + debtBefore >= lentBefore + 1);

        asset.burnAll(address(vault));
        if (bal > 0) asset.mint(address(vault), bal);
        vault.setAccountingState(dsh, totSupply, oldDebtRate, oldLendRate, 1000, rf);
        vm.warp(1000 + dt);

        (uint256 newDebtRate, uint256 newLendRate) = vault.exposed_calculateGlobalInterest();
        uint256 debtAfter = vault.exposed_convertToAssets(dsh, newDebtRate, true);
        uint256 lentAfter = vault.exposed_convertToAssets(totSupply, newLendRate, true);

        assertGe(bal + debtAfter, lentAfter, "solvency preserved with >=10% reserveFactor and >=1 wei reserve");
    }
}
