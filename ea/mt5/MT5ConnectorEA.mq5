#property version   "1.26"
#ifdef CONNECTOR_HOSTED_BUILD
#property description "MT5 Connector v1.0.26 (hosted build) — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."
#else
#ifdef CONNECTOR_NO_DLL_BUILD
#property description "MT5 Connector v1.0.26 (no-DLL build) — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."
#else
#property description "MT5 Connector v1.0.26 — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."
#endif
#endif

#define CONNECTOR_VERSION "1.0.26"

input string Platform = "mt5";
input string ConnectorId = "";
input string ConnectorSecret = "";
input string IngestUrl = "";
input int    SigningSchemeVersion = 1;
input int    TimestampSkewSeconds = 300;
input bool   SnapshotRequired = true;
input int    HeartbeatSeconds = 15;
input int    SecretVersion = 1;
input bool   SignEnvelopes = true;
// Set only on hosted cloud terminals by the provisioner. Leave empty on your own terminal.
input string RunnerToken = "";
input int    HistoryMaxRows = 1500;
// Live ticks are opt-in by the server: it asks for them in its heartbeat answer only while something reads quotes
// from this account. Set false to never send ticks, whatever the server asks.
input bool   SendTicks = true;

#define CONNECTOR_MAX_PERSISTED_SEQUENCE 9007199254740991
#define CONNECTOR_MAX_RECOVERABLE_SEQUENCE 9007199254740990

long   g_ingestSequence = 0;
int    g_sequenceRecoveryCount = 0;
bool   g_ingestConfigurationValid = false;
string g_ingestBaseUrl = "";
string g_sequenceStateKey = "";
// Single runner: true while the server answers runner:"standby" (a hosted cloud terminal runs this
// account). A standby EA executes no commands and sends no events or snapshots; it keeps a
// slow heartbeat and resumes by itself when the server answers runner:"active".
bool     g_runnerStandby = false;
datetime g_lastStandbyHeartbeat = 0;
#define CONNECTOR_STANDBY_HEARTBEAT_SECONDS 60

// ---- Live ticks (server-driven; see connectorTickApplyDirective).
// The EA sends nothing until the heartbeat answer carries {"market_data":{"ticks":true,"interval_ms":1000,"watch":[..]}}.
// An older server never sends it and an older EA ignores it, so either side can be updated first.
#define CONNECTOR_TICK_SLOTS 24
#define CONNECTOR_TICK_DEFAULT_INTERVAL_MS 1000
#define CONNECTOR_TICK_MIN_INTERVAL_MS 250
#define CONNECTOR_TICK_MAX_INTERVAL_MS 5000
#define CONNECTOR_TICK_BACKOFF_MAX_SECONDS 60
bool     g_ticksOn = false;
int      g_ticksIntervalMs = CONNECTOR_TICK_DEFAULT_INTERVAL_MS;
int      g_ticksTimerMs = 0;
string   g_tickWatch = "|";
datetime g_lastHeartbeatAt = 0;
datetime g_ticksBackoffUntil = 0;
int      g_ticksBackoffSeconds = 0;
int      g_tickSlots = 0;
string   g_tickSymbol[CONNECTOR_TICK_SLOTS];
double   g_tickBid[CONNECTOR_TICK_SLOTS];
double   g_tickAsk[CONNECTOR_TICK_SLOTS];
double   g_tickLast[CONNECTOR_TICK_SLOTS];
long     g_tickTimeMsc[CONNECTOR_TICK_SLOTS];

// ---- Transport. Three builds from this one source:
// - Standard build (this file): HTTP goes through WinINet, so the terminal needs no WebRequest
//   allow-list and any port works. MetaTrader only starts it with DLL imports allowed for this EA
//   (the one-step setup allows that for this EA only).
// - No-DLL build (the NoDLL wrapper defines CONNECTOR_NO_DLL_BUILD): WebRequest only, no DLL import at
//   all, for terminals that forbid DLLs. It needs the ingest URL in the WebRequest allow-list.
// - Hosted build (CONNECTOR_HOSTED_BUILD): WinINet, hosted cloud terminals only.
#ifndef CONNECTOR_NO_DLL_BUILD
#import "wininet.dll"
long InternetOpenW(string agent, uint accessType, string proxy, string proxyBypass, uint flags);
long InternetConnectW(long internet, string server, ushort port, string user, string password, uint service, uint flags, long context);
long HttpOpenRequestW(long connection, string verb, string object, string version, string referer, long acceptTypes, uint flags, long context);
int  HttpSendRequestW(long request, string headers, uint headersLength, uchar &optional[], uint optionalLength);
int  HttpQueryInfoW(long request, uint infoLevel, uint &buffer, uint &bufferLength, uint &index);
int  InternetReadFile(long file, uchar &buffer[], uint toRead, uint &read);
int  InternetSetOptionW(long internet, uint option, uint &buffer, uint bufferLength);
int  InternetCloseHandle(long internet);
#import
#define CONNECTOR_INET_OPEN_TYPE_PRECONFIG 0
#define CONNECTOR_INET_SERVICE_HTTP 3
#define CONNECTOR_INET_FLAG_SECURE 0x00800000
#define CONNECTOR_INET_FLAG_RELOAD 0x80000000
#define CONNECTOR_INET_FLAG_NO_CACHE_WRITE 0x04000000
#define CONNECTOR_INET_FLAG_KEEP_CONNECTION 0x00400000
#define CONNECTOR_INET_FLAG_NO_COOKIES 0x00080000
#define CONNECTOR_HTTP_QUERY_STATUS_CODE 19
#define CONNECTOR_HTTP_QUERY_FLAG_NUMBER 0x20000000
#define CONNECTOR_INET_OPTION_CONNECT_TIMEOUT 2
#define CONNECTOR_INET_OPTION_SEND_TIMEOUT 5
#define CONNECTOR_INET_OPTION_RECEIVE_TIMEOUT 6
long     g_directInternet = 0;  // one WinINet session per EA, reused (keeps TLS connections alive)

// User-Agent of the direct (WinINet) transport.
string connectorUserAgent()
  {
#ifdef CONNECTOR_HOSTED_BUILD
   return("Connector/" + CONNECTOR_VERSION + " (hosted)");
#else
   return("Connector/" + CONNECTOR_VERSION);
#endif
  }

// POSTs body to url through WinINet. Returns the HTTP status, or -1 when no response arrived.
int connectorDirectHttpPost(string url, string headers, int timeoutMs, uchar &body[], uchar &response[])
  {
   ArrayResize(response, 0);
   bool secure = (StringFind(url, "https://") == 0);
   int schemeLength = secure ? 8 : (StringFind(url, "http://") == 0 ? 7 : -1);
   if(schemeLength < 0)
      return(-1);
   string rest = StringSubstr(url, schemeLength);
   int slash = StringFind(rest, "/");
   string hostPort = (slash < 0) ? rest : StringSubstr(rest, 0, slash);
   string path = (slash < 0) ? "/" : StringSubstr(rest, slash);
   ushort port = secure ? 443 : 80;
   string host = hostPort;
   int colon = StringFind(hostPort, ":");
   if(colon > 0)
     {
      host = StringSubstr(hostPort, 0, colon);
      port = (ushort)StringToInteger(StringSubstr(hostPort, colon + 1));
     }
   if(g_directInternet == 0)
     {
      g_directInternet = InternetOpenW(connectorUserAgent(), CONNECTOR_INET_OPEN_TYPE_PRECONFIG, NULL, NULL, 0);
      if(g_directInternet == 0)
        {
         Print("Connector HTTP: InternetOpen failed");
         return(-1);
        }
      uint timeout = (uint)timeoutMs;
      InternetSetOptionW(g_directInternet, CONNECTOR_INET_OPTION_CONNECT_TIMEOUT, timeout, 4);
      InternetSetOptionW(g_directInternet, CONNECTOR_INET_OPTION_SEND_TIMEOUT, timeout, 4);
      InternetSetOptionW(g_directInternet, CONNECTOR_INET_OPTION_RECEIVE_TIMEOUT, timeout, 4);
     }
   long connection = InternetConnectW(g_directInternet, host, port, NULL, NULL, CONNECTOR_INET_SERVICE_HTTP, 0, 0);
   if(connection == 0)
     {
      Print("Connector HTTP: InternetConnect failed");
      return(-1);
     }
   uint flags = CONNECTOR_INET_FLAG_RELOAD | CONNECTOR_INET_FLAG_NO_CACHE_WRITE |
                CONNECTOR_INET_FLAG_KEEP_CONNECTION | CONNECTOR_INET_FLAG_NO_COOKIES;
   if(secure)
      flags |= CONNECTOR_INET_FLAG_SECURE;
   long request = HttpOpenRequestW(connection, "POST", path, "HTTP/1.1", NULL, 0, flags, 0);
   if(request == 0)
     {
      Print("Connector HTTP: HttpOpenRequest failed");
      InternetCloseHandle(connection);
      return(-1);
     }
   int statusCode = -1;
   if(HttpSendRequestW(request, headers, (uint)StringLen(headers), body, (uint)ArraySize(body)) == 0)
      Print("Connector HTTP: HttpSendRequest failed");
   else
     {
      uint status = 0, statusLength = 4, index = 0;
      if(HttpQueryInfoW(request, CONNECTOR_HTTP_QUERY_STATUS_CODE | CONNECTOR_HTTP_QUERY_FLAG_NUMBER, status, statusLength, index) != 0)
         statusCode = (int)status;
      uchar chunk[];
      ArrayResize(chunk, 8192);
      uint received = 0;
      while(InternetReadFile(request, chunk, 8192, received) != 0 && received > 0)
        {
         int previous = ArraySize(response);
         ArrayResize(response, previous + (int)received);
         ArrayCopy(response, chunk, previous, 0, (int)received);
        }
     }
   InternetCloseHandle(request);
   InternetCloseHandle(connection);
   return(statusCode);
  }

#else
// No DLL import in this build: the WinINet transport does not exist and is never selected.
int connectorDirectHttpPost(string url, string headers, int timeoutMs, uchar &body[], uchar &response[])
  {
   ArrayResize(response, 0);
   return(-1);
  }
#endif

bool     g_directHttp = false;  // true: WinINet transport (standard and hosted builds); false: WebRequest (no-DLL build)

#ifdef CONNECTOR_HOSTED_BUILD
// ---- Hosted build: MT5ConnectorEAHosted.mq5 defines CONNECTOR_HOSTED_BUILD and includes this file.
// It runs only on hosted cloud terminals started by the provisioner:
// - HTTP always goes through the direct transport above, so the terminal needs no WebRequest
//   allow-list. The terminal must allow DLL imports ([Experts] AllowDllImport=1).
// - RunnerToken is required (the single-runner token the provisioner registered).
// - Market Watch stays empty: a symbol is selected only for an order and released afterwards.
//   The terminal itself refuses to hide symbols with open positions/orders or an open chart.
#define HOSTED_MARKET_WATCH_TRIM_SECONDS 300
datetime g_hostedLastMarketWatchTrim = 0;

// Hides every Market Watch symbol the terminal lets go of. The terminal keeps the chart symbol and
// symbols with open positions or pending orders, which is exactly what the connector still needs.
void connectorHostedTrimMarketWatch()
  {
   g_hostedLastMarketWatchTrim = TimeLocal();
   for(int index = SymbolsTotal(true) - 1; index >= 0; index--)
     {
      string symbolName = SymbolName(index, true);
      if(symbolName != _Symbol && !connectorTickSymbolListed(g_tickWatch, symbolName))
         SymbolSelect(symbolName, false);
     }
  }

bool connectorHostedValidateRuntime()
  {
   if(StringLen(RunnerToken) < 1)
     {
      Print("Connector hosted build: RunnerToken is required. This build runs only on hosted cloud terminals.");
      return(false);
     }
   if(!MQLInfoInteger(MQL_DLLS_ALLOWED))
     {
      Print("Connector hosted build: allow DLL imports for this EA ([Experts] AllowDllImport=1).");
      return(false);
     }
   return(true);
  }
#endif

// Tells the setup file how this start went: the day's log also holds the lines of earlier runs.
void connectorWriteStartState(string state)
  {
   int handle = FileOpen("connector-start.txt", FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(handle == INVALID_HANDLE)
      return;
   FileWriteString(handle, state);
   FileClose(handle);
  }

int OnInit()
  {
   if(!connectorSequenceRecoveryParserSelfTest())
     {
      Print("Connector sequence recovery parser self-test failed; connector disabled.");
      return(INIT_FAILED);
     }
   g_ingestConfigurationValid = connectorValidateIngestConfiguration();
   if(!g_ingestConfigurationValid)
     return(INIT_FAILED);
#ifdef CONNECTOR_HOSTED_BUILD
   if(!connectorHostedValidateRuntime())
     {
      g_ingestConfigurationValid = false;
      return(INIT_PARAMETERS_INCORRECT);
     }
   connectorHostedTrimMarketWatch();
   g_directHttp = true;
#else
#ifdef CONNECTOR_NO_DLL_BUILD
   g_directHttp = false;
#else
   g_directHttp = true;
#endif
#endif
   g_ingestBaseUrl = connectorTrimBaseUrl(IngestUrl);
   g_sequenceStateKey = legacySequencePrefix() + ConnectorId;
   connectorRestoreIngestSequence();
   connectorSendSetupDiagnostic(true);
   if(SnapshotRequired)
      connectorPushSnapshot();
   EventSetTimer(HeartbeatSeconds);
#ifdef CONNECTOR_HOSTED_BUILD
   Print("MT5 Connector v1.0.26 (hosted build): timer=", HeartbeatSeconds, "s base=", g_ingestBaseUrl, " signed=", SignEnvelopes);
#else
   Print("MT5 Connector v1.0.26: timer=", HeartbeatSeconds, "s base=", g_ingestBaseUrl, " signed=", SignEnvelopes,
         " transport=", (g_directHttp ? "direct" : "webrequest"));
#endif
   connectorWriteStartState("running");
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   if(g_runnerStandby)
      Comment("");
  }

void OnTick()
  {
  }

void OnTimer()
  {
   if(!g_ingestConfigurationValid)
      return;
#ifdef CONNECTOR_HOSTED_BUILD
   if(TimeLocal() - g_hostedLastMarketWatchTrim >= HOSTED_MARKET_WATCH_TRIM_SECONDS)
      connectorHostedTrimMarketWatch();
#endif
   connectorSendSetupDiagnostic(false);
   if(g_runnerStandby)
     {
      connectorTickSetOn(false, 0);
      if(TimeLocal() - g_lastStandbyHeartbeat < CONNECTOR_STANDBY_HEARTBEAT_SECONDS)
         return;
      g_lastStandbyHeartbeat = TimeLocal();
     }
   // While ticks run the timer fires every interval_ms; the heartbeat keeps its own cadence.
   if(g_ticksOn && TimeLocal() - g_lastHeartbeatAt < HeartbeatSeconds)
     {
      connectorTickPush();
      return;
     }
   g_lastHeartbeatAt = TimeLocal();
   bool wasStandby = g_runnerStandby;
   string responseBody = connectorPostMinimalRoute("heartbeat", "{}");
   if(StringLen(responseBody) == 0 || g_runnerStandby)
      return;
   connectorTickApplyDirective(responseBody);
   // Back from standby: send a fresh snapshot (no data was sent while on standby).
   if(wasStandby || connectorResponseRequestsSnapshot(responseBody))
      connectorPushSnapshot();
   connectorDrainPendingCommands(responseBody);
   connectorTickPush();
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
   string eventsJson = "[" + connectorBuildTransactionEventJson(trans) + "]";
   string innerPayload = "{\"events\":" + eventsJson + "}";
   connectorPostMinimalRoute("events", innerPayload);
  }

bool connectorValidateIngestConfiguration()
  {
   if(StringLen(IngestUrl) < 12)
     {
      Print("Connector: set IngestUrl from the Connect portal.");
      return(false);
     }
   if(StringFind(IngestUrl, "http://", 0) != 0 && StringFind(IngestUrl, "https://", 0) != 0)
     {
      Print("Connector: IngestUrl must start with http:// or https://");
      return(false);
     }
   if(StringLen(Platform) < 2)
     return(false);
   if(SecretVersion < 1)
      return(false);
   if(SignEnvelopes && StringLen(ConnectorSecret) < 8)
     {
      Print("Connector: signed envelopes require ConnectorSecret.");
      return(false);
     }
   return(true);
  }

string connectorTrimBaseUrl(string baseUrl)
  {
   string trimmed = baseUrl;
   StringTrimLeft(trimmed);
   StringTrimRight(trimmed);
   while(StringLen(trimmed) > 0 && StringGetCharacter(trimmed, StringLen(trimmed) - 1) == '/')
      trimmed = StringSubstr(trimmed, 0, StringLen(trimmed) - 1);
   return(trimmed);
  }

void connectorRestoreIngestSequence()
  {
   if(StringLen(g_sequenceStateKey) < 1 || !GlobalVariableCheck(g_sequenceStateKey))
      return;
   double storedValue = GlobalVariableGet(g_sequenceStateKey);
   if(storedValue < 0 || storedValue > CONNECTOR_MAX_PERSISTED_SEQUENCE || MathFloor(storedValue) != storedValue)
     {
      Print("Connector sequence state invalid; starting at zero for safe recovery.");
      return;
     }
   g_ingestSequence = (long)storedValue;
  }

void connectorPersistIngestSequence()
  {
   if(StringLen(g_sequenceStateKey) < 1)
      return;
   if(!GlobalVariableSet(g_sequenceStateKey, (double)g_ingestSequence))
     {
      Print("Connector sequence state persistence failed.");
      return;
     }
   GlobalVariablesFlush();
  }

string connectorBuildRouteUrl(string routeSuffix)
  {
   return(g_ingestBaseUrl + "/" + routeSuffix);
  }

string connectorJsonEscape(string value)
  {
   string out = value;
   StringReplace(out, "\\", "\\\\");
   StringReplace(out, "\"", "\\\"");
   // Control characters (a newline in an order comment) would make the JSON invalid.
   for(int code = 1; code < 32; code++)
      StringReplace(out, ShortToString((ushort)code), StringFormat("\\u%04x", code));
   return(out);
  }

string connectorMt5OrderTypeName(long orderType)
  {
   if(orderType == ORDER_TYPE_BUY_LIMIT || orderType == ORDER_TYPE_SELL_LIMIT)
      return("limit");
   if(orderType == ORDER_TYPE_BUY_STOP || orderType == ORDER_TYPE_SELL_STOP)
      return("stop");
   if(orderType == ORDER_TYPE_BUY_STOP_LIMIT || orderType == ORDER_TYPE_SELL_STOP_LIMIT)
      return("stop_limit");
   return("market");
  }

string connectorMt5OrderSide(long orderType)
  {
   if(orderType == ORDER_TYPE_SELL || orderType == ORDER_TYPE_SELL_LIMIT ||
      orderType == ORDER_TYPE_SELL_STOP || orderType == ORDER_TYPE_SELL_STOP_LIMIT)
      return("sell");
   return("buy");
  }

string connectorMt5OrderStateName(long orderState)
  {
   if(orderState == ORDER_STATE_CANCELED)
      return("cancelled");
   if(orderState == ORDER_STATE_PARTIAL)
      return("partially_filled");
   if(orderState == ORDER_STATE_FILLED)
      return("filled");
   return("new");
  }

string connectorMt5DealSide(long dealType)
  {
   // Deals carry DEAL_TYPE_*; trans.order_type is not filled for DEAL_ADD.
   if(dealType == DEAL_TYPE_SELL)
      return("sell");
   return("buy");
  }

string connectorMt5TerminalOrderStatus(long orderState)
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

long connectorServerUtcOffsetSeconds()
  {
   // Trade-server time minus UTC, rounded to 15 minutes (server zones are whole quarters).
   long rawOffset = (long)TimeTradeServer() - (long)TimeGMT();
   long quarters = (long)MathRound((double)rawOffset / 900.0);
   return(quarters * 900);
  }

string connectorUtcIso(datetime serverTime)
  {
   // MQL datetimes are trade-server wall clock; ingest expects UTC.
   if(serverTime <= 0)
      return("");
   MqlDateTime parts;
   TimeToStruct((datetime)((long)serverTime - connectorServerUtcOffsetSeconds()), parts);
   return(StringFormat("%04d-%02d-%02dT%02d:%02d:%02dZ",
                       parts.year, parts.mon, parts.day, parts.hour, parts.min, parts.sec));
  }

string connectorAccountTradeModeName(ENUM_ACCOUNT_TRADE_MODE tradeMode)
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

// Prices go on the wire with the symbol's own digits, never fewer than five: an instrument quoted
// with more than five decimals (crypto, some CFDs) used to serialize rounded or as 0.00000. An unknown
// symbol (no digits to read) keeps eight decimals so nothing is cut.
string connectorPriceText(string symbolValue, double price)
  {
   int digits = 8;
   if(StringLen(symbolValue) > 0)
      digits = MathMax(5, (int)SymbolInfoInteger(symbolValue, SYMBOL_DIGITS));
   return(DoubleToString(price, digits));
  }

// Price fields of a pending order row. The entry price of a stop order is its trigger (stop_price);
// the entry price of a limit order is its limit_price; a stop-limit order's limit is stopLimitPrice.
// The attached stop-loss and take-profit travel in their own fields and never in stop_price.
string connectorPendingOrderPricesJson(string symbolValue, bool isStopTrigger, double entryPrice,
                                       double stopLimitPrice, double stopLoss, double takeProfit)
  {
   double limitPrice = isStopTrigger ? stopLimitPrice : entryPrice;
   double stopPrice = isStopTrigger ? entryPrice : 0.0;
   return(
      "\"limit_price\":" + connectorPriceText(symbolValue, limitPrice) +
      ",\"stop_price\":" + connectorPriceText(symbolValue, stopPrice) +
      ",\"stop_loss\":" + connectorPriceText(symbolValue, stopLoss) +
      ",\"take_profit\":" + connectorPriceText(symbolValue, takeProfit)
   );
  }

// A snapshot may say "this is the complete open set of the logged-in account" only when the terminal is
// connected to its trade server, a login is active and every list was built without a skipped row
// (a disconnected terminal reports empty lists, which Core must never read as "everything closed").
string connectorSnapshotCompleteJson(bool listsComplete)
  {
   if(!listsComplete)
      return("");
   if(TerminalInfoInteger(TERMINAL_CONNECTED) == 0)
      return("");
   if(AccountInfoInteger(ACCOUNT_LOGIN) <= 0)
      return("");
   return(",\"snapshot_complete\":true");
  }

// Snapshot accounts[].trade_allowed: the terminal's own answer to "can this login trade?" (ACCOUNT_TRADE_ALLOWED
// is false for an investor, read-only password; MT4 reads it with AccountInfoInteger too). A disconnected terminal
// answers false for everything, so it is left out then: the server reads a missing field as unknown, never as read-only.
string connectorAccountTradeAllowedJson()
  {
   if(TerminalInfoInteger(TERMINAL_CONNECTED) == 0)
      return("");
   return(AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) != 0 ? ",\"trade_allowed\":true" : ",\"trade_allowed\":false");
  }

string connectorBuildSnapshotInnerPayload()
  {
   string login = IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN));
   string currency = connectorJsonEscape(AccountInfoString(ACCOUNT_CURRENCY));
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double margin = AccountInfoDouble(ACCOUNT_MARGIN);
   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   // Paper vs live comes from the terminal's trade mode, never a guess.
   string server = connectorJsonEscape(AccountInfoString(ACCOUNT_SERVER));
   string tradeMode = connectorAccountTradeModeName(
      (ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE)
   );

   string accountsJson =
      "[{\"login\":\"" + login +
      "\",\"server\":\"" + server +
      "\",\"trade_mode\":\"" + tradeMode +
      "\"" + connectorAccountTradeAllowedJson() +
      ",\"currency\":\"" + currency +
      "\",\"balance\":" + DoubleToString(balance, 2) +
      ",\"equity\":" + DoubleToString(equity, 2) +
      ",\"margin\":" + DoubleToString(margin, 2) +
      ",\"free_margin\":" + DoubleToString(freeMargin, 2) + "}]";

   int positionsRead = 0;  // [snap]
   int ordersRead = 0;  // [snap]
   string positionsJson = "[";
   int positionCount = PositionsTotal();
   for(int i = 0; i < positionCount; i++)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      positionsRead++;  // [snap]
      if(StringLen(positionsJson) > 1)
         positionsJson += ",";
      string symbol = connectorJsonEscape(PositionGetString(POSITION_SYMBOL));
      double volume = PositionGetDouble(POSITION_VOLUME);
      double priceOpen = PositionGetDouble(POSITION_PRICE_OPEN);
      double stopLoss = PositionGetDouble(POSITION_SL);
      double takeProfit = PositionGetDouble(POSITION_TP);
      double priceCurrent = PositionGetDouble(POSITION_PRICE_CURRENT);
      double positionProfit = PositionGetDouble(POSITION_PROFIT);
      long sideType = (long)PositionGetInteger(POSITION_TYPE);
      string side = (sideType == POSITION_TYPE_SELL) ? "sell" : "buy";
      datetime openTime = (datetime)PositionGetInteger(POSITION_TIME);
      positionsJson +=
         "{\"position_id\":\"" + IntegerToString((long)ticket) +
         "\",\"time_open\":\"" + connectorUtcIso(openTime) +
         "\",\"symbol\":\"" + symbol +
         "\",\"volume\":" + DoubleToString(volume, 4) +
         ",\"price_open\":" + connectorPriceText(symbol, priceOpen) +
         ",\"stop_loss\":" + connectorPriceText(symbol, stopLoss) +
         ",\"take_profit\":" + connectorPriceText(symbol, takeProfit) +
         ",\"price_current\":" + connectorPriceText(symbol, priceCurrent) +
         ",\"profit\":" + DoubleToString(positionProfit, 2) +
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
      ordersRead++;  // [snap]
      if(StringLen(ordersJson) > 1)
         ordersJson += ",";
      string orderSymbol = connectorJsonEscape(OrderGetString(ORDER_SYMBOL));
      double orderVolume = OrderGetDouble(ORDER_VOLUME_CURRENT);
      long orderType = (long)OrderGetInteger(ORDER_TYPE);
      long orderState = (long)OrderGetInteger(ORDER_STATE);
      double orderPriceOpen = OrderGetDouble(ORDER_PRICE_OPEN);
      bool isStopLimit = (orderType == ORDER_TYPE_BUY_STOP_LIMIT || orderType == ORDER_TYPE_SELL_STOP_LIMIT);
      bool isStopTrigger = (isStopLimit || orderType == ORDER_TYPE_BUY_STOP || orderType == ORDER_TYPE_SELL_STOP);
      double stopLimitPrice = isStopLimit ? OrderGetDouble(ORDER_PRICE_STOPLIMIT) : 0.0;
      datetime setupTime = (datetime)OrderGetInteger(ORDER_TIME_SETUP);
      ordersJson +=
         "{\"order_id\":\"" + IntegerToString((long)orderTicket) +
         "\",\"symbol\":\"" + orderSymbol +
         "\",\"volume_current\":" + DoubleToString(orderVolume, 4) +
         ",\"order_type\":\"" + connectorMt5OrderTypeName(orderType) +
         "\",\"side\":\"" + connectorMt5OrderSide(orderType) +
         "\",\"status\":\"" + connectorMt5OrderStateName(orderState) +
         "\"," +
         connectorPendingOrderPricesJson(
            orderSymbol, isStopTrigger, orderPriceOpen, stopLimitPrice,
            OrderGetDouble(ORDER_SL), OrderGetDouble(ORDER_TP)) +
         ",\"time_setup\":\"" + connectorUtcIso(setupTime) +
         "\",\"login\":\"" + login + "\"}";
     }
   ordersJson += "]";
   // A skipped row or a set that changed while it was read means the lists are not whole.  // [snap]
   bool listsComplete = (positionsRead == positionCount && ordersRead == orderCount &&  // [snap]
                         PositionsTotal() == positionCount && OrdersTotal() == orderCount);  // [snap]

   return(
      "{\"accounts\":" + accountsJson +
      ",\"positions\":" + positionsJson +
      ",\"orders\":" + ordersJson +
      ",\"balances\":[]" + connectorSnapshotCompleteJson(listsComplete) + "}"
   );
  }

void connectorPushSnapshot()
  {
   string innerPayload = connectorBuildSnapshotInnerPayload();
   string responseBody = connectorPostMinimalRoute("snapshot", innerPayload);
   // sync_history is enqueued on snapshot ingest; drain here (not only heartbeat).
   if(StringLen(responseBody) > 0)
      connectorDrainPendingCommands(responseBody);
  }

string connectorMt5DealEntryName(long dealEntry)
  {
   if(dealEntry == DEAL_ENTRY_IN)
      return("in");
   if(dealEntry == DEAL_ENTRY_OUT)
      return("out");
   if(dealEntry == DEAL_ENTRY_INOUT)
      return("inout");
   if(dealEntry == DEAL_ENTRY_OUT_BY)
      return("out_by");
   return("unknown");
  }

// What the broker charged on one deal, plus the fields that tell an opening deal from a closing one.
// Commission, swap and fee are signed account-currency amounts (a charge is negative), sent as the
// terminal reports them; Core turns commission + fee into the fill's commission_fee. The deal must be
// in the terminal's history; when it is not, no fields are sent.
string connectorDealCostFieldsJson(ulong dealTicket)
  {
   // A deal the history cache cannot read yet would report 0 for every charge. Send nothing instead
   // (Core stores no commission rather than a false 0); the history sync backfills it.
   if(!HistoryDealSelect(dealTicket))
      return("");
   return(
      ",\"commission\":" + DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_COMMISSION), 8) +
      ",\"swap\":" + DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_SWAP), 8) +
      ",\"fee\":" + DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_FEE), 8) +
      ",\"entry\":\"" + connectorMt5DealEntryName(HistoryDealGetInteger(dealTicket, DEAL_ENTRY)) +
      "\",\"magic\":" + IntegerToString(HistoryDealGetInteger(dealTicket, DEAL_MAGIC))
   );
  }

string connectorDealTimeUtcIso(ulong dealTicket)
  {
   // A deal that was just added may not be in the history cache yet, so HistoryDealSelect can miss it.
   // Load the recent history and retry briefly. If it still cannot be read, use the trade-server clock
   // now (the same server wall clock DEAL_TIME is in) so the conversion to UTC is identical.
   for(int attempt = 0; attempt < 5; attempt++)
     {
      if(HistoryDealSelect(dealTicket))
         return(connectorUtcIso((datetime)HistoryDealGetInteger(dealTicket, DEAL_TIME)));
      datetime nowServer = TimeTradeServer();
      if(HistorySelect(nowServer - 86400, nowServer + 86400) && HistoryDealSelect(dealTicket))
         return(connectorUtcIso((datetime)HistoryDealGetInteger(dealTicket, DEAL_TIME)));
      Sleep(40);
     }
   return(connectorUtcIso(TimeTradeServer()));
  }

string connectorBuildTransactionEventJson(const MqlTradeTransaction& trans)
  {
   string login = IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN));
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
     {
      string symbol = connectorJsonEscape(trans.symbol);
      string dealTime = connectorDealTimeUtcIso(trans.deal);
      return(
         "{\"event_type\":\"order.fill\",\"payload\":{\"deal_id\":\"" + IntegerToString((long)trans.deal) +
         "\",\"order_id\":\"" + IntegerToString((long)trans.order) +
         "\",\"position_id\":\"" + IntegerToString((long)trans.position) +
         "\",\"symbol\":\"" + symbol +
         "\",\"volume\":" + DoubleToString(trans.volume, 4) +
         ",\"price\":" + connectorPriceText(symbol, trans.price) +
         ",\"side\":\"" + connectorMt5DealSide((long)trans.deal_type) +
         "\",\"deal_type\":" + IntegerToString((long)trans.deal_type) +
         connectorDealCostFieldsJson(trans.deal) +
         ",\"time\":\"" + dealTime +
         "\",\"login\":\"" + login + "\"}}"
      );
     }
   string side = connectorMt5OrderSide((long)trans.order_type);
   string status = "new";
   if(trans.type == TRADE_TRANSACTION_ORDER_DELETE)
      status = connectorMt5TerminalOrderStatus((long)trans.order_state);
   string symbol2 = connectorJsonEscape(trans.symbol);
   return(
      "{\"event_type\":\"order.upsert\",\"payload\":{\"order_id\":\"" + IntegerToString((long)trans.order) +
      "\",\"symbol\":\"" + symbol2 +
      "\",\"side\":\"" + side +
      "\",\"status\":\"" + status +
      "\",\"order_type\":\"" + connectorMt5OrderTypeName((long)trans.order_type) +
      "\",\"limit_price\":" + connectorPriceText(symbol2, trans.price) +
      ",\"volume\":" + DoubleToString(trans.volume, 4) +
      ",\"login\":\"" + login + "\"}}"
   );
  }

bool connectorResponseRequestsSnapshot(string responseBody)
  {
   return(
      StringFind(responseBody, "\"should_send_snapshot\":true", 0) >= 0 ||
      StringFind(responseBody, "\"should_send_snapshot\": true", 0) >= 0
   );
  }

int connectorExtractJsonIntField(string jsonObjectText, string fieldName, int defaultValue)
  {
   string needle = "\"" + fieldName + "\":";
   int needlePosition = StringFind(jsonObjectText, needle, 0);
   if(needlePosition < 0)
      return(defaultValue);
   int valueStart = needlePosition + StringLen(needle);
   string tail = StringSubstr(jsonObjectText, valueStart);
   return((int)StringToInteger(tail));
  }

void connectorExecuteSyncHistoryCommand(string commandObject)
  {
   bool initialSync = (StringFind(commandObject, "\"initial\":true", 0) >= 0);
   int maxRows = connectorExtractJsonIntField(commandObject, "max_rows", HistoryMaxRows);
   if(maxRows < 100)
      maxRows = 100;
   if(maxRows > 3000)
      maxRows = 3000;
   int lookbackDays = connectorExtractJsonIntField(commandObject, "lookback_days", 3);
   if(lookbackDays < 1)
      lookbackDays = 1;
   if(lookbackDays > 365)
      lookbackDays = 365;
   string historyPhase = connectorExtractJsonStringField(commandObject, "history_phase");
   if(StringLen(historyPhase) < 1)
      historyPhase = "deals";
   int dealOffset = connectorExtractJsonIntField(commandObject, "deal_offset", 0);
   int orderOffset = connectorExtractJsonIntField(commandObject, "order_offset", 0);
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
            string symbol = connectorJsonEscape(HistoryDealGetString(ticket, DEAL_SYMBOL));
            dealsJson +=
               "{\"deal_id\":\"" + IntegerToString((long)ticket) +
               "\",\"order_id\":\"" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_ORDER)) +
               "\",\"symbol\":\"" + symbol +
               "\",\"volume\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_VOLUME), 4) +
               ",\"price\":" + connectorPriceText(symbol, HistoryDealGetDouble(ticket, DEAL_PRICE)) +
               ",\"deal_type\":" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_TYPE)) +
               ",\"profit\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_PROFIT), 2) +
               connectorDealCostFieldsJson(ticket) +
               ",\"position_id\":\"" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_POSITION_ID)) + "\"" +
               ",\"comment\":\"" + connectorJsonEscape(HistoryDealGetString(ticket, DEAL_COMMENT)) +
               "\",\"time\":\"" + connectorUtcIso((datetime)HistoryDealGetInteger(ticket, DEAL_TIME)) +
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
            string orderSymbol = connectorJsonEscape(HistoryOrderGetString(orderTicket, ORDER_SYMBOL));
            long orderType = HistoryOrderGetInteger(orderTicket, ORDER_TYPE);
            string orderStatus = connectorMt5TerminalOrderStatus(HistoryOrderGetInteger(orderTicket, ORDER_STATE));
            ordersJson +=
               "{\"order_id\":\"" + IntegerToString((long)orderTicket) +
               "\",\"symbol\":\"" + orderSymbol +
               "\",\"side\":\"" + connectorMt5OrderSide(orderType) +
               "\",\"status\":\"" + orderStatus + "\",\"order_type\":\"" + connectorMt5OrderTypeName(orderType) +
               "\",\"limit_price\":" + connectorPriceText(orderSymbol, HistoryOrderGetDouble(orderTicket, ORDER_PRICE_OPEN)) +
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
            string symbol = connectorJsonEscape(HistoryDealGetString(ticket, DEAL_SYMBOL));
            dealsJson +=
               "{\"deal_id\":\"" + IntegerToString((long)ticket) +
               "\",\"order_id\":\"" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_ORDER)) +
               "\",\"symbol\":\"" + symbol +
               "\",\"volume\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_VOLUME), 4) +
               ",\"price\":" + connectorPriceText(symbol, HistoryDealGetDouble(ticket, DEAL_PRICE)) +
               ",\"deal_type\":" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_TYPE)) +
               ",\"profit\":" + DoubleToString(HistoryDealGetDouble(ticket, DEAL_PROFIT), 2) +
               connectorDealCostFieldsJson(ticket) +
               ",\"position_id\":\"" + IntegerToString((long)HistoryDealGetInteger(ticket, DEAL_POSITION_ID)) + "\"" +
               ",\"comment\":\"" + connectorJsonEscape(HistoryDealGetString(ticket, DEAL_COMMENT)) +
               "\",\"time\":\"" + connectorUtcIso((datetime)HistoryDealGetInteger(ticket, DEAL_TIME)) +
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
            string orderSymbol = connectorJsonEscape(HistoryOrderGetString(orderTicket, ORDER_SYMBOL));
            long orderType = HistoryOrderGetInteger(orderTicket, ORDER_TYPE);
            string orderStatus = connectorMt5TerminalOrderStatus(HistoryOrderGetInteger(orderTicket, ORDER_STATE));
            ordersJson +=
               "{\"order_id\":\"" + IntegerToString((long)orderTicket) +
               "\",\"symbol\":\"" + orderSymbol +
               "\",\"side\":\"" + connectorMt5OrderSide(orderType) +
               "\",\"status\":\"" + orderStatus + "\",\"order_type\":\"" + connectorMt5OrderTypeName(orderType) +
               "\",\"limit_price\":" + connectorPriceText(orderSymbol, HistoryOrderGetDouble(orderTicket, ORDER_PRICE_OPEN)) +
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
   connectorPostMinimalRoute("events", innerPayload);
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   if(StringLen(commandIdentifier) > 0)
     {
      string resultPayload =
         "{\"command_id\":\"" + commandIdentifier +
         "\",\"accepted\":true,\"ea_result\":{\"deal_rows\":" + IntegerToString(dealRows) +
         ",\"order_rows\":" + IntegerToString(orderRows) +
         ",\"history_phase\":\"" + historyPhase +
         "\",\"has_more_deals\":" + (hasMoreDeals ? "true" : "false") +
         ",\"has_more_orders\":" + (hasMoreOrders ? "true" : "false") + "}}";
      connectorPostMinimalRoute("command-result", resultPayload);
     }
  }

#define CONNECTOR_EA_MAGIC 26071201

string connectorExtractBalancedJsonObject(string text, int startPosition)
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

int connectorSkipJsonWhitespace(string text, int position)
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

bool connectorIsJsonDigit(ushort character)
  {
   return(character >= '0' && character <= '9');
  }

bool connectorIsJsonHexDigit(ushort character)
  {
   return(
      (character >= '0' && character <= '9') ||
      (character >= 'a' && character <= 'f') ||
      (character >= 'A' && character <= 'F')
   );
  }

int connectorSkipJsonStringToken(string text, int quotePosition)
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
         if(!connectorIsJsonHexDigit(hexCharacter))
            return(-1);
        }
      stringIndex += 4;
     }
   return(-1);
  }

int connectorSkipJsonNumberToken(string text, int numberPosition)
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
      while(numberIndex < numberLength && connectorIsJsonDigit(StringGetCharacter(text, numberIndex)))
         numberIndex++;
     }
   else
      return(-1);
   if(numberIndex < numberLength && StringGetCharacter(text, numberIndex) == '.')
     {
      numberIndex++;
      int fractionStart = numberIndex;
      while(numberIndex < numberLength && connectorIsJsonDigit(StringGetCharacter(text, numberIndex)))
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
      while(numberIndex < numberLength && connectorIsJsonDigit(StringGetCharacter(text, numberIndex)))
         numberIndex++;
      if(numberIndex == exponentStart)
         return(-1);
     }
   return(numberIndex);
  }

int connectorSkipJsonValueAtDepth(string text, int valuePosition, int depth)
  {
   if(depth > 32)
      return(-1);
   int position = connectorSkipJsonWhitespace(text, valuePosition);
   if(position >= StringLen(text))
      return(-1);
   ushort firstCharacter = StringGetCharacter(text, position);
   if(firstCharacter == '"')
      return(connectorSkipJsonStringToken(text, position));
   if(firstCharacter == '{')
     {
      int objectPosition = connectorSkipJsonWhitespace(text, position + 1);
      if(objectPosition < StringLen(text) && StringGetCharacter(text, objectPosition) == '}')
         return(objectPosition + 1);
      while(objectPosition < StringLen(text))
        {
         int objectKeyEnd = connectorSkipJsonStringToken(text, objectPosition);
         if(objectKeyEnd < 0)
            return(-1);
         int objectColonPosition = connectorSkipJsonWhitespace(text, objectKeyEnd);
         if(
            objectColonPosition >= StringLen(text) ||
            StringGetCharacter(text, objectColonPosition) != ':'
         )
            return(-1);
         int objectValueEnd = connectorSkipJsonValueAtDepth(text, objectColonPosition + 1, depth + 1);
         if(objectValueEnd < 0)
            return(-1);
         objectPosition = connectorSkipJsonWhitespace(text, objectValueEnd);
         if(objectPosition >= StringLen(text))
            return(-1);
         ushort objectDelimiter = StringGetCharacter(text, objectPosition);
         if(objectDelimiter == '}')
            return(objectPosition + 1);
         if(objectDelimiter != ',')
            return(-1);
         objectPosition = connectorSkipJsonWhitespace(text, objectPosition + 1);
         if(objectPosition >= StringLen(text) || StringGetCharacter(text, objectPosition) == '}')
            return(-1);
        }
      return(-1);
     }
   if(firstCharacter == '[')
     {
      int arrayPosition = connectorSkipJsonWhitespace(text, position + 1);
      if(arrayPosition < StringLen(text) && StringGetCharacter(text, arrayPosition) == ']')
         return(arrayPosition + 1);
      while(arrayPosition < StringLen(text))
        {
         int arrayValueEnd = connectorSkipJsonValueAtDepth(text, arrayPosition, depth + 1);
         if(arrayValueEnd < 0)
            return(-1);
         arrayPosition = connectorSkipJsonWhitespace(text, arrayValueEnd);
         if(arrayPosition >= StringLen(text))
            return(-1);
         ushort arrayDelimiter = StringGetCharacter(text, arrayPosition);
         if(arrayDelimiter == ']')
            return(arrayPosition + 1);
         if(arrayDelimiter != ',')
            return(-1);
         arrayPosition = connectorSkipJsonWhitespace(text, arrayPosition + 1);
         if(arrayPosition >= StringLen(text) || StringGetCharacter(text, arrayPosition) == ']')
            return(-1);
        }
      return(-1);
     }
   if(StringSubstr(text, position, 4) == "true" || StringSubstr(text, position, 4) == "null")
      return(position + 4);
   if(StringSubstr(text, position, 5) == "false")
      return(position + 5);
   return(connectorSkipJsonNumberToken(text, position));
  }

int connectorSkipJsonValue(string text, int valuePosition)
  {
   return(connectorSkipJsonValueAtDepth(text, valuePosition, 0));
  }

bool connectorFindDirectJsonFieldValue(
   string jsonObjectText,
   string fieldName,
   int &valuePosition
)
  {
   int position = connectorSkipJsonWhitespace(jsonObjectText, 0);
   if(position >= StringLen(jsonObjectText) || StringGetCharacter(jsonObjectText, position) != '{')
      return(false);
   position++;
   bool fieldFound = false;
   int fieldPosition = -1;
   while(position < StringLen(jsonObjectText))
     {
      position = connectorSkipJsonWhitespace(jsonObjectText, position);
      if(position >= StringLen(jsonObjectText))
         return(false);
      if(StringGetCharacter(jsonObjectText, position) == '}')
        {
         int trailingPosition = connectorSkipJsonWhitespace(jsonObjectText, position + 1);
         if(trailingPosition != StringLen(jsonObjectText))
            return(false);
         if(fieldFound)
            valuePosition = fieldPosition;
         return(fieldFound);
        }
      if(StringGetCharacter(jsonObjectText, position) != '"')
         return(false);
      int keyStart = position + 1;
      int keyTokenEnd = connectorSkipJsonStringToken(jsonObjectText, position);
      if(keyTokenEnd < 0)
         return(false);
      string key = StringSubstr(jsonObjectText, keyStart, keyTokenEnd - keyStart - 1);
      if(StringFind(key, "\\") >= 0)
         return(false);
      int colonPosition = connectorSkipJsonWhitespace(jsonObjectText, keyTokenEnd);
      if(colonPosition >= StringLen(jsonObjectText) || StringGetCharacter(jsonObjectText, colonPosition) != ':')
         return(false);
      int directValuePosition = connectorSkipJsonWhitespace(jsonObjectText, colonPosition + 1);
      int valueEnd = connectorSkipJsonValue(jsonObjectText, directValuePosition);
      if(valueEnd < 0)
         return(false);
      if(key == fieldName)
        {
         if(fieldFound)
            return(false);
         fieldFound = true;
         fieldPosition = directValuePosition;
        }
      position = connectorSkipJsonWhitespace(jsonObjectText, valueEnd);
      if(position >= StringLen(jsonObjectText))
         return(false);
      ushort delimiter = StringGetCharacter(jsonObjectText, position);
      if(delimiter == '}')
        {
         int trailingPositionAfterField = connectorSkipJsonWhitespace(jsonObjectText, position + 1);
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

bool connectorIsExactJsonObject(string text)
  {
   int objectStart = connectorSkipJsonWhitespace(text, 0);
   if(objectStart >= StringLen(text) || StringGetCharacter(text, objectStart) != '{')
      return(false);
   int objectEnd = connectorSkipJsonValue(text, objectStart);
   if(objectEnd < 0)
      return(false);
   return(connectorSkipJsonWhitespace(text, objectEnd) == StringLen(text));
  }

string connectorExtractJsonObjectField(string jsonObjectText, string fieldName)
  {
   int objectStart = -1;
   if(!connectorFindDirectJsonFieldValue(jsonObjectText, fieldName, objectStart))
      return("");
   if(objectStart >= StringLen(jsonObjectText) || StringGetCharacter(jsonObjectText, objectStart) != '{')
      return("");
   int objectEnd = connectorSkipJsonValue(jsonObjectText, objectStart);
   if(objectEnd < 0)
      return("");
   return(StringSubstr(jsonObjectText, objectStart, objectEnd - objectStart));
  }

bool connectorExtractJsonNonnegativeIntegerField(
   string jsonObjectText,
   string fieldName,
   long maximumValue,
   long &fieldValue
)
  {
   int valuePosition = -1;
   if(!connectorFindDirectJsonFieldValue(jsonObjectText, fieldName, valuePosition))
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

   valuePosition = connectorSkipJsonWhitespace(jsonObjectText, valuePosition);
   if(valuePosition >= StringLen(jsonObjectText))
      return(false);
   ushort delimiter = StringGetCharacter(jsonObjectText, valuePosition);
   if(delimiter != ',' && delimiter != '}')
      return(false);
   fieldValue = parsedValue;
   return(true);
  }

double connectorExtractJsonDoubleField(string jsonObjectText, string fieldName, double defaultValue)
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

bool connectorExtractJsonBoolField(string jsonObjectText, string fieldName, bool defaultValue)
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

// Fill evidence for a market order's command result. MqlTradeResult.price is 0 under market execution
// at many brokers, so the price falls back to the deal's DEAL_PRICE (read from history, retried briefly
// like connectorDealTimeUtcIso). Nothing is invented: no price means no fields, and the server then
// waits for the fill event instead.
string connectorMarketFillEvidenceJson(const MqlTradeResult& tradeResult)
  {
   double fillPrice = tradeResult.price;
   if(fillPrice <= 0.0 && tradeResult.deal > 0)
     {
      for(int attempt = 0; attempt < 5 && fillPrice <= 0.0; attempt++)
        {
         bool selected = HistoryDealSelect(tradeResult.deal);
         if(!selected)
           {
            datetime nowServer = TimeTradeServer();
            selected = HistorySelect(nowServer - 86400, nowServer + 86400) && HistoryDealSelect(tradeResult.deal);
           }
         if(selected)
            fillPrice = HistoryDealGetDouble(tradeResult.deal, DEAL_PRICE);
         else
            Sleep(40);
        }
     }
   if(fillPrice <= 0.0)
      return("");
   string dealTime = (tradeResult.deal > 0)
      ? connectorDealTimeUtcIso(tradeResult.deal)
      : connectorUtcIso(TimeTradeServer());
   string fillSymbol = (tradeResult.deal > 0 && HistoryDealSelect(tradeResult.deal))  // [digits]
      ? HistoryDealGetString(tradeResult.deal, DEAL_SYMBOL) : "";  // [digits]
   string evidence =
      ",\"fill_price\":" + connectorPriceText(fillSymbol, fillPrice) +
      ",\"executed_at\":\"" + dealTime + "\"";
   if(tradeResult.deal > 0)
      evidence += ",\"deal_id\":\"" + IntegerToString((long)tradeResult.deal) + "\"";
   return(evidence);
  }

// Recent command outcomes by command_id. Core never reuses an id, but the same command can reach
// the EA twice (a lost response, a redelivery). A repeat is answered with the stored outcome and
// never re-executed, so an order cannot be placed twice (MT-10).
#define CONNECTOR_COMMAND_MEMORY_SLOTS 200
string g_commandMemoryId[CONNECTOR_COMMAND_MEMORY_SLOTS];
bool g_commandMemoryAccepted[CONNECTOR_COMMAND_MEMORY_SLOTS];
long g_commandMemoryTicket[CONNECTOR_COMMAND_MEMORY_SLOTS];
long g_commandMemoryRetcode[CONNECTOR_COMMAND_MEMORY_SLOTS];
string g_commandMemoryComment[CONNECTOR_COMMAND_MEMORY_SLOTS];
string g_commandMemoryExtra[CONNECTOR_COMMAND_MEMORY_SLOTS];
int g_commandMemoryNext = 0;

int connectorFindCommandMemory(string commandIdentifier)
  {
   if(StringLen(commandIdentifier) < 1)
      return(-1);
   for(int slot = 0; slot < CONNECTOR_COMMAND_MEMORY_SLOTS; slot++)
      if(g_commandMemoryId[slot] == commandIdentifier)
         return(slot);
   return(-1);
  }

void connectorRememberCommandResult(string commandIdentifier, bool accepted, long ticket, long retcode,
                                    string commentText, string extraEaResultJson)
  {
   if(StringLen(commandIdentifier) < 1 || connectorFindCommandMemory(commandIdentifier) >= 0)
      return;
   int slot = g_commandMemoryNext;
   g_commandMemoryNext = (g_commandMemoryNext + 1) % CONNECTOR_COMMAND_MEMORY_SLOTS;
   g_commandMemoryId[slot] = commandIdentifier;
   g_commandMemoryAccepted[slot] = accepted;
   g_commandMemoryTicket[slot] = ticket;
   g_commandMemoryRetcode[slot] = retcode;
   g_commandMemoryComment[slot] = commentText;
   g_commandMemoryExtra[slot] = extraEaResultJson;
  }

void connectorPostCommandResultDetailed(
   string commandIdentifier,
   bool accepted,
   long ticket,
   uint retcode,
   string commentText,
   string extraEaResultJson = ""
  )
  {
   connectorRememberCommandResult(commandIdentifier, accepted, (long)ticket, (long)retcode, commentText, extraEaResultJson);
   string escapedComment = connectorJsonEscape(commentText);
   string eaResult =
      "{\"received_at_ms\":" + IntegerToString((long)GetTickCount()) +
      ",\"retcode\":" + IntegerToString((long)retcode) +
      ",\"comment\":\"" + escapedComment + "\"";
   if(ticket > 0)
      eaResult += ",\"ticket\":" + IntegerToString(ticket) +
                  ",\"order_id\":\"" + IntegerToString(ticket) + "\"";
   eaResult += extraEaResultJson;
   eaResult += "}";
   string acceptedLiteral = accepted ? "true" : "false";
   string innerPayload =
      "{\"command_id\":\"" + commandIdentifier +
      "\",\"accepted\":" + acceptedLiteral +
      ",\"ea_result\":" + eaResult + "}";
   connectorPostMinimalRoute("command-result", innerPayload);
  }

ENUM_ORDER_TYPE connectorResolveMt5PendingOrderType(string actionValue, string orderTypeValue)
  {
   bool isBuy = (actionValue == "buy");
   if(orderTypeValue == "limit")
      return(isBuy ? ORDER_TYPE_BUY_LIMIT : ORDER_TYPE_SELL_LIMIT);
   if(orderTypeValue == "stop_limit")
      return(isBuy ? ORDER_TYPE_BUY_STOP_LIMIT : ORDER_TYPE_SELL_STOP_LIMIT);
   return(isBuy ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP);
  }

ENUM_ORDER_TYPE_FILLING connectorResolveMt5FillingMode(string symbolValue)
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

double connectorNormalizeMt5Price(string symbolValue, double rawPrice)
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

// A symbol just added to Market Watch has no quote until the terminal syncs it (about 1 s).
void connectorWaitForQuote(string symbolValue)
  {
   for(int attempt = 0; attempt < 30 && SymbolInfoDouble(symbolValue, SYMBOL_BID) <= 0.0; attempt++)
      Sleep(100);
  }

// Time-in-force the EA can honour exactly as asked. Returns "" when it can, otherwise why not:
// the order is then refused before any trade call, never sent as something else (a DAY or GTD
// order must not silently rest as GTC). Empty means GTC (older Core).
string connectorTifRefusal(string tifValue, bool isMarket, double expireTimeTs, double nowTs, long symbolFillingMode)
  {
   if(StringLen(tifValue) < 1 || tifValue == "gtc" || tifValue == "day")
      return("");
   if(tifValue == "gtd")
     {
      if(isMarket)
         return("");
      if(expireTimeTs <= nowTs)
         return("gtd expire_time is missing or already past");
      return("");
     }
   if(tifValue == "ioc" || tifValue == "fok")
     {
      if(!isMarket)
         return("time_in_force " + tifValue + " is not supported on pending orders");
      long neededFlag = (tifValue == "ioc") ? (long)SYMBOL_FILLING_IOC : (long)SYMBOL_FILLING_FOK;
      if((symbolFillingMode & neededFlag) != neededFlag)
         return("symbol does not allow " + tifValue + " fills");
      return("");
     }
   return("unsupported time_in_force");
  }

ENUM_ORDER_TYPE_TIME connectorMt5TypeTime(string tifValue)
  {
   if(tifValue == "day")
      return(ORDER_TIME_DAY);
   if(tifValue == "gtd")
      return(ORDER_TIME_SPECIFIED);
   return(ORDER_TIME_GTC);
  }

// Retcodes after which the server may still have executed the request: timeout and no connection to the trade
// server. Any other failing retcode means it was not executed.
bool connectorIsIndeterminateTradeRetcode(uint retcode)
  {
   return(retcode == TRADE_RETCODE_TIMEOUT || retcode == TRADE_RETCODE_CONNECTION);
  }

// Looks for the order a timed-out OrderSend may have created: our magic, symbol, type and volume, a comment that
// starts with the one we sent, set up since sentAt (pending orders and order history). Returns its ticket, or 0.
long connectorFindSentOrder(const MqlTradeRequest &request, datetime sentAt)
  {
   for(int attempt = 0; attempt < 5; attempt++)
     {
      if(attempt > 0)
         Sleep(500);
      for(int pending = OrdersTotal() - 1; pending >= 0; pending--)
        {
         ulong pendingTicket = OrderGetTicket(pending);
         if(pendingTicket == 0)
            continue;
         if(OrderGetInteger(ORDER_MAGIC) == (long)request.magic && OrderGetString(ORDER_SYMBOL) == request.symbol &&
            OrderGetInteger(ORDER_TYPE) == (long)request.type &&
            MathAbs(OrderGetDouble(ORDER_VOLUME_INITIAL) - request.volume) < 0.0000001 &&
            OrderGetInteger(ORDER_TIME_SETUP) >= (long)sentAt &&
            StringFind(OrderGetString(ORDER_COMMENT), request.comment) == 0)
            return((long)pendingTicket);
        }
      if(!HistorySelect(sentAt, TimeCurrent() + 60))
         continue;
      for(int past = HistoryOrdersTotal() - 1; past >= 0; past--)
        {
         ulong pastTicket = HistoryOrderGetTicket(past);
         if(pastTicket == 0)
            continue;
         if(HistoryOrderGetInteger(pastTicket, ORDER_MAGIC) == (long)request.magic &&
            HistoryOrderGetString(pastTicket, ORDER_SYMBOL) == request.symbol &&
            HistoryOrderGetInteger(pastTicket, ORDER_TYPE) == (long)request.type &&
            MathAbs(HistoryOrderGetDouble(pastTicket, ORDER_VOLUME_INITIAL) - request.volume) < 0.0000001 &&
            StringFind(HistoryOrderGetString(pastTicket, ORDER_COMMENT), request.comment) == 0 &&
            HistoryOrderGetInteger(pastTicket, ORDER_STATE) != ORDER_STATE_REJECTED &&
            HistoryOrderGetInteger(pastTicket, ORDER_STATE) != ORDER_STATE_CANCELED)
            return((long)pastTicket);
        }
     }
   return(0);
  }

void connectorExecutePlaceOrderCommand(string commandObject)
  {
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   string payloadObject = connectorExtractJsonObjectField(commandObject, "payload");
   if(StringLen(commandIdentifier) < 1 || StringLen(payloadObject) < 2)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "missing command_id or payload");
      return;
     }

   string symbolValue = connectorExtractJsonStringField(payloadObject, "symbol");
   string actionValue = connectorExtractJsonStringField(payloadObject, "action");
   string orderTypeValue = connectorExtractJsonStringField(payloadObject, "order_type");
   double volumeLots = connectorExtractJsonDoubleField(payloadObject, "order_qty", 0.0);
   double limitPrice = connectorExtractJsonDoubleField(payloadObject, "price", 0.0);
   double stopEntryPrice = connectorExtractJsonDoubleField(payloadObject, "stop_price", 0.0);
   double stopLossPrice = connectorExtractJsonDoubleField(payloadObject, "stop_loss", 0.0);
   double takeProfitPrice = connectorExtractJsonDoubleField(payloadObject, "take_profit", 0.0);

   if(StringLen(symbolValue) < 1 || volumeLots <= 0.0 || (actionValue != "buy" && actionValue != "sell"))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "invalid place payload");
      return;
     }
   if(!SymbolSelect(symbolValue, true))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, GetLastError(), "symbol select failed");
      return;
     }
   string tifValue = connectorExtractJsonStringField(payloadObject, "time_in_force");  // [tif]
   double expireTimeTs = connectorExtractJsonDoubleField(payloadObject, "expire_time_ts", 0.0);  // [tif]
   string clientOrderId = connectorExtractJsonStringField(payloadObject, "client_order_id");  // [tif]
   string tifRefusal = connectorTifRefusal(tifValue, orderTypeValue == "market", expireTimeTs, (double)TimeGMT(),  // [tif]
                                           SymbolInfoInteger(symbolValue, SYMBOL_FILLING_MODE));  // [tif]
   if(StringLen(tifRefusal) > 0)  // [tif]
     {  // [tif]
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, tifRefusal);  // [tif]
      return;  // [tif]
     }  // [tif]
   if(orderTypeValue == "market")
      connectorWaitForQuote(symbolValue);

   MqlTradeRequest tradeRequest;
   MqlTradeResult tradeResult;
   ZeroMemory(tradeRequest);
   ZeroMemory(tradeResult);
   tradeRequest.symbol = symbolValue;
   tradeRequest.volume = volumeLots;
   tradeRequest.deviation = 20;
   tradeRequest.magic = CONNECTOR_EA_MAGIC;
   tradeRequest.sl = connectorNormalizeMt5Price(symbolValue, stopLossPrice);
   tradeRequest.tp = connectorNormalizeMt5Price(symbolValue, takeProfitPrice);
   tradeRequest.type_filling = connectorResolveMt5FillingMode(symbolValue);
   if(tifValue == "ioc")  // [tif]
      tradeRequest.type_filling = ORDER_FILLING_IOC;  // [tif]
   if(tifValue == "fok")  // [tif]
      tradeRequest.type_filling = ORDER_FILLING_FOK;  // [tif]
   if(StringLen(clientOrderId) > 0)  // [tif]
      tradeRequest.comment = StringSubstr(clientOrderId, 0, 31);  // [tif]

   if(orderTypeValue == "market")
     {
      tradeRequest.action = TRADE_ACTION_DEAL;
      tradeRequest.type = (actionValue == "buy") ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      tradeRequest.price = (actionValue == "buy")
         ? SymbolInfoDouble(symbolValue, SYMBOL_ASK)
         : SymbolInfoDouble(symbolValue, SYMBOL_BID);
      tradeRequest.price = connectorNormalizeMt5Price(symbolValue, tradeRequest.price);
     }
   else if(orderTypeValue == "limit" || orderTypeValue == "stop" || orderTypeValue == "stop_limit")
     {
      tradeRequest.action = TRADE_ACTION_PENDING;
      tradeRequest.type = connectorResolveMt5PendingOrderType(actionValue, orderTypeValue);
      tradeRequest.type_time = connectorMt5TypeTime(tifValue);  // [tif]
      if(tifValue == "gtd")  // [tif]
         tradeRequest.expiration = (datetime)((long)expireTimeTs + connectorServerUtcOffsetSeconds());  // [tif]
      tradeRequest.price = connectorNormalizeMt5Price(
         symbolValue,
         (orderTypeValue == "limit") ? limitPrice : stopEntryPrice
      );
      if(orderTypeValue == "stop_limit")
        {
         // MqlTradeRequest: price is the stop trigger, stoplimit is the limit price placed once triggered.
         tradeRequest.stoplimit = connectorNormalizeMt5Price(symbolValue, limitPrice);
         if(tradeRequest.stoplimit <= 0.0)
           {
            connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "stop_limit needs price (limit) and stop_price (trigger)");
            return;
           }
        }
      if(tradeRequest.price <= 0.0)
        {
         connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "pending price required");
         return;
        }
     }
   else
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "unsupported order_type");
      return;
     }

   datetime sentAt = TimeCurrent() - 5;
   ResetLastError();
   bool sent = OrderSend(tradeRequest, tradeResult);
   long ticket = (long)tradeResult.order;
   if(ticket <= 0)
      ticket = (long)tradeResult.deal;
   bool recovered = false;
   if(!sent || (tradeResult.retcode != TRADE_RETCODE_DONE && tradeResult.retcode != TRADE_RETCODE_PLACED &&
      tradeResult.retcode != TRADE_RETCODE_DONE_PARTIAL))
     {
      uint failureCode = tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError();
      string failureComment = tradeResult.comment;
      if(StringLen(failureComment) < 1)
         failureComment = "OrderSend failed";
      if(!connectorIsIndeterminateTradeRetcode(failureCode))
        {
         connectorPostCommandResultDetailed(commandIdentifier, false, ticket, failureCode, failureComment);
         return;
        }
      // Unknown whether the server executed it: look for the order before answering.
      ticket = connectorFindSentOrder(tradeRequest, sentAt);
      if(ticket <= 0)
        {
         connectorPostCommandResultDetailed(commandIdentifier, false, 0, failureCode,
            "OrderSend outcome unknown: the order may still execute", ",\"indeterminate\":true");
         return;
        }
      recovered = true;
     }
   string fillEvidence = (orderTypeValue == "market" && !recovered) ? connectorMarketFillEvidenceJson(tradeResult) : "";
   fillEvidence += ",\"applied_tif\":\"" + (StringLen(tifValue) > 0 ? tifValue : "gtc") + "\"";  // [tif]
   connectorPostCommandResultDetailed(commandIdentifier, true, ticket, tradeResult.retcode, tradeResult.comment, fillEvidence);
  }

// Close one position by ticket (full or partial volume). Works on hedging and
// netting accounts: the closing deal names the position it reduces, so it is
// never an opposite order that opens a new position.
void connectorExecuteClosePositionCommand(string commandObject)
  {
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   string payloadObject = connectorExtractJsonObjectField(commandObject, "payload");
   if(StringLen(commandIdentifier) < 1 || StringLen(payloadObject) < 2)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "missing command_id or payload");
      return;
     }
   string positionIdText = connectorExtractJsonStringField(payloadObject, "position_id");
   long positionTicket = StringToInteger(positionIdText);
   double closeLots = connectorExtractJsonDoubleField(payloadObject, "volume", 0.0);
   if(positionTicket <= 0 || closeLots <= 0.0)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "invalid close payload (position_id and volume required)");
      return;
     }
   if(!PositionSelectByTicket((ulong)positionTicket))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, positionTicket, 0, "position not found (already closed)");
      return;
     }
   string symbolValue = PositionGetString(POSITION_SYMBOL);
   double positionLots = PositionGetDouble(POSITION_VOLUME);
   ENUM_POSITION_TYPE positionType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
   if(closeLots > positionLots + 0.0000001)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, positionTicket, 0,
         "volume exceeds the position size (" + DoubleToString(positionLots, 2) + ")");
      return;
     }
   string actionValue = connectorExtractJsonStringField(payloadObject, "action");
   string closingAction = (positionType == POSITION_TYPE_BUY) ? "sell" : "buy";
   if(StringLen(actionValue) > 0 && actionValue != closingAction)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, positionTicket, 0, "action does not close this position");
      return;
     }
   string requestedSymbol = connectorExtractJsonStringField(payloadObject, "symbol");
   if(StringLen(requestedSymbol) > 0 && requestedSymbol != symbolValue)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, positionTicket, 0, "symbol does not match the position");
      return;
     }
   connectorWaitForQuote(symbolValue);

   MqlTradeRequest tradeRequest;
   MqlTradeResult tradeResult;
   ZeroMemory(tradeRequest);
   ZeroMemory(tradeResult);
   tradeRequest.action = TRADE_ACTION_DEAL;
   tradeRequest.position = (ulong)positionTicket;
   tradeRequest.symbol = symbolValue;
   tradeRequest.volume = closeLots;
   tradeRequest.deviation = 20;
   tradeRequest.magic = CONNECTOR_EA_MAGIC;
   tradeRequest.type = (positionType == POSITION_TYPE_BUY) ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
   tradeRequest.price = connectorNormalizeMt5Price(
      symbolValue,
      (positionType == POSITION_TYPE_BUY)
         ? SymbolInfoDouble(symbolValue, SYMBOL_BID)
         : SymbolInfoDouble(symbolValue, SYMBOL_ASK)
   );
   tradeRequest.type_filling = connectorResolveMt5FillingMode(symbolValue);

   ResetLastError();
   bool sent = OrderSend(tradeRequest, tradeResult);
   long ticket = (long)tradeResult.order;
   if(ticket <= 0)
      ticket = (long)tradeResult.deal;
   if(!sent || (tradeResult.retcode != TRADE_RETCODE_DONE && tradeResult.retcode != TRADE_RETCODE_DONE_PARTIAL))
     {
      string failureComment = tradeResult.comment;
      if(StringLen(failureComment) < 1)
         failureComment = "close failed";
      connectorPostCommandResultDetailed(
         commandIdentifier,
         false,
         ticket,
         tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
         failureComment
      );
      return;
     }
   string fillEvidence = connectorMarketFillEvidenceJson(tradeResult);
   connectorPostCommandResultDetailed(commandIdentifier, true, ticket, tradeResult.retcode, tradeResult.comment, fillEvidence);
  }

// True while the terminal still lists the pending order (cancel ack, EA 1.0.23+).
bool connectorMt5OrderStillPending(long ticket)
  {
   return(OrderSelect((ulong)ticket));
  }

// Waits up to ~1 s for a removed pending order to leave the terminal's order list.
bool connectorMt5CancelConfirmed(long ticket)
  {
   for(int attempt = 0; attempt < 10; attempt++)
     {
      if(!connectorMt5OrderStillPending(ticket))
         return(true);
      Sleep(100);
     }
   return(false);
  }

void connectorExecuteCancelOrderCommand(string commandObject)
  {
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   string payloadObject = connectorExtractJsonObjectField(commandObject, "payload");
   string orderIdText = connectorExtractJsonStringField(payloadObject, "order_id");
   if(StringLen(orderIdText) < 1)
      orderIdText = connectorExtractJsonStringField(payloadObject, "orderId");
   long orderTicket = StringToInteger(orderIdText);
   if(orderTicket <= 0)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "order_id required");
      return;
     }

   // Volume already executed when the cancel is sent (a partly filled pending
   // order keeps working with the rest), so a replacement is sized from it.
   string filledJson = "";
   if(OrderSelect((ulong)orderTicket))
     {
      double filledVolume = OrderGetDouble(ORDER_VOLUME_INITIAL) - OrderGetDouble(ORDER_VOLUME_CURRENT);
      if(filledVolume < 0.0)
         filledVolume = 0.0;
      filledJson = ",\"filled_quantity\":" + DoubleToString(filledVolume, 8);
     }

   MqlTradeRequest tradeRequest;
   MqlTradeResult tradeResult;
   ZeroMemory(tradeRequest);
   ZeroMemory(tradeResult);
   tradeRequest.action = TRADE_ACTION_REMOVE;
   tradeRequest.order = (ulong)orderTicket;
   tradeRequest.magic = CONNECTOR_EA_MAGIC;
   ResetLastError();
   bool sent = OrderSend(tradeRequest, tradeResult);
   if(!sent || (tradeResult.retcode != TRADE_RETCODE_DONE && tradeResult.retcode != TRADE_RETCODE_PLACED))
     {
      string failureComment = tradeResult.comment;
      if(StringLen(failureComment) < 1)
         failureComment = "cancel failed";
      connectorPostCommandResultDetailed(
         commandIdentifier,
         false,
         orderTicket,
         tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
         failureComment
      );
      return;
     }
   // The cancel ack says whether the order is really gone (EA 1.0.23+). A
   // removal the server accepted but the terminal still lists is unknown, never
   // a confirmed cancel: the caller must not place a replacement.
   if(!connectorMt5CancelConfirmed(orderTicket))
     {
      connectorPostCommandResultDetailed(
         commandIdentifier,
         false,
         orderTicket,
         tradeResult.retcode,
         "cancel sent but the order is still listed: outcome unknown",
         ",\"indeterminate\":true,\"cancel_confirmed\":false" + filledJson
      );
      return;
     }
   connectorPostCommandResultDetailed(
      commandIdentifier, true, orderTicket, tradeResult.retcode, tradeResult.comment,
      ",\"cancel_confirmed\":true" + filledJson
   );
  }

void connectorExecuteModifyOrderCommand(string commandObject)
  {
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   string payloadObject = connectorExtractJsonObjectField(commandObject, "payload");
   string modifyTarget = connectorExtractJsonStringField(payloadObject, "modify_target");
   if(StringLen(modifyTarget) < 1)
      modifyTarget = "order";

   double stopLossPrice = connectorExtractJsonDoubleField(payloadObject, "stop_loss", -1.0);
   double takeProfitPrice = connectorExtractJsonDoubleField(payloadObject, "take_profit", -1.0);
   bool clearStopLoss = connectorExtractJsonBoolField(payloadObject, "clear_stop_loss", false);
   bool clearTakeProfit = connectorExtractJsonBoolField(payloadObject, "clear_take_profit", false);

   if(modifyTarget == "position_risk")
     {
      string positionIdText = connectorExtractJsonStringField(payloadObject, "position_id");
      long positionTicket = StringToInteger(positionIdText);
      if(positionTicket <= 0)
        {
         connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "position_id required");
         return;
        }
      if(!PositionSelectByTicket((ulong)positionTicket))
        {
         connectorPostCommandResultDetailed(commandIdentifier, false, positionTicket, GetLastError(), "position not found");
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
      tradeRequest.magic = CONNECTOR_EA_MAGIC;
      ResetLastError();
      bool sent = OrderSend(tradeRequest, tradeResult);
      if(!sent || tradeResult.retcode != TRADE_RETCODE_DONE)
        {
         string failureComment = tradeResult.comment;
         if(StringLen(failureComment) < 1)
            failureComment = "position SL/TP modify failed";
         connectorPostCommandResultDetailed(
            commandIdentifier,
            false,
            positionTicket,
            tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
            failureComment
         );
         return;
        }
      connectorPostCommandResultDetailed(commandIdentifier, true, positionTicket, tradeResult.retcode, tradeResult.comment);
      return;
     }

   string orderIdText = connectorExtractJsonStringField(payloadObject, "order_id");
   long orderTicket = StringToInteger(orderIdText);
   if(orderTicket <= 0)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "order_id required");
      return;
     }
   if(!OrderSelect(orderTicket))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, orderTicket, GetLastError(), "pending order not found");
      return;
     }

   long pendingType = OrderGetInteger(ORDER_TYPE);
   bool isStopLimitOrder = (pendingType == ORDER_TYPE_BUY_STOP_LIMIT || pendingType == ORDER_TYPE_SELL_STOP_LIMIT);
   double nextPrice = isStopLimitOrder ? OrderGetDouble(ORDER_PRICE_OPEN)
                      : connectorExtractJsonDoubleField(payloadObject, "price", OrderGetDouble(ORDER_PRICE_OPEN));
   // A stop-limit order keeps its trigger in ORDER_PRICE_OPEN and its limit in ORDER_PRICE_STOPLIMIT:
   // payload price edits the limit, stop_price edits the trigger.
   double nextStopLimit = isStopLimitOrder
      ? connectorExtractJsonDoubleField(payloadObject, "price", OrderGetDouble(ORDER_PRICE_STOPLIMIT))
      : OrderGetDouble(ORDER_PRICE_STOPLIMIT);
   double nextStopLoss = clearStopLoss ? 0.0 : (stopLossPrice >= 0.0 ? stopLossPrice : OrderGetDouble(ORDER_SL));
   double nextTakeProfit = clearTakeProfit ? 0.0 : (takeProfitPrice >= 0.0 ? takeProfitPrice : OrderGetDouble(ORDER_TP));
   double nextVolume = connectorExtractJsonDoubleField(payloadObject, "order_qty", OrderGetDouble(ORDER_VOLUME_CURRENT));
   double stopTrigger = connectorExtractJsonDoubleField(payloadObject, "stop_price", -1.0);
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
   tradeRequest.magic = CONNECTOR_EA_MAGIC;
   tradeRequest.symbol = OrderGetString(ORDER_SYMBOL);
   tradeRequest.type = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
   // A modify that omits these resets a day/expiry order to good-till-cancelled.
   tradeRequest.type_time = (ENUM_ORDER_TYPE_TIME)OrderGetInteger(ORDER_TYPE_TIME);
   tradeRequest.expiration = (datetime)OrderGetInteger(ORDER_TIME_EXPIRATION);
   tradeRequest.stoplimit = nextStopLimit;
   ResetLastError();
   bool sent = OrderSend(tradeRequest, tradeResult);
   if(!sent || tradeResult.retcode != TRADE_RETCODE_DONE)
     {
      string failureComment = tradeResult.comment;
      if(StringLen(failureComment) < 1)
         failureComment = "pending modify failed";
      connectorPostCommandResultDetailed(
         commandIdentifier,
         false,
         orderTicket,
         tradeResult.retcode != 0 ? tradeResult.retcode : (uint)GetLastError(),
         failureComment
      );
      return;
     }
   connectorPostCommandResultDetailed(commandIdentifier, true, orderTicket, tradeResult.retcode, tradeResult.comment);
  }

// get_bars (1.0.13): finished-or-forming candles for one symbol and timeframe over a UTC
// range, read from the terminal's own history (CopyRates). Times go back raw (trade-server
// wall clock) with the server and UTC clocks so Core converts; nothing is sent to the
// broker and no order path is touched. Capped per call; `truncated` + the last bar time
// let the caller page.
ENUM_TIMEFRAMES connectorTimeframeFromName(string name)
  {
   if(name == "M1")  return(PERIOD_M1);
   if(name == "M5")  return(PERIOD_M5);
   if(name == "M15") return(PERIOD_M15);
   if(name == "M30") return(PERIOD_M30);
   if(name == "H1")  return(PERIOD_H1);
   if(name == "H4")  return(PERIOD_H4);
   if(name == "D1")  return(PERIOD_D1);
   return(PERIOD_CURRENT);
  }

void connectorExecuteGetBarsCommand(string commandObject)
  {
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   string payloadObject = connectorExtractJsonObjectField(commandObject, "payload");
   if(StringLen(commandIdentifier) < 1 || StringLen(payloadObject) < 2)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "missing command_id or payload");
      return;
     }
   string barSymbol = connectorExtractJsonStringField(payloadObject, "symbol");
   string timeframeName = connectorExtractJsonStringField(payloadObject, "timeframe");
   int fromUtc = connectorExtractJsonIntField(payloadObject, "from_ts", 0);
   int toUtc = connectorExtractJsonIntField(payloadObject, "to_ts", 0);
   int maxBars = connectorExtractJsonIntField(payloadObject, "max_bars", 500);
   ENUM_TIMEFRAMES timeframe = connectorTimeframeFromName(timeframeName);
   if(StringLen(barSymbol) < 1 || timeframe == PERIOD_CURRENT || fromUtc <= 0 || toUtc <= fromUtc)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "invalid get_bars payload (symbol, timeframe, from_ts, to_ts)");
      return;
     }
   if(maxBars < 1)
      maxBars = 1;
   if(maxBars > 1000)
      maxBars = 1000;
   if(!SymbolSelect(barSymbol, true))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "symbol not available on this account");
      return;
     }
   long offsetSeconds = connectorServerUtcOffsetSeconds();
   datetime fromServer = (datetime)((long)fromUtc + offsetSeconds);
   datetime toServer = (datetime)((long)toUtc + offsetSeconds);
   MqlRates rates[];
   int copied = -1;
   // Terminals load history lazily: a few short retries, never a long block in the timer.
   for(int attempt = 0; attempt < 4; attempt++)
     {
      ResetLastError();
      copied = CopyRates(barSymbol, timeframe, fromServer, toServer, rates);
      if(copied > 0)
         break;
      Sleep(250);
     }
   if(copied < 0)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, (uint)GetLastError(), "no history for this symbol and timeframe");
      return;
     }
   ArraySetAsSeries(rates, false);   // oldest first
   int digits = (int)SymbolInfoInteger(barSymbol, SYMBOL_DIGITS);
   int emitted = copied > maxBars ? maxBars : copied;
   string barsJson = "[";
   for(int i = 0; i < emitted; i++)
     {
      if(i > 0)
         barsJson += ",";
      barsJson += "[" + IntegerToString((long)rates[i].time) +
                  "," + DoubleToString(rates[i].open, digits) +
                  "," + DoubleToString(rates[i].high, digits) +
                  "," + DoubleToString(rates[i].low, digits) +
                  "," + DoubleToString(rates[i].close, digits) +
                  "," + IntegerToString((long)rates[i].tick_volume) + "]";
     }
   barsJson += "]";
   string extra =
      ",\"symbol\":\"" + connectorJsonEscape(barSymbol) + "\"" +
      ",\"timeframe\":\"" + timeframeName + "\"" +
      ",\"server_now_ts\":" + IntegerToString((long)TimeTradeServer()) +
      ",\"gmt_now_ts\":" + IntegerToString((long)TimeGMT()) +
      ",\"server_offset_s\":" + IntegerToString(offsetSeconds) +
      ",\"truncated\":" + (copied > maxBars ? "true" : "false") +
      ",\"bars\":" + barsJson;
   connectorPostCommandResultDetailed(commandIdentifier, true, 0, 0, "ok", extra);
  }

// Order-affecting commands are gated before any trade call (see connectorOrderCommandRefused).
bool connectorIsOrderCommandKind(string commandKind)
  {
   return(commandKind == "place_order" || commandKind == "close_position" ||
          commandKind == "cancel_order" || commandKind == "modify_order");
  }

// expires_at_ms is the server's epoch-ms deadline stamped when the command was queued, which is
// the moment the API stops waiting and tells the caller the order failed. A command past it must
// never reach the trade server. 0 / absent means no deadline (older Core), run as before.
bool connectorCommandExpired(double expiresAtMs, double nowMs)
  {
   return(expiresAtMs > 0.0 && nowMs > expiresAtMs);
  }

// True when this command id already has an outcome: it is posted again, nothing is executed.
bool connectorReplayCommandResult(string commandIdentifier)
  {
   int slot = connectorFindCommandMemory(commandIdentifier);
   if(slot < 0)
      return(false);
   connectorPostCommandResultDetailed(commandIdentifier, g_commandMemoryAccepted[slot], g_commandMemoryTicket[slot],
                                      (uint)g_commandMemoryRetcode[slot], g_commandMemoryComment[slot],
                                      g_commandMemoryExtra[slot]);
   return(true);
  }

// The account the order was meant for. Core sends it as a digit string; a bare number is accepted too.
string connectorExtractAccountNumber(string payloadObject)
  {
   string accountText = connectorExtractJsonStringField(payloadObject, "account_number");
   if(StringLen(accountText) > 0)
      return(accountText);
   double accountNumeric = connectorExtractJsonDoubleField(payloadObject, "account_number", 0.0);
   if(accountNumeric > 0.0)
      return(IntegerToString((long)accountNumeric));
   return("");
  }

// An order must trade the account it was placed for. One connection can hold several logins, and the
// terminal trades whichever login is current, so a command for another account is refused. Empty
// means no account was named (older Core): run as before.
bool connectorAccountMismatch(string wantedAccount, string loggedInAccount)
  {
   return(StringLen(wantedAccount) > 0 && wantedAccount != loggedInAccount);
  }

// True when the command was refused here (a failed result is already posted).
bool connectorOrderCommandRefused(string commandKind, string commandObject)
  {
   if(!connectorIsOrderCommandKind(commandKind))
      return(false);
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   if(connectorReplayCommandResult(commandIdentifier))
      return(true);
   double expiresAtMs = connectorExtractJsonDoubleField(commandObject, "expires_at_ms", 0.0);
   if(connectorCommandExpired(expiresAtMs, (double)TimeGMT() * 1000.0))
     {
      if(StringLen(commandIdentifier) > 0)
         connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "command expired");
      return(true);
     }
   string loggedInAccount = IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN));
   string wantedAccount = connectorExtractAccountNumber(connectorExtractJsonObjectField(commandObject, "payload"));
   if(connectorAccountMismatch(wantedAccount, loggedInAccount))
     {
      if(StringLen(commandIdentifier) > 0)
         connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0,
            "account mismatch: terminal is logged in to " + loggedInAccount);
      return(true);
     }
   return(false);
  }

void connectorDrainPendingCommands(string heartbeatResponseBody)
  {
   if(g_runnerStandby)
      return;  // standby: never execute commands (the server withholds them too)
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
      string commandObject = connectorExtractBalancedJsonObject(commandsBlock, objectStart);
      if(StringLen(commandObject) < 2)
         break;
      string commandKind = connectorExtractJsonStringField(commandObject, "kind");
      if(connectorOrderCommandRefused(commandKind, commandObject))
        {
         commandCursor = objectStart + StringLen(commandObject);
         continue;
        }
      if(commandKind == "sync_history")
         connectorExecuteSyncHistoryCommand(commandObject);
      else if(commandKind == "place_order")
         connectorExecutePlaceOrderCommand(commandObject);
      else if(commandKind == "close_position")
         connectorExecuteClosePositionCommand(commandObject);
      else if(commandKind == "get_bars")
         connectorExecuteGetBarsCommand(commandObject);
      else if(commandKind == "cancel_order")
         connectorExecuteCancelOrderCommand(commandObject);
      else if(commandKind == "modify_order")
         connectorExecuteModifyOrderCommand(commandObject);
      else
        {
         string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
         if(StringLen(commandIdentifier) > 0)
            connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "unsupported command kind");
        }
      commandCursor = objectStart + StringLen(commandObject);
     }
#ifdef CONNECTOR_HOSTED_BUILD
   connectorHostedTrimMarketWatch();  // release order symbols the terminal no longer needs
#endif
  }

string connectorExtractJsonStringField(string jsonObjectText, string fieldName)
  {
   int valuePosition = -1;
   if(!connectorFindDirectJsonFieldValue(jsonObjectText, fieldName, valuePosition))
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

void connectorPostCommandResult(string commandIdentifier)
  {
   // Legacy helper kept for sync_history callers that still use the simple ACK.
   connectorPostCommandResultDetailed(commandIdentifier, true, 0, 0, "ack");
  }

string connectorBuildCanonicalPayloadJson(long sequenceNumber, int secretVersion, string platformValue, string innerPayloadJson)
  {
   // Canonical JSON: keys sorted alphabetically, no spaces.
   return(
      "{\"connector_version\":\"" + CONNECTOR_VERSION +
      "\",\"payload\":" + innerPayloadJson +
      ",\"platform\":\"" + platformValue +
      "\",\"secret_version\":" + IntegerToString(secretVersion) +
      ",\"sequence\":" + IntegerToString(sequenceNumber) + "}"
   );
  }

string connectorHmacSha256Hex(string secretValue, string messageValue)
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

// Symbols of the open positions and pending orders ("|A|B|").
string connectorTickAccountSymbols()
  {
   string list = "|";
   int count = 0;
   for(int index = PositionsTotal() - 1; index >= 0 && count < CONNECTOR_TICK_SLOTS; index--)
     {
      string name = PositionGetSymbol(index);
      if(StringLen(name) > 0 && !connectorTickSymbolListed(list, name))
        {
         list += name + "|";
         count++;
        }
     }
   for(int orderIndex = OrdersTotal() - 1; orderIndex >= 0 && count < CONNECTOR_TICK_SLOTS; orderIndex--)
     {
      if(OrderGetTicket(orderIndex) == 0)
         continue;
      string orderSymbol = OrderGetString(ORDER_SYMBOL);
      if(StringLen(orderSymbol) > 0 && !connectorTickSymbolListed(list, orderSymbol))
        {
         list += orderSymbol + "|";
         count++;
        }
     }
   return(list);
  }

// The terminal's latest tick. time_msc is trade-server wall-clock milliseconds.
bool connectorTickRead(string symbol, double &bid, double &ask, double &last, long &timeMsc)
  {
   MqlTick tick;
   if(!SymbolInfoTick(symbol, tick))
      return(false);
   bid = tick.bid;
   ask = tick.ask;
   last = tick.last;
   timeMsc = (long)tick.time_msc;
   return(true);
  }

// Trade-server time minus UTC, so the server can turn time_msc into UTC. Left out when the terminal is offline.
string connectorTickServerOffsetJson()
  {
   if(TerminalInfoInteger(TERMINAL_CONNECTED) == 0)
      return("");
   return(",\"server_offset_s\":" + IntegerToString(connectorServerUtcOffsetSeconds()));
  }

// ---- Live ticks. Which symbols: the account's own positions and orders, plus the watch list the server asked
// for (at most CONNECTOR_TICK_SLOTS in all, the account's first). How often: one batch per timer tick, at most
// one row per symbol and only for symbols whose quote changed since the last batch (coalescing), so the rate per
// symbol never passes 1000/interval_ms updates a second (interval_ms is 250 or more). A price that is not known
// is left out of the row, never sent as 0.
bool connectorTickSymbolListed(string list, string symbol)
  {
   return(StringFind(list, "|" + symbol + "|", 0) >= 0);
  }

// Next name of a "|A|B|" list; cursor starts at 1. Empty string at the end.
string connectorTickNextName(string list, int &cursor)
  {
   if(cursor >= StringLen(list))
      return("");
   int separator = StringFind(list, "|", cursor);
   if(separator < 0)
      return("");
   string name = StringSubstr(list, cursor, separator - cursor);
   cursor = separator + 1;
   return(name);
  }

string connectorTickParseWatch(string directiveObject)
  {
   string list = "|";
   int fieldStart = StringFind(directiveObject, "\"watch\"", 0);
   if(fieldStart < 0)
      return(list);
   int open = StringFind(directiveObject, "[", fieldStart);
   if(open < 0)
      return(list);
   int close = StringFind(directiveObject, "]", open);
   if(close < open)
      return(list);
   int cursor = open + 1;
   int count = 0;
   while(cursor < close && count < CONNECTOR_TICK_SLOTS)
     {
      int quoteOpen = StringFind(directiveObject, "\"", cursor);
      if(quoteOpen < 0 || quoteOpen > close)
         break;
      int quoteClose = StringFind(directiveObject, "\"", quoteOpen + 1);
      if(quoteClose < 0 || quoteClose > close)
         break;
      string name = StringSubstr(directiveObject, quoteOpen + 1, quoteClose - quoteOpen - 1);
      cursor = quoteClose + 1;
      if(StringLen(name) < 1 || StringLen(name) > 32 || StringFind(name, "|", 0) >= 0 || StringFind(name, "\\", 0) >= 0)
         continue;
      if(!connectorTickSymbolListed(list, name))
        {
         list += name + "|";
         count++;
        }
     }
   return(list);
  }

// Switches between the plain heartbeat timer and the millisecond timer that carries ticks.
void connectorTickSetOn(bool wantTicks, int intervalMs)
  {
   if(wantTicks == g_ticksOn && (!wantTicks || intervalMs == g_ticksTimerMs))
      return;
   EventKillTimer();
   g_ticksOn = wantTicks;
   g_tickSlots = 0;
   g_ticksBackoffSeconds = 0;
   g_ticksBackoffUntil = 0;
   if(wantTicks)
     {
      g_ticksTimerMs = intervalMs;
      EventSetMillisecondTimer(intervalMs);
      Print("Connector: live ticks on, every ", intervalMs, " ms");
     }
   else
     {
      g_ticksTimerMs = 0;
      g_tickWatch = "|";
      EventSetTimer(HeartbeatSeconds);
      Print("Connector: live ticks off");
     }
  }

// Reads the "market_data" block of an ingest answer. No block, or SendTicks=false, or a standby EA: no ticks.
void connectorTickApplyDirective(string responseBody)
  {
   bool wantTicks = false;
   int intervalMs = g_ticksIntervalMs;
   if(SendTicks && !g_runnerStandby)
     {
      string directive = connectorExtractJsonObjectField(responseBody, "market_data");
      if(StringLen(directive) > 1 && connectorExtractJsonBoolField(directive, "ticks", false))
        {
         wantTicks = true;
         intervalMs = connectorExtractJsonIntField(directive, "interval_ms", CONNECTOR_TICK_DEFAULT_INTERVAL_MS);
         if(intervalMs < CONNECTOR_TICK_MIN_INTERVAL_MS)
            intervalMs = CONNECTOR_TICK_MIN_INTERVAL_MS;
         if(intervalMs > CONNECTOR_TICK_MAX_INTERVAL_MS)
            intervalMs = CONNECTOR_TICK_MAX_INTERVAL_MS;
         g_ticksIntervalMs = intervalMs;
         g_tickWatch = connectorTickParseWatch(directive);
        }
     }
   connectorTickSetOn(wantTicks, intervalMs);
  }

int connectorTickSlot(string symbol)
  {
   for(int index = 0; index < g_tickSlots; index++)
      if(g_tickSymbol[index] == symbol)
         return(index);
   if(g_tickSlots >= CONNECTOR_TICK_SLOTS)
      return(-1);
   if(!SymbolSelect(symbol, true))
      return(-1);  // the broker has no such symbol on this account
   int slot = g_tickSlots;
   g_tickSlots++;
   g_tickSymbol[slot] = symbol;
   g_tickBid[slot] = 0.0;
   g_tickAsk[slot] = 0.0;
   g_tickLast[slot] = 0.0;
   g_tickTimeMsc[slot] = 0;
   return(slot);
  }

// Drops the state of symbols that are no longer wanted, so a changing watch list never fills the slots.
void connectorTickPrune(string wanted)
  {
   int kept = 0;
   for(int index = 0; index < g_tickSlots; index++)
     {
      if(!connectorTickSymbolListed(wanted, g_tickSymbol[index]))
         continue;
      if(kept != index)
        {
         g_tickSymbol[kept] = g_tickSymbol[index];
         g_tickBid[kept] = g_tickBid[index];
         g_tickAsk[kept] = g_tickAsk[index];
         g_tickLast[kept] = g_tickLast[index];
         g_tickTimeMsc[kept] = g_tickTimeMsc[index];
        }
      kept++;
     }
   g_tickSlots = kept;
  }

// The account's own symbols first, then the server's watch list, never more than the slot count.
string connectorTickWantedSymbols()
  {
   string wanted = connectorTickAccountSymbols();
   int count = 0;
   int cursor = 1;
   while(StringLen(connectorTickNextName(wanted, cursor)) > 0)
      count++;
   cursor = 1;
   while(count < CONNECTOR_TICK_SLOTS)
     {
      string name = connectorTickNextName(g_tickWatch, cursor);
      if(StringLen(name) < 1)
         break;
      if(!connectorTickSymbolListed(wanted, name))
        {
         wanted += name + "|";
         count++;
        }
     }
   return(wanted);
  }

// One batch of changed quotes as an ingest payload, or "" when nothing changed.
string connectorTickBuildBatch()
  {
   string wanted = connectorTickWantedSymbols();
   connectorTickPrune(wanted);
   string rows = "";
   int rowCount = 0;
   int cursor = 1;
   while(rowCount < CONNECTOR_TICK_SLOTS)
     {
      string symbol = connectorTickNextName(wanted, cursor);
      if(StringLen(symbol) < 1)
         break;
      int slot = connectorTickSlot(symbol);
      if(slot < 0)
         continue;
      double bid = 0.0;
      double ask = 0.0;
      double last = 0.0;
      long timeMsc = 0;
      if(!connectorTickRead(symbol, bid, ask, last, timeMsc))
         continue;
      if(bid == g_tickBid[slot] && ask == g_tickAsk[slot] && last == g_tickLast[slot] && timeMsc == g_tickTimeMsc[slot])
         continue;
      g_tickBid[slot] = bid;
      g_tickAsk[slot] = ask;
      g_tickLast[slot] = last;
      g_tickTimeMsc[slot] = timeMsc;
      string row = "{\"symbol\":\"" + connectorJsonEscape(symbol) + "\"";
      if(bid > 0.0)
         row += ",\"bid\":\"" + connectorPriceText(symbol, bid) + "\"";
      if(ask > 0.0)
         row += ",\"ask\":\"" + connectorPriceText(symbol, ask) + "\"";
      if(last > 0.0)
         row += ",\"last\":\"" + connectorPriceText(symbol, last) + "\"";
      if(timeMsc > 0)
         row += ",\"time_msc\":" + IntegerToString(timeMsc);
      row += "}";
      if(rowCount > 0)
         rows += ",";
      rows += row;
      rowCount++;
     }
   if(rowCount == 0)
      return("");
   return("{\"ticks\":[" + rows + "]" + connectorTickServerOffsetJson() + "}");
  }

// Sends one batch. A failed send backs off (2 s doubling to a minute) and drops that batch: ticks are a latest-value
// feed, the next change carries the current quote. The answer's market_data block can switch ticks off at once.
void connectorTickPush()
  {
   if(!g_ticksOn || g_runnerStandby)
      return;
   if(TimeLocal() < g_ticksBackoffUntil)
      return;
   string batch = connectorTickBuildBatch();
   if(StringLen(batch) < 1)
      return;
   string responseBody = connectorPostMinimalRoute("ticks", batch);
   if(StringLen(responseBody) == 0)
     {
      g_ticksBackoffSeconds = (g_ticksBackoffSeconds < 1) ? 2 : MathMin(g_ticksBackoffSeconds * 2, CONNECTOR_TICK_BACKOFF_MAX_SECONDS);
      g_ticksBackoffUntil = TimeLocal() + g_ticksBackoffSeconds;
      return;
     }
   g_ticksBackoffSeconds = 0;
   connectorTickApplyDirective(responseBody);
  }

// ---- Setup diagnostic: before the first full heartbeat the EA tells the server how it sees itself (version,
// terminal build, DLL / WebRequest permission, connected and logged in, trading allowed, last transport error).
// Same signed envelope and HTTP code as every other request, sent to the "setup-ping" route with sequence 0
// (the route keeps no sequence, so the heartbeat sequence is untouched). It repeats once a minute until the
// account is logged in (the "EA loaded but not logged in yet" state), then stops. No account data is sent.
#define CONNECTOR_DIAGNOSTIC_INTERVAL_SECONDS 60
#define CONNECTOR_DIAGNOSTIC_MAX_ATTEMPTS 30
long     g_lastTransportError = 0;
datetime g_lastDiagnosticAt = 0;
int      g_diagnosticAttempts = 0;
bool     g_diagnosticDone = false;
string connectorJsonBool(bool value)
  {
   return(value ? "true" : "false");
  }

// Inner payload of the diagnostic: keys sorted, no spaces, like the envelope. webrequest_allowed is only
// present where it is known (the no-DLL build, which delivers it through WebRequest).
string connectorBuildDiagnosticJson(long terminalBuild, bool dllAllowed, bool webRequestKnown, bool webRequestAllowed, bool connected, bool loggedIn, bool tradeAllowed, long lastError)
  {
   return(
      "{\"build\":" + IntegerToString(terminalBuild) +
      ",\"connected\":" + connectorJsonBool(connected) +
      ",\"dll_allowed\":" + connectorJsonBool(dllAllowed) +
      ",\"ea_version\":\"" + CONNECTOR_VERSION +
      "\",\"last_error\":" + IntegerToString(lastError) +
      ",\"logged_in\":" + connectorJsonBool(loggedIn) +
      ",\"source\":\"ea\"" +
      ",\"trade_allowed\":" + connectorJsonBool(tradeAllowed) +
      (webRequestKnown ? ",\"webrequest_allowed\":" + connectorJsonBool(webRequestAllowed) : "") +
      "}"
   );
  }

void connectorSendSetupDiagnostic(bool force)
  {
   if(g_diagnosticDone || StringLen(g_ingestBaseUrl) < 8)
      return;
   if(!force && TimeLocal() - g_lastDiagnosticAt < CONNECTOR_DIAGNOSTIC_INTERVAL_SECONDS)
      return;
   g_lastDiagnosticAt = TimeLocal();
   g_diagnosticAttempts++;
   bool connected = (bool)TerminalInfoInteger(TERMINAL_CONNECTED);
   bool loggedIn = connected && AccountInfoInteger(ACCOUNT_LOGIN) > 0;
   bool tradeAllowed = (bool)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) && (bool)MQLInfoInteger(MQL_TRADE_ALLOWED);
   bool dllAllowed = (bool)MQLInfoInteger(MQL_DLLS_ALLOWED);
   string inner = connectorBuildDiagnosticJson(
      (long)TerminalInfoInteger(TERMINAL_BUILD),
      dllAllowed,
      !g_directHttp,
      !g_directHttp,
      connected,
      loggedIn,
      tradeAllowed,
      g_lastTransportError
   );
   string responseText = "";
   int httpCode = connectorPostMinimalRouteAttempt("setup-ping", inner, 0, responseText);
   bool sent = (httpCode >= 200 && httpCode <= 299);
   // Done once delivered with the account logged in; a server without the route (404) or too many tries also end it.
   if((sent && loggedIn) || httpCode == 404 || g_diagnosticAttempts >= CONNECTOR_DIAGNOSTIC_MAX_ATTEMPTS)
      g_diagnosticDone = true;
  }

int connectorPostMinimalRouteAttempt(
   string routeSuffix,
   string innerPayloadJson,
   long sequenceValue,
   string &responseText
)
  {
   if(StringLen(g_ingestBaseUrl) < 8)
      return(-1);
   string requestUrl = connectorBuildRouteUrl(routeSuffix);
   string canonicalBody = connectorBuildCanonicalPayloadJson(
      sequenceValue,
      SecretVersion,
      Platform,
      innerPayloadJson
   );
   uchar  postData[];
   StringToCharArray(canonicalBody, postData, 0, WHOLE_ARRAY, CP_UTF8);
   if(ArraySize(postData) > 0 && postData[ArraySize(postData) - 1] == 0)
      ArrayResize(postData, ArraySize(postData) - 1);

   string httpHeaders = "Content-Type: application/json\r\n";
   httpHeaders += wireHeaderPrefix() + "Connector-Id: " + ConnectorId + "\r\n";
   httpHeaders += wireHeaderPrefix() + "Secret-Version: " + IntegerToString(SecretVersion) + "\r\n";
   httpHeaders += wireHeaderPrefix() + "Scheme-Version: " + IntegerToString(SigningSchemeVersion) + "\r\n";
   httpHeaders += wireHeaderPrefix() + "Timestamp: " + IntegerToString((long)TimeGMT()) + "\r\n";
   if(SignEnvelopes)
     {
      string signatureHex = connectorHmacSha256Hex(ConnectorSecret, canonicalBody);
      httpHeaders += wireHeaderPrefix() + "Signature: " + signatureHex + "\r\n";
     }
   if(StringLen(RunnerToken) > 0)
      httpHeaders += wireHeaderPrefix() + "Runner-Token: " + RunnerToken + "\r\n";

   uchar  responseData[];
   ResetLastError();
   int httpCode = -1;
   if(g_directHttp)
     {
      httpCode = connectorDirectHttpPost(requestUrl, httpHeaders, 12000, postData, responseData);
      if(httpCode == -1)
        {
         Print("Connector HTTP failed route=", routeSuffix);
         return(-1);
        }
     }
   else
     {
      string responseHeaders;
      httpCode = WebRequest("POST", requestUrl, httpHeaders, 12000, postData, responseData, responseHeaders);
      if(httpCode == -1)
        {
         int lastErrorCode = GetLastError();
         g_lastTransportError = lastErrorCode;
         Print("Connector WebRequest failed route=", routeSuffix, " err=", lastErrorCode);
         if(lastErrorCode == 4014)
            Print("Connector err 4014: add the ingest URL under Tools > Options > Expert Advisors > Allow WebRequest for listed URL.");
         return(-1);
        }
     }
   responseText = CharArrayToString(responseData, 0, WHOLE_ARRAY, CP_UTF8);
   return(httpCode);
  }

bool connectorTryExtractSequenceRecovery(string responseText, long &expectedSequence)
  {
   if(!connectorIsExactJsonObject(responseText))
      return(false);
   string errorObject = connectorExtractJsonObjectField(responseText, "error");
   if(StringLen(errorObject) < 2)
      return(false);
   string errorCode = connectorExtractJsonStringField(errorObject, "code");
   if(errorCode != "MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER")
      return(false);
   string detailsObject = connectorExtractJsonObjectField(errorObject, "details");
   if(StringLen(detailsObject) < 2)
      return(false);
   long parsedSequence = -1;
   if(!connectorExtractJsonNonnegativeIntegerField(
      detailsObject,
      "expected_sequence",
      CONNECTOR_MAX_RECOVERABLE_SEQUENCE,
      parsedSequence
   ))
      return(false);
   expectedSequence = parsedSequence;
   return(true);
  }

bool connectorSequenceRecoveryParserSelfTest()
  {
   long parsedSequence = -1;
   string validResponse =
      "{\"meta\":[true,false,null,-1.5e+2,{\"ok\":\"yes\"}],\"error\":{" +
      "\"code\":\"MT_CONNECTOR_SEQUENCE_OUT_OF_ORDER\",\"details\":{" +
      "\"expected_sequence\":7,\"last_acknowledged_sequence\":6}}}";
   if(!connectorTryExtractSequenceRecovery(validResponse, parsedSequence) || parsedSequence != 7)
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
      if(connectorTryExtractSequenceRecovery(malformedResponses[caseIndex], parsedSequence))
         return(false);
     }
   return(true);
  }

// Reads the additive "runner" field of an ingest response. Missing field (older server) = active.
void connectorUpdateRunnerRole(string responseText)
  {
   bool standby = (connectorExtractJsonStringField(responseText, "runner") == "standby");
   if(standby == g_runnerStandby)
      return;
   g_runnerStandby = standby;
   if(standby)
     {
      g_lastStandbyHeartbeat = TimeLocal();
      Print("This account is running on a hosted cloud terminal; this EA is on standby (no orders, no data sent).");
      Comment("This account is running on a hosted cloud terminal; this EA is on standby.");
     }
   else
     {
      Print("Connector: this EA is the active connector again; resuming.");
      Comment("");
     }
  }

string connectorPostMinimalRoute(string routeSuffix, string innerPayloadJson)
  {
   if(g_runnerStandby && (routeSuffix == "events" || routeSuffix == "snapshot" || routeSuffix == "ticks"))
      return("");  // standby: the cloud terminal reports this account
   if(g_ingestSequence > CONNECTOR_MAX_RECOVERABLE_SEQUENCE)
     {
      Print("Connector sequence exhausted; refusing request before send.");
      return("");
     }
   string responseText = "";
   int httpCode = connectorPostMinimalRouteAttempt(
      routeSuffix,
      innerPayloadJson,
      g_ingestSequence,
      responseText
   );
   if(httpCode >= 200 && httpCode <= 299)
     {
      g_ingestSequence++;
      connectorPersistIngestSequence();
      connectorUpdateRunnerRole(responseText);
      return(responseText);
     }

   long expectedSequence = -1;
   if(httpCode == 409 && connectorTryExtractSequenceRecovery(responseText, expectedSequence))
     {
      g_sequenceRecoveryCount++;
      Print(
         "Connector sequence recovery route=",
         routeSuffix,
         " count=",
         g_sequenceRecoveryCount,
         " duplicate_installation_possible=",
         (g_sequenceRecoveryCount > 1)
      );
      g_ingestSequence = expectedSequence;
      string retryResponseText = "";
      int retryHttpCode = connectorPostMinimalRouteAttempt(
         routeSuffix,
         innerPayloadJson,
         expectedSequence,
         retryResponseText
      );
      if(retryHttpCode >= 200 && retryHttpCode <= 299)
        {
         g_ingestSequence = expectedSequence + 1;
         connectorPersistIngestSequence();
         connectorUpdateRunnerRole(retryResponseText);
         return(retryResponseText);
        }
      Print("Connector sequence recovery failed route=", routeSuffix, " status=", retryHttpCode);
      return("");
     }

   Print("Connector HTTP failure route=", routeSuffix, " status=", httpCode);
   return("");
  }

// Legacy transport and replay-state namespace remain byte-compatible.
string wireHeaderPrefix()
  {
   ushort chars[] = {88,45,70,105,110,97,116,105,99,45};
   return(ShortArrayToString(chars));
  }
string legacySequencePrefix()
  {
   ushort chars[] = {70,73,78,65,84,73,67,95,78,69,88,84,95,83,69,81,85,69,78,67,69,95};
   return(ShortArrayToString(chars));
  }
