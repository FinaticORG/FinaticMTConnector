// MT4 history is withheld; no history.batch page is ever emitted from here.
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
// - Scan-aware command under a VERIFIED policy: still the durable hold. Emitting
//   pages from a per-scan frozen inventory (raw slots vs filtered rows) is not
//   implemented; unreachable while the real policy allowlist is empty, and it
//   must land before any provider policy is allowlisted.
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

// 1: complete echo in echo; 0: no scan fields (legacy); -1: partial or malformed.
int finaticMt4HistoryScanEcho(string commandObject, string &echo)
  {
   echo = "";
   string payload = finaticExtractJsonObjectField(commandObject, "payload");
   if(payload == "")
      payload = finaticExtractJsonObjectField(commandObject, "args");
   if(payload == "")
      return(0);
   if(StringFind(payload, "\"scan_id\"", 0) < 0 && StringFind(payload, "\"scan_generation\"", 0) < 0 &&
      StringFind(payload, "\"page_seq\"", 0) < 0 && StringFind(payload, "\"page_attempt\"", 0) < 0)
      return(0);
   string scanId = finaticExtractJsonStringField(payload, "scan_id");
   long generation = 0;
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

string finaticMt4HistoryScanResult(string commandId, string status, string reasonCode, string echo)
  {
   string result = "{\"command_id\":\"" + finaticJsonEscape(commandId) +
                   "\",\"op\":\"sync_history\",\"accepted\":false,\"executed\":false,\"status\":\"" + status + "\"";
   if(reasonCode != "")
      result += ",\"reason_code\":\"" + reasonCode + "\"";
   return(result + "," + echo + ",\"retcode\":0}");
  }

// True when a scan-aware command was fully answered here (or already was). False
// leaves the caller's durable hold in charge. Never executes or emits a page.
bool finaticMt4HistoryAnswerScan(string commandObject, string commandId)
  {
   string echo = "";
   if(finaticMt4HistoryScanEcho(commandObject, echo) != 1)
      return(false);
   int seenIndex = finaticSeenFind(commandId);
   if(seenIndex >= 0)
     {
      // Redelivery after restart or a lost ACK: re-report the stored answer only.
      if(g_seenState[seenIndex] == "S" || g_seenState[seenIndex] == "I")
         finaticResultAdd(commandId, g_seenResult[seenIndex]);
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
      return(false); // verified policy: page emission not implemented, keep the hold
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
   for(int i = 0; i < ArraySize(openWall); i++)
     {
      datetime candidate = closeWall[i] > 0 ? closeWall[i] : openWall[i];
      long candidateMs = 0;
      if(!finaticMt4UtcMilliseconds(candidate, false, candidateMs))
         return(false);
      if(earliestMs == 0 || candidateMs < earliestMs)
         earliestMs = candidateMs;
     }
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
