// SPDX-License-Identifier: LicenseRef-BUSL
pragma solidity 0.8.29;

import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {PausableUpgradeable} from '@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol';
import {TransferSpec} from '@circle-gateway/src/lib/TransferSpec.sol';
import {TransferSpecLib} from '@circle-gateway/src/lib/TransferSpecLib.sol';

import {IReinvestmentController} from '../src/interfaces/IReinvestmentController.sol';

import {ReinvestmentControllerTestBase} from './ReinvestmentController.Base.t.sol';

/// @dev The scenarios of audit findings #011 and #012, with the burns {divest} accounted for
/// tracked through the Gateway's used transfer spec hashes
contract ReinvestmentControllerPendingBurnsTest is ReinvestmentControllerTestBase {
  uint256 internal constant INVESTED = 400_000e6;
  uint256 internal constant DIVESTED = 300_000e6;
  uint256 internal constant CONFIGURED_FEE = 2e6;
  uint256 internal constant CHARGED_FEE = 1e6;

  function setUp() public override {
    super.setUp();

    _setMaxFee(CONFIGURED_FEE);
    _invest(INVESTED);
  }

  function test_divest_tracksTheBurn() public {
    bytes32 specHash = _divestWithDeferredBurn(DIVESTED);

    IReinvestmentController.PendingBurn[] memory burns = controller.getPendingBurns();
    assertEq(burns.length, 1);
    assertEq(burns[0].transferSpecHash, specHash);
    assertEq(burns[0].reserve, DIVESTED + CONFIGURED_FEE);
    assertEq(controller.getPendingBurnReserve(), DIVESTED + CONFIGURED_FEE);
  }

  /// @dev The mock minter burns as it mints, so the burn has landed by the time {divest} returns
  function test_divest_burnLandedWithTheMint() public {
    _divest(DIVESTED, CONFIGURED_FEE);

    assertEq(controller.getPendingBurns().length, 1);
    assertEq(controller.getPendingBurnReserve(), 0);
  }

  /// @dev Finding #011's example. Without the reserve, the dust withdrawal would queue
  /// 300,002 USDC, the burn would take 200,003 of it, and 99,999 would be stuck: more than
  /// {withdraw} can return to a Hub owed 99,998, and too much for {claimDust} to pay out
  function test_finding011_dustWithdrawalExcludesThePendingBurn() public {
    bytes32 specHash = _divestWithDeferredBurn(DIVESTED);
    _pause();

    vm.expectRevert(IReinvestmentController.NoDust.selector);
    vm.prank(admin);
    controller.initiateDustWithdrawal();

    _burn(DIVESTED, CHARGED_FEE, specHash);

    vm.prank(admin);
    controller.initiateDustWithdrawal();
    assertEq(controller.getPendingDust(), CONFIGURED_FEE - CHARGED_FEE);
    assertEq(controller.getPendingBurns().length, 0);

    vm.roll(block.number + WITHDRAWAL_DELAY);
    vm.prank(admin);
    controller.claimDust(admin);
    assertEq(usdc.balanceOf(admin), CONFIGURED_FEE - CHARGED_FEE);

    _exitFully();
  }

  /// @dev Real dust, here a donation, is still claimable while a burn is pending, and the burn
  /// then lands against the available balance alone
  function test_finding011_realDustIsClaimableWhileABurnIsPending() public {
    bytes32 specHash = _divestWithDeferredBurn(DIVESTED);
    _donate(5e6);
    _pause();

    vm.prank(admin);
    controller.initiateDustWithdrawal();
    assertEq(controller.getPendingDust(), 5e6);

    _burn(DIVESTED, CONFIGURED_FEE, specHash);
    assertEq(wallet.withdrawingBalance(address(usdc), address(controller)), 5e6);

    vm.roll(block.number + WITHDRAWAL_DELAY);
    vm.prank(admin);
    controller.claimDust(admin);
    assertEq(usdc.balanceOf(admin), 5e6);

    _exitFully();
  }

  /// @dev Finding #012's example: a dust withdrawal right after a full divest whose burn charges
  /// the full fee. The whole Gateway balance is owed to the burn, so nothing is queued that the
  /// burn could swallow, and {pendingDust} cannot go stale
  function test_finding012_noDustRightAfterAFullDivest() public {
    bytes32 specHash = _divestWithDeferredBurn(INVESTED - CONFIGURED_FEE);
    _pause();

    vm.expectRevert(IReinvestmentController.NoDust.selector);
    vm.prank(admin);
    controller.initiateDustWithdrawal();

    _burn(INVESTED - CONFIGURED_FEE, CONFIGURED_FEE, specHash);
    _unpause();

    assertEq(controller.getPendingDust(), 0);
    assertEq(hub.getAssetSwept(assetId), 0);
  }

  /// @dev A batch debit by Circle can still take a queued dust withdrawal whole. The stale
  /// {pendingDust} survives {unpause}, but {initiateWithdrawal} clears it, so {claimDust} cannot
  /// pay out the principal queued next
  function test_finding012_initiateWithdrawalClearsStalePendingDust() public {
    _donate(5e6);
    _pause();

    vm.prank(admin);
    controller.initiateDustWithdrawal();
    _batchDebitWithdrawing(5e6);
    _unpause();
    assertEq(controller.getPendingDust(), 5e6);

    _pause();
    vm.prank(admin);
    controller.initiateWithdrawal();
    assertEq(controller.getPendingDust(), 0);

    vm.roll(block.number + WITHDRAWAL_DELAY);
    vm.expectRevert(IReinvestmentController.NoDustWithdrawalInProcess.selector);
    vm.prank(admin);
    controller.claimDust(admin);

    vm.prank(admin);
    controller.withdraw();
    assertEq(hub.getAssetSwept(assetId), 0);
  }

  function test_dropPendingBurn_releasesItsReserve() public {
    bytes32 specHash = _divestWithDeferredBurn(DIVESTED);
    _pause();

    vm.expectEmit(address(controller));
    emit IReinvestmentController.PendingBurnDropped(specHash, DIVESTED + CONFIGURED_FEE);
    vm.prank(admin);
    controller.dropPendingBurn(specHash);

    assertEq(controller.getPendingBurns().length, 0);
    assertEq(controller.getPendingBurnReserve(), 0);

    vm.prank(admin);
    controller.initiateDustWithdrawal();
    assertEq(controller.getPendingDust(), DIVESTED + CONFIGURED_FEE);
  }

  function test_dropPendingBurn_revertsWith_UnknownPendingBurn() public {
    _pause();

    vm.expectRevert(IReinvestmentController.UnknownPendingBurn.selector);
    vm.prank(admin);
    controller.dropPendingBurn(bytes32(uint256(1)));
  }

  function test_dropPendingBurn_revertsWith_ExpectedPause() public {
    bytes32 specHash = _divestWithDeferredBurn(DIVESTED);

    vm.expectRevert(PausableUpgradeable.ExpectedPause.selector);
    vm.prank(admin);
    controller.dropPendingBurn(specHash);
  }

  function test_dropPendingBurn_revertsWith_AccessControlUnauthorizedAccount() public {
    bytes32 specHash = _divestWithDeferredBurn(DIVESTED);
    _pause();

    vm.expectRevert(
      abi.encodeWithSelector(
        IAccessControl.AccessControlUnauthorizedAccount.selector,
        keeper,
        controller.DEFAULT_ADMIN_ROLE()
      )
    );
    vm.prank(keeper);
    controller.dropPendingBurn(specHash);
  }

  /// @dev The mint lands and {divest} lowers swept by `amount + maxFee`, but the Gateway balance is
  /// untouched until {_burn}
  function _divestWithDeferredBurn(uint256 amount) internal returns (bytes32 specHash) {
    TransferSpec memory spec = _defaultTransferSpec(amount);
    specHash = keccak256(TransferSpecLib.encodeTransferSpec(spec));

    vm.mockCall(address(minter), abi.encodeWithSelector(minter.gatewayMint.selector), '');
    usdc.mint(address(controller), amount);
    _payKeeperFee();
    vm.prank(keeper);
    controller.divest(amount, _encodeAttestation(spec), hex'1234');
    vm.clearMockedCalls();
  }

  function _divest(uint256 amount, uint256 fee) internal {
    minter.setNextFee(fee);
    _payKeeperFee();
    vm.prank(keeper);
    controller.divest(amount, _encodeAttestation(_defaultTransferSpec(amount)), hex'1234');
  }

  function _payKeeperFee() internal {
    usdc.mint(keeper, CONFIGURED_FEE);
    vm.prank(keeper);
    usdc.approve(address(controller), CONFIGURED_FEE);
  }

  function _burn(uint256 amount, uint256 fee, bytes32 specHash) internal {
    vm.prank(address(minter));
    wallet.gatewayBurn(address(usdc), address(controller), amount, fee, specHash);
  }

  /// @dev Stands in for a `submitBatch` debit: no burn intent, so no transfer spec hash, and it
  /// reaches the withdrawing balance once the available one is used up
  function _batchDebitWithdrawing(uint256 amount) internal {
    uint256 available = wallet.availableBalance(address(usdc), address(controller));

    vm.prank(address(minter));
    wallet.gatewayBurn(address(usdc), address(controller), available + amount, 0);

    usdc.approve(address(wallet), type(uint256).max);
    usdc.mint(address(this), available);
    wallet.depositFor(address(usdc), address(controller), available);
  }

  function _exitFully() internal {
    vm.prank(admin);
    controller.initiateWithdrawal();
    vm.roll(block.number + WITHDRAWAL_DELAY);
    vm.prank(admin);
    controller.withdraw();
    _unpause();

    assertEq(hub.getAssetSwept(assetId), 0);
    assertEq(controller.getPendingDust(), 0);
  }
}
