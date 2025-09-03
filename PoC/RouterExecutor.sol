// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import "./Interfaces.sol";
import "./SwapTypes.sol";

/**
 * @title RouteExecutor
 * @notice On-chain executor for off-chain computed optimal routes
 * @dev Verifies and executes pre-calculated routes with signature validation
 */
contract RouteExecutor is IRouteExecutor, Ownable, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;
    using ECDSA for bytes32;
    using MessageHashUtils for bytes32;

    // Authorized route signers (off-chain route calculators)
    mapping(address => bool) public authorizedSigners;
    mapping(bytes32 => bool) public executedRoutes;
    mapping(address => uint256) public userNonces;
    
    uint256 public constant MAX_ROUTE_AGE = 300; // 5 minutes
    uint256 public constant PROTOCOL_FEE_BPS = 5; // 0.05%
    uint256 public constant BPS_DENOMINATOR = 10000;
    
    address public feeRecipient;
    
    // Supported scoring models
    mapping(SwapTypes.ScoringModel => bool) public supportedModels;
    
    // Events
    event RouteExecuted(
        bytes32 indexed routeId,
        address indexed user,
        SwapTypes.ScoringModel model,
        uint256 amountIn,
        uint256 amountOut,
        uint256 gasUsed
    );
    
    event SignerAdded(address indexed signer);
    event SignerRemoved(address indexed signer);
    
    constructor(address _feeRecipient) Ownable(msg.sender) {
        feeRecipient = _feeRecipient;
        
        // Enable both scoring models
        supportedModels[SwapTypes.ScoringModel.MAX_OUTPUT] = true;
        supportedModels[SwapTypes.ScoringModel.FASTEST_ROUTE] = true;
    }

    /**
     * @notice Execute a pre-calculated route with signature verification
     * @param quote The route quote containing execution parameters
     * @param params User swap parameters
     * @param signature Signature from authorized route calculator
     */
    function executeRoute(
        SwapTypes.RouteQuote calldata quote,
        SwapTypes.SwapParams calldata params,
        bytes calldata signature
    ) external payable nonReentrant whenNotPaused returns (uint256 amountOut) {
        // Verify route signature
        require(verifyRouteSignature(quote, signature), "Invalid signature");
        require(supportedModels[quote.model], "Unsupported scoring model");
        require(block.timestamp <= params.deadline, "Route expired");
        
        // Generate route ID
        bytes32 routeId = keccak256(abi.encodePacked(
            msg.sender,
            params.tokenIn,
            params.tokenOut,
            params.amountIn,
            userNonces[msg.sender]++,
            block.timestamp
        ));
        
        require(!executedRoutes[routeId], "Route already executed");
        executedRoutes[routeId] = true;
        
        uint256 gasStart = gasleft();
        
        // Transfer tokens from user
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        
        // Take protocol fee
        uint256 feeAmount = (params.amountIn * PROTOCOL_FEE_BPS) / BPS_DENOMINATOR;
        uint256 amountAfterFee = params.amountIn - feeAmount;
        
        if (feeAmount > 0) {
            IERC20(params.tokenIn).safeTransfer(feeRecipient, feeAmount);
        }
        
        // Execute route based on scoring model
        if (quote.model == SwapTypes.ScoringModel.MAX_OUTPUT) {
            amountOut = _executeMaxOutputRoute(quote, params, amountAfterFee);
        } else if (quote.model == SwapTypes.ScoringModel.FASTEST_ROUTE) {
            amountOut = _executeFastestRoute(quote, params, amountAfterFee);
        }
        
        require(amountOut >= params.minAmountOut, "Insufficient output amount");
        
        // Transfer output to recipient
        address recipient = params.recipient == address(0) ? msg.sender : params.recipient;
        IERC20(params.tokenOut).safeTransfer(recipient, amountOut);
        
        uint256 gasUsed = gasStart - gasleft();
        
        emit RouteExecuted(routeId, msg.sender, quote.model, params.amountIn, amountOut, gasUsed);
    }

    /**
     * @notice Execute route optimized for maximum output
     */
    function _executeMaxOutputRoute(
        SwapTypes.RouteQuote calldata quote,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private returns (uint256 amountOut) {
        // Execute each step in the optimal path
        uint256 currentAmount = amountIn;
        address currentToken = params.tokenIn;
        
        for (uint i = 0; i < quote.path.chains.length; i++) {
            SwapTypes.ChainInfo memory chainInfo = quote.path.chains[i];
            SwapTypes.RouteStep[] memory steps = quote.path.stepsPerChain[i];
            
            // If this is a cross-chain step, handle bridging
            if (i > 0) {
                // This would involve cross-chain bridging logic
                // For demo purposes, assume tokens are already on the correct chain
                continue;
            }
            
            // Execute steps on current chain
            for (uint j = 0; j < steps.length; j++) {
                SwapTypes.RouteStep memory step = steps[j];
                
                if (step.tokenIn != step.tokenOut) {
                    currentAmount = _executeSwapStep(step, currentAmount);
                    currentToken = step.tokenOut;
                }
            }
        }
        
        amountOut = currentAmount;
    }

    /**
     * @notice Execute route optimized for speed
     */
    function _executeFastestRoute(
        SwapTypes.RouteQuote calldata quote,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private returns (uint256 amountOut) {
        // For fastest route, prefer direct swaps and minimize hops
        // This is a simplified implementation
        
        if (params.tokenIn == params.tokenOut) {
            return amountIn;
        }
        
        // Execute the most direct route (single hop if possible)
        if (quote.path.stepsPerChain.length > 0 && quote.path.stepsPerChain[0].length > 0) {
            SwapTypes.RouteStep memory directStep = quote.path.stepsPerChain[0][0];
            amountOut = _executeSwapStep(directStep, amountIn);
        } else {
            // Fallback to simple swap
            amountOut = _executeSimpleSwap(params.tokenIn, params.tokenOut, amountIn);
        }
    }

    /**
     * @notice Execute a single swap step
     */
    function _executeSwapStep(
        SwapTypes.RouteStep memory step,
        uint256 amountIn
    ) private returns (uint256 amountOut) {
        // Approve DEX router
        IERC20(step.tokenIn).safeApprove(step.dexRouter, amountIn);
        
        // Create path
        address[] memory path = new address[](2);
        path[0] = step.tokenIn;
        path[1] = step.tokenOut;
        
        // Execute swap
        try IDEXRouter(step.dexRouter).swapExactTokensForTokens(
            amountIn,
            0, // We'll check minimum later
            path,
            address(this),
            block.timestamp + 300
        ) returns (uint[] memory amounts) {
            amountOut = amounts[amounts.length - 1];
        } catch {
            // Fallback: return input amount (no swap)
            amountOut = amountIn;
        }
    }

    /**
     * @notice Execute a simple direct swap
     */
    function _executeSimpleSwap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) private returns (uint256 amountOut) {
        // This would integrate with a default DEX router
        // For demo purposes, assume 1:1 conversion with 0.3% fee
        amountOut = amountIn - (amountIn * 30 / BPS_DENOMINATOR);
    }

    /**
     * @notice Verify route signature from authorized signer
     */
    function verifyRouteSignature(
        SwapTypes.RouteQuote calldata quote,
        bytes calldata signature
    ) public view override returns (bool) {
        // Create message hash
        bytes32 messageHash = keccak256(abi.encodePacked(
            quote.expectedOutput,
            quote.estimatedGasCost,
            quote.estimatedTime,
            quote.confidence,
            quote.netValue,
            uint8(quote.model),
            block.timestamp / 100 // Round to prevent signature replay within time window
        ));
        
        // Convert to Ethereum signed message hash
        bytes32 ethSignedMessageHash = messageHash.toEthSignedMessageHash();
        
        // Recover signer address
        address signer = ethSignedMessageHash.recover(signature);
        
        // Check if signer is authorized
        return authorizedSigners[signer];
    }

    /**
     * @notice Get route scoring based on model
     */
    function calculateRouteScore(
        SwapTypes.RouteQuote calldata quote,
        uint256 inputValueUSD
    ) external pure returns (uint256 score) {
        if (quote.model == SwapTypes.ScoringModel.MAX_OUTPUT) {
            // Score based on net value (output - costs)
            score = quote.netValue * 100 / inputValueUSD;
        } else if (quote.model == SwapTypes.ScoringModel.FASTEST_ROUTE) {
            // Score based on speed (inverse of time)
            if (quote.estimatedTime > 0) {
                score = 100000 / quote.estimatedTime; // Higher score for faster routes
            } else {
                score = 100000; // Instant
            }
        }
        
        // Apply confidence multiplier
        score = (score * quote.confidence) / 100;
    }

    /**
     * @notice Estimate gas cost for route execution
     */
    function estimateGasCost(SwapTypes.RouteQuote calldata quote) 
        external 
        view 
        returns (uint256 estimatedGas) 
    {
        // Base gas cost
        estimatedGas = 100000;
        
        // Add gas for each chain in the path
        uint256 chainCount = quote.path.chains.length;
        estimatedGas += chainCount * 50000;
        
        // Add gas for each swap step
        for (uint i = 0; i < quote.path.stepsPerChain.length; i++) {
            estimatedGas += quote.path.stepsPerChain[i].length * 120000;
        }
        
        // Cross-chain operations are more expensive
        if (chainCount > 1) {
            estimatedGas += (chainCount - 1) * 200000;
        }
    }

    // ============ Admin Functions ============

    function addAuthorizedSigner(address signer) external onlyOwner {
        authorizedSigners[signer] = true;
        emit SignerAdded(signer);
    }

    function removeAuthorizedSigner(address signer) external onlyOwner {
        authorizedSigners[signer] = false;
        emit SignerRemoved(signer);
    }

    function setSupportedModel(SwapTypes.ScoringModel model, bool supported) external onlyOwner {
        supportedModels[model] = supported;
    }

    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        feeRecipient = _feeRecipient;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function withdrawToken(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    function withdrawETH() external onlyOwner {
        payable(owner()).transfer(address(this).balance);
    }

    // ============ View Functions ============

    function isAuthorizedSigner(address signer) external view returns (bool) {
        return authorizedSigners[signer];
    }

    function isRouteExecuted(bytes32 routeId) external view returns (bool) {
        return executedRoutes[routeId];
    }

    function getUserNonce(address user) external view returns (uint256) {
        return userNonces[user];
    }

    receive() external payable {}
}