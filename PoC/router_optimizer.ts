import { ethers } from 'ethers';
import axios from 'axios';

// Types matching the Solidity structs
interface ChainInfo {
  chainId: number;
  avalancheBlockchainID: string;
  chainlinkChainSelector: string;
  isAvalancheChain: boolean;
  routerAddress: string;
  name: string;
}

interface RouteStep {
  dexRouter: string;
  tokenIn: string;
  tokenOut: string;
  expectedAmountOut: string;
  estimatedGas: string;
  extraData: string;
}

interface ChainPath {
  chains: ChainInfo[];
  stepsPerChain: RouteStep[][];
}

interface RouteQuote {
  expectedOutput: string;
  estimatedGasCost: string;
  estimatedTime: string;
  confidence: number;
  path: ChainPath;
  netValue: string;
  model: ScoringModel;
}

enum ScoringModel {
  MAX_OUTPUT = 0,
  FASTEST_ROUTE = 1
}

interface SwapParams {
  tokenIn: string;
  tokenOut: string;
  amountIn: string;
  minAmountOut: string;
  recipient: string;
  deadline: number;
  chainPath: ChainPath;
  route: RouteStep[];
  scoringModel: ScoringModel;
  extraData: string;
}

// Configuration for different chains
const CHAIN_CONFIG = {
  // Avalanche Fuji C-Chain
  43113: {
    name: 'Avalanche Fuji C-Chain',
    rpc: 'https://api.avax-test.network/ext/bc/C/rpc',
    isAvalancheChain: true,
    avalancheBlockchainID: '0x7fc93d85c6d62c5b2ac0b519c87010ea5294012d1e407030d6acd0021cac10d5',
    chainlinkChainSelector: '14767482510784806043',
    dexRouters: [
      '0x2D99ABD9008Dc933ff5c0CD271B88309593aB921', // TraderJoe V2
      '0x60aE616a2155Ee3d9A68541Ba4544862310933d4'  // Pangolin
    ],
    tokens: {
      USDC: '0x5425890298aed601595a70AB815c96711a31Bc65',
      WAVAX: '0xd00ae08403B9bbb9124bB305C09058E32C39A48c'
    }
  },
  // Arbitrum Sepolia
  421614: {
    name: 'Arbitrum Sepolia',
    rpc: 'https://sepolia-rollup.arbitrum.io/rpc',
    isAvalancheChain: false,
    chainlinkChainSelector: '3478487238524512106',
    dexRouters: [
      '0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D', // Uniswap V2
      '0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F'  // SushiSwap
    ],
    tokens: {
      USDC: '0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d',
      WETH: '0xE591bf0A0CF924A0674d7792db046B23CEbF5f34'
    }
  }
} as const;

/**
 * Cross-Chain Route Optimizer
 * Calculates optimal routes using two scoring models:
 * 1. MAX_OUTPUT - Maximizes net value after all costs
 * 2. FASTEST_ROUTE - Optimizes for speed of execution
 */
export class CrossChainRouteOptimizer {
  private providers: Map<number, ethers.JsonRpcProvider> = new Map();
  private priceCache: Map<string, number> = new Map();
  private gasCache: Map<string, number> = new Map();

  constructor() {
    // Initialize providers for each chain
    for (const [chainId, config] of Object.entries(CHAIN_CONFIG)) {
      this.providers.set(
        parseInt(chainId), 
        new ethers.JsonRpcProvider(config.rpc)
      );
    }
  }

  /**
   * Find optimal route between tokens across chains
   */
  async findOptimalRoute(
    fromChain: number,
    toChain: number,
    tokenIn: string,
    tokenOut: string,
    amountIn: string,
    scoringModel: ScoringModel = ScoringModel.MAX_OUTPUT
  ): Promise<RouteQuote> {
    console.log(`Finding optimal route: ${fromChain} -> ${toChain}`);
    console.log(`Tokens: ${tokenIn} -> ${tokenOut}`);
    console.log(`Amount: ${amountIn}`);
    console.log(`Model: ${ScoringModel[scoringModel]}`);

    // Generate possible routes
    const routes = await this.generateRoutes(fromChain, toChain, tokenIn, tokenOut);
    
    // Score and rank routes
    const scoredRoutes = await Promise.all(
      routes.map(route => this.scoreRoute(route, amountIn, scoringModel))
    );

    // Select best route based on scoring model
    const bestRoute = this.selectBestRoute(scoredRoutes, scoringModel);
    
    if (!bestRoute) {
      throw new Error('No viable route found');
    }

    return bestRoute;
  }

  /**
   * Generate possible routes between chains
   */
  private async generateRoutes(
    fromChain: number,
    toChain: number,
    tokenIn: string,
    tokenOut: string
  ): Promise<ChainPath[]> {
    const routes: ChainPath[] = [];

    // Same chain route
    if (fromChain === toChain) {
      const route = await this.generateSameChainRoute(fromChain, tokenIn, tokenOut);
      if (route) routes.push(route);
    } else {
      // Cross-chain routes
      const crossChainRoutes = await this.generateCrossChainRoutes(
        fromChain, toChain, tokenIn, tokenOut
      );
      routes.push(...crossChainRoutes);
    }

    return routes;
  }

  /**
   * Generate same-chain route
   */
  private async generateSameChainRoute(
    chainId: number,
    tokenIn: string,
    tokenOut: string
  ): Promise<ChainPath | null> {
    const config = CHAIN_CONFIG[chainId as keyof typeof CHAIN_CONFIG];
    if (!config) return null;

    const chainInfo: ChainInfo = {
      chainId,
      avalancheBlockchainID: config.avalancheBlockchainID || '',
      chainlinkChainSelector: config.chainlinkChainSelector || '',
      isAvalancheChain: config.isAvalancheChain,
      routerAddress: '', // Will be set by the router contract
      name: config.name
    };

    // Generate direct swap step
    const directStep = await this.generateSwapStep(chainId, tokenIn, tokenOut);
    
    return {
      chains: [chainInfo],
      stepsPerChain: [directStep ? [directStep] : []]
    };
  }

  /**
   * Generate cross-chain routes
   */
  private async generateCrossChainRoutes(
    fromChain: number,
    toChain: number,
    tokenIn: string,
    tokenOut: string
  ): Promise<ChainPath[]> {
    const routes: ChainPath[] = [];

    // Direct bridge route
    const directRoute = await this.generateDirectBridgeRoute(
      fromChain, toChain, tokenIn, tokenOut
    );
    if (directRoute) routes.push(directRoute);

    // Hub route through Fuji C-Chain (if not already involved)
    if (fromChain !== 43113 && toChain !== 43113) {
      const hubRoute = await this.generateHubRoute(
        fromChain, toChain, tokenIn, tokenOut
      );
      if (hubRoute) routes.push(hubRoute);
    }

    return routes;
  }

  /**
   * Generate direct bridge route
   */
  private async generateDirectBridgeRoute(
    fromChain: number,
    toChain: number,
    tokenIn: string,
    tokenOut: string
  ): Promise<ChainPath | null> {
    const fromConfig = CHAIN_CONFIG[fromChain as keyof typeof CHAIN_CONFIG];
    const toConfig = CHAIN_CONFIG[toChain as keyof typeof CHAIN_CONFIG];
    
    if (!fromConfig || !toConfig) return null;

    // Create chain infos
    const fromChainInfo: ChainInfo = {
      chainId: fromChain,
      avalancheBlockchainID: fromConfig.avalancheBlockchainID || '',
      chainlinkChainSelector: fromConfig.chainlinkChainSelector || '',
      isAvalancheChain: fromConfig.isAvalancheChain,
      routerAddress: '',
      name: fromConfig.name
    };

    const toChainInfo: ChainInfo = {
      chainId: toChain,
      avalancheBlockchainID: toConfig.avalancheBlockchainID || '',
      chainlinkChainSelector: toConfig.chainlinkChainSelector || '',
      isAvalancheChain: toConfig.isAvalancheChain,
      routerAddress: '',
      name: toConfig.name
    };

    // Generate steps for each chain
    const fromSteps: RouteStep[] = [];
    const toSteps: RouteStep[] = [];

    // Source chain: swap to bridgeable token if needed
    const bridgeToken = this.getBridgeToken(fromChain, toChain);
    if (tokenIn !== bridgeToken) {
      const swapStep = await this.generateSwapStep(fromChain, tokenIn, bridgeToken);
      if (swapStep) fromSteps.push(swapStep);
    }

    // Destination chain: swap from bridge token to target if needed
    if (bridgeToken !== tokenOut) {
      const swapStep = await this.generateSwapStep(toChain, bridgeToken, tokenOut);
      if (swapStep) toSteps.push(swapStep);
    }

    return {
      chains: [fromChainInfo, toChainInfo],
      stepsPerChain: [fromSteps, toSteps]
    };
  }

  /**
   * Generate hub route through Fuji C-Chain
   */
  private async generateHubRoute(
    fromChain: number,
    toChain: number,
    tokenIn: string,
    tokenOut: string
  ): Promise<ChainPath | null> {
    const fujiChainInfo: ChainInfo = {
      chainId: 43113,
      avalancheBlockchainID: '0x7fc93d85c6d62c5b2ac0b519c87010ea5294012d1e407030d6acd0021cac10d5',
      chainlinkChainSelector: '14767482510784806043',
      isAvalancheChain: true,
      routerAddress: '',
      name: 'Avalanche Fuji C-Chain'
    };

    // Generate route: fromChain -> Fuji -> toChain
    const fromToFuji = await this.generateDirectBridgeRoute(fromChain, 43113, tokenIn, tokenOut);
    const fujiToTarget = await this.generateDirectBridgeRoute(43113, toChain, tokenIn, tokenOut);

    if (!fromToFuji || !fujiToTarget) return null;

    // Combine routes
    return {
      chains: [fromToFuji.chains[0], fujiChainInfo, fujiToTarget.chains[1]],
      stepsPerChain: [
        fromToFuji.stepsPerChain[0],
        [], // No steps on Fuji (just forwarding)
        fujiToTarget.stepsPerChain[1]
      ]
    };
  }

  /**
   * Generate swap step for DEX
   */
  private async generateSwapStep(
    chainId: number,
    tokenIn: string,
    tokenOut: string
  ): Promise<RouteStep | null> {
    const config = CHAIN_CONFIG[chainId as keyof typeof CHAIN_CONFIG];
    if (!config) return null;

    // Find best DEX router
    let bestRouter = '';
    let bestOutput = '0';
    let bestGas = '150000';

    for (const router of config.dexRouters) {
      try {
        const output = await this.getExpectedOutput(chainId, router, tokenIn, tokenOut, '1000000'); // 1 USDC
        if (ethers.parseUnits(output) > ethers.parseUnits(bestOutput)) {
          bestRouter = router;
          bestOutput = output;
        }
      } catch (error) {
        console.log(`DEX ${router} failed for pair ${tokenIn}/${tokenOut}`);
      }
    }

    if (!bestRouter) return null;

    return {
      dexRouter: bestRouter,
      tokenIn,
      tokenOut,
      expectedAmountOut: bestOutput,
      estimatedGas: bestGas,
      extraData: '0x'
    };
  }

  /**
   * Score a route based on the selected model
   */
  private async scoreRoute(
    route: ChainPath,
    amountIn: string,
    model: ScoringModel
  ): Promise<RouteQuote> {
    const estimatedOutput = await this.calculateExpectedOutput(route, amountIn);
    const estimatedGas = this.calculateEstimatedGas(route);
    const estimatedTime = this.calculateEstimatedTime(route);
    const confidence = this.calculateConfidence(route);
    
    // Get USD values for net value calculation
    const outputValueUSD = await this.getUSDValue(route.chains[route.chains.length - 1].chainId, '', estimatedOutput);
    const gasCostUSD = await this.calculateGasCostUSD(route, estimatedGas);
    
    const netValue = Math.max(0, outputValueUSD - gasCostUSD).toString();

    return {
      expectedOutput: estimatedOutput,
      estimatedGasCost: estimatedGas,
      estimatedTime: estimatedTime.toString(),
      confidence,
      path: route,
      netValue,
      model
    };
  }

  /**
   * Select best route based on scoring model
   */
  private selectBestRoute(routes: RouteQuote[], model: ScoringModel): RouteQuote | null {
    if (routes.length === 0) return null;

    return routes.reduce((best, current) => {
      if (model === ScoringModel.MAX_OUTPUT) {
        // Choose route with highest net value
        return parseFloat(current.netValue) > parseFloat(best.netValue) ? current : best;
      } else {
        // Choose fastest route
        return parseInt(current.estimatedTime) < parseInt(best.estimatedTime) ? current : best;
      }
    });
  }

  /**
   * Calculate expected output for a route
   */
  private async calculateExpectedOutput(route: ChainPath, amountIn: string): Promise<string> {
    let currentAmount = amountIn;
    
    for (let i = 0; i < route.stepsPerChain.length; i++) {
      const steps = route.stepsPerChain[i];
      
      for (const step of steps) {
        // Simulate swap
        try {
          currentAmount = await this.getExpectedOutput(
            route.chains[i].chainId,
            step.dexRouter,
            step.tokenIn,
            step.tokenOut,
            currentAmount
          );
        } catch {
          // Apply default slippage of 0.5%
          currentAmount = (parseFloat(currentAmount) * 0.995).toString();
        }
      }
    }
    
    return currentAmount;
  }

  /**
   * Calculate estimated gas for route
   */
  private calculateEstimatedGas(route: ChainPath): string {
    let totalGas = 100000; // Base gas

    // Add gas for each chain
    for (let i = 0; i < route.chains.length; i++) {
      const steps = route.stepsPerChain[i];
      
      // Add gas for each swap
      totalGas += steps.length * 120000;
      
      // Add gas for cross-chain operations
      if (i > 0) {
        totalGas += route.chains[i].isAvalancheChain ? 200000 : 300000; // Teleporter vs CCIP
      }
    }

    return totalGas.toString();
  }

  /**
   * Calculate estimated time for route execution
   */
  private calculateEstimatedTime(route: ChainPath): number {
    let totalTime = 30; // Base 30 seconds

    for (let i = 0; i < route.chains.length; i++) {
      const steps = route.stepsPerChain[i];
      
      // Add time for each swap (15 seconds each)
      totalTime += steps.length * 15;
      
      // Add time for cross-chain operations
      if (i > 0) {
        totalTime += route.chains[i].isAvalancheChain ? 60 : 300; // Teleporter vs CCIP
      }
    }

    return totalTime;
  }

  /**
   * Calculate confidence score for route
   */
  private calculateConfidence(route: ChainPath): number {
    let confidence = 100;

    // Reduce confidence for each additional chain
    confidence -= (route.chains.length - 1) * 10;

    // Reduce confidence for each swap step
    const totalSteps = route.stepsPerChain.reduce((sum, steps) => sum + steps.length, 0);
    confidence -= totalSteps * 5;

    return Math.max(60, confidence); // Minimum 60% confidence
  }

  /**
   * Get expected output from DEX
   */
  private async getExpectedOutput(
    chainId: number,
    router: string,
    tokenIn: string,
    tokenOut: string,
    amountIn: string
  ): Promise<string> {
    // This would integrate with actual DEX routers
    // For demo purposes, apply a 0.3% fee
    const amountOut = parseFloat(amountIn) * 0.997;
    return amountOut.toString();
  }

  /**
   * Get USD value of token amount
   */
  private async getUSDValue(chainId: number, token: string, amount: string): Promise<number> {
    // This would integrate with price feeds like CoinGecko
    // For demo purposes, assume 1:1 USD conversion
    return parseFloat(amount);
  }

  /**
   * Calculate gas cost in USD
   */
  private async calculateGasCostUSD(route: ChainPath, estimatedGas: string): Promise<number> {
    // This would calculate actual gas costs based on current gas prices
    // For demo purposes, assume $5 per cross-chain swap
    const crossChainSteps = route.chains.length - 1;
    return crossChainSteps * 5 + 2; // Base $2 + $5 per cross-chain step
  }

  /**
   * Get appropriate bridge token for chain pair
   */
  private getBridgeToken(fromChain: number, toChain: number): string {
    const fromConfig = CHAIN_CONFIG[fromChain as keyof typeof CHAIN_CONFIG];
    const toConfig = CHAIN_CONFIG[toChain as keyof typeof CHAIN_CONFIG];
    
    // Prefer USDC for bridging
    if (fromConfig?.tokens.USDC && toConfig?.tokens.USDC) {
      return fromConfig.tokens.USDC;
    }
    
    // Fallback to first available token
    return Object.values(fromConfig?.tokens || {})[0] || '';
  }

  /**
   * Sign route quote with private key
   */
  signRouteQuote(quote: RouteQuote, privateKey: string): string {
    const wallet = new ethers.Wallet(privateKey);
    
    const messageHash = ethers.keccak256(
      ethers.AbiCoder.defaultAbiCoder().encode(
        ['uint256', 'uint256', 'uint256', 'uint256', 'uint256', 'uint8', 'uint256'],
        [
          quote.expectedOutput,
          quote.estimatedGasCost,
          quote.estimatedTime,
          quote.confidence,
          quote.netValue,
          quote.model,
          Math.floor(Date.now() / 100000) // Time-based nonce
        ]
      )
    );
    
    return wallet.signMessageSync(ethers.getBytes(messageHash));
  }
}

// Example usage
async function example() {
  const optimizer = new CrossChainRouteOptimizer();
  
  try {
    // Find optimal route from Arbitrum Sepolia to Avalanche Fuji
    const quote = await optimizer.findOptimalRoute(
      421614, // Arbitrum Sepolia
      43113,  // Avalanche Fuji
      '0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d', // ARB USDC
      '0x5425890298aed601595a70AB815c96711a31Bc65', // FUJI USDC
      '1000000', // 1 USDC
      ScoringModel.MAX_OUTPUT
    );
    
    console.log('Optimal route found:');
    console.log(`Expected output: ${quote.expectedOutput}`);
    console.log(`Estimated gas: ${quote.estimatedGasCost}`);
    console.log(`Estimated time: ${quote.estimatedTime}s`);
    console.log(`Confidence: ${quote.confidence}%`);
    console.log(`Net value: $${quote.netValue}`);
    
    // Sign the quote
    const privateKey = '0x' + '56289e99c94b6912bfc12adc093c9b51124f0dc54ac7a766b2bc5ccf558d8027';
    const signature = optimizer.signRouteQuote(quote, privateKey);
    console.log(`Signature: ${signature}`);
    
  } catch (error) {
    console.error('Route optimization failed:', error);
  }
}

// Run example if this file is executed directly
if (require.main === module) {
  example();
}