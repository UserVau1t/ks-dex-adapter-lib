// SPDX-License-Identifier: LicenseRef-UserVault
pragma solidity ^0.8.24;

import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';

interface IOracleVaultDirectory {
  function isPool(address base, address quote, address pool) external view returns (bool);
}

interface IOracleLiquidity {
  struct Request {
    bool buyBase;
    uint256 baseAmount;
    uint256 minBase;
    uint256 minOut;
    uint256 maxIn;
    uint256 deadline;
    uint256 expectedVersion;
    uint16 maxTiers;
    address recipient;
  }

  struct Result {
    uint256 baseFilled;
    uint256 amountIn;
    uint256 amountOut;
    uint256 fees;
    uint256 protocol;
  }
  function execute(Request calldata request, bytes[] calldata proofs)
    external
    returns (Result memory);
  function executeQuoteAmount(Request calldata request, bytes[] calldata proofs)
    external
    returns (Result memory);
}

/// Settles the exact-input slice allocated by Kyber. Other legs keep their own funds.
contract OracleVaultAdapter {
  using SafeERC20 for IERC20;
  IOracleVaultDirectory public immutable directory;
  address public immutable executor;
  address private immutable implementation;

  error InvalidLeg();
  error UnexpectedSettlement();

  constructor(IOracleVaultDirectory factory, address routeExecutor) {
    if (address(factory).code.length == 0 || routeExecutor == address(0)) revert InvalidLeg();
    directory = factory;
    executor = routeExecutor;
    implementation = address(this);
  }

  function executeOracleVault(
    bytes calldata data,
    uint256 amountIn,
    address tokenIn,
    address tokenOut,
    address recipient
  ) external payable returns (uint256 amountUnused, uint256 amountOut) {
    bool standalone = address(this) == implementation;
    if (standalone ? msg.sender != executor : address(this) != executor) revert InvalidLeg();
    // In delegatecall mode msg.value belongs to the enclosing multi-leg route.
    if (
      (standalone && msg.value != 0) || amountIn == 0 || tokenIn == tokenOut
        || recipient == address(0) || (standalone && recipient == address(this))
    ) revert InvalidLeg();

    (
      address pool,
      bool buy,
      uint256 minOut,
      uint256 version,
      uint256 deadline,
      uint16 tiers,
      bytes[] memory proofs
    ) = abi.decode(data, (address, bool, uint256, uint256, uint256, uint16, bytes[]));
    if (proofs.length != 2) revert InvalidLeg();
    if (
      pool == address(0) || minOut == 0 || tiers == 0 || tiers > 1001
        || !directory.isPool(buy ? tokenOut : tokenIn, buy ? tokenIn : tokenOut, pool)
    ) revert InvalidLeg();

    IOracleLiquidity.Request memory request = IOracleLiquidity.Request(
      buy, amountIn, amountIn, minOut, amountIn, deadline, version, tiers, recipient
    );
    IERC20 input = IERC20(tokenIn);
    uint256 inputBefore = input.balanceOf(address(this));
    uint256 outputBefore = IERC20(tokenOut).balanceOf(recipient);
    input.forceApprove(pool, amountIn);
    IOracleLiquidity.Result memory fill = buy
      ? IOracleLiquidity(pool).executeQuoteAmount(request, proofs)
      : IOracleLiquidity(pool).execute(request, proofs);
    input.forceApprove(pool, 0);
    amountOut = IERC20(tokenOut).balanceOf(recipient) - outputBefore;
    if (
      fill.amountIn != amountIn || inputBefore - input.balanceOf(address(this)) != amountIn
        || amountOut < minOut || fill.amountOut != amountOut
    ) revert UnexpectedSettlement();
    return (0, amountOut);
  }
}
