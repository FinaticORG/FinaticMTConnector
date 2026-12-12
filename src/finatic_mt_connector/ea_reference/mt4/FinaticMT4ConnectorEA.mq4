#property version   "1.04"
#property description "Finatic MT4 Connector v1.0.4 — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."

#define FINATIC_CONNECTOR_VERSION "1.0.4"

input string FinaticPlatform = "mt4";
input string FinaticConnectorId = "";
input string FinaticConnectorSecret = "";
input string FinaticIngestUrl = "";
input int    FinaticSigningSchemeVersion = 1;
input int    FinaticTimestampSkewSeconds = 300;
input bool   FinaticSnapshotRequired = true;
input int    FinaticHeartbeatSeconds = 15;
input int    FinaticSecretVersion = 1;
input bool   FinaticSignEnvelopes = true;
input int    FinaticHistoryMaxRows = 80;

#define FINATIC_MAX_PERSISTED_SEQUENCE 2147483647
#define FINATIC_MAX_RECOVERABLE_SEQUENCE 2147483646

int    g_ingestSequence = 0;
int    g_sequenceRecoveryCount = 0;
bool   g_ingestConfigurationValid = false;
string g_ingestBaseUrl = "";
string g_webRequestAllowlistOrigin = "";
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
   g_webRequestAllowlistOrigin = finaticExtractWebRequestAllowlistOrigin(g_ingestBaseUrl);
   g_sequenceStateKey = "FINATIC_NEXT_SEQUENCE_" + FinaticConnectorId;
   finaticRestoreIngestSequence();
   if(FinaticSnapshotRequired)
      finaticPushSnapshot();
   EventSetTimer(FinaticHeartbeatSeconds);
   Print(
      "Finatic MT4 Connector v1.0.4: timer=",
      FinaticHeartbeatSeconds,
      "s base=",
      g_ingestBaseUrl,
      " signed=",
      FinaticSignEnvelopes,
      " allowlist=",
      g_webRequestAllowlistOrigin
   );
   finaticWarnIfIngestUrlUsesCustomPort();
   return(INIT_SUCCEEDED);
  }

void finaticWarnIfIngestUrlUsesCustomPort()
  {
   // MQL4 WebRequest maps http->:80 and https->:443 only; explicit :8001 etc. yields err 5200
   // even when curl/PowerShell and MT5 (WinInet) reach the same URL. See metatrader.mdoc.
   if(StringFind(FinaticIngestUrl, "://", 0) < 0)
      return;
   int hostStart = StringFind(FinaticIngestUrl, "://", 0) + 3;
   int portColon = StringFind(FinaticIngestUrl, ":", hostStart);
   if(portColon < 0)
      return;
   int pathSlash = StringFind(FinaticIngestUrl, "/", portColon);
   int portEnd = (pathSlash < 0) ? StringLen(FinaticIngestUrl) : pathSlash;
   string portToken = StringSubstr(FinaticIngestUrl, portColon + 1, portEnd - portColon - 1);
   if(portToken == "80" || portToken == "443")
      return;
   Print(
      "Finatic WARNING: MT4 WebRequest cannot use custom port :",
      portToken,
      " (err 5200). curl/MT5 may still work. For local dev use https://api-staging.finatic.dev ingest URL, or proxy port 80->Background."
   );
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

void OnTrade()
  {
   if(!g_ingestConfigurationValid)
      return;
   string eventJson = finaticBuildTradeEventJson();
   if(StringLen(eventJson) < 2)
      return;
   string innerPayload = "{\"events\":[" + eventJson + "]}";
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
   if(StringLen(FinaticConnectorId) < 8)
     {
      Print("Finatic: set FinaticConnectorId from the Connect portal.");
      return(false);
     }
   if(FinaticSignEnvelopes && StringLen(FinaticConnectorSecret) < 8)
     {
      Print("Finatic: signed envelopes require FinaticConnectorSecret.");
      return(false);
     }
   return(true);
  }

string finaticExtractWebRequestAllowlistOrigin(string ingestBaseUrl)
  {
   int protocolEnd = StringFind(ingestBaseUrl, "://", 0);
   if(protocolEnd < 0)
      return(ingestBaseUrl);
   int pathStart = StringFind(ingestBaseUrl, "/", protocolEnd + 3);
   if(pathStart < 0)
      return(ingestBaseUrl);
   return(StringSubstr(ingestBaseUrl, 0, pathStart));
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
   g_ingestSequence = (int)storedValue;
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

bool finaticIsMarketPositionOrderType(int orderType)
  {
   return(orderType == OP_BUY || orderType == OP_SELL);
  }

bool finaticIsTradeHistoryOrderType(int orderType)
  {
   // OP_BALANCE / OP_CREDIT have empty OrderSymbol() and are not trade orders.
   return(orderType == OP_BUY
       || orderType == OP_SELL
       || orderType == OP_BUYLIMIT
       || orderType == OP_SELLLIMIT
       || orderType == OP_BUYSTOP
       || orderType == OP_SELLSTOP);
  }

string finaticMt4OrderTypeName(int orderType)
  {
   if(orderType == OP_BUYLIMIT || orderType == OP_SELLLIMIT)
      return("limit");
   if(orderType == OP_BUYSTOP || orderType == OP_SELLSTOP)
      return("stop");
   return("market");
  }

string finaticMt4OrderSide(int orderType)
  {
   if(orderType == OP_SELL || orderType == OP_SELLLIMIT || orderType == OP_SELLSTOP)
      return("sell");
   return("buy");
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
   string login = IntegerToString(AccountNumber());
   string currency = finaticJsonEscape(AccountCurrency());
   double balance = AccountBalance();
   double equity = AccountEquity();
   double margin = AccountMargin();
   double freeMargin = AccountFreeMargin();
   // Paper vs live comes from the terminal's trade mode, never a guess.
   string server = finaticJsonEscape(AccountServer());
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
   string ordersJson = "[";
   int orderCount = OrdersTotal();
   for(int j = orderCount - 1; j >= 0; j--)
     {
      if(!OrderSelect(j, SELECT_BY_POS, MODE_TRADES))
         continue;
      string orderSymbol = finaticJsonEscape(OrderSymbol());
      double orderVolume = OrderLots();
      int orderTicket = OrderTicket();
      int orderType = OrderType();
      if(finaticIsMarketPositionOrderType(orderType))
        {
         if(StringLen(positionsJson) > 1)
            positionsJson += ",";
         string side = (orderType == OP_SELL) ? "sell" : "buy";
         positionsJson +=
            "{\"position_id\":\"" + IntegerToString(orderTicket) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"volume\":" + DoubleToString(orderVolume, 4) +
            ",\"price_open\":" + DoubleToString(OrderOpenPrice(), 5) +
            ",\"stop_loss\":" + DoubleToString(OrderStopLoss(), 5) +
            ",\"take_profit\":" + DoubleToString(OrderTakeProfit(), 5) +
            ",\"side\":\"" + side +
            "\",\"login\":\"" + login + "\"}";
         if(StringLen(ordersJson) > 1)
            ordersJson += ",";
         ordersJson +=
            "{\"order_id\":\"" + IntegerToString(orderTicket) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"volume_current\":" + DoubleToString(orderVolume, 4) +
            ",\"order_type\":\"market\",\"side\":\"" + side +
            "\",\"status\":\"filled\",\"limit_price\":" + DoubleToString(OrderOpenPrice(), 5) +
            ",\"login\":\"" + login + "\"}";
        }
      else
        {
         if(StringLen(ordersJson) > 1)
            ordersJson += ",";
         ordersJson +=
            "{\"order_id\":\"" + IntegerToString(orderTicket) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"volume_current\":" + DoubleToString(orderVolume, 4) +
            ",\"order_type\":\"" + finaticMt4OrderTypeName(orderType) +
            "\",\"side\":\"" + finaticMt4OrderSide(orderType) +
            "\",\"status\":\"new\",\"limit_price\":" + DoubleToString(OrderOpenPrice(), 5) +
            ",\"stop_price\":" + DoubleToString(OrderStopLoss(), 5) +
            ",\"time_setup\":\"" + TimeToString(OrderOpenTime(), TIME_DATE|TIME_SECONDS) +
            "\",\"login\":\"" + login + "\"}";
        }
     }
   positionsJson += "]";
   ordersJson += "]";

   return(
      "{\"accounts\":" + accountsJson +
      ",\"positions\":" + positionsJson +
      ",\"orders\":" + ordersJson +
      ",\"balances\":[]}"
   );
  }

string finaticBuildTradeEventJson()
  {
   string side;
   if(!OrderSelect(OrdersTotal() - 1, SELECT_BY_POS, MODE_TRADES))
      return("");
   string login = IntegerToString(AccountNumber());
   string symbol = finaticJsonEscape(OrderSymbol());
   int orderTicket = OrderTicket();
   int orderType = OrderType();
   if(finaticIsMarketPositionOrderType(orderType))
     {
      side = (orderType == OP_SELL) ? "sell" : "buy";
      return(
         "{\"event_type\":\"order.fill\",\"payload\":{\"deal_id\":\"" + IntegerToString(orderTicket) +
         "\",\"order_id\":\"" + IntegerToString(orderTicket) +
         "\",\"symbol\":\"" + symbol +
         "\",\"volume\":" + DoubleToString(OrderLots(), 4) +
         ",\"price\":" + DoubleToString(OrderOpenPrice(), 5) +
         ",\"side\":\"" + finaticMt4OrderSide(orderType) +
         "\",\"login\":\"" + login + "\"}}"
      );
     }
   side = finaticMt4OrderSide(orderType);
   return(
      "{\"event_type\":\"order.upsert\",\"payload\":{\"order_id\":\"" + IntegerToString(orderTicket) +
      "\",\"symbol\":\"" + symbol +
      "\",\"side\":\"" + side +
      "\",\"status\":\"new\",\"order_type\":\"" + finaticMt4OrderTypeName(orderType) +
      "\",\"limit_price\":" + DoubleToString(OrderOpenPrice(), 5) +
      ",\"volume\":" + DoubleToString(OrderLots(), 4) +
      ",\"login\":\"" + login + "\"}}"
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
   return(StrToInteger(tail));
  }

void finaticExecuteSyncHistoryCommand(string commandObject)
  {
   bool initialSync = (StringFind(commandObject, "\"initial\":true", 0) >= 0);
   int maxRows = finaticExtractJsonIntField(commandObject, "max_rows", FinaticHistoryMaxRows);
   if(maxRows < 20)
      maxRows = 20;
   if(maxRows > 3000)
      maxRows = 3000;
   int lookbackDays = finaticExtractJsonIntField(commandObject, "lookback_days", 3);
   if(lookbackDays < 1)
      lookbackDays = 1;
   if(lookbackDays > 365)
      lookbackDays = 365;
   string historyPhase = finaticExtractJsonStringField(commandObject, "history_phase");
   if(StringLen(historyPhase) < 1)
      historyPhase = "orders";
   int dealOffset = finaticExtractJsonIntField(commandObject, "deal_offset", 0);
   int orderOffset = finaticExtractJsonIntField(commandObject, "order_offset", 0);
   datetime toTime = TimeCurrent();
   datetime fromTime = initialSync ? (datetime)0 : (toTime - lookbackDays * 86400);
   string login = IntegerToString(AccountNumber());
   string ordersJson = "[";
   int orderRows = 0;
   int historyTotal = OrdersHistoryTotal();
   int dealTotal = 0;
   datetime earliestHistoryAt = 0;
   bool hasMoreDeals = false;
   bool hasMoreOrders = false;
   int j;
   int orderEnd;
   int historyStart;
   string orderSymbol;
   int orderType;
   if(orderOffset == 0)
     {
      for(j = 0; j < historyTotal; j++)
        {
         if(!OrderSelect(j, SELECT_BY_POS, MODE_HISTORY))
            continue;
         datetime rowTime = OrderCloseTime();
         if(rowTime <= 0)
            rowTime = OrderOpenTime();
         if(earliestHistoryAt == 0 || (rowTime > 0 && rowTime < earliestHistoryAt))
            earliestHistoryAt = rowTime;
        }
     }
   if(initialSync && historyPhase == "deals")
     {
      dealTotal = 0;
      hasMoreDeals = false;
     }
   else if(initialSync && historyPhase == "orders")
     {
      orderEnd = historyTotal;
      if(orderEnd > orderOffset + maxRows)
         orderEnd = orderOffset + maxRows;
      for(j = orderOffset; j < orderEnd; j++)
        {
         if(!OrderSelect(j, SELECT_BY_POS, MODE_HISTORY))
            continue;
         orderType = OrderType();
         if(!finaticIsTradeHistoryOrderType(orderType))
            continue;
         orderSymbol = finaticJsonEscape(OrderSymbol());
         if(StringLen(orderSymbol) < 1)
            continue;
         if(orderRows > 0)
            ordersJson += ",";
         ordersJson +=
            "{\"order_id\":\"" + IntegerToString(OrderTicket()) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"side\":\"" + finaticMt4OrderSide(orderType) +
            "\",\"status\":\"filled\",\"order_type\":\"" + finaticMt4OrderTypeName(orderType) +
            "\",\"volume\":" + DoubleToString(OrderLots(), 4) +
            ",\"close_price\":" + DoubleToString(OrderClosePrice(), 5) +
            ",\"profit\":" + DoubleToString(OrderProfit(), 2) +
            // comment MUST close its quote before the next key or /events 422s
            // (orjson \"Extra data\") and transactions_synced_at never stamps → Syncing forever.
            ",\"comment\":\"" + finaticJsonEscape(OrderComment()) + "\"" +
            ",\"open_time\":\"" + TimeToString(OrderOpenTime(), TIME_DATE|TIME_SECONDS) + "\"" +
            ",\"close_time\":\"" + TimeToString(OrderCloseTime(), TIME_DATE|TIME_SECONDS) + "\"" +
            ",\"login\":\"" + login + "\"}";
         orderRows++;
        }
      hasMoreOrders = (orderOffset + orderRows) < historyTotal;
     }
   else if(!initialSync)
     {
      historyStart = MathMax(0, historyTotal - maxRows);
      for(j = historyStart; j < historyTotal; j++)
        {
         if(!OrderSelect(j, SELECT_BY_POS, MODE_HISTORY))
            continue;
         if(OrderCloseTime() < fromTime && OrderOpenTime() < fromTime)
            continue;
         orderType = OrderType();
         if(!finaticIsTradeHistoryOrderType(orderType))
            continue;
         orderSymbol = finaticJsonEscape(OrderSymbol());
         if(StringLen(orderSymbol) < 1)
            continue;
         if(orderRows > 0)
            ordersJson += ",";
         ordersJson +=
            "{\"order_id\":\"" + IntegerToString(OrderTicket()) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"side\":\"" + finaticMt4OrderSide(orderType) +
            "\",\"status\":\"filled\",\"order_type\":\"" + finaticMt4OrderTypeName(orderType) +
            "\",\"volume\":" + DoubleToString(OrderLots(), 4) +
            ",\"close_price\":" + DoubleToString(OrderClosePrice(), 5) +
            ",\"profit\":" + DoubleToString(OrderProfit(), 2) +
            ",\"comment\":\"" + finaticJsonEscape(OrderComment()) + "\"" +
            ",\"open_time\":\"" + TimeToString(OrderOpenTime(), TIME_DATE|TIME_SECONDS) + "\"" +
            ",\"close_time\":\"" + TimeToString(OrderCloseTime(), TIME_DATE|TIME_SECONDS) + "\"" +
            ",\"login\":\"" + login + "\"}";
         orderRows++;
        }
     }
   ordersJson += "]";
   string historyPayload =
      "{\"login\":\"" + login +
      "\",\"initial\":" + (initialSync ? "true" : "false") +
      ",\"from_timestamp_ms\":" + IntegerToString((int)fromTime * 1000) +
      ",\"earliest_available_ms\":" + IntegerToString((int)earliestHistoryAt * 1000) +
      ",\"history_phase\":\"" + historyPhase +
      "\",\"deal_offset\":" + IntegerToString(dealOffset) +
      ",\"deal_page_rows\":0" +
      ",\"history_total_deals\":" + IntegerToString(dealTotal) +
      ",\"has_more_deals\":" + (hasMoreDeals ? "true" : "false") +
      ",\"order_offset\":" + IntegerToString(orderOffset) +
      ",\"order_page_rows\":" + IntegerToString(orderRows) +
      ",\"history_total_orders\":" + IntegerToString(historyTotal) +
      ",\"has_more_orders\":" + (hasMoreOrders ? "true" : "false") +
      ",\"pagination\":{\"phase\":\"" + historyPhase +
      "\",\"deal_offset\":" + IntegerToString(dealOffset) +
      ",\"deal_page_rows\":0,\"deal_total\":" + IntegerToString(dealTotal) +
      ",\"has_more_deals\":" + (hasMoreDeals ? "true" : "false") +
      ",\"order_offset\":" + IntegerToString(orderOffset) +
      ",\"order_page_rows\":" + IntegerToString(orderRows) +
      ",\"order_total\":" + IntegerToString(historyTotal) +
      ",\"has_more_orders\":" + (hasMoreOrders ? "true" : "false") + "}" +
      ",\"deals\":[],\"orders\":" + ordersJson + "}";
   string innerPayload =
      "{\"events\":[{\"event_type\":\"history.batch\",\"payload\":{\"history\":" + historyPayload + "}}]}";
   finaticPostMinimalRoute("events", innerPayload);
   string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
   if(StringLen(commandIdentifier) > 0)
     {
      string resultPayload =
         "{\"command_id\":\"" + commandIdentifier +
         "\",\"accepted\":true,\"ea_result\":{\"order_rows\":" + IntegerToString(orderRows) + "}}";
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
      int character = StringGetCharacter(text, index);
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
      int character = StringGetCharacter(text, position);
      if(character != ' ' && character != '\t' && character != '\r' && character != '\n')
         break;
      position++;
     }
   return(position);
  }

bool finaticIsJsonDigit(int character)
  {
   return(character >= '0' && character <= '9');
  }

bool finaticIsJsonHexDigit(int character)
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
      int stringCharacter = StringGetCharacter(text, stringIndex);
      if(stringCharacter == '"')
         return(stringIndex + 1);
      if(stringCharacter < 32)
         return(-1);
      if(stringCharacter != '\\')
         continue;
      stringIndex++;
      if(stringIndex >= StringLen(text))
         return(-1);
      int escapeCharacter = StringGetCharacter(text, stringIndex);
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
         int hexCharacter = StringGetCharacter(text, stringIndex + unicodeOffset);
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
   int firstDigit = StringGetCharacter(text, numberIndex);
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
   int firstCharacter = StringGetCharacter(text, position);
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
         int objectDelimiter = StringGetCharacter(text, objectPosition);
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
         int arrayDelimiter = StringGetCharacter(text, arrayPosition);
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
      int delimiter = StringGetCharacter(jsonObjectText, position);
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
      int character = StringGetCharacter(jsonObjectText, valuePosition);
      if(character < '0' || character > '9')
         break;
      int digitValue = character - '0';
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
   int delimiter = StringGetCharacter(jsonObjectText, valuePosition);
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
      int character = StringGetCharacter(jsonObjectText, valueStart);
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
   int ticket,
   int retcode,
   string commentText
  )
  {
   string escapedComment = finaticJsonEscape(commentText);
   string eaResult =
      "{\"received_at_ms\":" + IntegerToString(GetTickCount()) +
      ",\"retcode\":" + IntegerToString(retcode) +
      ",\"comment\":\"" + escapedComment + "\"";
   if(ticket > 0)
      eaResult = eaResult + ",\"ticket\":" + IntegerToString(ticket) +
                 ",\"order_id\":\"" + IntegerToString(ticket) + "\"";
   eaResult = eaResult + "}";
   string acceptedLiteral = accepted ? "true" : "false";
   string innerPayload =
      "{\"command_id\":\"" + commandIdentifier +
      "\",\"accepted\":" + acceptedLiteral +
      ",\"ea_result\":" + eaResult + "}";
   finaticPostMinimalRoute("command-result", innerPayload);
  }

int finaticResolveMt4OrderCommand(string actionValue, string orderTypeValue)
  {
   bool isBuy = (actionValue == "buy");
   if(orderTypeValue == "market")
      return(isBuy ? OP_BUY : OP_SELL);
   if(orderTypeValue == "limit")
      return(isBuy ? OP_BUYLIMIT : OP_SELLLIMIT);
   return(isBuy ? OP_BUYSTOP : OP_SELLSTOP);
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
   if(orderTypeValue != "market" && orderTypeValue != "limit" && orderTypeValue != "stop")
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "unsupported order_type");
      return;
     }

   int orderCommand = finaticResolveMt4OrderCommand(actionValue, orderTypeValue);
   double sendPrice = 0.0;
   if(orderTypeValue == "market")
      sendPrice = (actionValue == "buy") ? MarketInfo(symbolValue, MODE_ASK) : MarketInfo(symbolValue, MODE_BID);
   else if(orderTypeValue == "limit")
      sendPrice = limitPrice;
   else
      sendPrice = stopEntryPrice;
   if(sendPrice <= 0.0)
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "price required");
      return;
     }

   ResetLastError();
   int ticket = OrderSend(
      symbolValue,
      orderCommand,
      volumeLots,
      sendPrice,
      20,
      stopLossPrice,
      takeProfitPrice,
      "finatic",
      FINATIC_EA_MAGIC,
      0,
      CLR_NONE
   );
   if(ticket < 0)
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, GetLastError(), "OrderSend failed");
      return;
     }
   finaticPostCommandResultDetailed(commandIdentifier, true, ticket, 0, "ok");
  }

void finaticExecuteCancelOrderCommand(string commandObject)
  {
   string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
   string payloadObject = finaticExtractJsonObjectField(commandObject, "payload");
   string orderIdText = finaticExtractJsonStringField(payloadObject, "order_id");
   if(StringLen(orderIdText) < 1)
      orderIdText = finaticExtractJsonStringField(payloadObject, "orderId");
   int orderTicket = (int)StringToInteger(orderIdText);
   if(orderTicket <= 0)
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "order_id required");
      return;
     }
   if(!OrderSelect(orderTicket, SELECT_BY_TICKET))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, orderTicket, GetLastError(), "order not found");
      return;
     }
   ResetLastError();
   if(!OrderDelete(orderTicket))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, orderTicket, GetLastError(), "OrderDelete failed");
      return;
     }
   finaticPostCommandResultDetailed(commandIdentifier, true, orderTicket, 0, "ok");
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

   int targetTicket = 0;
   if(modifyTarget == "position_risk")
     {
      string positionIdText = finaticExtractJsonStringField(payloadObject, "position_id");
      targetTicket = (int)StringToInteger(positionIdText);
     }
   else
     {
      string orderIdText = finaticExtractJsonStringField(payloadObject, "order_id");
      targetTicket = (int)StringToInteger(orderIdText);
     }
   if(targetTicket <= 0)
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, 0, "ticket required");
      return;
     }
   if(!OrderSelect(targetTicket, SELECT_BY_TICKET))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, targetTicket, GetLastError(), "order/position not found");
      return;
     }

   double nextPrice = OrderOpenPrice();
   if(modifyTarget != "position_risk")
     {
      double requestedPrice = finaticExtractJsonDoubleField(payloadObject, "price", -1.0);
      double stopTrigger = finaticExtractJsonDoubleField(payloadObject, "stop_price", -1.0);
      if(requestedPrice >= 0.0)
         nextPrice = requestedPrice;
      if(stopTrigger >= 0.0)
         nextPrice = stopTrigger;
     }
   double nextStopLoss = clearStopLoss ? 0.0 : (stopLossPrice >= 0.0 ? stopLossPrice : OrderStopLoss());
   double nextTakeProfit = clearTakeProfit ? 0.0 : (takeProfitPrice >= 0.0 ? takeProfitPrice : OrderTakeProfit());

   ResetLastError();
   if(!OrderModify(targetTicket, nextPrice, nextStopLoss, nextTakeProfit, 0, CLR_NONE))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, targetTicket, GetLastError(), "OrderModify failed");
      return;
     }
   finaticPostCommandResultDetailed(commandIdentifier, true, targetTicket, 0, "ok");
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
      int character = StringGetCharacter(jsonObjectText, closingQuote);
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
   finaticPostCommandResultDetailed(commandIdentifier, true, 0, 0, "ack");
  }

string finaticBuildCanonicalPayloadJson(
   int sequenceNumber,
   int secretVersion,
   string platformValue,
   string innerPayloadJson
)
  {
   // Must match Python json.dumps(..., sort_keys=True): connector_version, payload, platform, secret_version, sequence.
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
   int i;
   int j;
   char secretBytes[];
   StringToCharArray(secretValue, secretBytes, 0, WHOLE_ARRAY);
   if(ArraySize(secretBytes) > 0 && secretBytes[ArraySize(secretBytes) - 1] == 0)
      ArrayResize(secretBytes, ArraySize(secretBytes) - 1);

   char keyBlock[];
   ArrayResize(keyBlock, 64);
   ArrayInitialize(keyBlock, 0);
   if(ArraySize(secretBytes) > 64)
     {
      char hashedKey[];
      char empty[];
      CryptEncode(CRYPT_HASH_SHA256, secretBytes, empty, hashedKey);
      for(i = 0; i < 32 && i < ArraySize(hashedKey); i++)
         keyBlock[i] = hashedKey[i];
     }
   else
     {
      for(i = 0; i < ArraySize(secretBytes); i++)
         keyBlock[i] = secretBytes[i];
     }

   char innerKeyPad[];
   char outerKeyPad[];
   ArrayResize(innerKeyPad, 64);
   ArrayResize(outerKeyPad, 64);
   for(i = 0; i < 64; i++)
     {
      innerKeyPad[i] = (char)(keyBlock[i] ^ 0x36);
      outerKeyPad[i] = (char)(keyBlock[i] ^ 0x5c);
     }

   char messageBytes[];
   StringToCharArray(messageValue, messageBytes, 0, WHOLE_ARRAY);
   if(ArraySize(messageBytes) > 0 && messageBytes[ArraySize(messageBytes) - 1] == 0)
      ArrayResize(messageBytes, ArraySize(messageBytes) - 1);

   char innerInput[];
   ArrayResize(innerInput, 64 + ArraySize(messageBytes));
   for(i = 0; i < 64; i++)
      innerInput[i] = innerKeyPad[i];
   for(j = 0; j < ArraySize(messageBytes); j++)
      innerInput[64 + j] = messageBytes[j];

   char innerHash[];
   char emptyKey[];
   CryptEncode(CRYPT_HASH_SHA256, innerInput, emptyKey, innerHash);

   char outerInput[];
   ArrayResize(outerInput, 64 + ArraySize(innerHash));
   for(i = 0; i < 64; i++)
      outerInput[i] = outerKeyPad[i];
   for(j = 0; j < ArraySize(innerHash); j++)
      outerInput[64 + j] = innerHash[j];

   char outerHash[];
   CryptEncode(CRYPT_HASH_SHA256, outerInput, emptyKey, outerHash);

   string hexResult = "";
   for(i = 0; i < ArraySize(outerHash); i++)
     {
      string byteHex = StringFormat("%02x", (int)outerHash[i] & 0xFF);
      hexResult += byteHex;
     }
   return(hexResult);
  }

int finaticPostMinimalRouteAttempt(
   string routeSuffix,
   string innerPayloadJson,
   int sequenceValue,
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
   char postData[];
   int postLen = StringToCharArray(canonicalBody, postData, 0, WHOLE_ARRAY);
   if(postLen > 0)
      postLen -= 1;
   ArrayResize(postData, postLen);

   string httpHeaders = "Content-Type: application/json\r\n";
   httpHeaders += "X-Finatic-Connector-Id: " + FinaticConnectorId + "\r\n";
   httpHeaders += "X-Finatic-Secret-Version: " + IntegerToString(FinaticSecretVersion) + "\r\n";
   httpHeaders += "X-Finatic-Scheme-Version: " + IntegerToString(FinaticSigningSchemeVersion) + "\r\n";
   httpHeaders += "X-Finatic-Timestamp: " + IntegerToString(TimeGMT()) + "\r\n";
   if(FinaticSignEnvelopes)
     {
      string signatureHex = finaticHmacSha256Hex(FinaticConnectorSecret, canonicalBody);
      httpHeaders += "X-Finatic-Signature: " + signatureHex + "\r\n";
     }

   char responseData[];
   string responseHeaders;
   ResetLastError();
   int httpCode = WebRequest(
      "POST",
      requestUrl,
      httpHeaders,
      12000,
      postData,
      responseData,
      responseHeaders
   );
   if(httpCode == -1)
     {
      int lastErrorCode = GetLastError();
      Print(
         "Finatic WebRequest failed route=",
         routeSuffix,
         " err=",
         lastErrorCode
      );
      if(lastErrorCode == 4060)
         Print(
            "Finatic err 4060: URL not allowed. Add ",
            g_webRequestAllowlistOrigin,
            " under Tools->Options->Expert Advisors, then restart MT4."
         );
      else if(lastErrorCode == 5200)
         Print(
            "Finatic err 5200: TCP connect failed (allowlist is OK). Confirm FinaticBackground is running at ",
            g_webRequestAllowlistOrigin,
            ". Test in cmd: curl ",
            g_webRequestAllowlistOrigin,
            "/docs — broker-branded MT4 builds may block external WebRequest entirely."
         );
      return(-1);
     }
   responseText = CharArrayToString(responseData, 0, WHOLE_ARRAY);
   return(httpCode);
  }

bool finaticTryExtractSequenceRecovery(string responseText, int &expectedSequence)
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
   expectedSequence = (int)parsedSequence;
   return(true);
  }

bool finaticSequenceRecoveryParserSelfTest()
  {
   int parsedSequence = -1;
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

   int expectedSequence = -1;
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
