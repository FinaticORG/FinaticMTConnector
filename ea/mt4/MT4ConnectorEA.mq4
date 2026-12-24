#property version   "1.25"
#ifdef CONNECTOR_HOSTED_BUILD
#property description "MT4 Connector v1.0.25 (hosted build) — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."
#else
#ifdef CONNECTOR_NO_DLL_BUILD
#property description "MT4 Connector v1.0.25 (no-DLL build) — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."
#else
#property description "MT4 Connector v1.0.25 — place/modify/cancel trading, Mode A/C SL/TP, signed ingest."
#endif
#endif

#define CONNECTOR_VERSION "1.0.25"

input string Platform = "mt4";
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
input int    HistoryMaxRows = 80;
// Live ticks are opt-in by the server: it asks for them in its heartbeat answer only while something reads quotes
// from this account. Set false to never send ticks, whatever the server asks.
input bool   SendTicks = true;

#define CONNECTOR_MAX_PERSISTED_SEQUENCE 2147483647
#define CONNECTOR_MAX_RECOVERABLE_SEQUENCE 2147483646

int    g_ingestSequence = 0;
int    g_sequenceRecoveryCount = 0;
bool   g_ingestConfigurationValid = false;
string g_ingestBaseUrl = "";
string g_webRequestAllowlistOrigin = "";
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
int InternetOpenW(string agent, int accessType, string proxy, string proxyBypass, int flags);
int InternetConnectW(int internet, string server, int port, string user, string password, int service, int flags, int context);
int HttpOpenRequestW(int connection, string verb, string object, string version, string referer, int acceptTypes, uint flags, int context);
int HttpSendRequestW(int request, string headers, int headersLength, char &optional[], int optionalLength);
int HttpQueryInfoW(int request, int infoLevel, int &buffer, int &bufferLength, int &index);
int InternetReadFile(int file, char &buffer[], int toRead, int &read);
int InternetSetOptionW(int internet, int option, int &buffer, int bufferLength);
int InternetCloseHandle(int internet);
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
int      g_directInternet = 0;  // one WinINet session per EA, reused (keeps TLS connections alive)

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
int connectorDirectHttpPost(string url, string headers, int timeoutMs, char &body[], char &response[])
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
   int port = secure ? 443 : 80;
   string host = hostPort;
   int colon = StringFind(hostPort, ":");
   if(colon > 0)
     {
      host = StringSubstr(hostPort, 0, colon);
      port = (int)StringToInteger(StringSubstr(hostPort, colon + 1));
     }
   if(g_directInternet == 0)
     {
      g_directInternet = InternetOpenW(connectorUserAgent(), CONNECTOR_INET_OPEN_TYPE_PRECONFIG, NULL, NULL, 0);
      if(g_directInternet == 0)
        {
         Print("Connector HTTP: InternetOpen failed");
         return(-1);
        }
      int timeout = timeoutMs;
      InternetSetOptionW(g_directInternet, CONNECTOR_INET_OPTION_CONNECT_TIMEOUT, timeout, 4);
      InternetSetOptionW(g_directInternet, CONNECTOR_INET_OPTION_SEND_TIMEOUT, timeout, 4);
      InternetSetOptionW(g_directInternet, CONNECTOR_INET_OPTION_RECEIVE_TIMEOUT, timeout, 4);
     }
   int connection = InternetConnectW(g_directInternet, host, port, NULL, NULL, CONNECTOR_INET_SERVICE_HTTP, 0, 0);
   if(connection == 0)
     {
      Print("Connector HTTP: InternetConnect failed");
      return(-1);
     }
   uint flags = CONNECTOR_INET_FLAG_RELOAD | CONNECTOR_INET_FLAG_NO_CACHE_WRITE |
                CONNECTOR_INET_FLAG_KEEP_CONNECTION | CONNECTOR_INET_FLAG_NO_COOKIES;
   if(secure)
      flags |= CONNECTOR_INET_FLAG_SECURE;
   int request = HttpOpenRequestW(connection, "POST", path, "HTTP/1.1", NULL, 0, flags, 0);
   if(request == 0)
     {
      Print("Connector HTTP: HttpOpenRequest failed");
      InternetCloseHandle(connection);
      return(-1);
     }
   int statusCode = -1;
   if(HttpSendRequestW(request, headers, StringLen(headers), body, ArraySize(body)) == 0)
      Print("Connector HTTP: HttpSendRequest failed");
   else
     {
      int status = 0;
      int statusLength = 4;
      int index = 0;
      if(HttpQueryInfoW(request, CONNECTOR_HTTP_QUERY_STATUS_CODE | CONNECTOR_HTTP_QUERY_FLAG_NUMBER, status, statusLength, index) != 0)
         statusCode = status;
      char chunk[];
      ArrayResize(chunk, 8192);
      int received = 0;
      while(InternetReadFile(request, chunk, 8192, received) != 0 && received > 0)
        {
         int previous = ArraySize(response);
         ArrayResize(response, previous + received);
         ArrayCopy(response, chunk, previous, 0, received);
        }
     }
   InternetCloseHandle(request);
   InternetCloseHandle(connection);
   return(statusCode);
  }

#else
// No DLL import in this build: the WinINet transport does not exist and is never selected.
int connectorDirectHttpPost(string url, string headers, int timeoutMs, char &body[], char &response[])
  {
   ArrayResize(response, 0);
   return(-1);
  }
#endif

bool     g_directHttp = false;  // true: WinINet transport (standard and hosted builds); false: WebRequest (no-DLL build)

#ifdef CONNECTOR_HOSTED_BUILD
// ---- Hosted build: MT4ConnectorEAHosted.mq4 defines CONNECTOR_HOSTED_BUILD and includes this file.
// It runs only on hosted cloud terminals started by the provisioner:
// - HTTP always goes through the direct transport above, so the terminal needs no WebRequest
//   allow-list (and custom ports work). The terminal must allow DLL imports.
// - RunnerToken is required (the single-runner token the provisioner registered).
// - Market Watch stays empty: a symbol is selected only for an order and released afterwards.
//   The terminal itself refuses to hide symbols with open orders or an open chart.
// MT4 is 32-bit: WinINet handles are 32-bit ints.
#define HOSTED_MARKET_WATCH_TRIM_SECONDS 300
datetime g_hostedLastMarketWatchTrim = 0;

// Hides every Market Watch symbol the terminal lets go of. The terminal keeps the chart symbol and
// symbols with open orders, which is exactly what the connector still needs.
void connectorHostedTrimMarketWatch()
  {
   g_hostedLastMarketWatchTrim = TimeLocal();
   for(int index = SymbolsTotal(true) - 1; index >= 0; index--)
     {
      string symbolName = SymbolName(index, true);
      if(symbolName != Symbol() && !connectorTickSymbolListed(g_tickWatch, symbolName))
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
      Print("Connector hosted build: allow DLL imports for this EA.");
      return(false);
     }
   return(true);
  }
#endif

// Tells the setup file how the EA started: MT4 holds its log lines in memory for many minutes.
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
   if(g_directHttp && !IsDllsAllowed())
     {
      connectorWriteStartState("dll-blocked");
      Print("Connector cannot start: DLL imports are not allowed for this EA (\"Allow DLL imports\" in its Common tab).");
      return(INIT_FAILED);
     }
   g_ingestBaseUrl = connectorTrimBaseUrl(IngestUrl);
   g_webRequestAllowlistOrigin = connectorExtractWebRequestAllowlistOrigin(g_ingestBaseUrl);
   g_sequenceStateKey = legacySequencePrefix() + ConnectorId;
   connectorRestoreIngestSequence();
   connectorSendSetupDiagnostic(true);
   if(SnapshotRequired)
      connectorPushSnapshot();
   EventSetTimer(HeartbeatSeconds);
   Print(
#ifdef CONNECTOR_HOSTED_BUILD
      "MT4 Connector v1.0.25 (hosted build): timer=",
#else
      "MT4 Connector v1.0.25: timer=",
#endif
      HeartbeatSeconds,
      "s base=",
      g_ingestBaseUrl,
      " signed=",
      SignEnvelopes,
      " allowlist=",
      g_webRequestAllowlistOrigin,
      " transport=",
      (g_directHttp ? "direct" : "webrequest")
   );
   if(!g_directHttp)
      connectorWarnIfIngestUrlUsesCustomPort();  // WebRequest-only limit
   connectorWriteStartState("running");
   return(INIT_SUCCEEDED);
  }

void connectorWarnIfIngestUrlUsesCustomPort()
  {
   // MQL4 WebRequest maps http->:80 and https->:443 only; explicit :8001 etc. yields err 5200
   // even when curl/PowerShell and MT5 (WinInet) reach the same URL. See metatrader.mdoc.
   if(StringFind(IngestUrl, "://", 0) < 0)
      return;
   int hostStart = StringFind(IngestUrl, "://", 0) + 3;
   int portColon = StringFind(IngestUrl, ":", hostStart);
   if(portColon < 0)
      return;
   int pathSlash = StringFind(IngestUrl, "/", portColon);
   int portEnd = (pathSlash < 0) ? StringLen(IngestUrl) : pathSlash;
   string portToken = StringSubstr(IngestUrl, portColon + 1, portEnd - portColon - 1);
   if(portToken == "80" || portToken == "443")
      return;
   Print(
      "Connector WARNING: MT4 WebRequest cannot use custom port :",
      portToken,
      " (err 5200). curl/MT5 may still work. Use the HTTPS ingest URL supplied by your administrator on port 443."
   );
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

void OnTrade()
  {
   if(!g_ingestConfigurationValid)
      return;
   string eventJson = connectorBuildTradeEventJson();
   if(StringLen(eventJson) < 2)
      return;
   string innerPayload = "{\"events\":[" + eventJson + "]}";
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
   if(StringLen(ConnectorId) < 8)
     {
      Print("Connector: set ConnectorId from the Connect portal.");
      return(false);
     }
   if(SignEnvelopes && StringLen(ConnectorSecret) < 8)
     {
      Print("Connector: signed envelopes require ConnectorSecret.");
      return(false);
     }
   return(true);
  }

string connectorExtractWebRequestAllowlistOrigin(string ingestBaseUrl)
  {
   int protocolEnd = StringFind(ingestBaseUrl, "://", 0);
   if(protocolEnd < 0)
      return(ingestBaseUrl);
   int pathStart = StringFind(ingestBaseUrl, "/", protocolEnd + 3);
   if(pathStart < 0)
      return(ingestBaseUrl);
   return(StringSubstr(ingestBaseUrl, 0, pathStart));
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
   g_ingestSequence = (int)storedValue;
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

bool connectorIsMarketPositionOrderType(int orderType)
  {
   return(orderType == OP_BUY || orderType == OP_SELL);
  }

bool connectorIsTradeHistoryOrderType(int orderType)
  {
   // OP_BALANCE / OP_CREDIT have empty OrderSymbol() and are not trade orders.
   return(orderType == OP_BUY
       || orderType == OP_SELL
       || orderType == OP_BUYLIMIT
       || orderType == OP_SELLLIMIT
       || orderType == OP_BUYSTOP
       || orderType == OP_SELLSTOP);
  }

string connectorMt4OrderTypeName(int orderType)
  {
   if(orderType == OP_BUYLIMIT || orderType == OP_SELLLIMIT)
      return("limit");
   if(orderType == OP_BUYSTOP || orderType == OP_SELLSTOP)
      return("stop");
   return("market");
  }

string connectorMt4OrderSide(int orderType)
  {
   if(orderType == OP_SELL || orderType == OP_SELLLIMIT || orderType == OP_SELLSTOP)
      return("sell");
   return("buy");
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
// with more than five decimals used to serialize rounded or as 0.00000. An unknown symbol keeps
// eight decimals so nothing is cut.
string connectorPriceText(string symbolValue, double price)
  {
   int digits = 8;
   if(StringLen(symbolValue) > 0)
      digits = MathMax(5, (int)MarketInfo(symbolValue, MODE_DIGITS));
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
   if(!IsConnected())
      return("");
   if(AccountNumber() <= 0)
      return("");
   return(",\"snapshot_complete\":true");
  }

// Snapshot accounts[].trade_allowed: the terminal's own answer to "can this login trade?" (ACCOUNT_TRADE_ALLOWED
// is false for an investor, read-only password; MT4 reads it with AccountInfoInteger too). A disconnected terminal
// answers false for everything, so it is left out then: the server reads a missing field as unknown, never as read-only.
string connectorAccountTradeAllowedJson()
  {
   if(!IsConnected())
      return("");
   return(AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) != 0 ? ",\"trade_allowed\":true" : ",\"trade_allowed\":false");
  }

string connectorBuildSnapshotInnerPayload()
  {
   string login = IntegerToString(AccountNumber());
   string currency = connectorJsonEscape(AccountCurrency());
   double balance = AccountBalance();
   double equity = AccountEquity();
   double margin = AccountMargin();
   double freeMargin = AccountFreeMargin();
   // Paper vs live comes from the terminal's trade mode, never a guess.
   string server = connectorJsonEscape(AccountServer());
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

   int ordersRead = 0;  // [snap]
   string positionsJson = "[";
   string ordersJson = "[";
   int orderCount = OrdersTotal();
   for(int j = orderCount - 1; j >= 0; j--)
     {
      if(!OrderSelect(j, SELECT_BY_POS, MODE_TRADES))
         continue;
      ordersRead++;  // [snap]
      string orderSymbol = connectorJsonEscape(OrderSymbol());
      double orderVolume = OrderLots();
      int orderTicket = OrderTicket();
      int orderType = OrderType();
      if(connectorIsMarketPositionOrderType(orderType))
        {
         if(StringLen(positionsJson) > 1)
            positionsJson += ",";
         string side = (orderType == OP_SELL) ? "sell" : "buy";
         positionsJson +=
            "{\"position_id\":\"" + IntegerToString(orderTicket) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"volume\":" + DoubleToString(orderVolume, 4) +
            ",\"price_open\":" + connectorPriceText(orderSymbol, OrderOpenPrice()) +
            ",\"stop_loss\":" + connectorPriceText(orderSymbol, OrderStopLoss()) +
            ",\"take_profit\":" + connectorPriceText(orderSymbol, OrderTakeProfit()) +
            ",\"price_current\":" + connectorPriceText(orderSymbol, OrderClosePrice()) +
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
            "\",\"status\":\"filled\",\"limit_price\":" + connectorPriceText(orderSymbol, OrderOpenPrice()) +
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
            ",\"order_type\":\"" + connectorMt4OrderTypeName(orderType) +
            "\",\"side\":\"" + connectorMt4OrderSide(orderType) +
            "\",\"status\":\"new\"," +
            connectorPendingOrderPricesJson(
               orderSymbol, (orderType == OP_BUYSTOP || orderType == OP_SELLSTOP), OrderOpenPrice(), 0.0,
               OrderStopLoss(), OrderTakeProfit()) +
            ",\"time_setup\":\"" + TimeToString(OrderOpenTime(), TIME_DATE|TIME_SECONDS) +
            "\",\"login\":\"" + login + "\"}";
        }
     }
   positionsJson += "]";
   ordersJson += "]";
   // A skipped row or a set that changed while it was read means the list is not whole.  // [snap]
   bool listsComplete = (ordersRead == orderCount && OrdersTotal() == orderCount);  // [snap]

   return(
      "{\"accounts\":" + accountsJson +
      ",\"positions\":" + positionsJson +
      ",\"orders\":" + ordersJson +
      ",\"balances\":[]" + connectorSnapshotCompleteJson(listsComplete) + "}"
   );
  }

// Broker charges and the entry price of the order currently selected in the history pool. MT4 keeps
// one record per trade (open then close), so commission and swap are the trade's totals as the
// terminal reports them (a charge is negative); Core turns commission into the fill's commission_fee.
string connectorMt4TradeCostFieldsJson()
  {
   return(
      ",\"commission\":" + DoubleToString(OrderCommission(), 8) +
      ",\"swap\":" + DoubleToString(OrderSwap(), 8) +
      ",\"open_price\":" + DoubleToString(OrderOpenPrice(), 8)
   );
  }

string connectorBuildTradeEventJson()
  {
   string side;
   if(!OrderSelect(OrdersTotal() - 1, SELECT_BY_POS, MODE_TRADES))
      return("");
   string login = IntegerToString(AccountNumber());
   string symbol = connectorJsonEscape(OrderSymbol());
   int orderTicket = OrderTicket();
   int orderType = OrderType();
   if(connectorIsMarketPositionOrderType(orderType))
     {
      side = (orderType == OP_SELL) ? "sell" : "buy";
      return(
         "{\"event_type\":\"order.fill\",\"payload\":{\"deal_id\":\"" + IntegerToString(orderTicket) +
         "\",\"order_id\":\"" + IntegerToString(orderTicket) +
         "\",\"symbol\":\"" + symbol +
         "\",\"volume\":" + DoubleToString(OrderLots(), 4) +
         ",\"price\":" + connectorPriceText(symbol, OrderOpenPrice()) +
         ",\"side\":\"" + connectorMt4OrderSide(orderType) +
         "\",\"login\":\"" + login + "\"}}"
      );
     }
   side = connectorMt4OrderSide(orderType);
   return(
      "{\"event_type\":\"order.upsert\",\"payload\":{\"order_id\":\"" + IntegerToString(orderTicket) +
      "\",\"symbol\":\"" + symbol +
      "\",\"side\":\"" + side +
      "\",\"status\":\"new\",\"order_type\":\"" + connectorMt4OrderTypeName(orderType) +
      "\",\"limit_price\":" + connectorPriceText(symbol, OrderOpenPrice()) +
      ",\"volume\":" + DoubleToString(OrderLots(), 4) +
      ",\"login\":\"" + login + "\"}}"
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
   return(StrToInteger(tail));
  }

void connectorExecuteSyncHistoryCommand(string commandObject)
  {
   bool initialSync = (StringFind(commandObject, "\"initial\":true", 0) >= 0);
   int maxRows = connectorExtractJsonIntField(commandObject, "max_rows", HistoryMaxRows);
   if(maxRows < 20)
      maxRows = 20;
   if(maxRows > 3000)
      maxRows = 3000;
   int lookbackDays = connectorExtractJsonIntField(commandObject, "lookback_days", 3);
   if(lookbackDays < 1)
      lookbackDays = 1;
   if(lookbackDays > 365)
      lookbackDays = 365;
   string historyPhase = connectorExtractJsonStringField(commandObject, "history_phase");
   if(StringLen(historyPhase) < 1)
      historyPhase = "orders";
   int dealOffset = connectorExtractJsonIntField(commandObject, "deal_offset", 0);
   int orderOffset = connectorExtractJsonIntField(commandObject, "order_offset", 0);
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
         if(!connectorIsTradeHistoryOrderType(orderType))
            continue;
         orderSymbol = connectorJsonEscape(OrderSymbol());
         if(StringLen(orderSymbol) < 1)
            continue;
         if(orderRows > 0)
            ordersJson += ",";
         ordersJson +=
            "{\"order_id\":\"" + IntegerToString(OrderTicket()) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"side\":\"" + connectorMt4OrderSide(orderType) +
            "\",\"status\":\"filled\",\"order_type\":\"" + connectorMt4OrderTypeName(orderType) +
            "\",\"volume\":" + DoubleToString(OrderLots(), 4) +
            ",\"close_price\":" + connectorPriceText(orderSymbol, OrderClosePrice()) +
            ",\"profit\":" + DoubleToString(OrderProfit(), 2) +
            connectorMt4TradeCostFieldsJson() +
            // comment MUST close its quote before the next key or /events 422s
            // (orjson \"Extra data\") and transactions_synced_at never stamps → Syncing forever.
            ",\"comment\":\"" + connectorJsonEscape(OrderComment()) + "\"" +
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
         if(!connectorIsTradeHistoryOrderType(orderType))
            continue;
         orderSymbol = connectorJsonEscape(OrderSymbol());
         if(StringLen(orderSymbol) < 1)
            continue;
         if(orderRows > 0)
            ordersJson += ",";
         ordersJson +=
            "{\"order_id\":\"" + IntegerToString(OrderTicket()) +
            "\",\"symbol\":\"" + orderSymbol +
            "\",\"side\":\"" + connectorMt4OrderSide(orderType) +
            "\",\"status\":\"filled\",\"order_type\":\"" + connectorMt4OrderTypeName(orderType) +
            "\",\"volume\":" + DoubleToString(OrderLots(), 4) +
            ",\"close_price\":" + connectorPriceText(orderSymbol, OrderClosePrice()) +
            ",\"profit\":" + DoubleToString(OrderProfit(), 2) +
            connectorMt4TradeCostFieldsJson() +
            ",\"comment\":\"" + connectorJsonEscape(OrderComment()) + "\"" +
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
   connectorPostMinimalRoute("events", innerPayload);
   string commandIdentifier = connectorExtractJsonStringField(commandObject, "command_id");
   if(StringLen(commandIdentifier) > 0)
     {
      string resultPayload =
         "{\"command_id\":\"" + commandIdentifier +
         "\",\"accepted\":true,\"ea_result\":{\"order_rows\":" + IntegerToString(orderRows) + "}}";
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

int connectorSkipJsonWhitespace(string text, int position)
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

bool connectorIsJsonDigit(int character)
  {
   return(character >= '0' && character <= '9');
  }

bool connectorIsJsonHexDigit(int character)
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
   int firstDigit = StringGetCharacter(text, numberIndex);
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
   int firstCharacter = StringGetCharacter(text, position);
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
         int objectDelimiter = StringGetCharacter(text, objectPosition);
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
         int arrayDelimiter = StringGetCharacter(text, arrayPosition);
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
      int delimiter = StringGetCharacter(jsonObjectText, position);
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

   valuePosition = connectorSkipJsonWhitespace(jsonObjectText, valuePosition);
   if(valuePosition >= StringLen(jsonObjectText))
      return(false);
   int delimiter = StringGetCharacter(jsonObjectText, valuePosition);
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
   int ticket,
   int retcode,
   string commentText,
   string extraEaResultJson = ""
  )
  {
   connectorRememberCommandResult(commandIdentifier, accepted, (long)ticket, (long)retcode, commentText, extraEaResultJson);
   string escapedComment = connectorJsonEscape(commentText);
   string eaResult =
      "{\"received_at_ms\":" + IntegerToString(GetTickCount()) +
      ",\"retcode\":" + IntegerToString(retcode) +
      ",\"comment\":\"" + escapedComment + "\"";
   if(ticket > 0)
      eaResult = eaResult + ",\"ticket\":" + IntegerToString(ticket) +
                 ",\"order_id\":\"" + IntegerToString(ticket) + "\"";
   eaResult = eaResult + extraEaResultJson + "}";
   string acceptedLiteral = accepted ? "true" : "false";
   string innerPayload =
      "{\"command_id\":\"" + commandIdentifier +
      "\",\"accepted\":" + acceptedLiteral +
      ",\"ea_result\":" + eaResult + "}";
   connectorPostMinimalRoute("command-result", innerPayload);
  }

int connectorResolveMt4OrderCommand(string actionValue, string orderTypeValue)
  {
   bool isBuy = (actionValue == "buy");
   if(orderTypeValue == "market")
      return(isBuy ? OP_BUY : OP_SELL);
   if(orderTypeValue == "limit")
      return(isBuy ? OP_BUYLIMIT : OP_SELLLIMIT);
   return(isBuy ? OP_BUYSTOP : OP_SELLSTOP);
  }

// A symbol just added to Market Watch has no quote until the terminal syncs it (about 1 s).
void connectorWaitForQuote(string symbolValue)
  {
   for(int attempt = 0; attempt < 30 && MarketInfo(symbolValue, MODE_BID) <= 0.0; attempt++)
     {
      Sleep(100);
      RefreshRates();
     }
  }

// Time-in-force the EA can honour exactly as asked. Returns "" when it can, otherwise why not:
// the order is then refused before any trade call, never sent as something else. MT4 pending
// orders can only be GTC here: DAY and GTD need a UTC to trade-server time conversion that MT4
// cannot do reliably (TimeCurrent is the last quote time, stale over a weekend), and IOC/FOK
// have no MT4 request field. Market orders execute immediately, so DAY/GTC/GTD hold trivially.
string connectorTifRefusal(string tifValue, bool isMarket)
  {
   if(StringLen(tifValue) < 1 || tifValue == "gtc")
      return("");
   if(tifValue == "day" || tifValue == "gtd")
     {
      if(isMarket)
         return("");
      return("MT4 pending orders support time_in_force gtc only");
     }
   if(tifValue == "ioc" || tifValue == "fok")
      return("MT4 does not support time_in_force " + tifValue);
   return("unsupported time_in_force");
  }

// Errors after which the server may still have executed the order: trade timeout, order queued, order accepted
// for execution. Any other OrderSend error means it was not executed.
bool connectorIsIndeterminateOrderError(int errorCode)
  {
   return(errorCode == 128 || errorCode == 142 || errorCode == 143);
  }

// Looks for the order a timed-out OrderSend may have created: our magic, symbol, type and volume, a comment that
// starts with the one we sent, opened since sentAt. Returns its ticket, or -1 when the order pool has none.
int connectorFindSentOrder(string symbolValue, int orderCommand, double volumeLots, string orderComment, datetime sentAt)
  {
   for(int attempt = 0; attempt < 5; attempt++)
     {
      if(attempt > 0)
         Sleep(500);
      for(int pool = 0; pool < 2; pool++)
        {
         int total = (pool == 0) ? OrdersTotal() : OrdersHistoryTotal();
         int oldest = MathMax(0, total - 200);
         for(int index = total - 1; index >= oldest; index--)
           {
            if(!OrderSelect(index, SELECT_BY_POS, (pool == 0) ? MODE_TRADES : MODE_HISTORY))
               continue;
            if(OrderMagicNumber() != CONNECTOR_EA_MAGIC || OrderSymbol() != symbolValue || OrderType() != orderCommand)
               continue;
            if(OrderOpenTime() < sentAt || MathAbs(OrderLots() - volumeLots) > 0.0000001)
               continue;
            if(StringFind(OrderComment(), orderComment) != 0)
               continue;
            return(OrderTicket());
           }
        }
     }
   return(-1);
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
   if(orderTypeValue != "market" && orderTypeValue != "limit" && orderTypeValue != "stop")
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "unsupported order_type");
      return;
     }

   if(!SymbolSelect(symbolValue, true))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, GetLastError(), "symbol select failed");
      return;
     }
   string tifValue = connectorExtractJsonStringField(payloadObject, "time_in_force");  // [tif]
   string clientOrderId = connectorExtractJsonStringField(payloadObject, "client_order_id");  // [tif]
   string tifRefusal = connectorTifRefusal(tifValue, orderTypeValue == "market");  // [tif]
   if(StringLen(tifRefusal) > 0)  // [tif]
     {  // [tif]
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, tifRefusal);  // [tif]
      return;  // [tif]
     }  // [tif]
   string orderComment = "connector";  // [tif]
   if(StringLen(clientOrderId) > 0)  // [tif]
      orderComment = StringSubstr(clientOrderId, 0, 27);  // [tif]
   if(orderTypeValue == "market")
      connectorWaitForQuote(symbolValue);

   int orderCommand = connectorResolveMt4OrderCommand(actionValue, orderTypeValue);
   double sendPrice = 0.0;
   if(orderTypeValue == "market")
      sendPrice = (actionValue == "buy") ? MarketInfo(symbolValue, MODE_ASK) : MarketInfo(symbolValue, MODE_BID);
   else if(orderTypeValue == "limit")
      sendPrice = limitPrice;
   else
      sendPrice = stopEntryPrice;
   if(sendPrice <= 0.0)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "price required");
      return;
     }

   datetime sentAt = TimeCurrent() - 5;
   ResetLastError();
   int ticket = OrderSend(
      symbolValue,
      orderCommand,
      volumeLots,
      sendPrice,
      20,
      stopLossPrice,
      takeProfitPrice,
      orderComment,
      CONNECTOR_EA_MAGIC,
      0,
      CLR_NONE
   );
   if(ticket < 0)
     {
      int sendError = GetLastError();
      if(!connectorIsIndeterminateOrderError(sendError))
        {
         connectorPostCommandResultDetailed(commandIdentifier, false, 0, sendError, "OrderSend failed");
         return;
        }
      // Unknown whether the server executed it: look in the order pool before answering.
      ticket = connectorFindSentOrder(symbolValue, orderCommand, volumeLots, orderComment, sentAt);
      if(ticket < 0)
        {
         connectorPostCommandResultDetailed(commandIdentifier, false, 0, sendError,
            "OrderSend outcome unknown: the order may still execute", ",\"indeterminate\":true");
         return;
        }
     }
   string appliedTifJson = ",\"applied_tif\":\"" + (StringLen(tifValue) > 0 ? tifValue : "gtc") + "\"";  // [tif]
   connectorPostCommandResultDetailed(commandIdentifier, true, ticket, 0, "ok", appliedTifJson);
  }

// True while the order is still a live pending order (cancel ack, EA 1.0.23+).
// A deleted pending order is closed (history) or gone from the pool.
bool connectorMt4OrderStillPending(int ticket)
  {
   return(OrderSelect(ticket, SELECT_BY_TICKET) && OrderCloseTime() == 0);
  }

// Waits up to ~1 s for a deleted pending order to leave the trade pool.
bool connectorMt4CancelConfirmed(int ticket)
  {
   for(int attempt = 0; attempt < 10; attempt++)
     {
      if(!connectorMt4OrderStillPending(ticket))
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
   int orderTicket = (int)StringToInteger(orderIdText);
   if(orderTicket <= 0)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "order_id required");
      return;
     }
   if(!OrderSelect(orderTicket, SELECT_BY_TICKET))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, orderTicket, GetLastError(), "order not found");
      return;
     }
   ResetLastError();
   if(!OrderDelete(orderTicket))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, orderTicket, GetLastError(), "OrderDelete failed");
      return;
     }
   // The cancel ack says whether the order is really gone (EA 1.0.23+); see MT5.
   if(!connectorMt4CancelConfirmed(orderTicket))
     {
      connectorPostCommandResultDetailed(
         commandIdentifier, false, orderTicket, 0,
         "cancel sent but the order is still listed: outcome unknown",
         ",\"indeterminate\":true,\"cancel_confirmed\":false"
      );
      return;
     }
   connectorPostCommandResultDetailed(commandIdentifier, true, orderTicket, 0, "ok", ",\"cancel_confirmed\":true");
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

   int targetTicket = 0;
   if(modifyTarget == "position_risk")
     {
      string positionIdText = connectorExtractJsonStringField(payloadObject, "position_id");
      targetTicket = (int)StringToInteger(positionIdText);
     }
   else
     {
      string orderIdText = connectorExtractJsonStringField(payloadObject, "order_id");
      targetTicket = (int)StringToInteger(orderIdText);
     }
   if(targetTicket <= 0)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "ticket required");
      return;
     }
   if(!OrderSelect(targetTicket, SELECT_BY_TICKET))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, targetTicket, GetLastError(), "order/position not found");
      return;
     }

   double nextPrice = OrderOpenPrice();
   if(modifyTarget != "position_risk")
     {
      double requestedPrice = connectorExtractJsonDoubleField(payloadObject, "price", -1.0);
      double stopTrigger = connectorExtractJsonDoubleField(payloadObject, "stop_price", -1.0);
      if(requestedPrice >= 0.0)
         nextPrice = requestedPrice;
      if(stopTrigger >= 0.0)
         nextPrice = stopTrigger;
     }
   double nextStopLoss = clearStopLoss ? 0.0 : (stopLossPrice >= 0.0 ? stopLossPrice : OrderStopLoss());
   double nextTakeProfit = clearTakeProfit ? 0.0 : (takeProfitPrice >= 0.0 ? takeProfitPrice : OrderTakeProfit());

   // MT4 cannot change the volume of an existing order; say so instead of answering "ok".
   double requestedQuantity = connectorExtractJsonDoubleField(payloadObject, "order_qty", -1.0);
   if(modifyTarget != "position_risk" && requestedQuantity >= 0.0 && MathAbs(requestedQuantity - OrderLots()) > 0.0000001)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, targetTicket, 0, "MT4 cannot change the volume of an order");
      return;
     }

   ResetLastError();
   // Keep the pending order's own expiration: passing 0 would clear it.
   if(!OrderModify(targetTicket, nextPrice, nextStopLoss, nextTakeProfit, OrderExpiration(), CLR_NONE))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, targetTicket, GetLastError(), "OrderModify failed");
      return;
     }
   connectorPostCommandResultDetailed(commandIdentifier, true, targetTicket, 0, "ok");
  }

// get_bars (1.0.13): candles for one symbol and timeframe over a UTC range from the
// terminal's own history (iTime/iOpen/...). Times go back raw (trade-server clock) with the
// server and UTC clocks so Core converts. Capped lower than MT5 (200): WebRequest bodies
// stay small. Nothing is sent to the broker; no order path is touched.
int connectorTimeframeFromName(string name)
  {
   if(name == "M1")  return(PERIOD_M1);
   if(name == "M5")  return(PERIOD_M5);
   if(name == "M15") return(PERIOD_M15);
   if(name == "M30") return(PERIOD_M30);
   if(name == "H1")  return(PERIOD_H1);
   if(name == "H4")  return(PERIOD_H4);
   if(name == "D1")  return(PERIOD_D1);
   return(0);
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
   int maxBars = connectorExtractJsonIntField(payloadObject, "max_bars", 200);
   int timeframe = connectorTimeframeFromName(timeframeName);
   if(StringLen(barSymbol) < 1 || timeframe == 0 || fromUtc <= 0 || toUtc <= fromUtc)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "invalid get_bars payload (symbol, timeframe, from_ts, to_ts)");
      return;
     }
   if(maxBars < 1)
      maxBars = 1;
   if(maxBars > 200)
      maxBars = 200;
   if(!SymbolSelect(barSymbol, true))
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, 0, "symbol not available on this account");
      return;
     }
   // MT4 has no TimeTradeServer: the last tick time is the server clock (stale when the
   // market is closed; Core checks the offset against the expected zone before using it).
   int offsetSeconds = (int)(MathRound((double)(TimeCurrent() - TimeGMT()) / 900.0) * 900.0);
   datetime fromServer = (datetime)(fromUtc + offsetSeconds);
   datetime toServer = (datetime)(toUtc + offsetSeconds);
   int newestIndex = iBarShift(barSymbol, timeframe, toServer, false);
   int oldestIndex = iBarShift(barSymbol, timeframe, fromServer, false);
   // The first read of a symbol/timeframe starts the history download and answers empty
   // (seen live on Vantage MT4: first D1 and first H1 call fail, the next succeeds). Give
   // the terminal a few seconds to load it before giving up.
   for(int attempt = 0; attempt < 6 && (newestIndex < 0 || oldestIndex < 0 || iBars(barSymbol, timeframe) < 1); attempt++)
     {
      Sleep(500);
      RefreshRates();
      newestIndex = iBarShift(barSymbol, timeframe, toServer, false);
      oldestIndex = iBarShift(barSymbol, timeframe, fromServer, false);
     }
   if(newestIndex < 0 || oldestIndex < 0 || iBars(barSymbol, timeframe) < 1)
     {
      connectorPostCommandResultDetailed(commandIdentifier, false, 0, GetLastError(), "no history for this symbol and timeframe");
      return;
     }
   int digits = (int)MarketInfo(barSymbol, MODE_DIGITS);
   string barsJson = "[";
   int emitted = 0;
   bool truncated = false;
   for(int index = oldestIndex; index >= newestIndex; index--)
     {
      datetime barTime = iTime(barSymbol, timeframe, index);
      if(barTime < fromServer || barTime > toServer)
         continue;
      if(emitted >= maxBars)
        {
         truncated = true;
         break;
        }
      if(emitted > 0)
         barsJson += ",";
      barsJson += "[" + IntegerToString((int)barTime) +
                  "," + DoubleToString(iOpen(barSymbol, timeframe, index), digits) +
                  "," + DoubleToString(iHigh(barSymbol, timeframe, index), digits) +
                  "," + DoubleToString(iLow(barSymbol, timeframe, index), digits) +
                  "," + DoubleToString(iClose(barSymbol, timeframe, index), digits) +
                  "," + IntegerToString((int)iVolume(barSymbol, timeframe, index)) + "]";
      emitted++;
     }
   barsJson += "]";
   string extra =
      ",\"symbol\":\"" + connectorJsonEscape(barSymbol) + "\"" +
      ",\"timeframe\":\"" + timeframeName + "\"" +
      ",\"server_now_ts\":" + IntegerToString((int)TimeCurrent()) +
      ",\"gmt_now_ts\":" + IntegerToString((int)TimeGMT()) +
      ",\"server_offset_s\":" + IntegerToString(offsetSeconds) +
      ",\"truncated\":" + (truncated ? "true" : "false") +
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
   connectorPostCommandResultDetailed(commandIdentifier, g_commandMemoryAccepted[slot], (int)g_commandMemoryTicket[slot],
                                      (int)g_commandMemoryRetcode[slot], g_commandMemoryComment[slot],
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
   string loggedInAccount = IntegerToString((long)AccountNumber());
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

void connectorPostCommandResult(string commandIdentifier)
  {
   connectorPostCommandResultDetailed(commandIdentifier, true, 0, 0, "ack");
  }

string connectorBuildCanonicalPayloadJson(
   int sequenceNumber,
   int secretVersion,
   string platformValue,
   string innerPayloadJson
)
  {
   // Must match Python json.dumps(..., sort_keys=True): connector_version, payload, platform, secret_version, sequence.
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
   int i;
   int j;
   char secretBytes[];
   StringToCharArray(secretValue, secretBytes, 0, WHOLE_ARRAY, CP_UTF8);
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
   StringToCharArray(messageValue, messageBytes, 0, WHOLE_ARRAY, CP_UTF8);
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

// Symbols of the open trades and pending orders ("|A|B|").
string connectorTickAccountSymbols()
  {
   string list = "|";
   int count = 0;
   for(int index = OrdersTotal() - 1; index >= 0 && count < CONNECTOR_TICK_SLOTS; index--)
     {
      if(!OrderSelect(index, SELECT_BY_POS, MODE_TRADES))
         continue;
      string name = OrderSymbol();
      if(StringLen(name) > 0 && !connectorTickSymbolListed(list, name))
        {
         list += name + "|";
         count++;
        }
     }
   return(list);
  }

// The terminal's latest quote. MT4 has no per-tick last price and keeps the quote time in whole seconds.
bool connectorTickRead(string symbol, double &bid, double &ask, double &last, long &timeMsc)
  {
   bid = MarketInfo(symbol, MODE_BID);
   ask = MarketInfo(symbol, MODE_ASK);
   last = 0.0;
   timeMsc = (long)MarketInfo(symbol, MODE_TIME) * 1000;
   return(bid > 0.0 || ask > 0.0);
  }

// Trade-server time minus UTC, so the server can turn time_msc into UTC. MT4 has no server clock of its own:
// TimeCurrent() is the newest quote's time, which is old while the market is shut and then gives a wrong offset.
// The offset is therefore sent only when it is within a minute of a whole quarter hour (a fresh quote);
// otherwise the server treats the tick time as unknown.
string connectorTickServerOffsetJson()
  {
   long raw = (long)TimeCurrent() - (long)TimeGMT();
   long quarters = (long)MathRound((double)raw / 900.0);
   long residual = raw - quarters * 900;
   if(residual < 0)
      residual = -residual;
   if(residual > 60)
      return("");
   return(",\"server_offset_s\":" + IntegerToString(quarters * 900));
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
   bool connected = IsConnected();
   bool loggedIn = connected && AccountNumber() > 0;
   bool tradeAllowed = IsTradeAllowed();
   bool dllAllowed = IsDllsAllowed();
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
   int sequenceValue,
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
   char postData[];
   int postLen = StringToCharArray(canonicalBody, postData, 0, WHOLE_ARRAY, CP_UTF8);
   if(postLen > 0)
      postLen -= 1;
   ArrayResize(postData, postLen);

   string httpHeaders = "Content-Type: application/json\r\n";
   httpHeaders += wireHeaderPrefix() + "Connector-Id: " + ConnectorId + "\r\n";
   httpHeaders += wireHeaderPrefix() + "Secret-Version: " + IntegerToString(SecretVersion) + "\r\n";
   httpHeaders += wireHeaderPrefix() + "Scheme-Version: " + IntegerToString(SigningSchemeVersion) + "\r\n";
   httpHeaders += wireHeaderPrefix() + "Timestamp: " + IntegerToString(TimeGMT()) + "\r\n";
   if(SignEnvelopes)
     {
      string signatureHex = connectorHmacSha256Hex(ConnectorSecret, canonicalBody);
      httpHeaders += wireHeaderPrefix() + "Signature: " + signatureHex + "\r\n";
     }
   if(StringLen(RunnerToken) > 0)
      httpHeaders += wireHeaderPrefix() + "Runner-Token: " + RunnerToken + "\r\n";

   char responseData[];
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
      httpCode = WebRequest(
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
         g_lastTransportError = lastErrorCode;
         Print(
            "Connector WebRequest failed route=",
            routeSuffix,
            " err=",
            lastErrorCode
         );
         if(lastErrorCode == 4060)
            Print(
               "Connector err 4060: URL not allowed. Add ",
               g_webRequestAllowlistOrigin,
               " under Tools->Options->Expert Advisors (Allow WebRequest for listed URL), then restart MT4."
            );
         else if(lastErrorCode == 5200)
            Print(
               "Connector err 5200: TCP connect failed (allowlist is OK). Confirm Background is running at ",
               g_webRequestAllowlistOrigin,
               ". Test in cmd: curl ",
               g_webRequestAllowlistOrigin,
               "/docs — broker-branded MT4 builds may block external WebRequest entirely."
            );
         return(-1);
        }
     }
   responseText = CharArrayToString(responseData, 0, WHOLE_ARRAY, CP_UTF8);
   return(httpCode);
  }

bool connectorTryExtractSequenceRecovery(string responseText, int &expectedSequence)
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
   expectedSequence = (int)parsedSequence;
   return(true);
  }

bool connectorSequenceRecoveryParserSelfTest()
  {
   int parsedSequence = -1;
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

   int expectedSequence = -1;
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
