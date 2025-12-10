// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

interface IPancakeRouter02 {
    function WETH() external pure returns (address);
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external;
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
    /// @dev Fee to bps (100 = 1%, 500 = 5%)
    uint16 public buyFeeBasicPoints;
    uint16 public sellFeeBasicPoints;
    uint16 private constant MAX_FEE_BASIC_POINTS = 150; // 1.5%

    /// @dev Address when send BnB after swap fee tokens
    address public feeRecipient;

    /// @dev Address existed fee;
    mapping(address => bool) public isExcludedFromFees;

    /// @dev Address DEx pair (AMM)
    mapping(address => bool) public automatedMarketMakerPairs;

    /// @dev PancakeSwap router and main pair for swap
    IPancakeRouter02 public immutable pancakeRouter;
    address public pancakePair;

    /// @dev Settings for auto-swap fee tokent to BnB
    bool public swapEnabled = true;
    bool private inSwap;
    uint256 public swapTokensAtAmount; // upper limit for swap, start swapping

    event FeeRecipientUpdate(address indexed newRecipient);
    event FeesUpdate(uint16 buyFeeBps, uint16 sellFeeBps);
    event AutomatedMarketMarkerPairsSet(address indexed  pair, bool indexed value);
    event ExcludedFromFees(address indexed account, bool isExcluded);
    event SwapTokensForBnB(uint256 tokenAmount);

    constructor() ERC20("RushCat", "RUSHCAT") Ownable(msg.sender) {
        uint256 supply = 1_000_000_000 * 10 ** decimals();
        _mint(msg.sender, supply);

        feeRecipient = msg.sender;

        // start setting fee 1.5% for  buy/sell
        buyFeeBasicPoints = 150;
        sellFeeBasicPoints = 150;

        // exckuded from fee 
        isExcludedFromFees[msg.sender] = true;
        isExcludedFromFees[address(this)] = true;

        // PancakeSwap V2 router to BnB Chain
        pancakeRouter = IPancakeRouter02(
            0x10ED43C718714eb63d5aA57B78B54704E256024E
        );
        
        // upper limit value for auto swap (0.1% from supply)
        swapTokensAtAmount = 1_000_000 * 10 ** decimals();      
    }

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

    // try auto-swap first than use sell transaction
    if(
        swapEnabled &&
        !inSwap &&
        pancakePair != address(0) &&
        automatedMarketMakerPairs[to]
    ) {
        uint256 contractTokenBalance = balanceOf(address(this));
        if (contractTokenBalance >= swapTokensAtAmount) {
            _swapTokensForBnB(contractTokenBalance);
        }
    }

    uint16 feeBps;

    // if from AMM pir than buy
    if (automatedMarketMakerPairs[from]) {
        feeBps = buyFeeBasicPoints;
    }
    // else to AMM pair than sell
    else if(automatedMarketMakerPairs[to]) {
        feeBps = sellFeeBasicPoints;
    }

    if(feeBps != 0) {
        uint256 feeAmount = (amount * feeBps) / 10_000;
        uint256 sendAmount = amount - feeBps;

        // fee send to contract (than swap to BnB)
        super._update(from, address(this), feeAmount);
        super._update(from, to, sendAmount);
    } else {
        super._update(from, to, amount);
    }
    
 }

 /// @dev inside swap tokens to BnB and than send BnB to feeRecipient address
 function _swapTokensForBnB(uint256 tokenAmount) private  {
    if(tokenAmount == 0) return;
    if(feeRecipient == address(0)) return;

    inSwap = true;

    _approve(address(this), address(pancakeRouter), tokenAmount);

    address;
    path[0] = address(this);
    path[1] = pancakeRouter.WETH(); // to BnB Chain thet is WBNB

    // min inside = 0
    pancakeRouter.swapExactTokensForETHSupportingFeeOnTransferTokens(
        tokenAmount,
        0,
        path,
        feeRecipient,
        block.timestamp);
    
    emit SwapTokensForBnB(tokenAmount);
    inSwap = false;
 }

 // ===== ADMIN FUNCTIONS ===== 

 /// @notice change address fe recipient
 function setFeeRecipient(address _recipient) external onlyOwner {
    require(_recipient != address(0), "Zero address");
    feeRecipient = _recipient;
    emit  FeeRecipientUpdate((_recipient));
 }

 /// @notice change buy/sell fee percentage
 function setFees(uint16 _buyFeeBasicPoints, uint16 _sellFeeBasicPoints) external onlyOwner {
    require(_buyFeeBasicPoints <= MAX_FEE_BASIC_POINTS, "Buy fee too high");
    require(_sellFeeBasicPoints <= MAX_FEE_BASIC_POINTS, "Sell fee too high");

    buyFeeBasicPoints = _buyFeeBasicPoints;
    sellFeeBasicPoints = _sellFeeBasicPoints;

    emit FeesUpdate(_buyFeeBasicPoints, _sellFeeBasicPoints);
 }

 /// @notice set pair address (PancakeSwap pair) like AMM pair
 function setAutomatedMarketMarkerPair(address pair, bool value) external onlyOwner {
    require(pair != address(0), "Zero address");
    automatedMarketMakerPairs[pair] = value;
    emit AutomatedMarketMarkerPairsSet(pair, value);(pair, value);

    // firs need add pair like main pair for sell/fee
    if (value && pancakePair == address(0)) {
        pancakePair = pair;
    }
 }

 /// @notice add address to fee
 function setExcludedFromFees(address account, bool excluded) external onlyOwner {
    require(account != address(0), "Zero address");
    isExcludedFromFees[account] = excluded;
    emit ExcludedFromFees(account, excluded);
 }

 /// @notice on/off auto-swap fee to BnB
 function setSwapEnablesd(bool enabled) external onlyOwner {
    swapEnabled = enabled;
 }

 /// @notice bumrn tokens
 function burn(uint256 amount) external {
    _burn(msg.sender, amount);
 }

 /// @notice standart renouncOwnership
 function renouncOwnership() external onlyOwner {
    super.renounceOwnership();
}
 }