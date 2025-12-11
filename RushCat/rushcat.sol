// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

interface IPancakeRouter02 {
    function factory() external pure returns (address);
    function WETH() external pure returns (address);
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external;

    function addLiquidityETH(
        address token,
        uint amountTokenDesired,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline
    ) external payable returns (uint amountToken, uint amountETH, uint liquidity);
}

/**
 * @title RushCat
 * @notice ERC20/BEP20 токен з buy/sell fee на DEX-парах.
 * - Фіксований supply 1B
 * - Немає blacklist/honeypot
 * - Фі (0–5%) йде в токенах на контракт,
 *   контракт автоматично свапить їх у BNB і шле на feeRecipient.
 */
 contract RushCat is ERC20, Ownable {
    /// @dev is use testnet
    bool public isTesting = true;

    /// @dev Fee to bps (100 = 1%, 500 = 5%)
    uint16 public buyRecipientFee;
    uint16 public buyLiquidityFee;
    uint16 public buyFeeBasicPoints;

    uint16 public sellRecipientFee;
    uint16 public sellLiquidityFee;
    uint16 public sellFeeBasicPoints;

    uint16 private constant MAX_FEE_BASIC_POINTS = 500; // 5%

    /// @dev Address when send BnB after swap fee tokens
    address public feeRecipient;

    /// @dev LIMITS (Anti BOT Shield)
    bool public limitsInEffect = true; // if limits will be work
    bool public tradingActive = false; // If trading active now

    uint256 public maxTransactionAmount;
    uint256 public maxWallet;

    // anti whale limits (1% from all supply)
    uint256 public whaleSellThreshold;

    /// @dev Address existed fee;
    mapping(address => bool) public isExcludedFromFees;
    /// @dev addres exluded from limits (admin, pair)
    mapping (address => bool) public isExcludedFromLimits;
    /// @dev Address DEx pair (AMM)
    mapping(address => bool) public automatedMarketMakerPairs;

    /// @dev PancakeSwap router and main pair for swap
    IPancakeRouter02 public immutable pancakeRouter;
    address public pancakePair;

    /// @dev Settings for auto-swap fee tokent to BnB
    bool public swapEnabled = true;
    bool private inSwap;
    uint256 public swapTokensAtAmount; // upper limit for swap, start swapping

    // @dev Events
    event SwapAndLiquidity(uint256 tokenSwapped, uint256 ethReceived, uint256 tokensIntoLiquidity);
    event FeeRecipientUpdate(address indexed newRecipient);
    event FeesUpdate(uint16 buyFeeBps, uint16 sellFeeBps);
    event AutomatedMarketMarkerPairsSet(address indexed  pair, bool indexed value);
    event ExcludedFromFees(address indexed account, bool isExcluded);
    event SwapTokensForBnB(uint256 tokenAmount);
    event TradingEnable();
    event LimitsRemoved();
    event WhaleTaxTriggered(address indexed sender, uint256 amount);

    constructor() ERC20("RushCat", "RUSHCAT") Ownable(msg.sender) {
        uint256 supply = 1_000_000_000 * 10 ** decimals();
        // start setting fee 1.5% for  buy/sell
        feeRecipient = msg.sender;

        buyRecipientFee = 100;
        buyLiquidityFee = 50;
        buyFeeBasicPoints = buyLiquidityFee + buyRecipientFee;
        
        sellRecipientFee = 100;
        sellLiquidityFee = 50;
        sellFeeBasicPoints = sellLiquidityFee + sellRecipientFee;

        // PancakeSwap V2 router to BnB Chain
        // for testnet use address: 0xD99D1c33F9fC3444f8101754aBC46c52416550D1
        pancakeRouter = IPancakeRouter02(
            isTesting ? 0xD99D1c33F9fC3444f8101754aBC46c52416550D1 : 0x10ED43C718714eb63d5aA57B78B54704E256024E
        );

        // exckuded from fee 
        isExcludedFromFees[msg.sender] = true;
        isExcludedFromFees[address(this)] = true;

        isExcludedFromLimits[msg.sender] = true;
        isExcludedFromLimits[address(this)] = true;
        isExcludedFromLimits[address(0)] = true;
        isExcludedFromLimits[address(0xdead)] = true;
        isExcludedFromLimits[address(pancakeRouter)] = true;

        // setting limits (Anti-Sniper)
        // at start max transaction 1%, max wallet 2%
        maxTransactionAmount = supply * 1 / 100;
        maxWallet = supply * 2 / 100;

        // setting limits (Anti-Whale)
        // at start max transaction 1%, max wallet 5%
        whaleSellThreshold = supply * 1 / 100;

        // upper limit value for auto swap (0.1% from supply)
        swapTokensAtAmount = supply * 5 / 10000; // 0.05% from supply

        _mint(msg.sender, supply);
    }

    receive() external payable { }

     /**
    * @dev OpenZeppelin ERC20 v5 user a _update not use _transfer
    * logic for fee + auto-swap
    **/
    function _update(address from, address to, uint256 amount) internal override {
        // mint/burn or address without fee - simple transfer
        if(
            from == address(0) ||
            to == address(0) ||
            isExcludedFromFees[from] ||
            isExcludedFromFees[to]
        ) {
            super._update(from, to, amount);
            return;
        }

        // check limits (Anti-Sniper)
        if(limitsInEffect) {
            // is trading not active
            if(!tradingActive) {
                // transfer can open for owner or exluded fee address (ext. liquidity adds)
                require(
                    isExcludedFromLimits[from] || isExcludedFromLimits[to],
                    "Trading is not active!"
                );
            }

            // checkin when buy (Pair -> User)
            if(automatedMarketMakerPairs[from] && !isExcludedFromLimits[to]) {
                require(amount <= maxTransactionAmount, "Buy transfer amount exceeds the maxTransactionAmount.");
                require(amount + balanceOf(to) <= maxWallet, "Max wallet exceeded");
            }
            // checking when sell (User -> Pair)
            else if(automatedMarketMakerPairs[to] && !isExcludedFromLimits[from]) {
                require(amount <= maxTransactionAmount, "Sell transfer amount exceeds the maxTransactionAmount.");
            }
            // simple checking trading (User -> User)
            else if(!isExcludedFromLimits[to]) {
                require(amount + balanceOf(to) <= maxWallet, "Max wallet exceeded");
            }
        } 

        // === SWAP LOGIC ===
        // excluded fee for admins
        // Swap tokens to BnB (only when sale)
        uint256 contractTokenBalance = balanceOf(address(this));
        bool canSwap = contractTokenBalance >= swapTokensAtAmount;

        // try auto-swap first than use sell transaction
        if(
            canSwap &&
            swapEnabled &&
            !inSwap &&
            pancakePair != address(0) &&
            automatedMarketMakerPairs[to]
        ) {
            uint256 maxSwap = swapTokensAtAmount * 20;
            if (contractTokenBalance > maxSwap) {
                contractTokenBalance = maxSwap;
            }
            _swapTokensForBnB(contractTokenBalance);
        }
        
        // === FEE CALCULATION ===
        uint256 feeBps;
        // if from AMM pir than buy (from Pair -> User)
        if (automatedMarketMakerPairs[from]) {
            feeBps = (amount * buyFeeBasicPoints) / 10000;
            }
        // else to AMM pair than sell (User -> Pair)
        else if(automatedMarketMakerPairs[to]) {
            if(amount >= whaleSellThreshold) {
                feeBps = (amount * MAX_FEE_BASIC_POINTS) / 10000; // set 5% fee
                emit WhaleTaxTriggered(from , amount);
            } else {
                feeBps = (amount * sellFeeBasicPoints) / 10000;
            }
            
        }

        if(feeBps > 0) {
            // fee send to contract (than swap to BnB)
            super._update(from, address(this), feeBps);
            amount -= feeBps;
        }

        super._update(from, to, amount);
    }

     /// @dev inside swap tokens to BnB and than send BnB to feeRecipient address
    function _swapTokensForBnB(uint256 tokenAmount) private  {
        if(tokenAmount == 0) return;
        if(feeRecipient == address(0)) return;

        inSwap = true;

        uint256 totalShares = (buyLiquidityFee + sellLiquidityFee) + (buyRecipientFee + sellRecipientFee);
        if(totalShares == 0) {
            inSwap = false;
            return;
        }
        uint256 liquidityTokens = (tokenAmount * (buyLiquidityFee + sellLiquidityFee)) / totalShares / 2;
        uint256 tokenToSwap = tokenAmount - liquidityTokens;

        uint256 initialETHBalance = address(this).balance;
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = pancakeRouter.WETH(); 

        _approve(address(this), address(pancakeRouter), tokenAmount);

        // min inside = 0
        try pancakeRouter.swapExactTokensForETHSupportingFeeOnTransferTokens(
            tokenToSwap,
            0, // accept any amount of ETH
            path,
            feeRecipient,
            block.timestamp
        ) {} catch {
            inSwap = false;
            return;
        }

        uint256 ethBalance = address(this).balance - initialETHBalance;

        uint256 totalETHShare = totalShares - ((buyLiquidityFee + sellLiquidityFee) / 2);
        uint256 ethForLiquidity = (ethBalance * ((buyLiquidityFee + sellLiquidityFee) / 2)) / totalETHShare;

        uint256 ethForRecipient = ethBalance - ethForLiquidity;   

        if(ethForRecipient > 0) {
            (bool success, ) = payable(feeRecipient).call{value: ethForRecipient}("");
            require(success, "Transfer failed");
        }

        if(
            liquidityTokens > 0 &&
            ethForLiquidity > 0
        ) {
            addLiquidity(liquidityTokens, ethForLiquidity);
        }
    
        inSwap = false;
    }

    function addLiquidity(uint256 tokenAmount, uint256 ethAmount) private {
        _approve(address(this), address(pancakeRouter), tokenAmount);
        try pancakeRouter.addLiquidityETH{value: ethAmount}(
            address(this),
            tokenAmount,
            0,
            0,
            feeRecipient, // send to owner LP tokens
            block.timestamp
        ) {
            emit SwapAndLiquidity(tokenAmount, ethAmount, tokenAmount);
        } catch {}
    }

    // ===== ADMIN FUNCTIONS ===== 

    /// @notice set pair address (PancakeSwap pair) like AMM pair
    function setAutomatedMarketMarkerPair(address pair, bool value) external onlyOwner {
        require(pair != address(0), "Zero address");
        automatedMarketMakerPairs[pair] = value;
        isExcludedFromLimits[pair] = value;

        // firs need add pair like main pair for sell/fee
        if (value) {
            pancakePair = pair;
        }

        emit AutomatedMarketMarkerPairsSet(pair, value);
    }

    /// @notice activate trading (Anti-Sniper: enable when all in token is ready)
    function enableTrading() external onlyOwner {
        require(!tradingActive, "Trading already active!");
        tradingActive = true;
        emit TradingEnable();
    }

    /// @notice remove all limits (after start)
    function removeLimits() external onlyOwner {
        limitsInEffect = false;
        emit LimitsRemoved();
    }

    /// @notice change address fe recipient
    function setFeeRecipient(address _recipient) external onlyOwner {
        require(_recipient != address(0), "Zero address");
        feeRecipient = _recipient;
        emit  FeeRecipientUpdate((_recipient));
    }

    /// @notice update limits (not a lower a 0.5%, without block trading
    function updateLimits(uint256 _maxTx, uint256 _maxWallet) external onlyOwner {
        _maxTx = _maxTx * 10 ** decimals();
        _maxWallet = _maxWallet * 10 ** decimals();

        require(_maxTx >= (totalSupply() * 5 / 1000), "Limits to low");
        
        maxTransactionAmount = _maxTx;
        maxWallet = _maxWallet;
    }

    /// @notice change whale epper limit
    function setWhaleSellThreshold(uint256 amount) external onlyOwner {
        amount = amount * 10 ** decimals();
        require(amount >= totalSupply() * 1 / 1000, "Threshold too low (min 0.1%)");
        whaleSellThreshold = amount;
    }

    /// @notice change buy/sell fee percentage
    function setFees(
        uint16 _buyRecipientFee,
        uint16 _sellRecipientFee,
        uint16 _buyLiquidityFee,
        uint16 _sellLiquidityFee
    ) external onlyOwner {
        buyRecipientFee = _buyRecipientFee;
        buyLiquidityFee = _buyLiquidityFee;
        buyFeeBasicPoints = buyRecipientFee + buyLiquidityFee;
        
        sellRecipientFee = _sellRecipientFee;
        sellLiquidityFee = _sellLiquidityFee;
        sellFeeBasicPoints = sellRecipientFee + sellLiquidityFee;

        require(buyFeeBasicPoints <= MAX_FEE_BASIC_POINTS, "Buy fee too high");
        require(sellFeeBasicPoints <= MAX_FEE_BASIC_POINTS, "Sell fee too high");

        emit FeesUpdate(buyFeeBasicPoints, sellFeeBasicPoints);
    }

    /// @notice add address to fee
    function setExcludedFromFees(address account, bool excluded) external onlyOwner {
        require(account != address(0), "Zero address");
        isExcludedFromFees[account] = excluded;
        emit ExcludedFromFees(account, excluded);
    }

    /// @notice change swap upper limit
    function setSwapTokensAmount(uint256 amount) external onlyOwner {
        amount = amount * 10 ** decimals();
        require(amount >= 1000 * 10 ** decimals(), "Too low");
        swapTokensAtAmount = amount;
    }

    /// @notice on/off auto-swap fee to BnB
    function setSwapEnablesd(bool enabled) external onlyOwner {
        swapEnabled = enabled;
    }

    /// @notice burn tokens
    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    function renounceOwnership() public override onlyOwner {
        super.renounceOwnership();
    }
 }