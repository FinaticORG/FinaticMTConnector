// MT4 history: legacy commands are withheld; scan-aware commands are answered.
// History scan identity v1 (Core mt_history_pagination SCAN_ECHO_FIELDS, Background
// mt_history_scan): the server stamps scan_id, scan_generation, page_seq and
// page_attempt on each sync_history payload and renews a page attempt after a
// "deferred" (closed reason enum) or "expired" result that echoes them, without
// advancing its cursor. The EA only echoes server-issued fields, never invents them.
// - Scan-aware command, UTC policy missing or out of scope: durable closed-enum
//   deferral result with the exact echo (server backs off, then marks the scan
//   stalled / history_incomplete). No events, no offsets, no cursor movement.
// - Scan-aware command past its TTL: "expired" with the echo (server renews).
// - Legacy command (no scan fields) or malformed/partial echo: durable original
//   obligation as before; a result without a valid echo cannot renew the scan.
// - Scan-aware command under a VERIFIED, in-scope policy: one history.batch page
//   from the per-scan frozen inventory (finaticMt4HistoryScanFreeze), durably
//   prepared before an "ok" result that carries the same echo. The page's
//   pagination block carries the echo (Core parse_pagination_from_history_payload
//   / classify_history_page); offsets and totals count frozen inventory SLOTS,
//   so order_page_rows is the slot count consumed, not the emitted row count.
//   Any unresolved required time withholds the whole page (utc_policy_unresolved);
//   a policy other than the one the scan was frozen under is
//   utc_policy_scope_mismatch; an inventory that cannot be frozen is
//   journal_unavailable. Unreachable in production while the real policy
//   allowlist is EMPTY.
#ifndef FINATIC_DEFERRED_HISTORY_MQH
#define FINATIC_DEFERRED_HISTORY_MQH
#define FINATIC_HISTORY_OBLIGATION_LIMIT 5000
string g_historyObligationIds[];
string g_historyObligationCommands[];
int g_historyFrozenVerified[];
uint g_historyLastAttempt = 0;
uint g_historyRetryMs = 1000;
bool g_historyAttempted = false;
int g_historyObligationCount = 0;
bool g_historyInitialized = false;
bool g_historyHoldLogged = false;
int g_historyFreezeCursor = 0;
#define FINATIC_HISTORY_FREEZE_MAX_ROWS 100000
#define FINATIC_HISTORY_FREEZE_MAX_CHARS 8000000
string g_historyServer = "";
long g_historyAccount = 0;
string g_historyConnector = "";

bool finaticMt4HistoryScopeValid()
  {
   return(g_historyInitialized && AccountServer() == g_historyServer &&
          AccountNumber() == g_historyAccount && FinaticConnectorId == g_historyConnector);
  }

bool finaticMt4HistoryRemember(string id, string command)
  {
   if(g_historyObligationCount >= FINATIC_HISTORY_OBLIGATION_LIMIT ||
      ArrayResize(g_historyObligationIds, g_historyObligationCount + 1) != g_historyObligationCount + 1 ||
      ArrayResize(g_historyObligationCommands, g_historyObligationCount + 1) != g_historyObligationCount + 1 ||
      ArrayResize(g_historyFrozenVerified, g_historyObligationCount + 1) != g_historyObligationCount + 1)
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   g_historyObligationIds[g_historyObligationCount] = id;
   g_historyObligationCommands[g_historyObligationCount] = command;
   g_historyFrozenVerified[g_historyObligationCount] = 0;
   g_historyObligationCount++;
   return(true);
  }

// Called after scoped shared journal initialization and single-writer ownership.
bool finaticMt4HistoryInit()
  {
   if(g_historyInitialized)
      return(finaticMt4HistoryScopeValid() && !g_journalAppendBlocked);
   g_historyServer = AccountServer();
   g_historyAccount = AccountNumber();
   g_historyConnector = FinaticConnectorId;
   if(g_journalAppendBlocked || !finaticJournalTailComplete(finaticFileName("history-deferred")))
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   string lines[];
   int count = finaticReadLines(finaticFileName("history-deferred"), lines);
   if(count < 0 || g_journalAppendBlocked)
      return(false);
   for(int i = 0; i < count; i++)
     {
      // One opaque escaped command per record; IDs are parsed from the original
      // object instead of delimiter-splitting untrusted command IDs.
      string body = "";
      if(!finaticCheckedBody(lines[i], body) || StringSubstr(body, 0, 3) != "H1|")
        {
         g_journalAppendBlocked = true;
         return(false);
        }
      string command = finaticUnescapeLine(StringSubstr(body, 3));
      string id = finaticExtractJsonStringField(command, "command_id");
      if(id == "") id = finaticExtractJsonStringField(command, "id");
      string kind = finaticExtractJsonStringField(command, "kind");
      if(kind == "") kind = finaticExtractJsonStringField(command, "op");
      if(id == "" || kind != "sync_history")
        {
         g_journalAppendBlocked = true;
         return(false);
        }
      for(int previous = 0; previous < g_historyObligationCount; previous++)
         if(g_historyObligationIds[previous] == id)
           {
            g_journalAppendBlocked = true;
            return(false);
           }
      if(!finaticMt4HistoryRemember(id, command))
         return(false);
     }
   g_historyInitialized = true;
   return(true);
  }

// Server-issued opaque token (uuid4 today); anything else is not echoed.
bool finaticMt4HistoryScanToken(string value)
  {
   int length = StringLen(value);
   if(length < 1 || length > 64)
      return(false);
   for(int position = 0; position < length; position++)
     {
      int character = StringGetCharacter(value, position);
      if(!((character >= '0' && character <= '9') || (character >= 'a' && character <= 'z') ||
           (character >= 'A' && character <= 'Z') || character == '-' || character == '_'))
         return(false);
     }
   return(true);
  }

// Same result codes as finaticMt4HistoryScanEcho; also returns the scan identity.
int finaticMt4HistoryScanIdentity(string commandObject, string &echo, string &scanId, long &generation)
  {
   echo = "";
   scanId = "";
   generation = 0;
   string payload = finaticExtractJsonObjectField(commandObject, "payload");
   if(payload == "")
      payload = finaticExtractJsonObjectField(commandObject, "args");
   if(payload == "")
      return(0);
   if(StringFind(payload, "\"scan_id\"", 0) < 0 && StringFind(payload, "\"scan_generation\"", 0) < 0 &&
      StringFind(payload, "\"page_seq\"", 0) < 0 && StringFind(payload, "\"page_attempt\"", 0) < 0)
      return(0);
   scanId = finaticExtractJsonStringField(payload, "scan_id");
   long pageSeq = 0;
   long pageAttempt = 0;
   if(!finaticMt4HistoryScanToken(scanId) ||
      !finaticExtractJsonNonnegativeIntegerField(payload, "scan_generation", FINATIC_MAX_JSON_INT, generation) ||
      !finaticExtractJsonNonnegativeIntegerField(payload, "page_seq", FINATIC_MAX_JSON_INT, pageSeq) ||
      !finaticExtractJsonNonnegativeIntegerField(payload, "page_attempt", FINATIC_MAX_JSON_INT, pageAttempt))
      return(-1);
   echo = "\"scan_id\":\"" + scanId + "\",\"scan_generation\":" + IntegerToString(generation) +
          ",\"page_seq\":" + IntegerToString(pageSeq) + ",\"page_attempt\":" + IntegerToString(pageAttempt);
   return(1);
  }

// 1: complete echo in echo; 0: no scan fields (legacy); -1: partial or malformed.
int finaticMt4HistoryScanEcho(string commandObject, string &echo)
  {
   string scanId = "";
   long generation = 0;
   return(finaticMt4HistoryScanIdentity(commandObject, echo, scanId, generation));
  }

string finaticMt4HistoryScanResult(string commandId, string status, string reasonCode, string echo)
  {
   string result = "{\"command_id\":\"" + finaticJsonEscape(commandId) +
                   "\",\"op\":\"sync_history\",\"accepted\":" + (status == "ok" ? "true" : "false") +
                   ",\"executed\":" + (status == "ok" ? "true" : "false") + ",\"status\":\"" + status + "\"";
   if(reasonCode != "")
      result += ",\"reason_code\":\"" + reasonCode + "\"";
   return(result + "," + echo + ",\"retcode\":0}");
  }

// Converted UTC minimum over a whole inventory (close time, else open time).
// Every candidate must resolve (a slot with neither time withholds the whole
// object); an empty inventory leaves the zero sentinel. Never a wall minimum.
bool finaticMt4HistoryEarliestUtc(datetime &openWall[], datetime &closeWall[], long &earliestMs)
  {
   earliestMs = 0;
   if(ArraySize(openWall) != ArraySize(closeWall))
      return(false);
   for(int i = 0; i < ArraySize(openWall); i++)
     {
      datetime candidate = closeWall[i] > 0 ? closeWall[i] : openWall[i];
      long candidateMs = 0;
      if(!finaticMt4UtcMilliseconds(candidate, false, candidateMs))
         return(false);
      if(earliestMs == 0 || candidateMs < earliestMs)
         earliestMs = candidateMs;
     }
   return(true);
  }

//--- per-scan frozen inventory ------------------------------------------------
// One immutable inventory per (scope, scan_id, scan_generation), frozen at the
// first verified page of that scan and reused by every later page, retry and
// restart. Rows are ordered by ticket (unique; a duplicate refuses the freeze),
// so terminal history-tab order or period changes cannot move a row between
// pages. Raw broker wall times are kept; conversion happens per page with the
// policy whose version/digest the scan was frozen under.
#define FINATIC_HISTORY_SCAN_KEEP 8
string g_scanKey = "";
string g_scanPolicyVersion = "";
string g_scanPolicyDigest = "";
long g_scanCutoffWall = 0;
int g_scanTotal = 0;
bool g_scanInitial = false;
long g_scanFromWall = 0;
long g_scanMaxRows = 0;
long g_scanTicket[];
datetime g_scanOpen[];
datetime g_scanClose[];
string g_scanRow[];

string finaticMt4HistoryScanKey(string scanId, long generation)
  {
   return(finaticStateDigest("HS1|" + g_historyServer + "|" + IntegerToString(g_historyAccount) + "|" +
                             g_historyConnector + "|" + scanId + "|" + IntegerToString(generation)));
  }

bool finaticMt4HistoryScanReserve(int count)
  {
   return(ArrayResize(g_scanTicket, count) == count && ArrayResize(g_scanOpen, count) == count &&
          ArrayResize(g_scanClose, count) == count && ArrayResize(g_scanRow, count) == count);
  }

// Canonical decimal only (round-trips exactly).
bool finaticMt4HistoryLong(string text, long &value)
  {
   value = StringToInteger(text);
   return(StringLen(text) > 0 && IntegerToString(value) == text);
  }

// Bottom-up merge sort of slot indexes by ticket; false on duplicate tickets.
bool finaticMt4HistorySortByTicket(long &tickets[], int &order[], int count)
  {
   int scratch[];
   if(ArrayResize(order, count) != count || ArrayResize(scratch, count) != count)
      return(false);
   for(int i = 0; i < count; i++)
      order[i] = i;
   for(int width = 1; width < count; width *= 2)
     {
      for(int left = 0; left < count; left += 2 * width)
        {
         int middle = left + width < count ? left + width : count;
         int right = left + 2 * width < count ? left + 2 * width : count;
         int a = left;
         int b = middle;
         int out = left;
         while(a < middle && b < right)
           {
            if(tickets[order[b]] < tickets[order[a]])
              {
               scratch[out] = order[b];
               b++;
              }
            else
              {
               scratch[out] = order[a];
               a++;
              }
            out++;
           }
         while(a < middle)
           {
            scratch[out] = order[a];
            a++;
            out++;
           }
         while(b < right)
           {
            scratch[out] = order[b];
            b++;
            out++;
           }
        }
      for(int k = 0; k < count; k++)
         order[k] = scratch[k];
     }
   for(int c = 1; c < count; c++)
      if(tickets[order[c - 1]] >= tickets[order[c]])
         return(false);
   return(true);
  }

// Keep the most recent scan inventories; older files are removed best-effort.
void finaticMt4HistoryScanRetain(string key)
  {
   string indexName = finaticFileName("history-scan-index");
   string lines[];
   int count = finaticReadLines(indexName, lines);
   if(count < 0)
      return;
   string keep[];
   if(ArrayResize(keep, count + 1) != count + 1)
      return;
   int kept = 0;
   for(int i = 0; i < count; i++)
     {
      string body = "";
      if(!finaticCheckedBody(lines[i], body) || StringLen(body) != 64 || body == key)
         continue;
      keep[kept] = body;
      kept++;
     }
   keep[kept] = key;
   kept++;
   int drop = kept > FINATIC_HISTORY_SCAN_KEEP ? kept - FINATIC_HISTORY_SCAN_KEEP : 0;
   string output[];
   if(ArrayResize(output, kept - drop) != kept - drop)
      return;
   for(int j = drop; j < kept; j++)
      output[j - drop] = finaticCheckedFrame(keep[j]);
   if(!finaticRewriteLines(indexName, output, kept - drop))
      return;
   for(int k = 0; k < drop; k++)
      FileDelete(finaticFileName("history-scan-" + keep[k]), FINATIC_STORAGE_FLAGS);
  }

// 1: inventory cached; 0: this scan has no inventory yet; -1: unreadable (latched).
int finaticMt4HistoryScanLoad(string key)
  {
   if(key != "" && g_scanKey == key)
      return(1);
   g_scanKey = "";
   string fileName = finaticFileName("history-scan-" + key);
   if(!FileIsExist(fileName, FINATIC_STORAGE_FLAGS))
      return(0);
   string lines[];
   string header[];
   string body = "";
   long cutoff = 0;
   long total = 0;
   long fromWall = 0;
   long maxRows = 0;
   int count = finaticReadLines(fileName, lines);
   if(count < 1 || g_journalAppendBlocked || !finaticJournalTailComplete(fileName) ||
      !finaticCheckedBody(lines[0], body) || finaticSplitFields(body, 9, header) != 9 ||
      header[0] != "HS2" || header[1] != key || !finaticMt4HistoryLong(header[2], cutoff) ||
      !finaticMt4HistoryLong(header[3], total) || cutoff <= 0 || total != count - 1 ||
      (header[6] != "true" && header[6] != "false") ||
      !finaticMt4HistoryLong(header[7], fromWall) || fromWall < 0 ||
      !finaticMt4HistoryLong(header[8], maxRows) || maxRows < 1 || maxRows > 3000 ||
      !finaticMt4HistoryScanReserve(count - 1))
     {
      g_journalAppendBlocked = true;
      return(-1);
     }
   for(int i = 0; i < count - 1; i++)
     {
      string fields[];
      long ticket = 0;
      long openWall = 0;
      long closeWall = 0;
      if(!finaticCheckedBody(lines[i + 1], body) || finaticSplitFields(body, 5, fields) != 5 ||
         fields[0] != "HR" || !finaticMt4HistoryLong(fields[1], ticket) ||
         !finaticMt4HistoryLong(fields[2], openWall) || !finaticMt4HistoryLong(fields[3], closeWall) ||
         ticket <= 0 || openWall < 0 || closeWall < 0 || (i > 0 && ticket <= g_scanTicket[i - 1]))
        {
         g_journalAppendBlocked = true;
         return(-1);
        }
      g_scanTicket[i] = ticket;
      g_scanOpen[i] = (datetime)openWall;
      g_scanClose[i] = (datetime)closeWall;
      g_scanRow[i] = finaticUnescapeLine(fields[4]);
     }
   g_scanCutoffWall = cutoff;
   g_scanInitial = header[6] == "true";
   g_scanFromWall = fromWall;
   g_scanMaxRows = maxRows;
   g_scanTotal = count - 1;
   g_scanPolicyVersion = finaticUnescapeLine(header[4]);
   g_scanPolicyDigest = finaticUnescapeLine(header[5]);
   g_scanKey = key;
   return(1);
  }

// Time-free contents of the selected raw history slot. Re-observe these exact
// bytes before publishing the inventory: equal totals alone cannot detect a
// terminal reordering/replacement while the first observation was in progress.
string finaticMt4HistorySelectedRow()
  {
   int orderType = OrderType();
   string symbol = OrderSymbol();
   if(!finaticIsTradeHistoryOrderType(orderType) || StringLen(symbol) < 1)
      return("-");
   return("R{\"order_id\":\"" + IntegerToString(OrderTicket()) +
          "\",\"symbol\":\"" + finaticJsonEscape(symbol) +
          "\",\"side\":\"" + finaticMt4OrderSide(orderType) +
          "\",\"status\":\"filled\",\"order_type\":\"" + finaticMt4OrderTypeName(orderType) +
          "\",\"volume\":" + DoubleToString(OrderLots(), 4) +
          ",\"close_price\":" + DoubleToString(OrderClosePrice(), 5) +
          ",\"profit\":" + DoubleToString(OrderProfit(), 2) +
          ",\"comment\":\"" + finaticJsonEscape(OrderComment()) + "\"");
  }

// Freeze the complete history inventory (all types, zero times kept) for one
// scan. False: nothing frozen (g_journalAppendBlocked set on storage failure).
bool finaticMt4HistoryScanFreeze(string key, string payload)
  {
   g_scanKey = "";
   int count = OrdersHistoryTotal();
   long cutoff = (long)TimeCurrent(); // broker-wall lookback anchor ONLY
   if(key == "" || count < 0 || count > FINATIC_HISTORY_FREEZE_MAX_ROWS || cutoff <= 0)
      return(false);
   string initialText = finaticDirectValueText(payload, "initial");
   long maxRows = 0;
   long lookbackDays = 3;
   if((initialText != "true" && initialText != "false") ||
      !finaticExtractJsonNonnegativeIntegerField(payload, "max_rows", FINATIC_MAX_JSON_INT, maxRows) || maxRows < 1)
      return(false);
   if(maxRows > 3000)
      maxRows = 3000;
   string lookbackText = finaticDirectValueText(payload, "lookback_days");
   if(lookbackText != "" && lookbackText != "null" &&
      !finaticExtractJsonNonnegativeIntegerField(payload, "lookback_days", FINATIC_MAX_JSON_INT, lookbackDays))
      return(false);
   if(lookbackDays < 1)
      lookbackDays = 1;
   if(lookbackDays > 365)
      lookbackDays = 365;
   // Preserve MT4's server-local lookback comparison, NOT a UTC comparison
   // across a DST transition. The incoming UTC from_timestamp_ms was never the
   // MT4 local filter; report the converted frozen local cutoff as before.
   long fromWall = initialText == "true" ? 0 : cutoff - lookbackDays * 86400;
   if(fromWall < 0)
      return(false);
   long tickets[];
   datetime wallOpen[];
   datetime wallClose[];
   string rows[];
   int order[];
   if(ArrayResize(tickets, count) != count || ArrayResize(wallOpen, count) != count ||
      ArrayResize(wallClose, count) != count || ArrayResize(rows, count) != count)
      return(false);
   long chars = 0;
   for(int i = 0; i < count; i++)
     {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_HISTORY))
         return(false);
      tickets[i] = OrderTicket();
      wallOpen[i] = OrderOpenTime();
      wallClose[i] = OrderCloseTime();
      rows[i] = finaticMt4HistorySelectedRow();
      chars += StringLen(rows[i]);
      if(tickets[i] <= 0 || wallOpen[i] < 0 || wallClose[i] < 0 || chars > FINATIC_HISTORY_FREEZE_MAX_CHARS)
         return(false);
     }
   for(int verifySlot = 0; verifySlot < count; verifySlot++)
     {
      if(!OrderSelect(verifySlot, SELECT_BY_POS, MODE_HISTORY) ||
         OrderTicket() != tickets[verifySlot] || OrderOpenTime() != wallOpen[verifySlot] ||
         OrderCloseTime() != wallClose[verifySlot] || finaticMt4HistorySelectedRow() != rows[verifySlot])
         return(false);
     }
   if(OrdersHistoryTotal() != count || !finaticMt4HistoryScopeValid() || !finaticMt4PolicyScopeValid() ||
      !finaticMt4HistorySortByTicket(tickets, order, count))
      return(false);
   string output[];
   if(ArrayResize(output, count + 1) != count + 1 || !finaticMt4HistoryScanReserve(count))
      return(false);
   output[0] = finaticCheckedFrame("HS2|" + key + "|" + IntegerToString(cutoff) + "|" + IntegerToString(count) +
                                   "|" + finaticEscapeLine(g_policyVersion) + "|" + finaticEscapeLine(g_policyDigest) +
                                   "|" + initialText + "|" + IntegerToString(fromWall) + "|" + IntegerToString(maxRows));
   for(int slot = 0; slot < count; slot++)
     {
      int source = order[slot];
      g_scanTicket[slot] = tickets[source];
      g_scanOpen[slot] = wallOpen[source];
      g_scanClose[slot] = wallClose[source];
      g_scanRow[slot] = rows[source];
      output[slot + 1] = finaticCheckedFrame("HR|" + IntegerToString(tickets[source]) + "|" +
                                             IntegerToString((long)wallOpen[source]) + "|" +
                                             IntegerToString((long)wallClose[source]) + "|" +
                                             finaticEscapeLine(rows[source]));
     }
   if(!finaticRewriteLines(finaticFileName("history-scan-" + key), output, count + 1))
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   g_scanCutoffWall = cutoff;
   g_scanInitial = initialText == "true";
   g_scanFromWall = fromWall;
   g_scanMaxRows = maxRows;
   g_scanTotal = count;
   g_scanPolicyVersion = g_policyVersion;
   g_scanPolicyDigest = g_policyDigest;
   g_scanKey = key;
   finaticMt4HistoryScanRetain(key);
   return(!g_journalAppendBlocked);
  }

// Zero is the "not specified" sentinel and is never converted (emitted as "").
bool finaticMt4HistoryRowTime(datetime wall, string &iso, long &milliseconds)
  {
   iso = "";
   milliseconds = 0;
   if(wall == 0)
      return(true);
   if(!finaticMt4UtcMilliseconds(wall, false, milliseconds))
      return(false);
   iso = finaticUtcIso(wall);
   return(StringLen(iso) > 0);
  }

// 1 present and valid; 0 absent; -1 present but not a nonnegative integer.
int finaticMt4HistoryOptionalInt(string payload, string field, long &value)
  {
   value = 0;
   string text = finaticDirectValueText(payload, field);
   if(text == "" || text == "null")
      return(0);
   return(finaticExtractJsonNonnegativeIntegerField(payload, field, FINATIC_MAX_JSON_INT, value) ? 1 : -1);
  }

// Builds one history.batch record from the cached frozen inventory.
// 1: built; 0: a required time is unresolved (whole page withheld);
// -1: the command does not describe a page of this frozen inventory.
int finaticMt4HistoryScanPage(string payload, string echo, string &record)
  {
   record = "";
   string initialText = finaticDirectValueText(payload, "initial");
   if(initialText != "true" && initialText != "false")
      return(-1);
   bool initial = initialText == "true";
   string phase = finaticExtractJsonStringField(payload, "history_phase");
   if(phase == "" && finaticDirectValueText(payload, "history_phase") == "" && !initial)
      phase = "orders"; // incremental commands carry no cursor
   if(phase != "deals" && phase != "orders")
      return(-1);
   long maxRows = 0;
   long dealOffset = 0;
   long dealTotal = 0;
   long orderOffset = 0;
   long orderTotal = 0;
   long fromMs = 0;
   long lookbackDays = 0;
   if(!finaticExtractJsonNonnegativeIntegerField(payload, "max_rows", FINATIC_MAX_JSON_INT, maxRows) || maxRows < 1 ||
      finaticMt4HistoryOptionalInt(payload, "deal_offset", dealOffset) < 0 ||
      finaticMt4HistoryOptionalInt(payload, "deal_total", dealTotal) < 0 ||
      finaticMt4HistoryOptionalInt(payload, "order_offset", orderOffset) < 0 ||
      finaticMt4HistoryOptionalInt(payload, "order_total", orderTotal) < 0 ||
      finaticMt4HistoryOptionalInt(payload, "lookback_days", lookbackDays) < 0)
      return(-1);
   int fromState = finaticMt4HistoryOptionalInt(payload, "from_timestamp_ms", fromMs);
   // MT4 has no deals; a server cursor from another inventory is not this scan.
   // A new scan resumes the server cursor saved by an earlier scan, so a page-0
   // order_total may describe an earlier inventory. Offsets index THIS scan's
   // ticket-ordered frozen slots and the page reports this inventory's total;
   // an offset past the end cannot be served without skipping rows.
   if(fromState < 0 || dealTotal != 0 || orderOffset > g_scanTotal)
      return(-1);
   if(maxRows > 3000)
      maxRows = 3000;
   // Page/window membership is immutable for this scan. A changed command
   // cannot silently repartition the frozen page or change its filter window.
   if(initial != g_scanInitial || maxRows != g_scanMaxRows)
      return(-1);
   if(!finaticMt4UtcMilliseconds((datetime)g_scanFromWall, true, fromMs))
      return(0);
   long earliestMs = 0;
   if(!finaticMt4HistoryEarliestUtc(g_scanOpen, g_scanClose, earliestMs))
      return(0);
   int first = (int)orderOffset;
   int end = first;
   if(phase == "orders")
     {
      int rowsAllowed = (int)maxRows;
      if(initial)
         end = first + rowsAllowed < g_scanTotal ? first + rowsAllowed : g_scanTotal;
      else
        {
         first = g_scanTotal - rowsAllowed > 0 ? g_scanTotal - rowsAllowed : 0;
         end = g_scanTotal;
        }
     }
   string login = IntegerToString(g_historyAccount);
   string rows = "";
   int emitted = 0;
   for(int slot = first; slot < end; slot++)
     {
      if(StringSubstr(g_scanRow[slot], 0, 1) != "R")
         continue;
      string openIso = "";
      string closeIso = "";
      long openMs = 0;
      long closeMs = 0;
      if(!finaticMt4HistoryRowTime(g_scanOpen[slot], openIso, openMs) ||
         !finaticMt4HistoryRowTime(g_scanClose[slot], closeIso, closeMs))
         return(0);
      if(g_scanClose[slot] < g_scanFromWall && g_scanOpen[slot] < g_scanFromWall)
         continue;
      if(emitted > 0)
         rows += ",";
      rows += StringSubstr(g_scanRow[slot], 1) + ",\"open_time\":\"" + openIso +
              "\",\"close_time\":\"" + closeIso + "\",\"login\":\"" + login + "\"}";
      emitted++;
     }
   // Cursor fields count frozen SLOTS: the server advances order_offset by
   // order_page_rows, so filtered-out slots must still be consumed.
   int slots = end - first;
   bool hasMoreOrders = phase == "orders" && initial && end < g_scanTotal;
   string more = hasMoreOrders ? "true" : "false";
   string history =
      "{\"login\":\"" + login +
      "\",\"initial\":" + initialText +
      ",\"from_timestamp_ms\":" + IntegerToString(fromMs) +
      ",\"earliest_available_ms\":" + IntegerToString(earliestMs) +
      ",\"history_phase\":\"" + phase +
      "\",\"deal_offset\":" + IntegerToString(dealOffset) +
      ",\"deal_page_rows\":0,\"history_total_deals\":0,\"has_more_deals\":false" +
      ",\"order_offset\":" + IntegerToString(orderOffset) +
      ",\"order_page_rows\":" + IntegerToString(slots) +
      ",\"history_total_orders\":" + IntegerToString(g_scanTotal) +
      ",\"has_more_orders\":" + more +
      ",\"pagination\":{\"phase\":\"" + phase +
      "\",\"deal_offset\":" + IntegerToString(dealOffset) +
      ",\"deal_page_rows\":0,\"deal_total\":0,\"has_more_deals\":false" +
      ",\"order_offset\":" + IntegerToString(orderOffset) +
      ",\"order_page_rows\":" + IntegerToString(slots) +
      ",\"order_total\":" + IntegerToString(g_scanTotal) +
      ",\"has_more_orders\":" + more + "," + echo + "}" +
      ",\"deals\":[],\"orders\":[" + rows + "]}";
   record = "{\"event_type\":\"history.batch\",\"payload\":{\"history\":" + history + "}}";
   return(1);
  }

// True when a scan-aware command was fully answered here (or already was), or
// when answering is impossible right now (latched storage, or a page that could
// not be enqueued: no result, so a redelivery retries). False leaves the
// caller's durable hold in charge (legacy or malformed echo only).
bool finaticMt4HistoryAnswerScan(string commandObject, string commandId)
  {
   string echo = "";
   string scanId = "";
   long generation = 0;
   if(finaticMt4HistoryScanIdentity(commandObject, echo, scanId, generation) != 1)
      return(false);
   int seenIndex = finaticSeenFind(commandId);
   if(seenIndex >= 0)
     {
      // Redelivery after restart or a lost ACK: re-report the stored answer only.
      if(g_seenState[seenIndex] == "S" || g_seenState[seenIndex] == "I")
         finaticResultAdd(commandId, g_seenResult[seenIndex]);
      return(true);
     }
   // A page prepared before a crash keeps its bytes and is answered "ok",
   // whatever the clock or the policy says now.
   string pageIdentity = "history-page:" + commandId;
   string pageKey = finaticStateDigest(pageIdentity);
   if(pageKey == "")
      return(true);
   int prepared = finaticDurableFind(pageKey);
   if(prepared >= 0)
     {
      if(finaticDurableFinish(prepared) &&
         !finaticRecordCommandResult(commandId, finaticMt4HistoryScanResult(commandId, "ok", "", echo)))
         g_journalAppendBlocked = true;
      return(true);
     }
   long expiresAtMs = 0;
   string status = "deferred";
   string reason = "";
   if(!finaticExtractJsonNonnegativeIntegerField(commandObject, "expires_at_ms", FINATIC_MAX_JSON_INT, expiresAtMs) ||
      expiresAtMs <= 0)
      status = "rejected";
   else if(finaticServerNowMs() >= expiresAtMs)
      status = "expired";
   else if(!g_policyReady)
      reason = "utc_policy_unresolved";
   else if(!finaticMt4PolicyScopeValid())
      reason = "utc_policy_scope_mismatch";
   else
     {
      string key = finaticMt4HistoryScanKey(scanId, generation);
      int loaded = key == "" ? -1 : finaticMt4HistoryScanLoad(key);
      if(loaded < 0)
         return(true);
      // Deferrals never advance page_seq, so a scan's inventory is frozen at
      // page 0. A later page without one (evicted or lost) is never re-frozen:
      // a different inventory would skip or repeat rows within the scan.
      long pageSeq = -1;
      string scanPayload = finaticExtractJsonObjectField(commandObject, "payload");
      if(scanPayload == "")
         scanPayload = finaticExtractJsonObjectField(commandObject, "args");
      if(!finaticExtractJsonNonnegativeIntegerField(scanPayload, "page_seq", FINATIC_MAX_JSON_INT, pageSeq))
         pageSeq = -1;
      if(loaded == 0 && (pageSeq != 0 || !finaticMt4HistoryScanFreeze(key, scanPayload)))
        {
         if(g_journalAppendBlocked)
            return(true);
         reason = "journal_unavailable";
        }
      else if(g_scanPolicyVersion != g_policyVersion || g_scanPolicyDigest != g_policyDigest)
         reason = "utc_policy_scope_mismatch"; // never mix policies within one scan
      else
        {
         string payload = finaticExtractJsonObjectField(commandObject, "payload");
         if(payload == "")
            payload = finaticExtractJsonObjectField(commandObject, "args");
         string record = "";
         int built = finaticMt4HistoryScanPage(payload, echo, record);
         if(built < 0)
            status = "rejected";
         else if(built == 0)
            reason = "utc_policy_unresolved";
         else
           {
            if(!finaticDurableEnqueue(pageIdentity, record, g_policyVersion, g_policyDigest))
               return(true);
            status = "ok";
           }
        }
     }
   // Seen S fences this command id forever; renewal arrives as a new command id.
   if(!finaticRecordCommandResult(commandId, finaticMt4HistoryScanResult(commandId, status, reason, echo)))
      g_journalAppendBlocked = true;
   return(true);
  }

// True means this is a history command, NOT that it completed. The shared core
// must invoke this before generic P/expiry handling, including after restart.
bool finaticMt4HandleHistoryCommand(string commandObject, string commandId)
  {
   string kind = finaticExtractJsonStringField(commandObject, "kind");
   if(kind == "") kind = finaticExtractJsonStringField(commandObject, "op");
   if(kind != "sync_history")
      return(false);
   if(g_journalAppendBlocked)
      return(true);
   string embeddedId = finaticExtractJsonStringField(commandObject, "command_id");
   if(embeddedId == "") embeddedId = finaticExtractJsonStringField(commandObject, "id");
   if(!finaticMt4HistoryScopeValid() || commandId == "" || embeddedId != commandId)
     {
      g_journalAppendBlocked = true;
      return(true);
     }
   for(int i = 0; i < g_historyObligationCount; i++)
      if(g_historyObligationIds[i] == commandId)
        {
         if(g_historyObligationCommands[i] != commandObject)
           {
            g_journalAppendBlocked = true;
            Print("{\"event\":\"history_deferred_blocked\",\"reason\":\"command_identity_conflict\"}");
           }
         return(true);
        }
   if(finaticMt4HistoryAnswerScan(commandObject, commandId))
      return(true);
   // Reserve memory before appending; publish the in-memory obligation only
   // after durable success. On any failure stop sync delivery; do not ACK.
   if(g_historyObligationCount >= FINATIC_HISTORY_OBLIGATION_LIMIT ||
      ArrayResize(g_historyObligationIds, g_historyObligationCount + 1) != g_historyObligationCount + 1 ||
      ArrayResize(g_historyObligationCommands, g_historyObligationCount + 1) != g_historyObligationCount + 1 ||
      ArrayResize(g_historyFrozenVerified, g_historyObligationCount + 1) != g_historyObligationCount + 1)
     {
      g_journalAppendBlocked = true;
      return(true);
     }
   if(!finaticAppendLine(finaticFileName("history-deferred"),
                         finaticCheckedFrame("H1|" + finaticEscapeLine(commandObject))))
     {
      g_journalAppendBlocked = true;
      return(true);
     }
   g_historyObligationIds[g_historyObligationCount] = commandId;
   g_historyObligationCommands[g_historyObligationCount] = commandObject;
   g_historyFrozenVerified[g_historyObligationCount] = 0;
   g_historyObligationCount++;
   return(true);
  }

// Freeze the complete broker inventory before any filtering or UTC conversion.
// This is a local per-command observation, NOT authority to associate another
// command with this scan. Retries/restarts never replace a published observation.
// A failed first read has no established membership: the obligation stays pending.
bool finaticMt4HistoryFreeze(int index, string &frozen)
  {
   frozen = "";
   if(g_journalAppendBlocked || !finaticMt4HistoryScopeValid() ||
      index < 0 || index >= g_historyObligationCount)
      return(false);
   string command = g_historyObligationCommands[index];
   string identity = finaticStateDigest(command);
   string fileName = finaticFileName("history-frozen-" + identity);
   if(FileIsExist(fileName, FINATIC_STORAGE_FLAGS))
     {
      string lines[];
      string body = "";
      int savedCount = finaticReadLines(fileName, lines);
      string prefix = "HF1|" + identity + "|";
      if(savedCount != 1 || g_journalAppendBlocked || !finaticJournalTailComplete(fileName) ||
         !finaticCheckedBody(lines[0], body) || StringSubstr(body, 0, StringLen(prefix)) != prefix)
        {
         g_journalAppendBlocked = true;
         return(false);
        }
      frozen = finaticUnescapeLine(StringSubstr(body, StringLen(prefix)));
      g_historyFrozenVerified[index] = 1;
      return(true);
     }
   // Retaining the command is not permission to execute after its TTL. Existing
   // observations above remain readable; new observations await explicit renewal.
   long expires = 0;
   if(!finaticExtractJsonNonnegativeIntegerField(command, "expires_at_ms", FINATIC_MAX_JSON_INT, expires) ||
      expires <= finaticServerNowMs())
      return(false);
   int count = OrdersHistoryTotal();
   if(count < 0 || count > FINATIC_HISTORY_FREEZE_MAX_ROWS)
      return(false);
   long brokerCutoff = (long)TimeCurrent(); // broker-local filter boundary ONLY
   if(brokerCutoff <= 0)
      return(false);
   string rows = "";
   for(int i = 0; i < count; i++)
     {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_HISTORY))
         return(false);
      if(i > 0) rows += ",";
      rows += "{\"slot\":" + IntegerToString(i) +
              ",\"ticket\":" + IntegerToString(OrderTicket()) +
              ",\"type\":" + IntegerToString(OrderType()) +
              ",\"symbol\":\"" + finaticJsonEscape(OrderSymbol()) +
              "\",\"lots\":" + DoubleToString(OrderLots(), 4) +
              ",\"close_price\":" + DoubleToString(OrderClosePrice(), 5) +
              ",\"profit\":" + DoubleToString(OrderProfit(), 2) +
              ",\"comment\":\"" + finaticJsonEscape(OrderComment()) +
              "\",\"open_wall\":" + IntegerToString((long)OrderOpenTime()) +
              ",\"close_wall\":" + IntegerToString((long)OrderCloseTime()) + "}";
      if(StringLen(rows) > FINATIC_HISTORY_FREEZE_MAX_CHARS)
         return(false);
     }
   if(OrdersHistoryTotal() != count || !finaticMt4HistoryScopeValid())
      return(false);
   // Retain unfiltered slots, zero metadata and raw wall times. Local lookback
   // filtering and UTC minima must be derived from this immutable inventory,
   // never by comparing UTC cutoffs against broker times or choosing a wall min.
   string observation = "{\"broker_cutoff_wall\":" + IntegerToString(brokerCutoff) +
                        ",\"total\":" + IntegerToString(count) + ",\"rows\":[" + rows + "]}";
   string output[];
   if(ArrayResize(output, 1) != 1)
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   output[0] = finaticCheckedFrame("HF1|" + identity + "|" + finaticEscapeLine(observation));
   if(!finaticRewriteLines(fileName, output, 1))
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   frozen = observation;
   g_historyFrozenVerified[index] = 1;
   return(true);
  }

// Isolated metadata serializer; does not authorize emission or associate scans.
// Call only with the entire frozen inventory, BEFORE filtering a page. Compare
// converted UTC values, never convert a broker-wall minimum as a shortcut.
bool finaticMt4HistoryMetadata(datetime fromWall, datetime &openWall[],
                               datetime &closeWall[], string &metadata)
  {
   metadata = "";
   if(!finaticMt4PolicyScopeValid() || ArraySize(openWall) != ArraySize(closeWall))
      return(false);
   long fromMs = 0;
   if(!finaticMt4UtcMilliseconds(fromWall, true, fromMs))
      return(false);
   long earliestMs = 0;
   if(!finaticMt4HistoryEarliestUtc(openWall, closeWall, earliestMs))
      return(false);
   metadata = "{\"from_timestamp_ms\":" + IntegerToString(fromMs) +
              ",\"earliest_available_ms\":" + IntegerToString(earliestMs) + "}";
   return(true);
  }

void finaticMt4HistoryTick()
  {
   if(g_journalAppendBlocked || g_historyObligationCount == 0)
      return;
   if(!finaticMt4HistoryScopeValid())
     {
      g_journalAppendBlocked = true;
      return;
     }
   uint now = GetTickCount();
   // Unsigned subtraction preserves cadence over GetTickCount wraparound.
   if(g_historyAttempted && (uint)(now - g_historyLastAttempt) < g_historyRetryMs)
      return;
   g_historyAttempted = true;
   g_historyLastAttempt = now;
   int selected = -1;
   for(int scanned = 0; scanned < g_historyObligationCount; scanned++)
     {
      int candidate = g_historyFreezeCursor;
      g_historyFreezeCursor = (g_historyFreezeCursor + 1) % g_historyObligationCount;
      if(g_historyFrozenVerified[candidate] == 0)
        {
         selected = candidate;
         break;
        }
     }
   if(selected < 0)
     {
      g_historyRetryMs = 60000;
      return; // Already frozen: no disk read, hash, parse or broker scan.
     }
   string frozen;
   bool ready = finaticMt4HistoryFreeze(selected, frozen);
   if(ready) g_historyRetryMs = 1000;
   else if(g_historyRetryMs < 30000) g_historyRetryMs *= 2;
   else g_historyRetryMs = 60000;
   if(!g_historyHoldLogged)
     {
      Print("{\"event\":\"history_deferred\",\"reason\":\"history_page_emission_not_implemented\"}");
      g_historyHoldLogged = true;
     }
   // No terminal result and no event: the durable original obligation survives
   // restart/TTL. Releasing it requires reviewed per-scan page emission,
   // verified policy, UTC minima and durable prepared enqueue.
  }
#endif
