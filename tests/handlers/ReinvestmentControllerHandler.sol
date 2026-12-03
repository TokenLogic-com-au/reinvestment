// SPDX-License-Identifier: LicenseRef-BUSL
pragma solidity 0.8.29;

import {CommonBase} from 'forge-std/Base.sol';
import {StdCheats} from 'forge-std/StdCheats.sol';
import {StdUtils} from 'forge-std/StdUtils.sol';
import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';
import {TransferSpec} from '@circle-gateway/src/lib/TransferSpec.sol';

import {ReinvestmentController} from '../../src/ReinvestmentController.sol';

import {MockGatewayMinter} from '../mocks/MockGatewayMinter.sol';
import {MockGatewayWallet} from '../mocks/MockGatewayWallet.sol';
import {MockHub} from '../mocks/MockHub.sol';
import {MockUSDC} from '../mocks/MockUSDC.sol';
import {GatewayPayloads} from '../utils/GatewayPayloads.sol';

contract ReinvestmentControllerHandler is CommonBase, StdCheats, StdUtils, GatewayPayloads {
  error OnlySelf();

  ReinvestmentController internal immutable CONTROLLER;
  MockHub internal immutable HUB;
  MockGatewayWallet internal immutable WALLET;
  MockGatewayMinter internal immutable MINTER;
  MockUSDC internal immutable USDC;
  address internal immutable ADMIN;
  address internal immutable KEEPER;
  address internal immutable PAUSER;

  uint256 public fullExitFailures;

  uint256 public batchCredited;

  /// @dev Values of the mints whose burns have not reached the Gateway yet
  uint256[] internal _burnsInFlight;

  /// @dev Transfer spec hashes of {_burnsInFlight}
  bytes32[] internal _hashesInFlight;

  uint256 internal _nonce;

  /// @dev Sum of {_burnsInFlight}
  uint256 public burnsInFlightValue;

  /// @dev Whether the withdrawal queued last came from {initiateDustWithdrawal}
  bool public queuedWithdrawalIsDust;

  constructor(
    ReinvestmentController controller,
    MockHub hub,
    MockGatewayWallet wallet,
    MockUSDC usdc,
    address admin,
    address keeper,
    address pauser
  ) {
    CONTROLLER = controller;
    HUB = hub;
    WALLET = wallet;
    MINTER = MockGatewayMinter(address(controller.GATEWAY_MINTER()));
    USDC = usdc;
    ADMIN = admin;
    KEEPER = keeper;
    PAUSER = pauser;

    _setPayloadContext(
      address(wallet),
      address(controller.GATEWAY_MINTER()),
      address(usdc),
      address(controller)
    );
  }

  function invest(uint256 amount) external {
    if (CONTROLLER.paused()) return;

    uint256 investable = CONTROLLER.getInvestableAmount();
    if (investable == 0) return;

    amount = bound(amount, 1, investable);

    vm.warp(block.timestamp + CONTROLLER.getInvestMinDelay() + 1);
    vm.prank(KEEPER);
    CONTROLLER.invest(amount);
  }

  /// @dev As in production, the mint lands and {divest} lowers swept by `amount + maxFee` while
  /// the Gateway balance is untouched: Circle's minter only mints, and its operator burns the
  /// deposit afterwards, here in {settleBurn}. Every divest therefore leaves a burn in flight
  function divest(uint256 amount) external {
    uint256 divestable = _divestable();
    if (divestable == 0) return;

    _divest(_boundTowardsMax(amount, 1, divestable));
  }

  /// @dev Leaves swept in place more often than {divest}, so that further burns can join the ones
  /// in flight
  function divestPartially(uint256 amount) external {
    uint256 divestable = _divestable();
    if (divestable == 0) return;

    _divest(bound(amount, 1, divestable));
  }

  /// @dev Circle lands the burns in any order
  function settleBurn(uint256 index, uint256 actualFee) external {
    uint256 count = _burnsInFlight.length;
    if (count == 0) return;

    _settleBurn(bound(index, 0, count - 1), actualFee);
  }

  function pause() external {
    if (CONTROLLER.paused()) return;

    vm.prank(PAUSER);
    CONTROLLER.pause();
  }

  function unpause() external {
    if (!CONTROLLER.paused()) return;
    if (_withdrawingBalance() != 0) return;

    vm.prank(ADMIN);
    CONTROLLER.unpause();
  }

  function initiateWithdrawal() external {
    if (!CONTROLLER.paused()) return;
    if (_withdrawingBalance() != 0) return;
    if (Math.min(_availableBalance(), CONTROLLER.getInvestedAmount()) == 0) return;

    vm.prank(ADMIN);
    CONTROLLER.initiateWithdrawal();

    queuedWithdrawalIsDust = false;
  }

  function initiateDustWithdrawal() external {
    if (!CONTROLLER.paused()) return;
    if (_withdrawingBalance() != 0) return;
    if (_availableBalance() <= CONTROLLER.getInvestedAmount()) return;
    if (CONTROLLER.getPendingBurnCount() != 0) return;

    vm.prank(ADMIN);
    CONTROLLER.initiateDustWithdrawal();

    queuedWithdrawalIsDust = true;
  }

  /// @dev Circle settles a burn within the withdrawal delay, so the burns in flight land before a
  /// queued withdrawal is completed, and may leave nothing of it. The same holds for {claimDust}
  /// and {fullExit}
  function withdraw(uint256 blocksAhead, uint256 feeSeed) external {
    if (_withdrawingBalance() == 0) return;

    _settleBurnsInFlight(feeSeed);
    if (_withdrawingBalance() == 0) return;
    // A dust withdrawal above swept cannot be reclaimed by the Hub; {claimDust} completes it
    if (_withdrawingBalance() > CONTROLLER.getInvestedAmount()) return;

    _rollPastWithdrawalDelay(blocksAhead);
    vm.prank(ADMIN);
    CONTROLLER.withdraw();
  }

  function claimDust(uint256 blocksAhead, uint256 feeSeed) external {
    if (!CONTROLLER.paused()) return;
    if (CONTROLLER.getPendingDust() == 0) return;
    if (_withdrawingBalance() == 0) return;

    _settleBurnsInFlight(feeSeed);
    if (_withdrawingBalance() == 0) return;

    _rollPastWithdrawalDelay(blocksAhead);
    vm.prank(ADMIN);
    CONTROLLER.claimDust(ADMIN);
  }

  function donate(uint256 amount) external {
    amount = bound(amount, 1, 1_000_000e6);

    USDC.mint(address(this), amount);
    USDC.approve(address(WALLET), amount);
    WALLET.depositFor(address(USDC), address(CONTROLLER), amount);
  }

  /// @dev Circle's `submitBatch` credits the controller when it receives a nanopayment (x402).
  /// Nothing stops one, and it can land at any time, paused or not, with a withdrawal queued
  function batchCredit(uint256 amount) external {
    amount = bound(amount, 1, 1_000_000e6);

    USDC.mint(address(WALLET), amount);
    WALLET.batchCredit(address(USDC), address(CONTROLLER), amount);
    batchCredited += amount;
  }

  /// @dev Restores exact backing. Excess left by a donation or an undercharged fee otherwise
  /// stays for most of a run, and a burn can only take a whole queued withdrawal when there is
  /// none. Skipped with a burn in flight, as what the burn is about to take is not excess, and
  /// {initiateDustWithdrawal} already queues it step by step
  function claimAllDust(uint256 blocksAhead) external {
    if (CONTROLLER.paused()) return;
    if (_burnsInFlight.length != 0) return;
    if (_availableBalance() <= CONTROLLER.getInvestedAmount()) return;

    vm.prank(PAUSER);
    CONTROLLER.pause();
    vm.prank(ADMIN);
    CONTROLLER.initiateDustWithdrawal();
    queuedWithdrawalIsDust = true;

    _rollPastWithdrawalDelay(blocksAhead);
    vm.prank(ADMIN);
    CONTROLLER.claimDust(ADMIN);
    vm.prank(ADMIN);
    CONTROLLER.unpause();
  }

  /// @dev A Gateway balance above what the Hub swept is a donation, or a fee {divest} pre-paid
  /// but Circle did not charge, and neither is reclaimable. Once swept reaches zero there is
  /// nothing left for the Hub to exit
  function fullExit(uint256 blocksAhead, uint256 feeSeed) external {
    if (CONTROLLER.paused()) return;

    uint256 available = _availableBalance();
    if (available == 0) return;
    if (CONTROLLER.getInvestedAmount() == 0) return;

    try this.executeFullExit(blocksAhead, feeSeed) {} catch {
      fullExitFailures++;
    }
  }

  function executeFullExit(uint256 blocksAhead, uint256 feeSeed) external {
    require(msg.sender == address(this), OnlySelf());

    vm.prank(PAUSER);
    CONTROLLER.pause();
    vm.prank(ADMIN);
    CONTROLLER.initiateWithdrawal();

    _settleBurnsInFlight(feeSeed);

    vm.roll(WALLET.withdrawalBlock(address(USDC), address(CONTROLLER)) + bound(blocksAhead, 0, 10));
    vm.prank(ADMIN);
    CONTROLLER.withdraw();
    vm.prank(ADMIN);
    CONTROLLER.unpause();
  }

  function supplyToHub(uint256 amount) external {
    HUB.add(bound(amount, 1, 10_000_000e6));
  }

  function burnsInFlight() external view returns (uint256) {
    return _burnsInFlight.length;
  }

  /// @dev What the burns in flight take from the Gateway if each charges {maxFee} in full
  function burnsInFlightReserve() public view returns (uint256) {
    return burnsInFlightValue + _burnsInFlight.length * CONTROLLER.getMaxFee();
  }

  /// @dev What the burns in flight will take stays out of reach, with their fees assumed charged
  /// in full
  function _divestable() internal view returns (uint256) {
    if (CONTROLLER.paused()) return 0;

    uint256 backed = Math.min(
      CONTROLLER.getInvestedAmount(),
      Math.saturatingSub(_availableBalance(), burnsInFlightReserve())
    );

    return Math.saturatingSub(backed, CONTROLLER.getMaxFee());
  }

  function _divest(uint256 amount) internal {
    vm.mockCall(address(MINTER), abi.encodeWithSelector(MINTER.gatewayMint.selector), '');
    USDC.mint(address(CONTROLLER), amount);
    TransferSpec memory spec = _defaultTransferSpec(amount);
    spec.salt = bytes32(++_nonce);
    vm.prank(KEEPER);
    CONTROLLER.divest(amount, _encodeAttestation(spec), 'signature');
    vm.clearMockedCalls();

    _burnsInFlight.push(amount);
    _hashesInFlight.push(_transferSpecHash(spec));
    burnsInFlightValue += amount;
  }

  function _settleBurn(uint256 index, uint256 actualFee) internal {
    uint256 amount = _burnsInFlight[index];
    bytes32 hash = _hashesInFlight[index];
    _burnsInFlight[index] = _burnsInFlight[_burnsInFlight.length - 1];
    _burnsInFlight.pop();
    _hashesInFlight[index] = _hashesInFlight[_hashesInFlight.length - 1];
    _hashesInFlight.pop();
    burnsInFlightValue -= amount;

    actualFee = _boundTowardsMax(actualFee, 0, CONTROLLER.getMaxFee());

    vm.prank(address(MINTER));
    WALLET.gatewayBurn(address(USDC), address(CONTROLLER), amount, actualFee, hash);

    bytes32[] memory hashes = new bytes32[](1);
    hashes[0] = hash;
    CONTROLLER.settleBurns(hashes);
  }

  function _settleBurnsInFlight(uint256 feeSeed) internal {
    while (_burnsInFlight.length != 0) {
      feeSeed = uint256(keccak256(abi.encode(feeSeed)));
      _settleBurn(_burnsInFlight.length - 1, feeSeed);
    }
  }

  /// @dev Lands on `max` half the time. Circle's fee is flat and equals {maxFee} today, and a burn
  /// only takes a whole queued withdrawal after a full divest charged the full fee, which uniform
  /// draws almost never produce
  function _boundTowardsMax(uint256 x, uint256 min, uint256 max) internal pure returns (uint256) {
    return x % 2 == 0 ? max : bound(x, min, max);
  }

  function _rollPastWithdrawalDelay(uint256 blocksAhead) internal {
    uint256 withdrawalBlock = WALLET.withdrawalBlock(address(USDC), address(CONTROLLER));
    vm.roll(Math.max(block.number, withdrawalBlock) + bound(blocksAhead, 0, 10));
  }

  function _availableBalance() internal view returns (uint256) {
    return WALLET.availableBalance(address(USDC), address(CONTROLLER));
  }

  function _withdrawingBalance() internal view returns (uint256) {
    return WALLET.withdrawingBalance(address(USDC), address(CONTROLLER));
  }
}
