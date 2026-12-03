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
#define FINATIC_BYTE char
#define FINATIC_HISTORY_MAX_ROWS 80
#define FINATIC_EA_MAGIC 26071201

input string FinaticConnectorId = "";
input string FinaticConnectorSecret = "";
input string FinaticIngestUrl = "";

string g_webRequestAllowlistOrigin = "";

#include "FinaticSyncCore.mqh"

int    g_poolTicket[];
int    g_poolType[];
double g_poolLots[];
double g_poolPrice[];
double g_poolSl[];
double g_poolTp[];
int    g_poolCount = 0;
bool   g_poolInitialized = false;
uint   g_lastReconcileTick = 0;

// Trade-server clock. MQL4 has no TimeTradeServer(): TimeCurrent() is the server time of the
// last quote and stops while the market is closed. The offset is learned from a quote that has
// just arrived and kept for quiet periods.
datetime g_lastQuoteServerTime = 0;
long     g_serverUtcOffsetSec = 0;
bool     g_serverUtcOffsetKnown = false;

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
   if(!finaticSyncInit(baseUrl))
      return(INIT_FAILED);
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
  }

void OnTick()
  {
  }

// MQL4 has no trade event: detect order-pool changes here, enqueue, then run the sync loop.
void OnTimer()
  {
   finaticObserveTradeServerClock();
   finaticMt4DiffOrderPool();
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

//--- trade-server time -> UTC --------------------------------------------------
bool finaticRoundedServerUtcOffset(long &offsetSec, long &residualSec)
  {
   // Trade-server time minus UTC, rounded to 15 minutes (server zones are whole quarters).
   long rawOffset = (long)TimeCurrent() - (long)TimeGMT();
   long quarters = (long)MathRound((double)rawOffset / 900.0);
   offsetSec = quarters * 900;
   residualSec = rawOffset - offsetSec;
   if(residualSec < 0)
      residualSec = -residualSec;
   return(offsetSec >= -43200 && offsetSec <= 50400);
  }

// Called every timer tick. A changed TimeCurrent() means a quote has just arrived, so its
// server time is current. Until then (EA started while the market is closed) accept the last
// quote only if it lands within 2 minutes of a quarter-hour offset.
void finaticObserveTradeServerClock()
  {
   datetime quoteTime = TimeCurrent();
   bool freshQuote = (g_lastQuoteServerTime > 0 && quoteTime != g_lastQuoteServerTime);
   g_lastQuoteServerTime = quoteTime;
   long offsetSec = 0;
   long residualSec = 0;
   if(quoteTime <= 0 || !finaticRoundedServerUtcOffset(offsetSec, residualSec))
      return;
   if(freshQuote || (!g_serverUtcOffsetKnown && residualSec <= 120))
     {
      if(!g_serverUtcOffsetKnown || offsetSec != g_serverUtcOffsetSec)
         Print("Finatic: trade server UTC offset ", offsetSec / 60, " min");
      g_serverUtcOffsetSec = offsetSec;
      g_serverUtcOffsetKnown = true;
     }
  }

long finaticServerUtcOffsetSeconds()
  {
   finaticObserveTradeServerClock();
   if(g_serverUtcOffsetKnown)
      return(g_serverUtcOffsetSec);
   long offsetSec = 0;
   long residualSec = 0;
   finaticRoundedServerUtcOffset(offsetSec, residualSec);
   return(offsetSec);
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

//--- MT4 order-pool diff -------------------------------------------------------
string finaticMt4FillEvent(string dealId, int ticket, string symbol, double lots, double price, string side, datetime fillServerTime, string login)
  {
   // Core rejects a fill without an execution time (FDX_ORDER_EXECUTION_EVIDENCE_MISSING).
   // The pool diff runs right after the trade, so the last quote time stands in when the
   // terminal has no open/close time for the ticket.
   if(fillServerTime <= 0)
      fillServerTime = TimeCurrent();
   // deal_type uses the MT5 DEAL_TYPE values (0 buy, 1 sell) shared by the Core mapper.
   string dealType = (side == "sell") ? "1" : "0";
   return(
      "{\"event_type\":\"order.fill\",\"payload\":{\"deal_id\":\"" + dealId +
      "\",\"order_id\":\"" + IntegerToString(ticket) +
      "\",\"position_id\":\"" + IntegerToString(ticket) +
      "\",\"symbol\":\"" + finaticJsonEscape(symbol) +
      "\",\"volume\":" + DoubleToString(lots, 4) +
      ",\"price\":" + DoubleToString(price, 5) +
      ",\"side\":\"" + side +
      "\",\"deal_type\":" + dealType +
      ",\"time\":\"" + finaticUtcIso(fillServerTime) +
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
   int total = OrdersTotal();
   int curTicket[];
   int curType[];
   double curLots[];
   double curPrice[];
   double curSl[];
   double curTp[];
   string curSymbol[];
   datetime curOpenTime[];
   ArrayResize(curTicket, total);
   ArrayResize(curType, total);
   ArrayResize(curLots, total);
   ArrayResize(curPrice, total);
   ArrayResize(curSl, total);
   ArrayResize(curTp, total);
   ArrayResize(curSymbol, total);
   ArrayResize(curOpenTime, total);
   int curCount = 0;
   for(int j = 0; j < total; j++)
     {
      if(!OrderSelect(j, SELECT_BY_POS, MODE_TRADES))
         continue;
      int orderType = OrderType();
      if(!finaticIsTradeHistoryOrderType(orderType))
         continue;
      curTicket[curCount] = OrderTicket();
      curType[curCount] = orderType;
      curLots[curCount] = OrderLots();
      curPrice[curCount] = OrderOpenPrice();
      curSl[curCount] = OrderStopLoss();
      curTp[curCount] = OrderTakeProfit();
      curSymbol[curCount] = OrderSymbol();
      // A triggered pending order takes its activation time as the open time.
      curOpenTime[curCount] = OrderOpenTime();
      curCount++;
     }

   if(g_poolInitialized)
     {
      string login = IntegerToString(AccountNumber());
      bool reconcile = false;
      // Opened or changed.
      for(int i = 0; i < curCount; i++)
        {
         int previous = -1;
         for(int k = 0; k < g_poolCount; k++)
            if(g_poolTicket[k] == curTicket[i])
              {
               previous = k;
               break;
              }
         bool nowMarket = finaticIsMarketPositionOrderType(curType[i]);
         string side = finaticMt4OrderSide(curType[i]);
         if(previous < 0 || (nowMarket && !finaticIsMarketPositionOrderType(g_poolType[previous])))
           {
            if(nowMarket)
              {
               finaticOutboxEnqueue(finaticMt4FillEvent(IntegerToString(curTicket[i]), curTicket[i], curSymbol[i], curLots[i], curPrice[i], side, curOpenTime[i], login));
               finaticOutboxEnqueue(finaticMt4PositionEvent(curTicket[i], curSymbol[i], curLots[i], curPrice[i], curSl[i], curTp[i], side, login));
              }
            else
               finaticOutboxEnqueue(finaticMt4OrderEvent(curTicket[i], curSymbol[i], curType[i], curLots[i], curPrice[i], "new", login));
           }
         else if(g_poolSl[previous] != curSl[i] || g_poolTp[previous] != curTp[i] ||
                 g_poolLots[previous] != curLots[i] || g_poolPrice[previous] != curPrice[i])
           {
            if(nowMarket)
               finaticOutboxEnqueue(finaticMt4PositionEvent(curTicket[i], curSymbol[i], curLots[i], curPrice[i], curSl[i], curTp[i], side, login));
            else
               finaticOutboxEnqueue(finaticMt4OrderEvent(curTicket[i], curSymbol[i], curType[i], curLots[i], curPrice[i], "new", login));
           }
        }
      // Closed or deleted: in the old pool, gone from the new one.
      for(int m = 0; m < g_poolCount; m++)
        {
         bool stillOpen = false;
         for(int n = 0; n < curCount; n++)
            if(curTicket[n] == g_poolTicket[m])
              {
               stillOpen = true;
               break;
              }
         if(stillOpen)
            continue;
         string symbolText = "";
         double closePrice = g_poolPrice[m];
         datetime closeTime = 0;
         if(OrderSelect(g_poolTicket[m], SELECT_BY_TICKET))
           {
            symbolText = OrderSymbol();
            if(OrderCloseTime() > 0)
              {
               closePrice = OrderClosePrice();
               closeTime = OrderCloseTime();
              }
           }
         if(finaticIsMarketPositionOrderType(g_poolType[m]))
           {
            // The close is the opposite deal on the same ticket: a BUY closes with a SELL.
            string closeSide = (g_poolType[m] == OP_BUY) ? "sell" : "buy";
            finaticOutboxEnqueue(finaticMt4FillEvent(IntegerToString(g_poolTicket[m]) + "-close", g_poolTicket[m], symbolText, g_poolLots[m], closePrice, closeSide, closeTime, login));
            reconcile = true;
           }
         else
            finaticOutboxEnqueue(finaticMt4OrderEvent(g_poolTicket[m], symbolText, g_poolType[m], g_poolLots[m], g_poolPrice[m], "cancelled", login));
        }
      // A closed position changes account state the event stream does not describe in full:
      // ask for a reconcile snapshot, at most every 30 s.
      if(reconcile && (int)(GetTickCount() - g_lastReconcileTick) >= 30000)
        {
         g_snapshotPending = true;
         g_lastReconcileTick = GetTickCount();
        }
     }

   ArrayResize(g_poolTicket, curCount);
   ArrayResize(g_poolType, curCount);
   ArrayResize(g_poolLots, curCount);
   ArrayResize(g_poolPrice, curCount);
   ArrayResize(g_poolSl, curCount);
   ArrayResize(g_poolTp, curCount);
   for(int c = 0; c < curCount; c++)
     {
      g_poolTicket[c] = curTicket[c];
      g_poolType[c] = curType[c];
      g_poolLots[c] = curLots[c];
      g_poolPrice[c] = curPrice[c];
      g_poolSl[c] = curSl[c];
      g_poolTp[c] = curTp[c];
     }
   g_poolCount = curCount;
   g_poolInitialized = true;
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

string finaticBuildSnapshotInnerPayload()
  {
   string login = IntegerToString(AccountNumber());
   string currency = finaticJsonEscape(AccountCurrency());
   double balance = AccountBalance();
   double equity = AccountEquity();
   double margin = AccountMargin();
   double freeMargin = AccountFreeMargin();

   string accountsJson =
      "[{\"login\":\"" + login +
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
            "\",\"time_open\":\"" + finaticUtcIso(OrderOpenTime()) +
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
            ",\"time_setup\":\"" + finaticUtcIso(OrderOpenTime()) +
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
   int maxRows = finaticExtractJsonIntField(commandObject, "max_rows", FINATIC_HISTORY_MAX_ROWS);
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
            ",\"open_time\":\"" + finaticUtcIso(OrderOpenTime()) + "\"" +
            ",\"close_time\":\"" + finaticUtcIso(OrderCloseTime()) + "\"" +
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
            ",\"open_time\":\"" + finaticUtcIso(OrderOpenTime()) + "\"" +
            ",\"close_time\":\"" + finaticUtcIso(OrderCloseTime()) + "\"" +
            ",\"login\":\"" + login + "\"}";
         orderRows++;
        }
     }
   ordersJson += "]";
   string historyPayload =
      "{\"login\":\"" + login +
      "\",\"initial\":" + (initialSync ? "true" : "false") +
      ",\"from_timestamp_ms\":" + IntegerToString((long)fromTime * 1000) +
      ",\"earliest_available_ms\":" + IntegerToString((long)earliestHistoryAt * 1000) +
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
   // Sync protocol: the history page rides the outbox (ordered, acked, retried).
   string historyEventRecord =
      "{\"event_type\":\"history.batch\",\"payload\":{\"history\":" + historyPayload + "}}";
   bool historyQueued = finaticOutboxEnqueue(historyEventRecord);
   string commandIdentifier = finaticExtractJsonStringField(commandObject, "command_id");
   if(StringLen(commandIdentifier) > 0)
     {
      string resultPayload =
         "{\"command_id\":\"" + commandIdentifier +
         "\",\"accepted\":" + (historyQueued ? "true" : "false") +
         ",\"executed\":" + (historyQueued ? "true" : "false") +
         ",\"status\":\"" + (historyQueued ? "ok" : "error") +
         "\",\"retcode\":0,\"ea_result\":{\"order_rows\":" + IntegerToString(orderRows) + "}}";
      finaticRecordCommandResult(commandIdentifier, resultPayload);
     }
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
