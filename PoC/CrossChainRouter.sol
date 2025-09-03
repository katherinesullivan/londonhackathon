// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "./Interfaces.sol";   // ITeleporter, ICCIP, IDexAdapter

contract CrossChainRouter {
  /// @custom:const true if this instance is on Avalanche C-Chain
  bool    public immutable isAvalanche;
  address public immutable hub;           // FujiHub address
  ITeleporter public immutable teleporter;
  ICCIP      public immutable  ccip;
  address    public immutable  ccipRouter;

  constructor(
    bool _isAvalanche,
    address _hub,
    address _teleporter,   // on Avalanche only
    address _ccip,         // on Arbitrum only
    address _ccipRouter    // on Arbitrum only
  ) {
    isAvalanche = _isAvalanche;
    hub         = _hub;
    teleporter  = ITeleporter(_teleporter);
    ccip        = ICCIP(_ccip);
    ccipRouter  = _ccipRouter;
  }

  /// @notice User calls this to initiate a cross-chain swap.
  /// @param tokenIn    token they deposit
  /// @param amountIn   amount to bridge & swap
  /// @param dstChainId Teleporter/CCIP chain ID of destination (see FujiHub)
  /// @param tokenOut   final token on destination chain
  /// @param minOut     slippage guard
  /// @param adapter    DEX adapter to use at FINAL chain
  /// @param dexData    adapter-specific swap data
  function swapCrossChain(
    address tokenIn,
    uint256 amountIn,
    uint32  dstChainId,
    address tokenOut,
    uint256 minOut,
    address adapter,
    bytes calldata dexData
  ) external payable {
    // pull tokens
    require(
      IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn),
      "transferFrom failed"
    );

    // encode everything for FujiHub
    bytes memory payload = abi.encode(
      msg.sender,     // final recipient
      tokenOut,
      minOut,
      adapter,
      dexData
    );

    if (isAvalanche) {
      // approve & call Teleporter → Fuji
      IERC20(tokenIn).approve(address(teleporter), amountIn);
      teleporter.deposit{ value: msg.value }(
        amountIn,
        tokenIn,
        dstChainId,           // e.g. FUJI_ID
        abi.encodePacked(hub),
        payload
      );
    } else {
      // approve & call CCIP → Fuji
      IERC20(tokenIn).approve(ccipRouter, amountIn);
      ICCIP.EVM2AnyMessage memory msgCCIP = ICCIP.EVM2AnyMessage({
        to           : hub,
        data         : payload,
        tokenAddress : tokenIn,
        tokenValue   : amountIn
      });
      ccip.send{ value: msg.value }(msgCCIP, ccipRouter, "");
    }
  }

  /// @notice Called by Teleporter on Avalanche (reverse-flow finalizer)
  function teleporter_receive(
    address tokenIn,
    uint256 amountIn,
    bytes calldata payload
  ) external {
    _finalize(tokenIn, amountIn, payload);
  }

  /// @notice Called by CCIP on Arbitrum (reverse-flow finalizer)
  function ccipReceive(
    address, /* sender */
    bytes memory payload,
    address tokenIn,
    uint256 amountIn
  ) external {
    _finalize(tokenIn, amountIn, payload);
  }

  function _finalize(
    address tokenIn,
    uint256 amountIn,
    bytes memory payload
  ) internal {
    // unpack: user, tokenOut, minOut, adapter, dexData
    (
      address recipient,
      address tokenOut,
      uint256 minOut,
      address adapter,
      bytes memory dexData
    ) = abi.decode(payload, (address, address, uint256, address, bytes));

    // perform the swap on-chain
    IERC20(tokenIn).approve(adapter, amountIn);
    uint256 amountOut = IDexAdapter(adapter).swap(
      tokenIn, amountIn, tokenOut, minOut, dexData
    );

    // send to the user
    IERC20(tokenOut).transfer(recipient, amountOut);
  }
}
