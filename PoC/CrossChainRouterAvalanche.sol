// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "../interfaces/IFujiForwarder.sol";
import "../interfaces/ITeleporterMessenger.sol";
import "../interfaces/ITesseractV2.sol";
import "./SwapTypes.sol";

/**
 * @title CrossChainRouterAvalanche
 * @notice Router for Avalanche L1s and C-Chain that integrates Tesseract for intra-Avalanche routing
 * @dev Deployed on Avalanche L1s and Fuji C-Chain
 */
contract CrossChainRouterAvalanche is Ownable, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    ITeleporterMessenger public immutable teleporter;
    ITesseractV2 public immutable tesseract;
    IFujiForwarder public fujiForwarder;
    
    uint256 public constant PROTOCOL_FEE_BPS = 10; // 0.1%
    uint256 public constant BPS_DENOMINATOR = 10000;
    
    address public feeRecipient;
    mapping(bytes32 => bool) public supportedAvalancheChains;
    mapping(uint64 => bool) public supportedExternalChains;
    
    // Events
    event CrossChainSwapInitiated(
        bytes32 indexed swapId,
        address indexed user,
        SwapTypes.ChainPath chainPath,
        uint256 amountIn,
        uint256 estimatedAmountOut
    );
    
    event SwapExecuted(
        bytes32 indexed swapId,
        address indexed recipient,
        address tokenOut,
        uint256 amountOut
    );

    constructor(
        address _teleporter,
        address _tesseract,
        address _feeRecipient
    ) {
        teleporter = ITeleporterMessenger(_teleporter);
        tesseract = ITesseractV2(_tesseract);
        feeRecipient = _feeRecipient;
    }

    /**
     * @notice Initiate a cross-chain swap
     * @param params Swap parameters including routing information
     */
    function initiateSwap(SwapTypes.SwapParams calldata params) 
        external 
        payable 
        nonReentrant 
        whenNotPaused 
        returns (bytes32 swapId) 
    {
        require(params.amountIn > 0, "Invalid amount");
        require(params.chainPath.chains.length >= 2, "Invalid chain path");
        
        // Generate swap ID
        swapId = keccak256(abi.encodePacked(
            msg.sender,
            block.timestamp,
            params.tokenIn,
            params.amountIn,
            block.chainid
        ));
        
        // Transfer tokens from user
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        
        // Take protocol fee
        uint256 feeAmount = (params.amountIn * PROTOCOL_FEE_BPS) / BPS_DENOMINATOR;
        uint256 amountAfterFee = params.amountIn - feeAmount;
        
        if (feeAmount > 0) {
            IERC20(params.tokenIn).safeTransfer(feeRecipient, feeAmount);
        }
        
        // Determine routing strategy
        if (_isIntraAvalancheSwap(params.chainPath)) {
            _executeIntraAvalancheSwap(swapId, params, amountAfterFee);
        } else if (_requiresExternalBridge(params.chainPath)) {
            _initiateExternalChainSwap(swapId, params, amountAfterFee);
        } else {
            _executeLocalSwap(swapId, params, amountAfterFee);
        }
        
        emit CrossChainSwapInitiated(
            swapId,
            msg.sender,
            params.chainPath,
            params.amountIn,
            params.minAmountOut
        );
    }

    /**
     * @notice Execute intra-Avalanche swap using Tesseract
     */
    function _executeIntraAvalancheSwap(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // Prepare Tesseract swap data
        bytes memory swapData = _prepareTesseractSwapData(
            params.tokenIn,
            params.tokenOut,
            amountIn,
            params.minAmountOut,
            params.route
        );
        
        // Approve Tesseract
        IERC20(params.tokenIn).safeApprove(address(tesseract), amountIn);
        
        // Execute via Tesseract
        uint256 amountOut = tesseract.swap(swapData);
        
        // Transfer output to recipient
        IERC20(params.tokenOut).safeTransfer(params.recipient, amountOut);
        
        emit SwapExecuted(swapId, params.recipient, params.tokenOut, amountOut);
    }

    /**
     * @notice Initiate swap to external chain via FujiForwarder
     */
    function _initiateExternalChainSwap(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // If we're on L1, first need to bridge to C-Chain
        if (block.chainid != 43113) { // Not on Fuji C-Chain
            _bridgeToFujiForwarder(swapId, params, amountIn);
        } else {
            // We're on C-Chain, send directly to FujiForwarder
            _sendToFujiForwarder(swapId, params, amountIn);
        }
    }

    /**
     * @notice Bridge tokens to Fuji C-Chain via Teleporter
     */
    function _bridgeToFujiForwarder(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // First, swap to a bridgeable token if needed
        address bridgeToken = params.tokenIn;
        uint256 bridgeAmount = amountIn;
        
        if (!_isBridgeableToken(params.tokenIn)) {
            // Use Tesseract to swap to USDC or WAVAX
            bridgeToken = _getBridgeToken(params.tokenIn);
            bytes memory swapData = _prepareTesseractSwapData(
                params.tokenIn,
                bridgeToken,
                amountIn,
                0, // Calculate min amount
                new SwapTypes.RouteStep[](0)
            );
            
            IERC20(params.tokenIn).safeApprove(address(tesseract), amountIn);
            bridgeAmount = tesseract.swap(swapData);
        }
        
        // Prepare message for FujiForwarder
        bytes memory message = abi.encode(
            swapId,
            params,
            bridgeToken,
            bridgeAmount
        );
        
        // Approve teleporter
        IERC20(bridgeToken).safeApprove(address(teleporter), bridgeAmount);
        
        // Send via Teleporter to FujiForwarder on C-Chain
        ITeleporterMessenger.TeleporterMessageInput memory teleporterMsg = 
            ITeleporterMessenger.TeleporterMessageInput({
                destinationBlockchainID: _getFujiBlockchainID(),
                destinationAddress: address(fujiForwarder),
                feeInfo: ITeleporterMessenger.TeleporterFeeInfo({
                    feeTokenAddress: address(0),
                    amount: msg.value
                }),
                requiredGasLimit: 500000,
                allowedRelayerAddresses: new address[](0),
                message: message
            });
            
        teleporter.sendCrossChainMessage(teleporterMsg);
    }

    /**
     * @notice Send tokens directly to FujiForwarder (when already on C-Chain)
     */
    function _sendToFujiForwarder(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        IERC20(params.tokenIn).safeTransfer(address(fujiForwarder), amountIn);
        fujiForwarder.forwardToExternalChain(swapId, params, params.tokenIn, amountIn);
    }

    /**
     * @notice Execute local swap on current chain
     */
    function _executeLocalSwap(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // Use Tesseract for local swaps
        bytes memory swapData = _prepareTesseractSwapData(
            params.tokenIn,
            params.tokenOut,
            amountIn,
            params.minAmountOut,
            params.route
        );
        
        IERC20(params.tokenIn).safeApprove(address(tesseract), amountIn);
        uint256 amountOut = tesseract.swap(swapData);
        
        IERC20(params.tokenOut).safeTransfer(params.recipient, amountOut);
        emit SwapExecuted(swapId, params.recipient, params.tokenOut, amountOut);
    }

    /**
     * @notice Receive tokens from external chain via FujiForwarder
     */
    function receiveFromExternal(
        bytes32 swapId,
        address tokenIn,
        uint256 amountIn,
        SwapTypes.SwapParams calldata originalParams
    ) external {
        require(msg.sender == address(fujiForwarder), "Unauthorized");
        
        // Execute final swap to desired token
        if (tokenIn != originalParams.tokenOut) {
            bytes memory swapData = _prepareTesseractSwapData(
                tokenIn,
                originalParams.tokenOut,
                amountIn,
                originalParams.minAmountOut,
                originalParams.route
            );
            
            IERC20(tokenIn).safeApprove(address(tesseract), amountIn);
            uint256 amountOut = tesseract.swap(swapData);
            
            IERC20(originalParams.tokenOut).safeTransfer(originalParams.recipient, amountOut);
            emit SwapExecuted(swapId, originalParams.recipient, originalParams.tokenOut, amountOut);
        } else {
            IERC20(tokenIn).safeTransfer(originalParams.recipient, amountIn);
            emit SwapExecuted(swapId, originalParams.recipient, tokenIn, amountIn);
        }
    }

    // Helper functions
    function _isIntraAvalancheSwap(SwapTypes.ChainPath memory chainPath) private view returns (bool) {
        // Check if all chains in path are Avalanche chains
        for (uint i = 0; i < chainPath.chains.length; i++) {
            if (!chainPath.chains[i].isAvalancheChain) {
                return false;
            }
        }
        return true;
    }

    function _requiresExternalBridge(SwapTypes.ChainPath memory chainPath) private view returns (bool) {
        // Check if any chain in path is external
        for (uint i = 0; i < chainPath.chains.length; i++) {
            if (!chainPath.chains[i].isAvalancheChain) {
                return true;
            }
        }
        return false;
    }

    function _isBridgeableToken(address token) private pure returns (bool) {
        // Simplified - in production, maintain a registry
        return token == 0x5425890298aed601595a70AB815c96711a31Bc65 || // Fuji USDC
               token == 0xd00ae08403B9bbb9124bB305C09058E32C39A48c; // Fuji WAVAX
    }

    function _getBridgeToken(address) private pure returns (address) {
        // Default to USDC for bridging
        return 0x5425890298aed601595a70AB815c96711a31Bc65; // Fuji USDC
    }

    function _getFujiBlockchainID() private pure returns (bytes32) {
        return 0x7fc93d85c6d62c5b2ac0b519c87010ea5294012d1e407030d6acd0021cac10d5; // Fuji C-Chain
    }

    function _prepareTesseractSwapData(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        SwapTypes.RouteStep[] memory route
    ) private pure returns (bytes memory) {
        // Prepare swap data for Tesseract
        // This is simplified - actual implementation would follow Tesseract's exact format
        return abi.encode(
            tokenIn,
            tokenOut,
            amountIn,
            minAmountOut,
            route
        );
    }

    // Admin functions
    function setFujiForwarder(address _fujiForwarder) external onlyOwner {
        fujiForwarder = IFujiForwarder(_fujiForwarder);
    }

    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        feeRecipient = _feeRecipient;
    }

    function addSupportedAvalancheChain(bytes32 blockchainID) external onlyOwner {
        supportedAvalancheChains[blockchainID] = true;
    }

    function addSupportedExternalChain(uint64 chainSelector) external onlyOwner {
        supportedExternalChains[chainSelector] = true;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function rescueTokens(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    receive() external payable {}
}