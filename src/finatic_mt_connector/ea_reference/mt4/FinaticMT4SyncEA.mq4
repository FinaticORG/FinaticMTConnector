#property version   "2.00"
#property description "Finatic MT4 Connector (sync protocol v1, preview): outbox + short-hold /sync loop + order-pool diff."

// Sync-protocol preview EA. Not yet a release asset: the legacy FinaticMT4ConnectorEA.mq4
// remains the shipped connector until Phase 0/1 acceptance. Protocol: docs/protocol/sync-v1.md.
// MQL4 has no OnTrade() event handler (the legacy EA's OnTrade is never called), so trade
// events come from diffing the order pool on the timer. Functions after the marker line are
// copied unchanged from FinaticMT4ConnectorEA.mq4 v1.0.2, except sync_history queues its page
// into the outbox and results are recorded instead of POSTed, and every datetime (snapshot,
// history) goes out as UTC ISO-8601 instead of trade-server wall clock.

#define FINATIC_CONNECTOR_VERSION "2.0.0-alpha.1"
#define FINATIC_PLATFORM "mt4"
#define FINATIC_DURABLE_MT4
#define FINATIC_STORAGE_FLAGS FILE_COMMON
#define FINATIC_BYTE char
#define FINATIC_HISTORY_MAX_ROWS 80
#define FINATIC_EA_MAGIC 26071201

input string FinaticConnectorId = "";
input string FinaticConnectorSecret = "";
input string FinaticIngestUrl = "";
// Set by the Finatic provisioner on Finatic-hosted terminals only. Leave empty on your own terminal.
input string FinaticRunnerToken = "";

string g_webRequestAllowlistOrigin = "";

#include "FinaticVerifiedPolicy.mqh"
#include "..\shared\FinaticSyncCore.mqh"
#include "FinaticDurableTransport.mqh"
#include "FinaticMt4Obligations.mqh"
#include "FinaticDeferredHistory.mqh"

int OnInit()
  {
   if(!finaticSyncSelfTest())
     {
      Print("Finatic sync parser self-test failed; connector disabled.");
      return(INIT_FAILED);
     }
   if(!finaticValidateConfiguration())
      return(INIT_FAILED);
   string baseUrl = finaticTrimBaseUrl(FinaticIngestUrl);
   g_webRequestAllowlistOrigin = finaticExtractWebRequestAllowlistOrigin(baseUrl);
   finaticWarnIfIngestUrlUsesCustomPort();
   finaticMt4PolicyInit(); // Missing policy withholds timestamps, not durable observation.
   if(!finaticSyncInit(baseUrl) || !finaticObservationsInit() || !finaticMt4HistoryInit())
     {
      finaticMt4StorageClose();
      return(INIT_FAILED);
     }
   if(!EventSetMillisecondTimer(FINATIC_TIMER_MS))
     {
      Print("Finatic: EventSetMillisecondTimer failed (err=", GetLastError(), "); falling back to a 1 s timer.");
      EventSetTimer(1);
     }
   Print("Finatic MT4 Connector v", FINATIC_CONNECTOR_VERSION, " (sync proto ", FINATIC_PROTO, ") outbox=", g_obCount, " pending_results=", g_resCount);
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   finaticMt4StorageClose();
   if(g_runnerStandby)
      Comment("");
  }

void OnTick()
  {
  }

// MQL4 has no trade event: detect order-pool changes here, enqueue, then run the sync loop.
void OnTimer()
  {
   finaticMt4DiffOrderPool();
   finaticMt4HistoryTick();
   finaticSyncTick();
  }

void finaticStringToBytes(string text, char &output[])
  {
   int length = StringToCharArray(text, output, 0, WHOLE_ARRAY);
   if(length > 0)
      length -= 1;
   ArrayResize(output, length);
  }

string finaticBytesToString(char &data[])
  {
   return(CharArrayToString(data, 0, WHOLE_ARRAY));
  }

int finaticTerminalBuild()
  {
   return((int)TerminalInfoInteger(TERMINAL_BUILD));
  }

void finaticWebRequestFailureHint(int errorCode)
  {
   if(errorCode == 4060)
      Print("Finatic err 4060: URL not allowed. Add ", g_webRequestAllowlistOrigin, " under Tools->Options->Expert Advisors, then restart MT4.");
   else if(errorCode == 5200)
      Print("Finatic err 5200: TCP connect failed (allowlist is OK). Confirm the ingest host is reachable from this machine; MT4 WebRequest only reaches ports 80/443.");
  }

void finaticWarnIfIngestUrlUsesCustomPort()
  {
   // MQL4 WebRequest maps http->:80 and https->:443 only; an explicit other port yields err 5200.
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
   Print("Finatic WARNING: MT4 WebRequest cannot use custom port :", portToken, " (err 5200).");
  }

//--- trade-server time -> UTC (verified event-date policy only) ----------------
string finaticUtcIso(datetime serverTime)
  {
   long milliseconds = 0;
   if(!finaticMt4UtcMilliseconds(serverTime, false, milliseconds))
      return("");
   MqlDateTime parts;
   if(!TimeToStruct((datetime)(milliseconds / 1000), parts))
      return("");
   return(StringFormat("%04d-%02d-%02dT%02d:%02d:%02dZ", parts.year, parts.mon,
                       parts.day, parts.hour, parts.min, parts.sec));
  }

//--- MT4 order-pool diff -------------------------------------------------------
string finaticMt4FillEvent(string dealId, int ticket, string symbol, double lots, double price, string side, datetime fillServerTime, string login)
  {
   if(fillServerTime <= 0 || ticket <= 0 || StringLen(symbol) == 0 ||
      lots <= 0 || price <= 0 || !MathIsValidNumber(lots) || !MathIsValidNumber(price) ||
      (side != "buy" && side != "sell"))
      return("");
   string fillUtc = finaticUtcIso(fillServerTime);
   if(StringLen(fillUtc) == 0)
     {
      Print("{\"event\":\"fill_unresolved\",\"reason\":\"" + g_policyDiagnostic + "\"}");
      return("");
     }
   // deal_type uses the MT5 DEAL_TYPE values (0 buy, 1 sell) shared by the Core mapper.
   string dealType = (side == "sell") ? "1" : "0";
   return(
      "{\"event_type\":\"order.fill\",\"payload\":{\"deal_id\":\"" + dealId +
      "\",\"order_id\":\"" + IntegerToString(ticket) +
      "\",\"position_id\":\"" + IntegerToString(ticket) +
      "\",\"symbol\":\"" + finaticJsonEscape(symbol) +
      "\",\"volume\":" + DoubleToString(lots, 8) +
      ",\"price\":" + DoubleToString(price, 8) +
      ",\"side\":\"" + side +
      "\",\"deal_type\":" + dealType +
      ",\"time\":\"" + fillUtc +
      "\",\"login\":\"" + login + "\"}}"
   );
  }

string finaticMt4PositionEvent(int ticket, string symbol, double lots, double price, double sl, double tp, string side, string login)
  {
   return(
      "{\"event_type\":\"position.upsert\",\"payload\":{\"position_id\":\"" + IntegerToString(ticket) +
      "\",\"symbol\":\"" + finaticJsonEscape(symbol) +
      "\",\"volume\":" + DoubleToString(lots, 4) +
      ",\"price_open\":" + DoubleToString(price, 5) +
      ",\"stop_loss\":" + DoubleToString(sl, 5) +
      ",\"take_profit\":" + DoubleToString(tp, 5) +
      ",\"side\":\"" + side +
      "\",\"login\":\"" + login + "\"}}"
   );
  }

string finaticMt4OrderEvent(int ticket, string symbol, int orderType, double lots, double price, string status, string login)
  {
   return(
      "{\"event_type\":\"order.upsert\",\"payload\":{\"order_id\":\"" + IntegerToString(ticket) +
      "\",\"symbol\":\"" + finaticJsonEscape(symbol) +
      "\",\"side\":\"" + finaticMt4OrderSide(orderType) +
      "\",\"status\":\"" + status +
      "\",\"order_type\":\"" + finaticMt4OrderTypeName(orderType) +
      "\",\"limit_price\":" + DoubleToString(price, 5) +
      ",\"volume\":" + DoubleToString(lots, 4) +
      ",\"login\":\"" + login + "\"}}"
   );
  }

void finaticMt4DiffOrderPool()
  {
   finaticObligationsTick();
  }

// ---- copied from FinaticMT4ConnectorEA.mq4 v1.0.2 (see header for the edits) ----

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
   if(!finaticMt4PolicyScopeValid())
      return("");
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
   if(orderCount < 0)
      return("");
   for(int j = orderCount - 1; j >= 0; j--)
     {
      if(!OrderSelect(j, SELECT_BY_POS, MODE_TRADES))
         return("");
      string openUtc = finaticUtcIso(OrderOpenTime());
      if(openUtc == "")
         return("");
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
            "\",\"time_open\":\"" + openUtc +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"volume\":" + DoubleToString(orderVolume, 4) +
            ",\"price_open\":" + DoubleToString(OrderOpenPrice(), 5) +
            ",\"stop_loss\":" + DoubleToString(OrderStopLoss(), 5) +
            ",\"take_profit\":" + DoubleToString(OrderTakeProfit(), 5) +
            ",\"price_current\":" + DoubleToString(OrderClosePrice(), 5) +
            ",\"profit\":" + DoubleToString(OrderProfit(), 2) +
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
            ",\"time_setup\":\"" + openUtc +
            "\",\"login\":\"" + login + "\"}";
        }
     }
   if(OrdersTotal() != orderCount || !finaticMt4PolicyScopeValid())
      return("");
   positionsJson += "]";
   ordersJson += "]";

   return(
      "{\"accounts\":" + accountsJson +
      ",\"positions\":" + positionsJson +
      ",\"orders\":" + ordersJson +
      ",\"balances\":[]}"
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
   string commandId = finaticExtractJsonStringField(commandObject, "command_id");
   if(commandId == "") commandId = finaticExtractJsonStringField(commandObject, "id");
   finaticMt4HandleHistoryCommand(commandObject, commandId);
  }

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

int finaticResolveMt4OrderCommand(string actionValue, string orderTypeValue)
  {
   bool isBuy = (actionValue == "buy");
   if(orderTypeValue == "market")
      return(isBuy ? OP_BUY : OP_SELL);
   if(orderTypeValue == "limit")
      return(isBuy ? OP_BUYLIMIT : OP_SELLLIMIT);
   return(isBuy ? OP_BUYSTOP : OP_SELLSTOP);
  }

// A symbol just added to Market Watch has no quote until the terminal syncs it (about 1 s).
void finaticWaitForQuote(string symbolValue)
  {
   for(int attempt = 0; attempt < 30 && MarketInfo(symbolValue, MODE_BID) <= 0.0; attempt++)
     {
      Sleep(100);
      RefreshRates();
     }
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

   if(!SymbolSelect(symbolValue, true))
     {
      finaticPostCommandResultDetailed(commandIdentifier, false, 0, GetLastError(), "symbol select failed");
      return;
     }
   if(orderTypeValue == "market")
      finaticWaitForQuote(symbolValue);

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

bool finaticValidateConfiguration()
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
   if(StringLen(FinaticConnectorId) < 8)
     {
      Print("Finatic: set FinaticConnectorId from the Connect portal.");
      return(false);
     }
   if(StringLen(FinaticConnectorSecret) < 8)
     {
      Print("Finatic: set FinaticConnectorSecret from the Connect portal.");
      return(false);
     }
   return(true);
  }
