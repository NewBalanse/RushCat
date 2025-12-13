// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";

// interfaces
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
 * @author RushCat Team
 * @notice ERC20/BEP20 token with Anti-Whale and Auto-Liquidity mechanism.
 */
 contract RushCat is ERC20, Ownable {
    // === Custom errors (Gas Saver) ===
    error ZeroAddress();
    error TradingNotActive();
    error MaxTxExceeded();
    error MaxWalletExceeded();
    error ThresholdTooLow();
    error LimitsTooLow();
    error FeesTooHigh();
    error TransferFailed();
    error InvalidAmount();
    
    address public pancakePair;
    address public feeRecipient;

    // Router
    IPancakeRouter02 public immutable pancakeRouter;

    //LIMITS (Anti BOT Shield)
    bool public limitsInEffect = true;
    bool public tradingActive;
    bool public swapEnabled = true;
    bool private inSwap;
    
    uint16 public buyRecipientFee;
    uint16 public buyLiquidityFee;
    uint16 public sellRecipientFee;
    uint16 public sellLiquidityFee;
    uint16 public sellFeeBasicPoints;
    uint16 public buyFeeBasicPoints;

    uint16 private constant MAX_FEE_BASIC_POINTS = 500; // 5%

    uint256 public maxTransactionAmount;
    uint256 public maxWallet;
    uint256 public whaleSellThreshold;
    uint256 public swapTokensAtAmount;

    mapping(address => bool) public isExcludedFromFees;
    mapping (address => bool) public isExcludedFromLimits;
    mapping(address => bool) public automatedMarketMakerPairs;

    // Events
    event SwapAndLiquidity(uint256 tokenSwapped, uint256 ethReceived, uint256 tokensIntoLiquidity);
    event FeeRecipientUpdate(address indexed newRecipient);
    event FeesUpdate(uint16 buyFeeBps, uint16 sellFeeBps);
    event AutomatedMarketMarkerPairsSet(address indexed  pair, bool indexed value);
    event ExcludedFromFees(address indexed account, bool isExcluded);
    event TradingEnable();
    event LimitsRemoved();
    event WhaleTaxTriggered(address indexed sender, uint256 amount);

    constructor() ERC20("RushCat", "RUSHCAT") Ownable(msg.sender) {
        uint256 supply = 1e9 * 10 ** decimals();
        
        feeRecipient = msg.sender;

        buyRecipientFee = 100;
        buyLiquidityFee = 50;
        sellRecipientFee = 100;
        sellLiquidityFee = 50;
        sellFeeBasicPoints = 150;
        buyFeeBasicPoints = 150;

        // PancakeSwap V2 router to BnB Chain
        // mainnet address: 0x10ED43C718714eb63d5aA57B78B54704E256024E
        // for testnet use address: 0xD99D1c33F9fC3444f8101754aBC46c52416550D1
        pancakeRouter = IPancakeRouter02(            
            0xD99D1c33F9fC3444f8101754aBC46c52416550D1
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
        maxTransactionAmount = supply / 100;
        maxWallet = supply * 2 / 100;
        whaleSellThreshold = supply / 100;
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
        if(amount == 0) {
            super._update(from, to, 0);
            return;
        }

        if(from == address(0) || to == address(0)) {
            super._update(from, to, amount);
            return;
        }

        if(isExcludedFromFees[from] || isExcludedFromFees[to]) {
            super._update(from, to, amount);
            return;
        }

        bool _limitsInEffect = limitsInEffect;
        bool _tradingActive = tradingActive;
        address _pair = pancakePair;

        bool _swapEnabled = swapEnabled;        

        // check limits (Anti-Sniper)
        if(_limitsInEffect) {
            if(!_tradingActive) {
                if(!isExcludedFromLimits[from] && !isExcludedFromLimits[to]) {
                    revert TradingNotActive();
                }
            }
            
            uint256 _maxTx = maxTransactionAmount;
            uint256 _maxWallet = maxWallet;
            // checkin when buy (Pair -> User)
            if(automatedMarketMakerPairs[from] && !isExcludedFromLimits[to]) {
                if(amount > _maxTx) revert MaxTxExceeded();
                if(amount + balanceOf(to) > _maxWallet) revert MaxWalletExceeded();
            }
            // checking when sell (User -> Pair)
            else if(automatedMarketMakerPairs[to] && !isExcludedFromLimits[from]) {
                if(amount > _maxTx) revert MaxTxExceeded();
            }
            // simple checking trading (User -> User)
            else if(!isExcludedFromLimits[to]) {
                if(amount + balanceOf(to) > _maxWallet) revert MaxWalletExceeded();
            }
        } 

        // try auto-swap first than use sell transaction
        if(
            automatedMarketMakerPairs[to] &&
            _swapEnabled &&
            !inSwap &&
            _pair != address(0)
        ) {
            uint256 contractTokenBalance = balanceOf(address(this));
            uint256 _swapTokensAtAmount = swapTokensAtAmount;
           
            if(contractTokenBalance >= _swapTokensAtAmount) {
                uint256 maxSwap = _swapTokensAtAmount * 20;
           
                if (contractTokenBalance > maxSwap) {
                    contractTokenBalance = maxSwap;
                }

                _swapTokensForBnB(contractTokenBalance);
            }
            
        }
        
        // === FEE CALCULATION ===
        uint256 feeBps = 0;
 
        if (automatedMarketMakerPairs[from]) {
            feeBps = (amount * buyFeeBasicPoints) / 10000;
        } else if(automatedMarketMakerPairs[to]) {       
            if(amount >= whaleSellThreshold) {
                feeBps = (amount * MAX_FEE_BASIC_POINTS) / 10000; // set 5% fee
                emit WhaleTaxTriggered(from , amount);
            } else {
                feeBps = (amount * sellFeeBasicPoints) / 10000;
            }
        }

        if(feeBps != 0) {
            super._update(from, address(this), feeBps);
            unchecked {
                amount -= feeBps;
            }
        }

        super._update(from, to, amount);
    }

    function _swapTokensForBnB(uint256 tokenAmount) private  {
        if(feeRecipient == address(0)) return;

        inSwap = true;

        uint256 totalShares;
        uint256 totalLiquidityShare;

        unchecked {
            totalLiquidityShare = buyLiquidityFee + sellLiquidityFee;
            totalShares = totalLiquidityShare + buyRecipientFee + sellRecipientFee;
        }
        

        if(totalShares == 0) {
            inSwap = false;
            return;
        }
        uint256 liquidityTokens = (tokenAmount * totalLiquidityShare) / totalShares >> 1;
        uint256 tokenToSwap;

        unchecked {
            tokenToSwap = tokenAmount - liquidityTokens;
        }

        uint256 initialETHBalance = address(this).balance;

        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = pancakeRouter.WETH(); 

        _approve(address(this), address(pancakeRouter), tokenToSwap);

        // min inside = 0
        try pancakeRouter.swapExactTokensForETHSupportingFeeOnTransferTokens(
            tokenToSwap,
            0, // accept any amount of ETH
            path,
            address(this),
            block.timestamp
        ) {} catch {
            inSwap = false;
            return;
        }

        uint256 ethBalance = address(this).balance - initialETHBalance;

        uint256 ethForLiquidity;
        uint256 ethForRecipient;

        unchecked {
            uint256 totalETHShare = totalShares - (totalLiquidityShare >> 1);
            ethForLiquidity = (ethBalance * (totalLiquidityShare >> 1)) / totalETHShare;
            ethForRecipient = ethBalance - ethForLiquidity;   
        }

        if(ethForRecipient > 0) {
            (bool success, ) = payable(feeRecipient).call{value: ethForRecipient}("");
            if(!success) revert TransferFailed();
        }

        if(liquidityTokens > 0 && ethForLiquidity > 0) {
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
        if(pair == address(0)) revert ZeroAddress();
        automatedMarketMakerPairs[pair] = value;
        isExcludedFromLimits[pair] = value;
        if (value) pancakePair = pair;
        emit AutomatedMarketMarkerPairsSet(pair, value);
    }
    /// @notice activate trading (Anti-Sniper: enable when all in token is ready)
    function enableTrading() external onlyOwner {
        if(tradingActive) revert TradingNotActive();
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
        if(_recipient == address(0)) revert ZeroAddress();
        feeRecipient = _recipient;
        emit FeeRecipientUpdate((_recipient));
    }
    /// @notice update limits (not a lower a 0.5%, without block trading
    function updateLimits(uint256 _maxTx, uint256 _maxWallet) external onlyOwner {
        uint256 decimalsMul = 10 ** decimals();
        uint256 maxTxRaw = _maxTx * decimalsMul;
        uint256 maxWalletRaw = _maxWallet * decimalsMul;

        if(maxTxRaw < totalSupply() * 5 / 1000) revert LimitsTooLow();
        
        maxTransactionAmount = maxTxRaw;
        maxWallet = maxWalletRaw;
    }
    /// @notice change whale epper limit
    function setWhaleSellThreshold(uint256 amount) external onlyOwner {
        uint256 thresholdRaw = amount * 10 ** decimals();
        if(thresholdRaw < totalSupply() / 1000) revert ThresholdTooLow();
        whaleSellThreshold = thresholdRaw;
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

        if(buyFeeBasicPoints > MAX_FEE_BASIC_POINTS || sellFeeBasicPoints > MAX_FEE_BASIC_POINTS) revert FeesTooHigh();
        emit FeesUpdate(buyFeeBasicPoints, sellFeeBasicPoints);
    }
    /// @notice add address to fee
    function setExcludedFromFees(address account, bool excluded) external onlyOwner {
        if(account == address(0)) revert ZeroAddress();
        isExcludedFromFees[account] = excluded;
        emit ExcludedFromFees(account, excluded);
    }
    /// @notice change swap upper limit
    function setSwapTokensAmount(uint256 amount) external onlyOwner {
        uint256 amountRaw = amount * 10 ** decimals();
        if(amountRaw < 1000 * 10 ** decimals()) revert InvalidAmount();
        swapTokensAtAmount = amountRaw;
    }
    /// @notice on/off auto-swap fee to BnB
    function setSwapEnabled(bool enabled) external onlyOwner {
        swapEnabled = enabled;
    }
    /// @notice burn tokens
    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }
 }