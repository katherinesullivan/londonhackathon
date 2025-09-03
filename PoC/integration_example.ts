import { ethers } from 'ethers';
import { CrossChainRouteOptimizer, ScoringModel } from './route-optimizer';

/**
 * Integration example showing how to use the cross-chain routing system
 * This demonstrates the complete flow from frontend to contract execution
 */

// Contract ABIs (simplified)
const ROUTER_ABI = [
  'function initiateSwap(tuple(address,address,uint256,uint256,address,uint256,tuple(tuple(uint256,bytes32,uint64,bool,address,string)[],tuple(address,address,address,uint256,uint256,bytes)[][]),tuple(address,address,address,uint256,uint256,bytes)[],uint8,bytes)) payable returns (bytes32)',
  'function getExpectedOutput(address,address,uint256,tuple) view returns (uint256)',
  'function getSupportedTokens() view returns (address[])',
  'function getSupportedChains() view returns (tuple[])',
  'event SwapInitiated(bytes32 indexed,address indexed,address,address,uint256)',
  'event SwapCompleted(bytes32 indexed,address indexed,uint256)'
];

const ERC20_ABI = [
  'function approve(address,uint256) returns (bool)',
  'function allowance(address,address) view returns (uint256)',
  'function balanceOf(address) view returns (uint256)',
  'function decimals() view returns (uint8)',
  'function symbol() view returns (string)'
];

// Contract addresses (update these with your deployed addresses)
const CONTRACT_ADDRESSES = {
  fuji: {
    chainId: 43113,
    router: '0x0000000000000000000000000000000000000000', // Replace with deployed address
    forwarder: '0x0000000000000000000000000000000000000000', // Replace with deployed address
    tokens: {
      USDC: '0x5425890298aed601595a70AB815c96711a31Bc65',
      WAVAX: '0xd00ae08403B9bbb9124bB305C09058E32C39A48c'
    }
  },
  arbitrumSepolia: {
    chainId: 421614,
    router: '0x0000000000000000000000000000000000000000', // Replace with deployed address
    tokens: {
      USDC: '0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d',
      WETH: '0xE591bf0A0CF924A0674d7792db046B23CEbF5f34'
    }
  }
};

/**
 * CrossChainSwapManager - Main class for managing cross-chain swaps
 */
export class CrossChainSwapManager {
  private optimizer: CrossChainRouteOptimizer;
  private providers: Map<number, ethers.Provider> = new Map();
  private signers: Map<number, ethers.Signer> = new Map();

  constructor() {
    this.optimizer = new CrossChainRouteOptimizer();
    this.initializeProviders();
  }

  /**
   * Initialize providers for supported chains
   */
  private initializeProviders() {
    // Fuji provider
    this.providers.set(43113, new ethers.JsonRpcProvider('https://api.avax-test.network/ext/bc/C/rpc'));
    
    // Arbitrum Sepolia provider  
    this.providers.set(421614, new ethers.JsonRpcProvider('https://sepolia-rollup.arbitrum.io/rpc'));
  }

  /**
   * Connect wallet to specific chain
   */
  async connectWallet(chainId: number, privateKey?: string): Promise<ethers.Signer> {
    const provider = this.providers.get(chainId);
    if (!provider) {
      throw new Error(`Provider not found for chain ${chainId}`);
    }

    let signer: ethers.Signer;
    
    if (privateKey) {
      // For backend/testing use
      signer = new ethers.Wallet(privateKey, provider);
    } else if (typeof window !== 'undefined' && window.ethereum) {
      // For frontend use with MetaMask
      const browserProvider = new ethers.BrowserProvider(window.ethereum);
      
      // Request account access
      await window.ethereum.request({ method: 'eth_requestAccounts' });
      
      // Switch to correct network
      await this.switchNetwork(chainId);
      
      signer = await browserProvider.getSigner();
    } else {
      throw new Error('No wallet connection available');
    }

    this.signers.set(chainId, signer);
    return signer;
  }

  /**
   * Switch MetaMask to specific network
   */
  private async switchNetwork(chainId: number) {
    if (!window.ethereum) return;

    const chainIdHex = `0x${chainId.toString(16)}`;
    
    try {
      await window.ethereum.request({
        method: 'wallet_switchEthereumChain',
        params: [{ chainId: chainIdHex }],
      });
    } catch (switchError: any) {
      // Network not added to MetaMask
      if (switchError.code === 4902) {
        const networkData = this.getNetworkData(chainId);
        await window.ethereum.request({
          method: 'wallet_addEthereumChain',
          params: [networkData],
        });
      } else {
        throw switchError;
      }
    }
  }

  /**
   * Get network data for MetaMask
   */
  private getNetworkData(chainId: number) {
    const networks: Record<number, any> = {
      43113: {
        chainId: '0xa869',
        chainName: 'Avalanche Fuji Testnet',
        nativeCurrency: { name: 'AVAX', symbol: 'AVAX', decimals: 18 },
        rpcUrls: ['https://api.avax-test.network/ext/bc/C/rpc'],
        blockExplorerUrls: ['https://testnet.snowtrace.io/']
      },
      421614: {
        chainId: '0x66eee',
        chainName: 'Arbitrum Sepolia',
        nativeCurrency: { name: 'ETH', symbol: 'ETH', decimals: 18 },
        rpcUrls: ['https://sepolia-rollup.arbitrum.io/rpc'],
        blockExplorerUrls: ['https://sepolia.arbiscan.io/']
      }
    };
    
    return networks[chainId];
  }

  /**
   * Get quote for cross-chain swap
   */
  async getSwapQuote(
    fromChainId: number,
    toChainId: number,
    tokenIn: string,
    tokenOut: string,
    amountIn: string,
    scoringModel: ScoringModel = ScoringModel.MAX_OUTPUT
  ) {
    console.log('🔍 Getting swap quote...');
    
    try {
      const quote = await this.optimizer.findOptimalRoute(
        fromChainId,
        toChainId,
        tokenIn,
        tokenOut,
        amountIn,
        scoringModel
      );
      
      console.log('✅ Quote received:', {
        expectedOutput: ethers.formatUnits(quote.expectedOutput, 6),
        estimatedTime: `${quote.estimatedTime}s`,
        confidence: `${quote.confidence}%`,
        netValue: `$${quote.netValue}`
      });
      
      return quote;
    } catch (error) {
      console.error('❌ Failed to get quote:', error);
      throw error;
    }
  }

  /**
   * Execute cross-chain swap
   */
  async executeSwap(
    fromChainId: number,
    toChainId: number,
    tokenIn: string,
    tokenOut: string,
    amountIn: string,
    recipient?: string,
    slippageBps: number = 500 // 5% default slippage
  ): Promise<{ swapId: string; txHash: string }> {
    console.log('🚀 Executing cross-chain swap...');
    
    // Step 1: Get optimal route
    const quote = await this.getSwapQuote(
      fromChainId,
      toChainId,
      tokenIn,
      tokenOut,
      amountIn
    );
    
    // Step 2: Get signer for source chain
    const signer = this.signers.get(fromChainId);
    if (!signer) {
      throw new Error(`No signer connected for chain ${fromChainId}`);
    }
    
    const signerAddress = await signer.getAddress();
    
    // Step 3: Check and approve token if needed
    await this.ensureTokenApproval(
      fromChainId,
      tokenIn,
      amountIn,
      signer
    );
    
    // Step 4: Prepare swap parameters
    const minAmountOut = this.calculateMinAmountOut(quote.expectedOutput, slippageBps);
    
    const swapParams = {
      tokenIn,
      tokenOut,
      amountIn: ethers.parseUnits(amountIn, 6), // Assuming 6 decimals
      minAmountOut,
      recipient: recipient || signerAddress,
      deadline: Math.floor(Date.now() / 1000) + 3600, // 1 hour
      chainPath: quote.path,
      route: [],
      scoringModel: quote.model,
      extraData: '0x'
    };
    
    // Step 5: Get router contract
    const routerAddress = this.getRouterAddress(fromChainId);
    const routerContract = new ethers.Contract(routerAddress, ROUTER_ABI, signer);
    
    // Step 6: Estimate gas and fees
    const ccipFees = this.estimateCCIPFees(fromChainId, toChainId);
    
    try {
      const gasEstimate = await routerContract.estimateGas.initiateSwap(swapParams, {
        value: ccipFees
      });
      
      console.log(`⛽ Estimated gas: ${gasEstimate}`);
      
      // Step 7: Execute transaction
      const tx = await routerContract.initiateSwap(swapParams, {
        value: ccipFees,
        gasLimit: gasEstimate * 120n / 100n // 20% buffer
      });
      
      console.log(`📝 Transaction sent: ${tx.hash}`);
      
      // Step 8: Wait for confirmation and extract swap ID
      const receipt = await tx.wait();
      console.log(`✅ Transaction confirmed in block ${receipt.blockNumber}`);
      
      // Extract swap ID from events
      const swapInitiatedEvent = receipt.logs.find((log: any) => {
        try {
          const decoded = routerContract.interface.parseLog(log);
          return decoded?.name === 'SwapInitiated';
        } catch {
          return false;
        }
      });
      
      let swapId = '';
      if (swapInitiatedEvent) {
        const decoded = routerContract.interface.parseLog(swapInitiatedEvent);
        swapId = decoded?.args[0] || '';
      }
      
      console.log(`🆔 Swap ID: ${swapId}`);
      
      return {
        swapId,
        txHash: tx.hash
      };
      
    } catch (error) {
      console.error('❌ Swap execution failed:', error);
      throw error;
    }
  }

  /**
   * Monitor swap completion
   */
  async monitorSwap(
    swapId: string,
    toChainId: number,
    recipient: string,
    tokenOut: string,
    onProgress?: (status: string) => void
  ): Promise<boolean> {
    console.log(`🔍 Monitoring swap ${swapId}...`);
    
    const provider = this.providers.get(toChainId);
    if (!provider) {
      throw new Error(`Provider not found for chain ${toChainId}`);
    }
    
    const tokenContract = new ethers.Contract(tokenOut, ERC20_ABI, provider);
    const initialBalance = await tokenContract.balanceOf(recipient);
    
    let attempts = 0;
    const maxAttempts = 60; // 10 minutes
    
    while (attempts < maxAttempts) {
      if (onProgress) {
        onProgress(`Checking... (${attempts + 1}/${maxAttempts})`);
      }
      
      await new Promise(resolve => setTimeout(resolve, 10000)); // Wait 10s
      
      const currentBalance = await tokenContract.balanceOf(recipient);
      
      if (currentBalance > initialBalance) {
        const received = currentBalance - initialBalance;
        const decimals = await tokenContract.decimals();
        
        console.log(`🎉 Swap completed! Received ${ethers.formatUnits(received, decimals)} tokens`);
        
        if (onProgress) {
          onProgress(`Completed! Received ${ethers.formatUnits(received, decimals)} tokens`);
        }
        
        return true;
      }
      
      attempts++;
    }
    
    console.log('⚠️ Swap monitoring timed out');
    if (onProgress) {
      onProgress('Monitoring timed out - check manually');
    }
    
    return false;
  }

  /**
   * Ensure token approval for router
   */
  private async ensureTokenApproval(
    chainId: number,
    tokenAddress: string,
    amount: string,
    signer: ethers.Signer
  ) {
    const routerAddress = this.getRouterAddress(chainId);
    const tokenContract = new ethers.Contract(tokenAddress, ERC20_ABI, signer);
    
    const currentAllowance = await tokenContract.allowance(
      await signer.getAddress(),
      routerAddress
    );
    
    const requiredAmount = ethers.parseUnits(amount, 6); // Assuming 6 decimals
    
    if (currentAllowance < requiredAmount) {
      console.log('🔓 Approving token...');
      const approveTx = await tokenContract.approve(routerAddress, requiredAmount);
      await approveTx.wait();
      console.log('✅ Token approved');
    }
  }

  /**
   * Calculate minimum amount out with slippage
   */
  private calculateMinAmountOut(expectedOutput: string, slippageBps: number): bigint {
    const expected = ethers.parseUnits(expectedOutput, 6);
    const slippageMultiplier = BigInt(10000 - slippageBps);
    return expected * slippageMultiplier / 10000n;
  }

  /**
   * Estimate CCIP fees
   */
  private estimateCCIPFees(fromChainId: number, toChainId: number): bigint {
    // Simplified fee estimation - in production, query actual CCIP router
    if (fromChainId === toChainId) {
      return 0n; // No cross-chain fees for same chain
    }
    
    // Base CCIP fees (approximate)
    return ethers.parseEther('0.01'); // 0.01 ETH/AVAX
  }

  /**
   * Get router address for chain
   */
  private getRouterAddress(chainId: number): string {
    if (chainId === 43113) {
      return CONTRACT_ADDRESSES.fuji.router;
    } else if (chainId === 421614) {
      return CONTRACT_ADDRESSES.arbitrumSepolia.router;
    }
    
    throw new Error(`No router configured for chain ${chainId}`);
  }

  /**
   * Get supported tokens for chain
   */
  async getSupportedTokens(chainId: number): Promise<Array<{address: string, symbol: string, decimals: number}>> {
    const provider = this.providers.get(chainId);
    if (!provider) {
      throw new Error(`Provider not found for chain ${chainId}`);
    }

    const routerAddress = this.getRouterAddress(chainId);
    const routerContract = new ethers.Contract(routerAddress, ROUTER_ABI, provider);
    
    try {
      const tokenAddresses = await routerContract.getSupportedTokens();
      
      const tokens = await Promise.all(
        tokenAddresses.map(async (address: string) => {
          const tokenContract = new ethers.Contract(address, ERC20_ABI, provider);
          const [symbol, decimals] = await Promise.all([
            tokenContract.symbol(),
            tokenContract.decimals()
          ]);
          
          return { address, symbol, decimals };
        })
      );
      
      return tokens;
    } catch (error) {
      console.error('Failed to get supported tokens:', error);
      return [];
    }
  }
}

// Example usage for frontend integration
export class SwapWidget {
  private swapManager: CrossChainSwapManager;
  
  constructor() {
    this.swapManager = new CrossChainSwapManager();
  }

  /**
   * Initialize the swap widget
   */
  async initialize() {
    // Connect to MetaMask
    if (typeof window !== 'undefined' && window.ethereum) {
      try {
        await this.swapManager.connectWallet(43113); // Connect to Fuji first
        console.log('✅ Wallet connected to Fuji');
      } catch (error) {
        console.error('Failed to connect wallet:', error);
      }
    }
  }

  /**
   * Handle swap execution from UI
   */
  async handleSwap(
    fromChain: number,
    toChain: number,
    tokenIn: string,
    tokenOut: string,
    amount: string,
    onProgress: (status: string) => void
  ) {
    try {
      onProgress('Connecting to source chain...');
      await this.swapManager.connectWallet(fromChain);
      
      onProgress('Getting quote...');
      const quote = await this.swapManager.getSwapQuote(
        fromChain,
        toChain,
        tokenIn,
        tokenOut,
        amount
      );
      
      onProgress('Executing swap...');
      const { swapId, txHash } = await this.swapManager.executeSwap(
        fromChain,
        toChain,
        tokenIn,
        tokenOut,
        amount
      );
      
      onProgress(`Swap initiated! TX: ${txHash}`);
      
      // Monitor completion
      const recipient = await (await this.swapManager.connectWallet(fromChain)).getAddress();
      
      onProgress('Monitoring swap completion...');
      const completed = await this.swapManager.monitorSwap(
        swapId,
        toChain,
        recipient,
        tokenOut,
        onProgress
      );
      
      if (completed) {
        onProgress('Swap completed successfully! 🎉');
      } else {
        onProgress('Swap monitoring timed out - check manually');
      }
      
    } catch (error) {
      console.error('Swap failed:', error);
      onProgress(`Swap failed: ${error instanceof Error ? error.message : 'Unknown error'}`);
    }
  }
}

// Export for use in frontend applications
export { ScoringModel };

// Example usage
async function exampleUsage() {
  const swapManager = new CrossChainSwapManager();
  
  // Connect wallet with private key (for testing) 
  const privateKey = '0x56289e99c94b6912bfc12adc093c9b51124f0dc54ac7a766b2bc5ccf558d8027';
  await swapManager.connectWallet(421614, privateKey); // Arbitrum Sepolia
  
  // Execute swap from Arbitrum to Fuji
  const result = await swapManager.executeSwap(
    421614, // From Arbitrum Sepolia
    43113,  // To Fuji C-Chain  
    '0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d', // ARB USDC
    '0x5425890298aed601595a70AB815c96711a31Bc65', // FUJI USDC
    '1' // 1 USDC
  );
  
  console.log('Swap result:', result);
}

// Uncomment to run example
// exampleUsage().catch(console.error);