package noiron.tyche;

import com.fasterxml.jackson.databind.JsonNode;
import jakarta.annotation.PostConstruct;
import lombok.extern.slf4j.Slf4j;
import okhttp3.Credentials;
import okhttp3.OkHttpClient;
import org.springframework.http.MediaType;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.web.client.RestClient;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.springframework.beans.factory.annotation.Value;

import java.io.IOException;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.util.Collections;
import java.util.List;
import java.util.Map;

@Slf4j
@Service
public class LocalSwapOrchestratorService {

    @Scheduled(cron = "0 12 * * 5")
    public void runAutomatedSwap() {
        triggerWeeklySwap();
    }

    private static final long POLYGON_CHAIN_ID = 137L;
    private static final String SAFE_ADDRESS = "0x5dd76AfEF498Fab393dC0115346B201033F6547C";
    private static final String MANA_ADDRESS = "0xA1c57f48F0Deb89f569dFbE6E2B7f46D33606fD4";
    private static final String USDC_ADDRESS = "0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359";
    private static final String MODULE_ADDRESS = "";


    private final Web3j web3j;
    private final String infuraAPIKey;
    private final String infuraAPISecret;
    private final Credentials executorCredentials;
    private final RestClient lifiClient;

    private final ObjectMapper objectMapper;


    public LocalSwapOrchestratorService(
            @Value("${swap.executor-private-key}") String executorPrivateKey,
            @Value("${swap.module-address}") String moduleAddress,
            @Value("${infura.api.secret:}") String infuraAPISecret,
            @Value("${infura.api.key:}") String infuraAPIKey,
            ObjectMapper objectMapper
    ) {
        this.executorCredentials = Credentials.create(executorPrivateKey);
        this.objectMapper = objectMapper;
        this.lifiClient = RestClient.create("https://li.quest");
        this.infuraAPISecret = infuraAPISecret;
        this.infuraAPIKey = infuraAPIKey;
        this.web3j = Web3j.build(createCustomHttpService("https://polygon-mainnet.infura.io/v3/" + infuraAPIKey));
    }

    public void triggerWeeklySwap(BigInteger swapAmount, String slippageDecimal) throws Exception {
        // 1. Fetch LI.FI quote where both fromAddress and toAddress are the Safe
        String quoteJson = lifiClient.get()
                .uri(uriBuilder -> uriBuilder
                        .path("/v1/quote")
                        .queryParam("fromChain", POLYGON_CHAIN_ID)
                        .queryParam("toChain", POLYGON_CHAIN_ID)
                        .queryParam("fromToken", MANA_ADDRESS)
                        .queryParam("toToken", USDC_ADDRESS)
                        .queryParam("fromAddress", SAFE_ADDRESS)
                        .queryParam("toAddress", SAFE_ADDRESS)
                        .queryParam("fromAmount", swapAmount.toString())
                        .queryParam("slippage", slippageDecimal)
                        .build())
                .retrieve()
                .body(String.class);

        JsonNode root = objectMapper.readTree(quoteJson);
        String lifiCalldataHex = root.path("transactionRequest").path("data").asText();
        BigInteger minUsdcOut = new BigInteger(root.path("estimate").path("toAmountMin").asText());

        byte[] lifiCalldata = Numeric.hexStringToByteArray(lifiCalldataHex);

        // 2. Encode executeAutomatedSwap(uint256, bytes, uint256)
        Function function = new Function(
                "executeAutomatedSwap",
                List.of(
                        new Uint256(swapAmount),
                        new DynamicBytes(lifiCalldata),
                        new Uint256(minUsdcOut)
                ),
                Collections.emptyList()
        );
        String encodedData = FunctionEncoder.encode(function);

        // 3. Build & sign transaction locally
        BigInteger nonce = web3j.ethGetTransactionCount(
                executorCredentials.getAddress(),
                DefaultBlockParameterName.LATEST
        ).send().getTransactionCount();

        GasFees gasFees = gasFeesService.getGasFees(web3JService.web3j);
        BigInteger gasLimit = BigInteger.valueOf(550_000L);              // LI.FI + ERC20 calls need headroom

        RawTransaction rawTx = RawTransaction.createTransaction(
                POLYGON_CHAIN_ID,
                nonce,
                gasLimit,
                MODULE_ADDRESS,
                BigInteger.ZERO,
                encodedData,
                gasFees.maxPriorityFeePerGas(),
                gasFees.maxFeePerGas()
        );

        byte[] signedMessage = TransactionEncoder.signMessage(rawTx, POLYGON_CHAIN_ID, executorCredentials);
        String signedHex = Numeric.toHexString(signedMessage);

        EthSendTransaction ethSendTx;
        try {
            ethSendTx = web3j.ethSendRawTransaction(hexValue).send();
        } catch (IOException e) {
            log.warn("Failed to send raw transaction. {}", e.getMessage());
            return;
        }

        if (ethSendTx.hasError()) {
            String errorMsg = ethSendTx.getError() != null ? ethSendTx.getError().getMessage() : "Transaction rejected by node";
            log.warn("Failed to send raw transaction. {}", errorMsg);
            return;
        }
        String txHash = ethSendTx.getTransactionHash();
        PollingTransactionReceiptProcessor processor = new PollingTransactionReceiptProcessor(web3j, 1500, 60);
        try {
            TransactionReceipt confirmedReceipt = processor.waitForTransactionReceipt(txHash);
            if (!confirmedReceipt.isStatusOK()) {
                String revertReason = confirmedReceipt.getRevertReason() != null ? confirmedReceipt.getRevertReason() : "Transaction reverted on-chain (status 0x0)");
                log.warn("Failed to send raw transaction. {}", revertReason);
            }

            log.info("Transaction receipt successfully executed. {}", txHash);
        } catch (IOException | TransactionException e) {
            String errorMessage = e.getMessage() != null ? e.getMessage() : "Polling failed or timed out";
            log.warn("Failed to send raw transaction. {}", errorMessage);
        }
    }

    private HttpService createCustomHttpService(String url) {
        OkHttpClient.Builder clientBuilder = new OkHttpClient.Builder();

        // Add an interceptor to add the Bearer token to each request
        clientBuilder.addInterceptor(chain -> {
            okhttp3.Request original = chain.request();
            okhttp3.Request request = original.newBuilder()
                    .header("Authorization", Credentials.basic(infuraAPIKey, infuraAPISecret))
                    .method(original.method(), original.body())
                    .build();
            return chain.proceed(request);
        });
        return new HttpService(url, clientBuilder.build());
    }

    private GasFees getGasFees(Web3j web3j) {
        BigInteger fallbackPriorityFee = BigInteger.valueOf(30_000_000_000L);
        BigInteger fallbackMaxFee = BigInteger.valueOf(80_000_000_000L);

        try {
            EthBlock latestBlock = web3j.ethGetBlockByNumber(DefaultBlockParameterName.LATEST, false).send();
            BigInteger baseFee = latestBlock.getBlock().getBaseFeePerGas();

            if (baseFee == null) {
                return new GasFees(fallbackMaxFee, fallbackPriorityFee);
            }

            BigInteger priorityFee;
            try {
                BigInteger suggestedTip = web3j.ethMaxPriorityFeePerGas().send().getMaxPriorityFeePerGas();
                priorityFee = suggestedTip.max(fallbackPriorityFee);
            } catch (Exception e) {
                priorityFee = fallbackPriorityFee;
            }

            BigInteger maxFee = baseFee.multiply(BigInteger.valueOf(11)).divide(BigInteger.valueOf(10)).add(priorityFee);
            return new GasFees(maxFee, priorityFee);
        } catch (IOException e) {
            return new GasFees(fallbackMaxFee, fallbackPriorityFee);
        }
    }
}
