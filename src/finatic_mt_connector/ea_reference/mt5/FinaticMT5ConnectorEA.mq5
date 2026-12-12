#property version   "1.04"
#property description "Finatic MT5 Connector v1.0.4 — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."

#define FINATIC_CONNECTOR_VERSION "1.0.4"

input string FinaticPlatform = "mt5";
input string FinaticConnectorId = "";
input string FinaticConnectorSecret = "";
input string FinaticIngestUrl = "";
input int    FinaticSigningSchemeVersion = 1;
input int    FinaticTimestampSkewSeconds = 300;
input bool   FinaticSnapshotRequired = true;
input int    FinaticHeartbeatSeconds = 15;
input int    FinaticSecretVersion = 1;
input bool   FinaticSignEnvelopes = true;
input int    FinaticHistoryMaxRows = 1500;

#define FINATIC_MAX_PERSISTED_SEQUENCE 9007199254740991
#define FINATIC_MAX_RECOVERABLE_SEQUENCE 9007199254740990

long   g_ingestSequence = 0;
int    g_sequenceRecoveryCount = 0;
bool   g_ingestConfigurationValid = false;
string g_ingestBaseUrl = "";
string g_sequenceStateKey = "";

int OnInit()
  {
   if(!finaticSequenceRecoveryParserSelfTest())
     {
      Print("Finatic sequence recovery parser self-test failed; connector disabled.");
      return(INIT_FAILED);
     }
   g_ingestConfigurationValid = finaticValidateIngestConfiguration();
   if(!g_ingestConfigurationValid)
     return(INIT_FAILED);
   g_ingestBaseUrl = finaticTrimBaseUrl(FinaticIngestUrl);
   g_sequenceStateKey = "FINATIC_NEXT_SEQUENCE_" + FinaticConnectorId;
   finaticRestoreIngestSequence();
   if(FinaticSnapshotRequired)
      finaticPushSnapshot();
   EventSetTimer(FinaticHeartbeatSeconds);
   Print("Finatic MT5 Connector v1.0.4: timer=", FinaticHeartbeatSeconds, "s base=", g_ingestBaseUrl, " signed=", FinaticSignEnvelopes);
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
  }

void OnTick()
  {
  }

void OnTimer()
  {
   if(!g_ingestConfigurationValid)
     return;
   string responseBody = finaticPostMinimalRoute("heartbeat", "{}");
   if(StringLen(responseBody) == 0)
      return;
   if(finaticResponseRequestsSnapshot(responseBody))
      finaticPushSnapshot();
   finaticDrainPendingCommands(responseBody);
  }

void OnTradeTransaction(const MqlTradeTransaction& trans, const MqlTradeRequest& request, const MqlTradeResult& result)
  {
   if(!g_ingestConfigurationValid)
     return;
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD && trans.type != TRADE_TRANSACTION_ORDER_ADD &&
      trans.type != TRADE_TRANSACTION_ORDER_UPDATE && trans.type != TRADE_TRANSACTION_ORDER_DELETE)
     return;

   if(trans.type == TRADE_TRANSACTION_DEAL_ADD &&
      trans.deal_type != DEAL_TYPE_BUY && trans.deal_type != DEAL_TYPE_SELL)
      return;  // balance/credit/fee deals reach ingest through history sync as transactions
   string eventsJson = "[" + finaticBuildTransactionEventJson(trans) + "]";
   string innerPayload = "{\"events\":" + eventsJson + "}";
   finaticPostMinimalRoute("events", innerPayload);
  }

bool finaticValidateIngestConfiguration()
  {
   if(StringLen(FinaticIngestUrl) < 12)
     {
      Print("Finatic: set FinaticIngestUrl from the Connect portal.");
      return(false);
     }
   if(StringFind(FinaticIngestUrl, "http://", 0) != 0 && StringFind(FinaticIngestUrl, "https://", 0) != 0)
     {
      Print("Finatic: FinaticIngestUrl must start with http:// or https://");
      return(false);
     }
   if(StringLen(FinaticPlatform) < 2)
     return(false);
   if(FinaticSecretVersion < 1)
      return(false);
   if(FinaticSignEnvelopes && StringLen(FinaticConnectorSecret) < 8)
     {
      Print("Finatic: signed envelopes require FinaticConnectorSecret.");
      return(false);
     }
   return(true);
  }

string finaticTrimBaseUrl(string baseUrl)
  {
   string trimmed = baseUrl;
   StringTrimLeft(trimmed);
   StringTrimRight(trimmed);
   while(StringLen(trimmed) > 0 && StringGetCharacter(trimmed, StringLen(trimmed) - 1) == '/')
      trimmed = StringSubstr(trimmed, 0, StringLen(trimmed) - 1);
   return(trimmed);
  }

void finaticRestoreIngestSequence()
  {
   if(StringLen(g_sequenceStateKey) < 1 || !GlobalVariableCheck(g_sequenceStateKey))
      return;
   double storedValue = GlobalVariableGet(g_sequenceStateKey);
   if(storedValue < 0 || storedValue > FINATIC_MAX_PERSISTED_SEQUENCE || MathFloor(storedValue) != storedValue)
     {
      Print("Finatic sequence state invalid; starting at zero for safe recovery.");
      return;
     }
   g_ingestSequence = (long)storedValue;
  }

void finaticPersistIngestSequence()
  {
   if(StringLen(g_sequenceStateKey) < 1)
      return;
   if(!GlobalVariableSet(g_sequenceStateKey, (double)g_ingestSequence))
     {
      Print("Finatic sequence state persistence failed.");
      return;
     }
   GlobalVariablesFlush();
  }

string finaticBuildRouteUrl(string routeSuffix)
  {
   return(g_ingestBaseUrl + "/" + routeSuffix);
  }

string finaticJsonEscape(string value)
  {
   string out = value;
   StringReplace(out, "\\", "\\\\");
   StringReplace(out, "\"", "\\\"");
   return(out);
  }

string finaticMt5OrderTypeName(long orderType)
  {
   if(orderType == ORDER_TYPE_BUY_LIMIT || orderType == ORDER_TYPE_SELL_LIMIT)
      return("limit");
   if(orderType == ORDER_TYPE_BUY_STOP || orderType == ORDER_TYPE_SELL_STOP)
      return("stop");
   if(orderType == ORDER_TYPE_BUY_STOP_LIMIT || orderType == ORDER_TYPE_SELL_STOP_LIMIT)
      return("stop_limit");
   return("market");
  }

string finaticMt5OrderSide(long orderType)
  {
   if(orderType == ORDER_TYPE_SELL || orderType == ORDER_TYPE_SELL_LIMIT ||
      orderType == ORDER_TYPE_SELL_STOP || orderType == ORDER_TYPE_SELL_STOP_LIMIT)
      return("sell");
   return("buy");
  }

string finaticMt5OrderStateName(long orderState)
  {
   if(orderState == ORDER_STATE_CANCELED)
      return("cancelled");
   if(orderState == ORDER_STATE_PARTIAL)
      return("partially_filled");
   if(orderState == ORDER_STATE_FILLED)
      return("filled");
   return("new");
  }

string finaticMt5DealSide(long dealType)
  {
   // Deals carry DEAL_TYPE_*; trans.order_type is not filled for DEAL_ADD.
   if(dealType == DEAL_TYPE_SELL)
      return("sell");
   return("buy");
  }

string finaticMt5TerminalOrderStatus(long orderState)
  {
   // ORDER_DELETE fires whenever an order leaves the active list, filled or not.
   if(orderState == ORDER_STATE_FILLED)
      return("filled");
   if(orderState == ORDER_STATE_PARTIAL)
      return("partially_filled");
   if(orderState == ORDER_STATE_EXPIRED)
      return("expired");
   if(orderState == ORDER_STATE_REJECTED)
      return("rejected");
   return("cancelled");
  }

long finaticServerUtcOffsetSeconds()
  {
   // Trade-server time minus UTC, rounded to 15 minutes (server zones are whole quarters).
   long rawOffset = (long)TimeTradeServer() - (long)TimeGMT();
   long quarters = (long)MathRound((double)rawOffset / 900.0);
   return(quarters * 900);
  }

string finaticUtcIso(datetime serverTime)
  {
   // MQL datetimes are trade-server wall clock; ingest expects UTC.
   if(serverTime <= 0)
      return("");
   MqlDateTime parts;
   TimeToStruct((datetime)((long)serverTime - finaticServerUtcOffsetSeconds()), parts);
   return(StringFormat("%04d-%02d-%02dT%02d:%02d:%02dZ",
                       parts.year, parts.mon, parts.day, parts.hour, parts.min, parts.sec));
  }

string finaticAccountTradeModeName(ENUM_ACCOUNT_TRADE_MODE tradeMode)
  {
   // Snapshot accounts[].trade_mode: Core stores demo and contest as paper.
   if(tradeMode == ACCOUNT_TRADE_MODE_DEMO)
      return("demo");
   if(tradeMode == ACCOUNT_TRADE_MODE_CONTEST)
      return("contest");
   if(tradeMode == ACCOUNT_TRADE_MODE_REAL)
      return("real");
   return("");
  }

string finaticBuildSnapshotInnerPayload()
  {
   string login = IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN));
   string currency = finaticJsonEscape(AccountInfoString(ACCOUNT_CURRENCY));
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double margin = AccountInfoDouble(ACCOUNT_MARGIN);
   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   // Paper vs live comes from the terminal's trade mode, never a guess.
   string server = finaticJsonEscape(AccountInfoString(ACCOUNT_SERVER));
   string tradeMode = finaticAccountTradeModeName(
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE)
   );

   string accountsJson =
      "[{\"login\":\"" + login +
      "\",\"server\":\"" + server +
      "\",\"trade_mode\":\"" + tradeMode +
      "\",\"currency\":\"" + currency +
      "\",\"balance\":" + DoubleToString(balance, 2) +
      ",\"equity\":" + DoubleToString(equity, 2) +
      ",\"margin\":" + DoubleToString(margin, 2) +
      ",\"free_margin\":" + DoubleToString(freeMargin, 2) + "}]";

   string positionsJson = "[";
   int positionCount = PositionsTotal();
   for(int i = 0; i < positionCount; i++)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      if(StringLen(positionsJson) > 1)
         positionsJson += ",";
      string symbol = finaticJsonEscape(PositionGetString(POSITION_SYMBOL));
      double volume = PositionGetDouble(POSITION_VOLUME);
      double priceOpen = PositionGetDouble(POSITION_PRICE_OPEN);
      double stopLoss = PositionGetDouble(POSITION_SL);
      double takeProfit = PositionGetDouble(POSITION_TP);
      long sideType = (long)PositionGetInteger(POSITION_TYPE);
      string side = (sideType == POSITION_TYPE_SELL) ? "sell" : "buy";
      datetime openTime = (datetime)PositionGetInteger(POSITION_TIME);
      positionsJson +=
         "{\"position_id\":\"" + IntegerToString((long)ticket) +
         "\",\"time_open\":\"" + finaticUtcIso(openTime) +
         "\",\"symbol\":\"" + symbol +
         "\",\"volume\":" + DoubleToString(volume, 4) +
         ",\"price_open\":" + DoubleToString(priceOpen, 5) +
         ",\"stop_loss\":" + DoubleToString(stopLoss, 5) +
         ",\"take_profit\":" + DoubleToString(takeProfit, 5) +
         ",\"side\":\"" + side +
         "\",\"login\":\"" + login + "\"}";
     }
   positionsJson += "]";

   string ordersJson = "[";
   int orderCount = OrdersTotal();
   for(int j = 0; j < orderCount; j++)
     {
      ulong orderTicket = OrderGetTicket(j);
      if(orderTicket == 0)
         continue;
      if(StringLen(ordersJson) > 1)
         ordersJson += ",";
      string orderSymbol = finaticJsonEscape(OrderGetString(ORDER_SYMBOL));
      double orderVolume = OrderGetDouble(ORDER_VOLUME_CURRENT);
      long orderType = (long)OrderGetInteger(ORDER_TYPE);
      long orderState = (long)OrderGetInteger(ORDER_STATE);
      double orderPriceOpen = OrderGetDouble(ORDER_PRICE_OPEN);
      double stopLoss = OrderGetDouble(ORDER_SL);
      double stopLimitPrice = OrderGetDouble(ORDER_PRICE_STOPLIMIT);
      double limitPrice = orderPriceOpen;
      double stopPrice = stopLoss;
      if(orderType == ORDER_TYPE_BUY_STOP || orderType == ORDER_TYPE_SELL_STOP)
        {
         stopPrice = orderPriceOpen;
         limitPrice = 0.0;
        }
      else if(orderType == ORDER_TYPE_BUY_STOP_LIMIT || orderType == ORDER_TYPE_SELL_STOP_LIMIT)
        {
         stopPrice = orderPriceOpen;
         limitPrice = stopLimitPrice;
        }
      datetime setupTime = (datetime)OrderGetInteger(ORDER_TIME_SETUP);
      ordersJson +=
         "{\"order_id\":\"" + IntegerToString((long)orderTicket) +
         "\",\"symbol\":\"" + orderSymbol +
         "\",\"volume_current\":" + DoubleToString(orderVolume, 4) +
         ",\"order_type\":\"" + finaticMt5OrderTypeName(orderType) +
         "\",\"side\":\"" + finaticMt5OrderSide(orderType) +
         "\",\"status\":\"" + finaticMt5OrderStateName(orderState) +
         "\",\"limit_price\":" + DoubleToString(limitPrice, 5) +
         ",\"stop_price\":" + DoubleToString(stopPrice, 5) +
         ",\"time_setup\":\"" + finaticUtcIso(setupTime) +
         "\",\"login\":\"" + login + "\"}";
     }
   ordersJson += "]";

   return(
      "{\"accounts\":" + accountsJson +
      ",\"positions\":" + positionsJson +
      ",\"orders\":" + ordersJson +
      ",\"balances\":[]}"
   );
  }

void finaticPushSnapshot()
  {
   string innerPayload = finaticBuildSnapshotInnerPayload();
   string responseBody = finaticPostMinimalRoute("snapshot", innerPayload);
   // sync_history is enqueued on snapshot ingest; drain here (not only heartbeat).
   if(StringLen(responseBody) > 0)
      finaticDrainPendingCommands(responseBody);
  }

string finaticBuildTransactionEventJson(const MqlTradeTransaction& trans)
  {
   string login = IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN));
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
     {
      string symbol = finaticJsonEscape(trans.symbol);
      string dealTime = "";
      if(HistoryDealSelect(trans.deal))
         dealTime = finaticUtcIso((datetime)HistoryDealGetInteger(trans.deal, DEAL_TIME));
      return(
         "{\"event_type\":\"order.fill\",\"payload\":{\"deal_id\":\"" + IntegerToString((long)trans.deal) +
         "\",\"order_id\":\"" + IntegerToString((long)trans.order) +
         "\",\"position_id\":\"" + IntegerToString((long)trans.position) +
         "\",\"symbol\":\"" + symbol +
         "\",\"volume\":" + DoubleToString(trans.volume, 4) +
         ",\"price\":" + DoubleToString(trans.price, 5) +
         ",\"side\":\"" + finaticMt5DealSide((long)trans.deal_type) +
         "\",\"deal_type\":" + IntegerToString((long)trans.deal_type) +
         ",\"time\":\"" + dealTime +
         "\",\"login\":\"" + login + "\"}}"
      );
     }
   string side = finaticMt5OrderSide((long)trans.order_type);
   string status = "new";
   if(trans.type == TRADE_TRANSACTION_ORDER_DELETE)
      status = finaticMt5TerminalOrderStatus((long)trans.order_state);
   string symbol2 = finaticJsonEscape(trans.symbol);
   return(
      "{\"event_type\":\"order.upsert\",\"payload\":{\"order_id\":\"" + IntegerToString((long)trans.order) +
      "\",\"symbol\":\"" + symbol2 +
      "\",\"side\":\"" + side +
      "\",\"status\":\"" + status +
      "\",\"order_type\":\"" + finaticMt5OrderTypeName((long)trans.order_type) +
      "\",\"limit_price\":" + DoubleToString(trans.price, 5) +
      ",\"volume\":" + DoubleToString(trans.volume, 4) +
      ",\"login\":\"" + login + "\"}}"
   );
  }

bool finaticResponseRequestsSnapshot(string responseBody)
  {
   return(
      StringFind(responseBody, "\"should_send_snapshot\":true", 0) >= 0 ||
      StringFind(responseBody, "\"should_send_snapshot\": true", 0) >= 0
   );
  }

int finaticExtractJsonIntField(string jsonObjectText, string fieldName, int defaultValue)
  {
   string needle = "\"" + fieldName + "\":";
   int needlePosition = StringFind(jsonObjectText, needle, 0);
   if(needlePosition < 0)
      return(defaultValue);
   int valueStart = needlePosition + StringLen(needle);
   string tail = StringSubstr(jsonObjectText, valueStart);
   return((int)StringToInteger(tail));
  }

void finaticExecuteSyncHistoryCommand(string commandObject)
  {
   bool initialSync = (StringFind(commandObject, "\"initial\":true", 0) >= 0);
   int maxRows = finaticExtractJsonIntField(commandObject, "max_rows", FinaticHistoryMaxRows);
   if(maxRows < 100)
      maxRows = 100;
   if(maxRows > 3000)
      maxRows = 3000;
   int lookbackDays = finaticExtractJsonIntField(commandObject, "lookback_days", 3);
   if(lookbackDays < 1)
      lookbackDays = 1;
   if(lookbackDays > 365)
      lookbackDays = 365;
   string historyPhase = finaticExtractJsonStringField(commandObject, "history_phase");
   if(StringLen(historyPhase) < 1)
      historyPhase = "deals";
   int dealOffset = finaticExtractJsonIntField(commandObject, "deal_offset", 0);
   int orderOffset = finaticExtractJsonIntField(commandObject, "order_offset", 0);
   datetime toTime = TimeCurrent();
   datetime fromTime = initialSync ? (datetime)0 : (toTime - (datetime)(lookbackDays * 86400));
   string login = IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN));
   string dealsJson = "[";
   string ordersJson = "[";
   int dealRows = 0;
   int orderRows = 0;
   int dealTotal = 0;
   int orderTotal = 0;
   datetime earliestHistoryAt = 0;
   bool hasMoreDeals = false;
   bool hasMoreOrders = false;
   if(HistorySelect(fromTime, toTime))
     {
      dealTotal = HistoryDealsTotal();
      orderTotal = HistoryOrdersTotal();
      if(dealOffset == 0)
        {
         for(int scanIndex = 0; scanIndex < dealTotal; scanIndex++)
           {
            ulong scanTicket = HistoryDealGetTicket(scanIndex);
            if(scanTicket == 0)
               continue;
            datetime scanTime = (datetime)HistoryDealGetInteger(scanTicket, DEAL_TIME);
            if(earliestHistoryAt == 0 || scanTime < earliestHistoryAt)
               earliestHistoryAt = scanTime;
           }
        }
      if(initialSync && historyPhase == "deals")
        {
         int dealEnd = MathMin(dealTotal, dealOffset + maxRows);
         for(int i = dealOffset; i < dealEnd; i++)
           {
            ulong ticket = HistoryDealGetTicket(i);
            if(ticket == 0)
               continue;
            if(dealRows > 0)
               dealsJson += ",";
            string symbol = finaticJsonEscape(HistoryDealGetString(ticket, DEAL_SYMBOL));
            dealsJson +=
               "{\"deal_id\":\"" + IntegerToString((long)ticket) +
               "\",\"order_id\":\"" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_ORDER)) +
               "\",\"symbol\":\"" + symbol +
               "\",\"volume\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_VOLUME), 4) +
               ",\"price\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_PRICE), 5) +
               ",\"deal_type\":" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_TYPE)) +
               ",\"profit\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_PROFIT), 2) +
               ",\"comment\":\"" + finaticJsonEscape(HistoryDealGetString(ticket, DEAL_COMMENT)) +
               "\",\"time\":\"" + finaticUtcIso((datetime)HistoryDealGetInteger(ticket, DEAL_TIME)) +
               "\",\"login\":\"" + login + "\"}";
            dealRows++;
           }
         hasMoreDeals = (dealOffset + dealRows) < dealTotal;
        }
      else if(initialSync && historyPhase == "orders")
        {
         int orderEnd = MathMin(orderTotal, orderOffset + maxRows);
         for(int j = orderOffset; j < orderEnd; j++)
           {
            ulong orderTicket = HistoryOrderGetTicket(j);
            if(orderTicket == 0)
               continue;
            if(orderRows > 0)
               ordersJson += ",";
            string orderSymbol = finaticJsonEscape(HistoryOrderGetString(orderTicket, ORDER_SYMBOL));
            long orderType = HistoryOrderGetInteger(orderTicket, ORDER_TYPE);
            ordersJson +=
               "{\"order_id\":\"" + IntegerToString((long)orderTicket) +
               "\",\"symbol\":\"" + orderSymbol +
               "\",\"side\":\"" + finaticMt5OrderSide(orderType) +
               "\",\"status\":\"filled\",\"order_type\":\"" + finaticMt5OrderTypeName(orderType) +
               "\",\"limit_price\":" + DoubleToString(HistoryOrderGetDouble(orderTicket, ORDER_PRICE_OPEN), 5) +
               ",\"volume_current\":" + DoubleToString(HistoryOrderGetDouble(orderTicket, ORDER_VOLUME_CURRENT), 4) +
               ",\"login\":\"" + login + "\"}";
            orderRows++;
           }
         hasMoreOrders = (orderOffset + orderRows) < orderTotal;
        }
      else if(!initialSync)
        {
         int dealStart = MathMax(0, dealTotal - maxRows);
         for(int i = dealStart; i < dealTotal; i++)
           {
            ulong ticket = HistoryDealGetTicket(i);
            if(ticket == 0)
               continue;
            if(dealRows > 0)
               dealsJson += ",";
            string symbol = finaticJsonEscape(HistoryDealGetString(ticket, DEAL_SYMBOL));
            dealsJson +=
               "{\"deal_id\":\"" + IntegerToString((long)ticket) +
               "\",\"order_id\":\"" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_ORDER)) +
               "\",\"symbol\":\"" + symbol +
               "\",\"volume\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_VOLUME), 4) +
               ",\"price\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_PRICE), 5) +
               ",\"deal_type\":" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_TYPE)) +
               ",\"profit\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_PROFIT), 2) +
               ",\"comment\":\"" + finaticJsonEscape(HistoryDealGetString(ticket, DEAL_COMMENT)) +
               "\",\"time\":\"" + finaticUtcIso((datetime)HistoryDealGetInteger(ticket, DEAL_TIME)) +
               "\",\"login\":\"" + login + "\"}";
            dealRows++;
           }
         int orderStart = MathMax(0, orderTotal - maxRows);
         for(int k = orderStart; k < orderTotal; k++)
           {
            ulong orderTicket = HistoryOrderGetTicket(k);
            if(orderTicket == 0)
               continue;
            if(orderRows > 0)
               ordersJson += ",";
            string orderSymbol = finaticJsonEscape(HistoryOrderGetString(orderTicket, ORDER_SYMBOL));
            long orderType = HistoryOrderGetInteger(orderTicket, ORDER_TYPE);
            ordersJson +=
               "{\"order_id\":\"" + IntegerToString((long)orderTicket) +
               "\",\"symbol\":\"" + orderSymbol +
               "\",\"side\":\"" + finaticMt5OrderSide(orderType) +
               "\",\"status\":\"filled\",\"order_type\":\"" + finaticMt5OrderTypeName(orderType) +
               "\",\"limit_price\":" + DoubleToString(HistoryOrderGetDouble(orderTicket, ORDER_PRICE_OPEN), 5) +
               ",\"volume_current\":" + DoubleToString(HistoryOrderGetDouble(orderTicket, ORDER_VOLUME_CURRENT), 4) +
               ",\"login\":\"" + login + "\"}";
            orderRows++;
           }
        }
     }
   dealsJson += "]";
   ordersJson += "]";
   string historyPayload =
      "{\"login\":\"" + login +
      "\",\"initial\":" + (initialSync ? "true" : "false") +
      ",\"from_timestamp_ms\":" + IntegerToString((long)fromTime * 1000) +
      ",\"earliest_available_ms\":" + IntegerToString((long)earliestHistoryAt * 1000) +
      ",\"history_phase\":\"" + historyPhase +
      "\",\"deal_offset\":" + IntegerToString(dealOffset) +
      ",\"deal_page_rows\":" + IntegerToString(dealRows) +
      ",\"history_total_deals\":" + IntegerToString(dealTotal) +
      ",\"has_more_deals\":" + (hasMoreDeals ? "true" : "false") +
      ",\"order_offset\":" + IntegerToString(orderOffset) +
      ",\"order_page_rows\":" + IntegerToString(orderRows) +
      ",\"history_total_orders\":" + IntegerToString(orderTotal) +
      ",\"has_more_orders\":" + (hasMoreOrders ? "true" : "false") +
      ",\"pagination\":{\"phase\":\"" + historyPhase +
      "\",\"deal_offset\":" + IntegerToString(dealOffset) +
      ",\"deal_page_rows\":" + IntegerToString(dealRows) +
      ",\"deal_total\":" + IntegerToString(dealTotal) +
      ",\"has_more_deals\":" + (hasMoreDeals ? "true" : "false") +
      ",\"order_offset\":" + IntegerToString(orderOffset) +
      ",\"order_page_rows\":" + IntegerToString(orderRows) +
      ",\"order_total\":" + IntegerToString(orderTotal) +
      ",\"has_more_orders\":" + (hasMoreOrders ? "true" : "false") + "}" +
      ",\"deals\":" + dealsJson +
      ",\"orders\":" + ordersJson + "}";
   string innerPayload =
      "{\"events\":[{\"event_type\":\"history.batch\",\"payload\":{\"history\":" + historyPayload + "}}]}";
   finaticPostMinimalRoute("events", innerPayload);
   string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
   if(StringLen(commandIdentifier) > 0)
     {
      string resultPayload =
         "{\"command_id\":\"" + commandIdentifier +
         "\",\"accepted\":true,\"ea_result\":{\"deal_rows\":" + IntegerToString(dealRows) +
         ",\"order_rows\":" + IntegerToString(orderRows) +
         ",\"history_phase\":\"" + historyPhase +
         "\",\"has_more_deals\":" + (hasMoreDeals ? "true" : "false") +
         ",\"has_more_orders\":" + (hasMoreOrders ? "true" : "false") + "}}";
      finaticPostMinimalRoute("command-result", resultPayload);
     }
  }

#define FINATIC_EA_MAGIC 26071201

string finaticExtractBalancedJsonObject(string text, int startPosition)
  {
   if(startPosition < 0 || startPosition >= StringLen(text))
      return("");
   if(StringGetCharacter(text, startPosition) != '{')
      return("");
   int depth = 0;
   bool inString = false;
   for(int index = startPosition; index < StringLen(text); index++)
     {
      ushort character = StringGetCharacter(text, index);
      if(character == '\\' && inString)
        {
         index++;
         continue;
        }
      if(character == '"')
        {
         inString = !inString;
         continue;
        }
      if(inString)
         continue;
      if(character == '{')
         depth++;
      else if(character == '}')
        {
         depth--;
         if(depth == 0)
            return(StringSubstr(text, startPosition, index - startPosition + 1));
        }
     }
   return("");
  }

int finaticSkipJsonWhitespace(string text, int position)
  {
   while(position < StringLen(text))
     {
      ushort character = StringGetCharacter(text, position);
      if(character != ' ' && character != '\t' && character != '\r' && character != '\n')
         break;
      position++;
     }
   return(position);
  }

bool finaticIsJsonDigit(ushort character)
  {
   return(character >= '0' && character <= '9');
  }

bool finaticIsJsonHexDigit(ushort character)
  {
   return(
      (character >= '0' && character <= '9') ||
      (character >= 'a' && character <= 'f') ||
      (character >= 'A' && character <= 'F')
   );
  }

int finaticSkipJsonStringToken(string text, int quotePosition)
  {
   if(quotePosition >= StringLen(text) || StringGetCharacter(text, quotePosition) != '"')
      return(-1);
   for(int stringIndex = quotePosition + 1; stringIndex < StringLen(text); stringIndex++)
     {
      ushort stringCharacter = StringGetCharacter(text, stringIndex);
      if(stringCharacter == '"')
         return(stringIndex + 1);
      if(stringCharacter < 32)
         return(-1);
      if(stringCharacter != '\\')
         continue;
      stringIndex++;
      if(stringIndex >= StringLen(text))
         return(-1);
      ushort escapeCharacter = StringGetCharacter(text, stringIndex);
      if(
         escapeCharacter == '"' || escapeCharacter == '\\' || escapeCharacter == '/' ||
         escapeCharacter == 'b' || escapeCharacter == 'f' || escapeCharacter == 'n' ||
         escapeCharacter == 'r' || escapeCharacter == 't'
      )
         continue;
      if(escapeCharacter != 'u' || stringIndex + 4 >= StringLen(text))
         return(-1);
      for(int unicodeOffset = 1; unicodeOffset <= 4; unicodeOffset++)
        {
         ushort hexCharacter = StringGetCharacter(text, stringIndex + unicodeOffset);
         if(!finaticIsJsonHexDigit(hexCharacter))
            return(-1);
        }
      stringIndex += 4;
     }
   return(-1);
  }

int finaticSkipJsonNumberToken(string text, int numberPosition)
  {
   int numberLength = StringLen(text);
   int numberIndex = numberPosition;
   if(numberIndex < numberLength && StringGetCharacter(text, numberIndex) == '-')
      numberIndex++;
   if(numberIndex >= numberLength)
      return(-1);
   ushort firstDigit = StringGetCharacter(text, numberIndex);
   if(firstDigit == '0')
      numberIndex++;
   else if(firstDigit >= '1' && firstDigit <= '9')
     {
      numberIndex++;
      while(numberIndex < numberLength && finaticIsJsonDigit(StringGetCharacter(text, numberIndex)))
         numberIndex++;
     }
   else
      return(-1);
   if(numberIndex < numberLength && StringGetCharacter(text, numberIndex) == '.')
     {
      numberIndex++;
      int fractionStart = numberIndex;
      while(numberIndex < numberLength && finaticIsJsonDigit(StringGetCharacter(text, numberIndex)))
         numberIndex++;
      if(numberIndex == fractionStart)
         return(-1);
     }
   if(
      numberIndex < numberLength &&
      (StringGetCharacter(text, numberIndex) == 'e' || StringGetCharacter(text, numberIndex) == 'E')
   )
     {
      numberIndex++;
      if(
         numberIndex < numberLength &&
         (StringGetCharacter(text, numberIndex) == '+' || StringGetCharacter(text, numberIndex) == '-')
      )
         numberIndex++;
      int exponentStart = numberIndex;
      while(numberIndex < numberLength && finaticIsJsonDigit(StringGetCharacter(text, numberIndex)))
         numberIndex++;
      if(numberIndex == exponentStart)
         return(-1);
     }
   return(numberIndex);
  }

int finaticSkipJsonValueAtDepth(string text, int valuePosition, int depth)
  {
   if(depth > 32)
      return(-1);
   int position = finaticSkipJsonWhitespace(text, valuePosition);
   if(position >= StringLen(text))
      return(-1);
   ushort firstCharacter = StringGetCharacter(text, position);
   if(firstCharacter == '"')
      return(finaticSkipJsonStringToken(text, position));
   if(firstCharacter == '{')
     {
      int objectPosition = finaticSkipJsonWhitespace(text, position + 1);
      if(objectPosition < StringLen(text) && StringGetCharacter(text, objectPosition) == '}')
         return(objectPosition + 1);
      while(objectPosition < StringLen(text))
        {
         int objectKeyEnd = finaticSkipJsonStringToken(text, objectPosition);
         if(objectKeyEnd < 0)
            return(-1);
         int objectColonPosition = finaticSkipJsonWhitespace(text, objectKeyEnd);
         if(
            objectColonPosition >= StringLen(text) ||
            StringGetCharacter(text, objectColonPosition) != ':'
         )
            return(-1);
         int objectValueEnd = finaticSkipJsonValueAtDepth(text, objectColonPosition + 1, depth + 1);
         if(objectValueEnd < 0)
            return(-1);
         objectPosition = finaticSkipJsonWhitespace(text, objectValueEnd);
         if(objectPosition >= StringLen(text))
            return(-1);
         ushort objectDelimiter = StringGetCharacter(text, objectPosition);
         if(objectDelimiter == '}')
            return(objectPosition + 1);
         if(objectDelimiter != ',')
            return(-1);
         objectPosition = finaticSkipJsonWhitespace(text, objectPosition + 1);
         if(objectPosition >= StringLen(text) || StringGetCharacter(text, objectPosition) == '}')
            return(-1);
        }
      return(-1);
     }
   if(firstCharacter == '[')
     {
      int arrayPosition = finaticSkipJsonWhitespace(text, position + 1);
      if(arrayPosition < StringLen(text) && StringGetCharacter(text, arrayPosition) == ']')
         return(arrayPosition + 1);
      while(arrayPosition < StringLen(text))
        {
         int arrayValueEnd = finaticSkipJsonValueAtDepth(text, arrayPosition, depth + 1);
         if(arrayValueEnd < 0)
            return(-1);
         arrayPosition = finaticSkipJsonWhitespace(text, arrayValueEnd);
         if(arrayPosition >= StringLen(text))
            return(-1);
         ushort arrayDelimiter = StringGetCharacter(text, arrayPosition);
         if(arrayDelimiter == ']')
            return(arrayPosition + 1);
         if(arrayDelimiter != ',')
            return(-1);
         arrayPosition = finaticSkipJsonWhitespace(text, arrayPosition + 1);
         if(arrayPosition >= StringLen(text) || StringGetCharacter(text, arrayPosition) == ']')
            return(-1);
        }
      return(-1);
     }
   if(StringSubstr(text, position, 4) == "true" || StringSubstr(text, position, 4) == "null")
      return(position + 4);
   if(StringSubstr(text, position, 5) == "false")
      return(position + 5);
   return(finaticSkipJsonNumberToken(text, position));
  }

int finaticSkipJsonValue(string text, int valuePosition)
  {
   return(finaticSkipJsonValueAtDepth(text, valuePosition, 0));
  }

bool finaticFindDirectJsonFieldValue(
   string jsonObjectText,
   string fieldName,
   int &valuePosition
)
  {
   int position = finaticSkipJsonWhitespace(jsonObjectText, 0);
   if(position >= StringLen(jsonObjectText) || StringGetCharacter(jsonObjectText, position) != '{')
      return(false);
   position++;
   bool fieldFound = false;
   int fieldPosition = -1;
   while(position < StringLen(jsonObjectText))
     {
      position = finaticSkipJsonWhitespace(jsonObjectText, position);
      if(position >= StringLen(jsonObjectText))
         return(false);
      if(StringGetCharacter(jsonObjectText, position) == '}')
        {
         int trailingPosition = finaticSkipJsonWhitespace(jsonObjectText, position + 1);
         if(trailingPosition != StringLen(jsonObjectText))
            return(false);
         if(fieldFound)
            valuePosition = fieldPosition;
         return(fieldFound);
        }
      if(StringGetCharacter(jsonObjectText, position) != '"')
         return(false);
      int keyStart = position + 1;
      int keyTokenEnd = finaticSkipJsonStringToken(jsonObjectText, position);
      if(keyTokenEnd < 0)
         return(false);
      string key = StringSubstr(jsonObjectText, keyStart, keyTokenEnd - keyStart - 1);
      if(StringFind(key, "\\") >= 0)
         return(false);
      int colonPosition = finaticSkipJsonWhitespace(jsonObjectText, keyTokenEnd);
      if(colonPosition >= StringLen(jsonObjectText) || StringGetCharacter(jsonObjectText, colonPosition) != ':')
         return(false);
      int directValuePosition = finaticSkipJsonWhitespace(jsonObjectText, colonPosition + 1);
      int valueEnd = finaticSkipJsonValue(jsonObjectText, directValuePosition);
      if(valueEnd < 0)
         return(false);
      if(key == fieldName)
        {
         if(fieldFound)
            return(false);
         fieldFound = true;
         fieldPosition = directValuePosition;
        }
      position = finaticSkipJsonWhitespace(jsonObjectText, valueEnd);
      if(position >= StringLen(jsonObjectText))
         return(false);
      ushort delimiter = StringGetCharacter(jsonObjectText, position);
      if(delimiter == '}')
        {
         int trailingPositionAfterField = finaticSkipJsonWhitespace(jsonObjectText, position + 1);
         if(trailingPositionAfterField != StringLen(jsonObjectText))
            return(false);
         if(fieldFound)
            valuePosition = fieldPosition;
         return(fieldFound);
        }
      if(delimiter != ',')
         return(false);
      position++;
     }
   return(false);
  }

bool finaticIsExactJsonObject(string text)
  {
   int objectStart = finaticSkipJsonWhitespace(text, 0);
   if(objectStart >= StringLen(text) || StringGetCharacter(text, objectStart) != '{')
      return(false);
   int objectEnd = finaticSkipJsonValue(text, objectStart);
   if(objectEnd < 0)
      return(false);
   return(finaticSkipJsonWhitespace(text, objectEnd) == StringLen(text));
  }

string finaticExtractJsonObjectField(string jsonObjectText, string fieldName)
  {
   int objectStart = -1;
   if(!finaticFindDirectJsonFieldValue(jsonObjectText, fieldName, objectStart))
      return("");
   if(objectStart >= StringLen(jsonObjectText) || StringGetCharacter(jsonObjectText, objectStart) != '{')
      return("");
   int objectEnd = finaticSkipJsonValue(jsonObjectText, objectStart);
   if(objectEnd < 0)
      return("");
   return(StringSubstr(jsonObjectText, objectStart, objectEnd - objectStart));
  }

bool finaticExtractJsonNonnegativeIntegerField(
   string jsonObjectText,
   string fieldName,
   long maximumValue,
   long &fieldValue
)
  {
   int valuePosition = -1;
   if(!finaticFindDirectJsonFieldValue(jsonObjectText, fieldName, valuePosition))
      return(false);
   if(valuePosition >= StringLen(jsonObjectText))
      return(false);

   long parsedValue = 0;
   int digitCount = 0;
   bool hasLeadingZero = StringGetCharacter(jsonObjectText, valuePosition) == '0';
   while(valuePosition < StringLen(jsonObjectText))
     {
      ushort character = StringGetCharacter(jsonObjectText, valuePosition);
      if(character < '0' || character > '9')
         break;
      int digitValue = (int)(character - '0');
      if(parsedValue > (maximumValue - digitValue) / 10)
         return(false);
      parsedValue = parsedValue * 10 + digitValue;
      digitCount++;
      valuePosition++;
     }
   if(digitCount == 0)
      return(false);
   if(hasLeadingZero && digitCount > 1)
      return(false);

   valuePosition = finaticSkipJsonWhitespace(jsonObjectText, valuePosition);
   if(valuePosition >= StringLen(jsonObjectText))
      return(false);
   ushort delimiter = StringGetCharacter(jsonObjectText, valuePosition);
   if(delimiter != ',' && delimiter != '}')
      return(false);
   fieldValue = parsedValue;
   return(true);
  }

double finaticExtractJsonDoubleField(string jsonObjectText, string fieldName, double defaultValue)
  {
   string needle = "\"" + fieldName + "\":";
   int needlePosition = StringFind(jsonObjectText, needle, 0);
   if(needlePosition < 0)
      return(defaultValue);
   int valueStart = needlePosition + StringLen(needle);
   while(valueStart < StringLen(jsonObjectText))
     {
      ushort character = StringGetCharacter(jsonObjectText, valueStart);
      if(character == ' ' || character == '\t' || character == '\r' || character == '\n')
        {
         valueStart++;
         continue;
        }
      break;
     }
   string tail = StringSubstr(jsonObjectText, valueStart);
   return(StringToDouble(tail));
  }

bool finaticExtractJsonBoolField(string jsonObjectText, string fieldName, bool defaultValue)
  {
   string needle = "\"" + fieldName + "\":";
   int needlePosition = StringFind(jsonObjectText, needle, 0);
   if(needlePosition < 0)
      return(defaultValue);
   int valueStart = needlePosition + StringLen(needle);
   string tail = StringSubstr(jsonObjectText, valueStart);
   StringTrimLeft(tail);
   if(StringFind(tail, "true", 0) == 0)
      return(true);
   if(StringFind(tail, "false", 0) == 0)
      return(false);
   return(defaultValue);
  }

void finaticPostCommandResultDetailed(
   string commandIdentifier,
   bool accepted,
   long ticket,
   uint retcode,
   string commentText
  )
  {
   string escapedComment = finaticJsonEscape(commentText);
   string eaResult =
      "{\"received_at_ms\":" + IntegerToString((long)GetTickCount()) +
      ",\"retcode\":" + IntegerToString((long)retcode) +
      ",\"comment\":\"" + escapedComment + "\"";
   if(ticket > 0)
      eaResult += ",\"ticket\":" + IntegerToString(ticket) +
                  ",\"order_id\":\"" + IntegerToString(ticket) + "\"";
   eaResult += "}";
   string acceptedLiteral = accepted ? "true" : "false";
   string innerPayload =
      "{\"command_id\":\"" + commandIdentifier +
      "\",\"accepted\":" + acceptedLiteral +
      ",\"ea_result\":" + eaResult + "}";
   finaticPostMinimalRoute("command-result", innerPayload);
  }

ENUM_ORDER_TYPE finaticResolveMt5PendingOrderType(string actionValue, string orderTypeValue)
  {
   bool isBuy = (actionValue == "buy");
   if(orderTypeValue == "limit")
      return(isBuy ? ORDER_TYPE_BUY_LIMIT : ORDER_TYPE_SELL_LIMIT);
   return(isBuy ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP);
  }

ENUM_ORDER_TYPE_FILLING finaticResolveMt5FillingMode(string symbolValue)
  {
   // Unset / RETURN filling under Market Execution yields retcode 10030
   // ("Unsupported filling mode"). Pick a mode advertised on the symbol.
   long fillingMode = SymbolInfoInteger(symbolValue, SYMBOL_FILLING_MODE);
   if((fillingMode & SYMBOL_FILLING_IOC) == SYMBOL_FILLING_IOC)
      return(ORDER_FILLING_IOC);
   if((fillingMode & SYMBOL_FILLING_FOK) == SYMBOL_FILLING_FOK)
      return(ORDER_FILLING_FOK);
   // RETURN is always available except under SYMBOL_TRADE_EXECUTION_MARKET.
   if(SymbolInfoInteger(symbolValue, SYMBOL_TRADE_EXEMODE) != SYMBOL_TRADE_EXECUTION_MARKET)
      return(ORDER_FILLING_RETURN);
   return(ORDER_FILLING_IOC);
  }

double finaticNormalizeMt5Price(string symbolValue, double rawPrice)
  {
   if(rawPrice <= 0.0)
      return(rawPrice);
   double tickSize = SymbolInfoDouble(symbolValue, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize > 0.0)
     {
      double ticks = MathRound(rawPrice / tickSize);
      return(NormalizeDouble(ticks * tickSize, (int)SymbolInfoInteger(symbolValue, SYMBOL_DIGITS)));
     }
   return(NormalizeDouble(rawPrice, (int)SymbolInfoInteger(symbolValue, SYMBOL_DIGITS)));
  }

void finaticExecutePlaceOrderCommand(string commandObject)
  {
   string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
   string payloadObject = finaticExtractJsonObjectField(commandObject, "payload");
   if(StringLen(commandIdentifier) < 1 || StringLen(payloadObject) < 2)
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "missing command_id or payload");
      return;
     }

   string symbolValue = finaticExtractJsonStringField(payloadObject, "symbol");
   string actionValue = finaticExtractJsonStringField(payloadObject, "action");
   string orderTypeValue = finaticExtractJsonStringField(payloadObject, "order_type");
   double volumeLots = finaticExtractJsonDoubleField(payloadObject, "order_qty", 0.0);
   double limitPrice = finaticExtractJsonDoubleField(payloadObject, "price", 0.0);
   double stopEntryPrice = finaticExtractJsonDoubleField(payloadObject, "stop_price", 0.0);
   double stopLossPrice = finaticExtractJsonDoubleField(payloadObject, "stop_loss", 0.0);
   double takeProfitPrice = finaticExtractJsonDoubleField(payloadObject, "take_profit", 0.0);

   if(StringLen(symbolValue) < 1 || volumeLots <= 0.0 || (actionValue != "buy" && actionValue != "sell"))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "invalid place payload");
      return;
     }
   if(!SymbolSelect(symbolValue, true))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, GetLastError(), "symbol select failed");
      return;
     }

   MqlTradeRequest tradeRequest;
   MqlTradeResult tradeResult;
   ZeroMemory(tradeRequest);
   ZeroMemory(tradeResult);
   tradeRequest.symbol = symbolValue;
   tradeRequest.volume = volumeLots;
   tradeRequest.deviation = 20;
   tradeRequest.magic = FINATIC_EA_MAGIC;
   tradeRequest.sl = finaticNormalizeMt5Price(symbolValue, stopLossPrice);
   tradeRequest.tp = finaticNormalizeMt5Price(symbolValue, takeProfitPrice);
   tradeRequest.type_filling = finaticResolveMt5FillingMode(symbolValue);

   if(orderTypeValue == "market")
     {
      tradeRequest.action = TRADE_ACTION_DEAL;
      tradeRequest.type = (actionValue == "buy") ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      tradeRequest.price = (actionValue == "buy")
         ? SymbolInfoDouble(symbolValue, SYMBOL_ASK)
         : SymbolInfoDouble(symbolValue, SYMBOL_BID);
      tradeRequest.price = finaticNormalizeMt5Price(symbolValue, tradeRequest.price);
     }
   else if(orderTypeValue == "limit" || orderTypeValue == "stop")
     {
      tradeRequest.action = TRADE_ACTION_PENDING;
      tradeRequest.type = finaticResolveMt5PendingOrderType(actionValue, orderTypeValue);
      tradeRequest.price = finaticNormalizeMt5Price(
         symbolValue,
         (orderTypeValue == "limit") ? limitPrice : stopEntryPrice
      );
      if(tradeRequest.price <= 0.0)
        {
         finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "pending price required");
         return;
        }
     }
   else
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "unsupported order_type");
      return;
     }

   ResetLastError();
   bool sent = OrderSend(tradeRequest, tradeResult);
   long ticket = (long)tradeResult.order;
   if(ticket <= 0)
      ticket = (long)tradeResult.deal;
   if(!sent || (tradeResult.retcode != TRADE_RETCODE_DONE && tradeResult.retcode != TRADE_RETCODE_PLACED &&
      tradeResult.retcode != TRADE_RETCODE_DONE_PARTIAL))
     {
      string failureComment = tradeResult.comment;
      if(StringLen(failureComment) < 1)
         failureComment = "OrderSend failed";
      finaticPostCommandResultDetailed(
         commandIdentifier,
         false,
         ticket,
         tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
         failureComment
      );
      return;
     }
   finaticPostCommandResultDetailed(commandIdentifier, true, ticket, tradeResult.retcode, tradeResult.comment);
  }

void finaticExecuteCancelOrderCommand(string commandObject)
  {
   string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
   string payloadObject = finaticExtractJsonObjectField(commandObject, "payload");
   string orderIdText = finaticExtractJsonStringField(payloadObject, "order_id");
   if(StringLen(orderIdText) < 1)
      orderIdText = finaticExtractJsonStringField(payloadObject, "orderId");
   long orderTicket = StringToInteger(orderIdText);
   if(orderTicket <= 0)
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "order_id required");
      return;
     }

   MqlTradeRequest tradeRequest;
   MqlTradeResult tradeResult;
   ZeroMemory(tradeRequest);
   ZeroMemory(tradeResult);
   tradeRequest.action = TRADE_ACTION_REMOVE;
   tradeRequest.order = (ulong)orderTicket;
   tradeRequest.magic = FINATIC_EA_MAGIC;
   ResetLastError();
   bool sent = OrderSend(tradeRequest, tradeResult);
   if(!sent || (tradeResult.retcode != TRADE_RETCODE_DONE && tradeResult.retcode != TRADE_RETCODE_PLACED))
     {
      string failureComment = tradeResult.comment;
      if(StringLen(failureComment) < 1)
         failureComment = "cancel failed";
      finaticPostCommandResultDetailed(
         commandIdentifier,
         false,
         orderTicket,
         tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
         failureComment
      );
      return;
     }
   finaticPostCommandResultDetailed(commandIdentifier, true, orderTicket, tradeResult.retcode, tradeResult.comment);
  }

void finaticExecuteModifyOrderCommand(string commandObject)
  {
   string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
   string payloadObject = finaticExtractJsonObjectField(commandObject, "payload");
   string modifyTarget = finaticExtractJsonStringField(payloadObject, "modify_target");
   if(StringLen(modifyTarget) < 1)
      modifyTarget = "order";

   double stopLossPrice = finaticExtractJsonDoubleField(payloadObject, "stop_loss", -1.0);
   double takeProfitPrice = finaticExtractJsonDoubleField(payloadObject, "take_profit", -1.0);
   bool clearStopLoss = finaticExtractJsonBoolField(payloadObject, "clear_stop_loss", false);
   bool clearTakeProfit = finaticExtractJsonBoolField(payloadObject, "clear_take_profit", false);

   if(modifyTarget == "position_risk")
     {
      string positionIdText = finaticExtractJsonStringField(payloadObject, "position_id");
      long positionTicket = StringToInteger(positionIdText);
      if(positionTicket <= 0)
        {
         finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "position_id required");
         return;
        }
      if(!PositionSelectByTicket((ulong)positionTicket))
        {
         finaticPostCommandResultDetailed(commandIdentifier, false, positionTicket, GetLastError(), "position not found");
         return;
        }
      string positionSymbol = PositionGetString(POSITION_SYMBOL);
      double currentStopLoss = PositionGetDouble(POSITION_SL);
      double currentTakeProfit = PositionGetDouble(POSITION_TP);
      double nextStopLoss = clearStopLoss ? 0.0 : (stopLossPrice >= 0.0 ? stopLossPrice : currentStopLoss);
      double nextTakeProfit = clearTakeProfit ? 0.0 : (takeProfitPrice >= 0.0 ? takeProfitPrice : currentTakeProfit);

      MqlTradeRequest tradeRequest;
      MqlTradeResult tradeResult;
      ZeroMemory(tradeRequest);
      ZeroMemory(tradeResult);
      tradeRequest.action = TRADE_ACTION_SLTP;
      tradeRequest.position = (ulong)positionTicket;
      tradeRequest.symbol = positionSymbol;
      tradeRequest.sl = nextStopLoss;
      tradeRequest.tp = nextTakeProfit;
      tradeRequest.magic = FINATIC_EA_MAGIC;
      ResetLastError();
      bool sent = OrderSend(tradeRequest, tradeResult);
      if(!sent || tradeResult.retcode != TRADE_RETCODE_DONE)
        {
         string failureComment = tradeResult.comment;
         if(StringLen(failureComment) < 1)
            failureComment = "position SL/TP modify failed";
         finaticPostCommandResultDetailed(
            commandIdentifier,
            false,
            positionTicket,
            tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
            failureComment
         );
         return;
        }
      finaticPostCommandResultDetailed(commandIdentifier, true, positionTicket, tradeResult.retcode, tradeResult.comment);
      return;
     }

   string orderIdText = finaticExtractJsonStringField(payloadObject, "order_id");
   long orderTicket = StringToInteger(orderIdText);
   if(orderTicket <= 0)
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "order_id required");
      return;
     }
   if(!OrderSelect(orderTicket))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, orderTicket, GetLastError(), "pending order not found");
      return;
     }

   double nextPrice = finaticExtractJsonDoubleField(payloadObject, "price", OrderGetDouble(ORDER_PRICE_OPEN));
   double nextStopLoss = clearStopLoss ? 0.0 : (stopLossPrice >= 0.0 ? stopLossPrice : OrderGetDouble(ORDER_SL));
   double nextTakeProfit = clearTakeProfit ? 0.0 : (takeProfitPrice >= 0.0 ? takeProfitPrice : OrderGetDouble(ORDER_TP));
   double nextVolume = finaticExtractJsonDoubleField(payloadObject, "order_qty", OrderGetDouble(ORDER_VOLUME_CURRENT));
   double stopTrigger = finaticExtractJsonDoubleField(payloadObject, "stop_price", -1.0);
   if(stopTrigger >= 0.0)
      nextPrice = stopTrigger;

   MqlTradeRequest tradeRequest;
   MqlTradeResult tradeResult;
   ZeroMemory(tradeRequest);
   ZeroMemory(tradeResult);
   tradeRequest.action = TRADE_ACTION_MODIFY;
   tradeRequest.order = (ulong)orderTicket;
   tradeRequest.price = nextPrice;
   tradeRequest.sl = nextStopLoss;
   tradeRequest.tp = nextTakeProfit;
   tradeRequest.volume = nextVolume;
   tradeRequest.magic = FINATIC_EA_MAGIC;
   tradeRequest.symbol = OrderGetString(ORDER_SYMBOL);
   tradeRequest.type = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
   ResetLastError();
   bool sent = OrderSend(tradeRequest, tradeResult);
   if(!sent || tradeResult.retcode != TRADE_RETCODE_DONE)
     {
      string failureComment = tradeResult.comment;
      if(StringLen(failureComment) < 1)
         failureComment = "pending modify failed";
      finaticPostCommandResultDetailed(
         commandIdentifier,
         false,
         orderTicket,
         tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
         failureComment
      );
      return;
     }
   finaticPostCommandResultDetailed(commandIdentifier, true, orderTicket, tradeResult.retcode, tradeResult.comment);
  }

void finaticDrainPendingCommands(string heartbeatResponseBody)
  {
   int searchPosition = StringFind(heartbeatResponseBody, "\"pending_commands\"", 0);
   if(searchPosition < 0)
      return;
   int openBracket = StringFind(heartbeatResponseBody, "[", searchPosition);
   if(openBracket < 0)
      return;
   int closeBracket = StringFind(heartbeatResponseBody, "]", openBracket);
   if(closeBracket <= openBracket + 1)
      return;
   string commandsBlock = StringSubstr(heartbeatResponseBody, openBracket + 1, closeBracket - openBracket - 1);
   if(StringLen(commandsBlock) < 2)
      return;
   int commandCursor = 0;
   while(commandCursor < StringLen(commandsBlock))
     {
      int objectStart = StringFind(commandsBlock, "{", commandCursor);
      if(objectStart < 0)
         break;
      string commandObject = finaticExtractBalancedJsonObject(commandsBlock, objectStart);
      if(StringLen(commandObject) < 2)
         break;
      string commandKind = finaticExtractJsonStringField(commandObject, "kind");
      if(commandKind == "sync_history")
         finaticExecuteSyncHistoryCommand(commandObject);
      else if(commandKind == "place_order")
         finaticExecutePlaceOrderCommand(commandObject);
      else if(commandKind == "cancel_order")
         finaticExecuteCancelOrderCommand(commandObject);
      else if(commandKind == "modify_order")
         finaticExecuteModifyOrderCommand(commandObject);
      else
        {
         string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
         if(StringLen(commandIdentifier) > 0)
            finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "unsupported command kind");
        }
      commandCursor = objectStart + StringLen(commandObject);
     }
  }

string finaticExtractJsonStringField(string jsonObjectText, string fieldName)
  {
   int valuePosition = -1;
   if(!finaticFindDirectJsonFieldValue(jsonObjectText, fieldName, valuePosition))
      return("");
   if(valuePosition >= StringLen(jsonObjectText) || StringGetCharacter(jsonObjectText, valuePosition) != '"')
      return("");
   for(int closingQuote = valuePosition + 1; closingQuote < StringLen(jsonObjectText); closingQuote++)
     {
      ushort character = StringGetCharacter(jsonObjectText, closingQuote);
      if(character == '\\')
        {
         closingQuote++;
         continue;
        }
      if(character == '"')
         return(StringSubstr(jsonObjectText, valuePosition + 1, closingQuote - valuePosition - 1));
     }
   return("");
  }

void finaticPostCommandResult(string commandIdentifier)
  {
   // Legacy helper kept for sync_history callers that still use the simple ACK.
   finaticPostCommandResultDetailed(commandIdentifier, true, 0, 0, "ack");
  }

string finaticBuildCanonicalPayloadJson(long sequenceNumber, int secretVersion, string platformValue, string innerPayloadJson)
  {
   // Canonical JSON: keys sorted alphabetically, no spaces.
   return(
      "{\"connector_version\":\"" + FINATIC_CONNECTOR_VERSION +
      "\",\"payload\":" + innerPayloadJson +
      ",\"platform\":\"" + platformValue +
      "\",\"secret_version\":" + IntegerToString(secretVersion) +
      ",\"sequence\":" + IntegerToString(sequenceNumber) + "}"
   );
  }

string finaticHmacSha256Hex(string secretValue, string messageValue)
  {
   uchar secretBytes[];
   StringToCharArray(secretValue, secretBytes, 0, WHOLE_ARRAY, CP_UTF8);
   // StringToCharArray appends terminating null when WHOLE_ARRAY used; trim it.
   if(ArraySize(secretBytes) > 0 && secretBytes[ArraySize(secretBytes) - 1] == 0)
      ArrayResize(secretBytes, ArraySize(secretBytes) - 1);

   uchar keyBlock[];
   ArrayResize(keyBlock, 64);
   ArrayInitialize(keyBlock, 0);
   if(ArraySize(secretBytes) > 64)
     {
      uchar hashedKey[];
      uchar empty[];
      CryptEncode(CRYPT_HASH_SHA256, secretBytes, empty, hashedKey);
      for(int i = 0; i < 32 && i < ArraySize(hashedKey); i++)
         keyBlock[i] = hashedKey[i];
     }
   else
     {
      for(int i = 0; i < ArraySize(secretBytes); i++)
         keyBlock[i] = secretBytes[i];
     }

   uchar innerKeyPad[];
   uchar outerKeyPad[];
   ArrayResize(innerKeyPad, 64);
   ArrayResize(outerKeyPad, 64);
   for(int i = 0; i < 64; i++)
     {
      innerKeyPad[i] = (uchar)(keyBlock[i] ^ 0x36);
      outerKeyPad[i] = (uchar)(keyBlock[i] ^ 0x5c);
     }

   uchar messageBytes[];
   StringToCharArray(messageValue, messageBytes, 0, WHOLE_ARRAY, CP_UTF8);
   if(ArraySize(messageBytes) > 0 && messageBytes[ArraySize(messageBytes) - 1] == 0)
      ArrayResize(messageBytes, ArraySize(messageBytes) - 1);

   uchar innerInput[];
   ArrayResize(innerInput, 64 + ArraySize(messageBytes));
   for(int i = 0; i < 64; i++)
      innerInput[i] = innerKeyPad[i];
   for(int j = 0; j < ArraySize(messageBytes); j++)
      innerInput[64 + j] = messageBytes[j];

   uchar innerHash[];
   uchar emptyKey[];
   CryptEncode(CRYPT_HASH_SHA256, innerInput, emptyKey, innerHash);

   uchar outerInput[];
   ArrayResize(outerInput, 64 + ArraySize(innerHash));
   for(int i = 0; i < 64; i++)
      outerInput[i] = outerKeyPad[i];
   for(int j = 0; j < ArraySize(innerHash); j++)
      outerInput[64 + j] = innerHash[j];

   uchar outerHash[];
   CryptEncode(CRYPT_HASH_SHA256, outerInput, emptyKey, outerHash);

   string hexResult = "";
   for(int i = 0; i < ArraySize(outerHash); i++)
     {
      string byteHex = StringFormat("%02x", outerHash[i]);
      hexResult += byteHex;
     }
   return(hexResult);
  }

int finaticPostMinimalRouteAttempt(
   string routeSuffix,
   string innerPayloadJson,
   long sequenceValue,
   string &responseText
)
  {
   if(StringLen(g_ingestBaseUrl) < 8)
      return(-1);
   string requestUrl = finaticBuildRouteUrl(routeSuffix);
   string canonicalBody = finaticBuildCanonicalPayloadJson(
      sequenceValue,
      FinaticSecretVersion,
      FinaticPlatform,
      innerPayloadJson
   );
   uchar  postData[];
   StringToCharArray(canonicalBody, postData, 0, WHOLE_ARRAY, CP_UTF8);
   if(ArraySize(postData) > 0 && postData[ArraySize(postData) - 1] == 0)
      ArrayResize(postData, ArraySize(postData) - 1);

   string httpHeaders = "Content-Type: application/json\r\n";
   httpHeaders += "X-Finatic-Connector-Id: " + FinaticConnectorId + "\r\n";
   httpHeaders += "X-Finatic-Secret-Version: " + IntegerToString(FinaticSecretVersion) + "\r\n";
   httpHeaders += "X-Finatic-Scheme-Version: " + IntegerToString(FinaticSigningSchemeVersion) + "\r\n";
   httpHeaders += "X-Finatic-Timestamp: " + IntegerToString((long)TimeGMT()) + "\r\n";
   if(FinaticSignEnvelopes)
     {
      string signatureHex = finaticHmacSha256Hex(FinaticConnectorSecret, canonicalBody);
      httpHeaders += "X-Finatic-Signature: " + signatureHex + "\r\n";
     }

   uchar  responseData[];
   string responseHeaders;
   ResetLastError();
   int httpCode = WebRequest("POST", requestUrl, httpHeaders, 12000, postData, responseData, responseHeaders);
   if(httpCode == -1)
     {
      Print("Finatic WebRequest failed route=", routeSuffix, " err=", GetLastError());
      return(-1);
     }
   responseText = CharArrayToString(responseData, 0, WHOLE_ARRAY, CP_UTF8);
   return(httpCode);
  }

bool finaticTryExtractSequenceRecovery(string responseText, long &expectedSequence)
  {
   if(!finaticIsExactJsonObject(responseText))
      return(false);
   string errorObject = finaticExtractJsonObjectField(responseText, "error");
   if(StringLen(errorObject) < 2)
      return(false);
   string errorCode = finaticExtractJsonStringField(errorObject, "code");
   if(errorCode != "MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER")
      return(false);
   string detailsObject = finaticExtractJsonObjectField(errorObject, "details");
   if(StringLen(detailsObject) < 2)
      return(false);
   long parsedSequence = -1;
   if(!finaticExtractJsonNonnegativeIntegerField(
      detailsObject,
      "expected_sequence",
      FINATIC_MAX_RECOVERABLE_SEQUENCE,
      parsedSequence
   ))
      return(false);
   expectedSequence = parsedSequence;
   return(true);
  }

bool finaticSequenceRecoveryParserSelfTest()
  {
   long parsedSequence = -1;
   string validResponse =
      "{\"meta\":[true,false,null,-1.5e+2,{\"ok\":\"yes\"}],\"error\":{" +
      "\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7,\"last_acknowledged_sequence\":6}}}";
   if(!finaticTryExtractSequenceRecovery(validResponse, parsedSequence) || parsedSequence != 7)
      return(false);

   string malformedResponses[14];
   malformedResponses[0] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"junk\":bogus,\"expected_sequence\":7}}}";
   malformedResponses[1] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7}garbage}}";
   malformedResponses[2] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7}}garbage}";
   malformedResponses[3] =
      "{\"error\":{\"code\":null,\"later\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\"," +
      "\"details\":{\"expected_sequence\":7}}}";
   malformedResponses[4] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"nested\":{\"expected_sequence\":7}}}}";
   malformedResponses[5] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7,}}}";
   malformedResponses[6] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7}},\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\"," +
      "\"details\":{\"expected_sequence\":8}}}";
   malformedResponses[7] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7,\"expected_sequence\":8}}}";
   malformedResponses[8] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7}},\"bad_string\":\"\\q\"}";
   malformedResponses[9] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7}}} trailing";
   malformedResponses[10] =
      "{\"\\u0065rror\":{},\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\"," +
      "\"details\":{\"expected_sequence\":7}}}";
   malformedResponses[11] =
      "{\"error\":{\"\\u0063ode\":\"OTHER\"," +
      "\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\"," +
      "\"details\":{\"expected_sequence\":7}}}";
   malformedResponses[12] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\"," +
      "\"\\u0064etails\":{},\"details\":{\"expected_sequence\":7}}}";
   malformedResponses[13] =
      "{\"error\":{\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"\\u0065xpected_sequence\":8,\"expected_sequence\":7}}}";
   for(int caseIndex = 0; caseIndex < ArraySize(malformedResponses); caseIndex++)
     {
      parsedSequence = -1;
      if(finaticTryExtractSequenceRecovery(malformedResponses[caseIndex], parsedSequence))
         return(false);
     }
   return(true);
  }

string finaticPostMinimalRoute(string routeSuffix, string innerPayloadJson)
  {
   if(g_ingestSequence > FINATIC_MAX_RECOVERABLE_SEQUENCE)
     {
      Print("Finatic sequence exhausted; refusing request before send.");
      return("");
     }
   string responseText = "";
   int httpCode = finaticPostMinimalRouteAttempt(
      routeSuffix,
      innerPayloadJson,
      g_ingestSequence,
      responseText
   );
   if(httpCode >= 200 && httpCode <= 299)
     {
      g_ingestSequence++;
      finaticPersistIngestSequence();
      return(responseText);
     }

   long expectedSequence = -1;
   if(httpCode == 409 && finaticTryExtractSequenceRecovery(responseText, expectedSequence))
     {
      g_sequenceRecoveryCount++;
      Print(
         "Finatic sequence recovery route=",
         routeSuffix,
         " count=",
         g_sequenceRecoveryCount,
         " duplicate_installation_possible=",
         (g_sequenceRecoveryCount > 1)
      );
      g_ingestSequence = expectedSequence;
      string retryResponseText = "";
      int retryHttpCode = finaticPostMinimalRouteAttempt(
         routeSuffix,
         innerPayloadJson,
         expectedSequence,
         retryResponseText
      );
      if(retryHttpCode >= 200 && retryHttpCode <= 299)
        {
         g_ingestSequence = expectedSequence + 1;
         finaticPersistIngestSequence();
         return(retryResponseText);
        }
      Print("Finatic sequence recovery failed route=", routeSuffix, " status=", retryHttpCode);
      return("");
     }

   Print("Finatic HTTP failure route=", routeSuffix, " status=", httpCode);
   return("");
  }
