// SPDX-License-Identifier: LicenseRef-BUSL
pragma solidity 0.8.29;

import {TransferSpec} from '@circle-gateway/src/lib/TransferSpec.sol';

import {IReinvestmentController} from '../src/interfaces/IReinvestmentController.sol';

import {ReinvestmentControllerTestBase} from './ReinvestmentController.Base.t.sol';

contract ReinvestmentControllerSettleBurnsTest is ReinvestmentControllerTestBase {
  uint256 internal constant INVESTED = 400_000e6;
  uint256 internal constant DIVESTED = 100_000e6;
  uint256 internal constant FEE = 2e6;
  uint256 internal constant CHARGED_FEE = 1e6;

  function setUp() public override {
    super.setUp();

    _setMaxFee(FEE);
    _invest(INVESTED);
  }

  function test_divest_recordsThePendingBurn() public {
    TransferSpec memory spec = _spec(DIVESTED, 'a');
    bytes32 hash = _transferSpecHash(spec);
    usdc.mint(keeper, FEE);
    vm.prank(keeper);
    usdc.approve(address(controller), FEE);

    vm.expectEmit(address(controller));
    emit IReinvestmentController.Divested(DIVESTED, FEE, hash);
    vm.prank(keeper);
    controller.divest(DIVESTED, _encodeAttestation(spec), hex'1234');

    assertTrue(controller.isBurnPending(hash));
    assertEq(controller.getPendingBurnCount(), 1);
  }

  function test_settleBurns() public {
    bytes32 hash = _divestWithDeferredBurn(DIVESTED, 'a');
    _burn(DIVESTED, hash);

    vm.expectEmit(address(controller));
    emit IReinvestmentController.BurnSettled(hash);
    vm.prank(alice);
    controller.settleBurns(_list(hash));

    assertFalse(controller.isBurnPending(hash));
    assertEq(controller.getPendingBurnCount(), 0);
  }

  function test_settleBurns_revertsWith_BurnNotExecuted() public {
    bytes32 hash = _divestWithDeferredBurn(DIVESTED, 'a');

    vm.expectRevert(IReinvestmentController.BurnNotExecuted.selector);
    controller.settleBurns(_list(hash));
  }

  function test_settleBurns_skipsUnknownHashes() public {
    vm.recordLogs();
    controller.settleBurns(_list(bytes32(uint256(1))));

    assertEq(vm.getRecordedLogs().length, 0);
  }

  /// @dev A hash the Gateway marked used for another depositor is not one of the controller's
  function test_settleBurns_skipsForeignBurns() public {
    bytes32 foreign = keccak256('foreign');
    vm.prank(address(minter));
    wallet.gatewayBurn(address(usdc), address(controller), 0, 0, foreign);

    bytes32 hash = _divestWithDeferredBurn(DIVESTED, 'a');

    controller.settleBurns(_list(foreign));
    assertEq(controller.getPendingBurnCount(), 1);
    assertTrue(controller.isBurnPending(hash));
  }

  /// @dev Settling one hash of a batch ahead of it, as a front-runner could, leaves the rest of the
  /// batch to settle instead of reverting it
  function test_settleBurns_batchSurvivesAFrontRunSettlement() public {
    bytes32 first = _divestWithDeferredBurn(DIVESTED, 'a');
    bytes32 second = _divestWithDeferredBurn(DIVESTED, 'b');
    _burn(DIVESTED, first);
    _burn(DIVESTED, second);

    vm.prank(alice);
    controller.settleBurns(_list(first));

    bytes32[] memory batch = new bytes32[](2);
    batch[0] = first;
    batch[1] = second;

    vm.expectEmit(address(controller));
    emit IReinvestmentController.BurnSettled(second);
    controller.settleBurns(batch);

    assertEq(controller.getPendingBurnCount(), 0);
  }

  function test_settleBurns_inAnyOrder() public {
    bytes32 first = _divestWithDeferredBurn(DIVESTED, 'a');
    bytes32 second = _divestWithDeferredBurn(DIVESTED, 'b');
    assertEq(controller.getPendingBurnCount(), 2);

    _burn(DIVESTED, second);
    controller.settleBurns(_list(second));
    assertEq(controller.getPendingBurnCount(), 1);

    _burn(DIVESTED, first);
    controller.settleBurns(_list(first));
    assertEq(controller.getPendingBurnCount(), 0);
  }

  /// @dev Finding #011's scenario: real dust, here a donation, cannot be withdrawn while a burn is
  /// pending, so a dust withdrawal never sizes itself from money Circle is still owed
  function test_initiateDustWithdrawal_revertsWith_BurnsPending() public {
    bytes32 hash = _divestWithDeferredBurn(DIVESTED, 'a');
    _donate(5e6);
    _pause();

    vm.expectRevert(IReinvestmentController.BurnsPending.selector);
    vm.prank(admin);
    controller.initiateDustWithdrawal();

    _burn(DIVESTED, hash);
    controller.settleBurns(_list(hash));

    vm.prank(admin);
    controller.initiateDustWithdrawal();
    assertEq(controller.getPendingDust(), 5e6 + FEE - CHARGED_FEE);

    vm.roll(block.number + WITHDRAWAL_DELAY);
    vm.prank(admin);
    controller.claimDust(admin);

    assertEq(usdc.balanceOf(admin), 5e6 + FEE - CHARGED_FEE);
    assertEq(
      wallet.availableBalance(address(usdc), address(controller)),
      hub.getAssetSwept(assetId)
    );
  }

  /// @dev A burn that never lands keeps the dust path closed, but principal still returns to the
  /// Hub and the controller can unpause
  function test_unsettledBurn_doesNotBlockPrincipal() public {
    _divestWithDeferredBurn(DIVESTED, 'a');
    _pause();

    vm.prank(admin);
    controller.initiateWithdrawal();
    vm.roll(block.number + WITHDRAWAL_DELAY);
    vm.prank(admin);
    controller.withdraw();

    assertEq(hub.getAssetSwept(assetId), 0);

    vm.expectRevert(IReinvestmentController.BurnsPending.selector);
    vm.prank(admin);
    controller.initiateDustWithdrawal();

    _unpause();
    assertFalse(controller.paused());
  }

  /// @dev The mint lands and {divest} lowers swept, but the Gateway balance is untouched until
  /// {_burn}
  function _divestWithDeferredBurn(uint256 amount, bytes32 salt) internal returns (bytes32 hash) {
    TransferSpec memory spec = _spec(amount, salt);
    hash = _transferSpecHash(spec);

    vm.mockCall(address(minter), abi.encodeWithSelector(minter.gatewayMint.selector), '');
    usdc.mint(address(controller), amount);
    usdc.mint(keeper, FEE);
    vm.startPrank(keeper);
    usdc.approve(address(controller), FEE);
    controller.divest(amount, _encodeAttestation(spec), hex'1234');
    vm.stopPrank();
    vm.clearMockedCalls();
  }

  function _burn(uint256 amount, bytes32 hash) internal {
    vm.prank(address(minter));
    wallet.gatewayBurn(address(usdc), address(controller), amount, CHARGED_FEE, hash);
  }

  function _spec(uint256 amount, bytes32 salt) internal view returns (TransferSpec memory spec) {
    spec = _defaultTransferSpec(amount);
    spec.salt = salt;
  }

  function _list(bytes32 hash) internal pure returns (bytes32[] memory list) {
    list = new bytes32[](1);
    list[0] = hash;
  }
}
