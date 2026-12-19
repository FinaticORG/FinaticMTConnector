// FinaticSyncCore.mqh - protocol-v1 sync loop shared by the MT4 and MT5 sync EAs.
//
// One file for both platforms: ea_reference/shared/. Each EA includes it by the relative
// path "..\shared\FinaticSyncCore.mqh", so a terminal build needs the shared/ directory as
// a sibling of mt4/ or mt5/ (see docs/protocol/sync-v1.md, "Source layout"). Platform
// specifics live in the including EA, which must define before the include:
//   FINATIC_BYTE                 uchar (MT5) / char (MT4)
//   FINATIC_PLATFORM             "mt5" / "mt4"
//   FINATIC_CONNECTOR_VERSION    semver string
// and these inputs: FinaticConnectorId, FinaticConnectorSecret, FinaticRunnerToken (empty
// unless the Finatic provisioner set it on a Finatic-hosted terminal)
// and provide these functions:
//   finaticStringToBytes / finaticBytesToString / finaticTerminalBuild
//   finaticWebRequestFailureHint(int err)
//   finaticBuildSnapshotInnerPayload()
//   finaticExecuteSyncHistoryCommand / ...PlaceOrder... / ...CancelOrder... / ...ModifyOrder...
// plus the JSON helpers (finaticFindDirectJsonFieldValue, finaticSkipJsonValue, ...).
//
// Wire protocol: see docs/protocol/sync-v1.md. NOT compiled or run in the authoring
// environment (no MetaEditor); see the PR description for what is unverified.

#ifndef FINATIC_SYNC_CORE_MQH
#define FINATIC_SYNC_CORE_MQH

#ifndef FINATIC_STORAGE_FLAGS
#define FINATIC_STORAGE_FLAGS 0
#endif

#define FINATIC_PROTO 1
#define FINATIC_TIMER_MS 100
#define FINATIC_MAX_OUTBOX_EVENTS 5000
#define FINATIC_MAX_OUTBOX_BYTES 8000000
#define FINATIC_MAX_BATCH_EVENTS 50
#define FINATIC_MAX_BATCH_BYTES 200000
#define FINATIC_MAX_BATCH_RESULTS 25
#define FINATIC_MAX_SEEN 500
#define FINATIC_DEFAULT_HOLD_MS 1000
#define FINATIC_MIN_NEXT_MS 0
#define FINATIC_MAX_NEXT_MS 30000
#define FINATIC_MAX_BACKOFF_MS 30000
#define FINATIC_MAX_JSON_INT 9007199254740990

//--- state ------------------------------------------------------------------
string g_filePrefix = "";
string g_syncUrl = "";
string g_epoch = "";
long   g_nextSeq = 1;
long   g_ackedSeq = 0;
long   g_obSeq[];
string g_obRec[];
int    g_obCount = 0;
long   g_obBytes = 0;
long   g_obDropped = 0;
string g_resId[];
string g_resJson[];
int    g_resCount = 0;
string g_seenId[];
string g_seenState[];
string g_seenResult[];
int    g_seenCount = 0;
int    g_seenFileLines = 0;
bool   g_snapshotPending = true;
uint   g_snapshotNextTick = 0;
long   g_serverOffsetMs = 0;
int    g_holdMs = FINATIC_DEFAULT_HOLD_MS;
int    g_nextMs = 250;
uint   g_nextDueTick = 0;
int    g_failCount = 0;
int    g_notFoundCount = 0;
bool   g_syncBusy = false;
bool   g_urlHintPrinted = false;
// Fail-stop after uncertain append; preserve recovery evidence.
bool   g_journalAppendBlocked = false;
// Single runner: true while the server answers runner:"standby" (Finatic runs this account in
// the cloud). Standby: no commands executed, no events or snapshots sent, slow polling; the EA
// resumes by itself when the server answers runner:"active".
bool   g_runnerStandby = false;

//--- small string helpers ---------------------------------------------------
string finaticEscapeLine(string value)
  {
   string out = value;
   StringReplace(out, "%", "%25");
   StringReplace(out, "|", "%7C");
   StringReplace(out, "\r", "%0D");
   StringReplace(out, "\n", "%0A");
   return(out);
  }

string finaticUnescapeLine(string value)
  {
   string out = value;
   StringReplace(out, "%0A", "\n");
   StringReplace(out, "%0D", "\r");
   StringReplace(out, "%7C", "|");
   StringReplace(out, "%25", "%");
   return(out);
  }

// Journal lines end with "|#" so a line truncated by a crash is detected and ignored.
bool finaticLineComplete(string line)
  {
   int length = StringLen(line);
   if(length < 4)
      return(false);
   return(StringGetCharacter(line, length - 2) == '|' && StringGetCharacter(line, length - 1) == '#');
  }

string finaticLineBody(string line)
  {
   return(StringSubstr(line, 0, StringLen(line) - 2));
  }

// Splits "T|a|b|c" into the first `parts-1` pipe-delimited fields; the last field
// takes the remainder (it may itself contain pipes).
int finaticSplitFields(string body, int parts, string &fields[])
  {
   ArrayResize(fields, parts);
   int cursor = 0;
   for(int index = 0; index < parts - 1; index++)
     {
      int pipePosition = StringFind(body, "|", cursor);
      if(pipePosition < 0)
         return(index);
      fields[index] = StringSubstr(body, cursor, pipePosition - cursor);
      cursor = pipePosition + 1;
     }
   fields[parts - 1] = StringSubstr(body, cursor);
   return(parts);
  }

string finaticFileName(string kind)
  {
   return(g_filePrefix + "." + kind);
  }

//--- file journal primitives ------------------------------------------------
int finaticReadLines(string fileName, string &lines[])
  {
   ArrayResize(lines, 0);
   if(!FileIsExist(fileName, FINATIC_STORAGE_FLAGS))
      return(0);
   int handle = FileOpen(fileName, FINATIC_STORAGE_FLAGS | FILE_READ | FILE_TXT | FILE_UNICODE | FILE_SHARE_READ | FILE_SHARE_WRITE);
   if(handle == INVALID_HANDLE)
     {
      g_journalAppendBlocked = true;
      return(-1);
     }
   int count = 0;
   while(!FileIsEnding(handle))
     {
      ResetLastError();
      string line = FileReadString(handle);
      if(GetLastError() != 0)
        {
         FileClose(handle);
         g_journalAppendBlocked = true;
         return(-1);
        }
      if(StringLen(line) < 1)
         continue;
      if(ArrayResize(lines, count + 1) != count + 1)
        {
         FileClose(handle);
         g_journalAppendBlocked = true;
         return(-1);
        }
      lines[count] = line;
      count++;
     }
   FileClose(handle);
   return(count);
  }

// Binary mode honors the four-character read length; TXT does not.
bool finaticJournalTailComplete(string fileName)
  {
   if(!FileIsExist(fileName, FINATIC_STORAGE_FLAGS))
      return(true);
   int handle = FileOpen(fileName, FINATIC_STORAGE_FLAGS | FILE_READ | FILE_BIN | FILE_UNICODE | FILE_SHARE_READ);
   if(handle == INVALID_HANDLE)
      return(false);
   ResetLastError();
   ulong size = FileSize(handle);
   bool sizeKnown = (GetLastError() == 0);
   bool complete = (sizeKnown && size == 0);
   // A BOM-only UTF-16 file is empty, not a partial journal record.
   if(sizeKnown && size == 2 && FileSeek(handle, 0, SEEK_SET))
     {
      ResetLastError();
      string marker = FileReadString(handle, 1);
      complete = (GetLastError() == 0 && StringLen(marker) == 1 && StringGetCharacter(marker, 0) == 65279);
     }
   if(sizeKnown && size >= 8 && size % 2 == 0 && FileSeek(handle, -8, SEEK_END))
     {
      ResetLastError();
      string tail = FileReadString(handle, 4);
      complete = (GetLastError() == 0 && tail == "|#\r\n");
     }
   FileClose(handle);
   return(complete);
  }

bool finaticVerifyTailRecord(string fileName, string record)
  {
   int handle = FileOpen(fileName, FINATIC_STORAGE_FLAGS | FILE_READ | FILE_BIN | FILE_UNICODE | FILE_SHARE_READ);
   if(handle == INVALID_HANDLE)
      return(false);
   int length = StringLen(record);
   bool ok = FileSeek(handle, -(long)length * 2, SEEK_END);
   if(ok)
     {
      ResetLastError();
      string actual = FileReadString(handle, length);
      ok = (GetLastError() == 0 && actual == record);
     }
   FileClose(handle);
   return(ok);
  }

bool finaticAppendLine(string fileName, string line)
  {
   if(g_journalAppendBlocked)
      return(false);
   // TXT expands bare LF; callers must escape embedded line breaks.
   if(StringFind(line, "\r") >= 0 || StringFind(line, "\n") >= 0 || !finaticLineComplete(line))
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   if(!finaticJournalTailComplete(fileName))
     {
      g_journalAppendBlocked = true;
      Print("{\"event\":\"journal_append_blocked\",\"reason\":\"unverified_tail\"}");
      return(false);
     }
   int handle = FileOpen(fileName, FINATIC_STORAGE_FLAGS | FILE_READ | FILE_WRITE | FILE_TXT | FILE_UNICODE | FILE_SHARE_READ);
   if(handle == INVALID_HANDLE)
     {
      g_journalAppendBlocked = true;
      Print("{\"event\":\"journal_append_failed\",\"reason\":\"open\"}");
      return(false);
     }
   if(!FileSeek(handle, 0, SEEK_END))
     {
      g_journalAppendBlocked = true;
      FileClose(handle);
      Print("{\"event\":\"journal_append_failed\",\"reason\":\"seek\"}");
      return(false);
     }
   string record = line + "\r\n";
   // FileWriteString returns BYTES: FILE_UNICODE uses two per MQL character.
   // https://docs.mql4.com/files/filewritestring
   uint expectedBytes = (uint)StringLen(record) * 2;
   uint writtenBytes = FileWriteString(handle, record);
   FileFlush(handle); // void API, not an independently verifiable durability receipt.
   FileClose(handle);
   if(writtenBytes != expectedBytes || !finaticVerifyTailRecord(fileName, record))
     {
      g_journalAppendBlocked = true;
      Print("{\"event\":\"journal_append_blocked\",\"reason\":\"write_count\"}");
      return(false);
     }
   return(true);
  }

// Write-to-temp then replace, so a crash leaves either the old or the new file.
bool finaticRewriteLines(string fileName, string &lines[], int count)
  {
   if(g_journalAppendBlocked)
      return(false);
   string tempName = fileName + ".tmp";
   int handle = FileOpen(tempName, FINATIC_STORAGE_FLAGS | FILE_WRITE | FILE_TXT | FILE_UNICODE);
   if(handle == INVALID_HANDLE)
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   bool complete = true;
   for(int index = 0; index < count; index++)
     {
      string line = lines[index];
      if(!finaticLineComplete(line) || StringFind(line, "\r") >= 0 || StringFind(line, "\n") >= 0)
        {
         complete = false;
         break;
        }
      string record = line + "\r\n";
      if(FileWriteString(handle, record) != (uint)StringLen(record) * 2)
        {
         complete = false;
         break;
        }
     }
   FileFlush(handle);
   FileClose(handle);
   string verified[];
   int verifiedCount = complete ? finaticReadLines(tempName, verified) : -1;
   if(verifiedCount != count)
      complete = false;
   for(int verifyIndex = 0; complete && verifyIndex < count; verifyIndex++)
      if(verified[verifyIndex] != lines[verifyIndex])
         complete = false;
   if(!complete || !FileMove(tempName, FINATIC_STORAGE_FLAGS, fileName, FILE_REWRITE | FINATIC_STORAGE_FLAGS))
     {
      g_journalAppendBlocked = true;
      Print("{\"event\":\"journal_rewrite_blocked\"}");
      return(false);
     }
   return(true);
  }

//--- outbox (events, per-connector sequence) --------------------------------
string finaticNewEpoch()
  {
   MathSrand((int)GetTickCount());
   return(IntegerToString((long)TimeGMT()) + "-" + IntegerToString((long)GetTickCount()) + "-" + IntegerToString(MathRand()));
  }

bool finaticOutboxRewrite()
  {
   string lines[];
   ArrayResize(lines, g_obCount + 1);
   lines[0] = "H|" + g_epoch + "|" + IntegerToString(g_nextSeq) + "|#";
   for(int index = 0; index < g_obCount; index++)
      lines[index + 1] = "E|" + IntegerToString(g_obSeq[index]) + "|" + finaticEscapeLine(g_obRec[index]) + "|#";
   return(finaticRewriteLines(finaticFileName("outbox"), lines, g_obCount + 1));
  }

void finaticOutboxLoad()
  {
   g_obCount = 0;
   g_obBytes = 0;
   g_epoch = "";
   bool existed = FileIsExist(finaticFileName("outbox"), FINATIC_STORAGE_FLAGS);
   long headerNext = 0;
   long maxSeq = 0;
   string lines[];
   int lineCount = finaticReadLines(finaticFileName("outbox"), lines);
   if(lineCount < 0)
      return;
   for(int index = 0; index < lineCount; index++)
     {
      string fields[];
      if(!finaticLineComplete(lines[index]) || finaticSplitFields(finaticLineBody(lines[index]), 3, fields) != 3)
        {
         g_journalAppendBlocked = true;
         return;
        }
      if(index == 0 && fields[0] == "H" && StringLen(fields[1]) > 0)
        {
         g_epoch = fields[1];
         headerNext = StringToInteger(fields[2]);
         if(headerNext < 1 || headerNext > FINATIC_MAX_JSON_INT || IntegerToString(headerNext) != fields[2])
           {
            g_journalAppendBlocked = true;
            return;
           }
        }
      else if(index > 0 && fields[0] == "E")
        {
         long seq = StringToInteger(fields[1]);
         if(seq <= 0 || seq >= FINATIC_MAX_JSON_INT || IntegerToString(seq) != fields[1] ||
            (maxSeq > 0 && seq != maxSeq + 1))
           {
            g_journalAppendBlocked = true;
            return;
           }
         ArrayResize(g_obSeq, g_obCount + 1);
         ArrayResize(g_obRec, g_obCount + 1);
         g_obSeq[g_obCount] = seq;
         g_obRec[g_obCount] = finaticUnescapeLine(fields[2]);
         g_obBytes += StringLen(g_obRec[g_obCount]);
         g_obCount++;
         maxSeq = seq;
        }
      else
        {
         g_journalAppendBlocked = true;
         return;
        }
     }
   if(StringLen(g_epoch) < 1)
     {
      // Missing or malformed identity is never repaired by inventing an epoch.
      // Only a wholly new stream may bootstrap. Retain every artifact on failure.
      if(existed || FileIsExist(finaticFileName("seen"), FINATIC_STORAGE_FLAGS) || FileIsExist(finaticFileName("results"), FINATIC_STORAGE_FLAGS))
        {
         g_journalAppendBlocked = true;
         return;
        }
      g_nextSeq = 1;
      g_epoch = finaticNewEpoch();
      if(!finaticOutboxRewrite())
         return;
     }
   else
     {
      g_nextSeq = MathMax(headerNext, maxSeq + 1);
      if(maxSeq > 0 && headerNext > maxSeq + 1)
        {
         g_journalAppendBlocked = true;
         return;
        }
     }
   g_ackedSeq = (g_obCount > 0) ? g_obSeq[0] - 1 : g_nextSeq - 1;
  }

// Enqueue only: no network, no HTTP. Safe to call from OnTradeTransaction / timer.
bool finaticOutboxAppendRaw(string eventRecordJson)
  {
   if(g_journalAppendBlocked || g_nextSeq < 1 || g_nextSeq >= FINATIC_MAX_JSON_INT)
      return(false);
   if(g_obCount >= FINATIC_MAX_OUTBOX_EVENTS || g_obBytes + StringLen(eventRecordJson) > FINATIC_MAX_OUTBOX_BYTES)
     {
      // Bounded storage: refuse the newest event (sequence stays gap-free) and ask the
      // server for a reconcile snapshot once connectivity returns.
      g_obDropped++;
      g_snapshotPending = true;
      Print("Finatic: outbox full, event refused (total refused=", g_obDropped, "); reconcile snapshot scheduled.");
      return(false);
     }
   if(ArrayResize(g_obSeq, g_obCount + 1) != g_obCount + 1 || ArrayResize(g_obRec, g_obCount + 1) != g_obCount + 1)
     {
      g_journalAppendBlocked = true;
      return(false);
     }
   long seq = g_nextSeq;
   if(!finaticAppendLine(finaticFileName("outbox"), "E|" + IntegerToString(seq) + "|" + finaticEscapeLine(eventRecordJson) + "|#"))
     {
      ArrayResize(g_obSeq, g_obCount);
      ArrayResize(g_obRec, g_obCount);
      return(false);
     }
   g_nextSeq++;
   g_obSeq[g_obCount] = seq;
   g_obRec[g_obCount] = eventRecordJson;
   g_obBytes += StringLen(eventRecordJson);
   g_obCount++;
   return(true);
  }

bool finaticOutboxEnqueue(string eventRecordJson)
  {
   if(g_runnerStandby)
      return(false); // standby: the cloud terminal reports this account
#ifdef FINATIC_DURABLE_MT4
   return(finaticDurableEnqueue("auto:" + g_epoch + ":" + IntegerToString(g_nextSeq), eventRecordJson, "", ""));
#else
   return(finaticOutboxAppendRaw(eventRecordJson));
#endif
  }

bool finaticOutboxAck(long ackedSeq)
  {
   if(g_journalAppendBlocked)
      return(false);
   if(ackedSeq <= g_ackedSeq)
      return(true);
#ifdef FINATIC_DURABLE_MT4
   if(!finaticDurableAck(ackedSeq))
      return(false);
#else
   if(ackedSeq > g_nextSeq - 1)
      ackedSeq = g_nextSeq - 1;
#endif
   string lines[];
   ArrayResize(lines, g_obCount + 1);
   lines[0] = "H|" + g_epoch + "|" + IntegerToString(g_nextSeq) + "|#";
   int keep = 0;
   for(int index = 0; index < g_obCount; index++)
      if(g_obSeq[index] > ackedSeq)
        {
         lines[keep + 1] = "E|" + IntegerToString(g_obSeq[index]) + "|" + finaticEscapeLine(g_obRec[index]) + "|#";
         keep++;
        }
   if(!finaticRewriteLines(finaticFileName("outbox"), lines, keep + 1))
      return(false);
   keep = 0;
   for(int memoryIndex = 0; memoryIndex < g_obCount; memoryIndex++)
     {
      if(g_obSeq[memoryIndex] <= ackedSeq)
        {
         g_obBytes -= StringLen(g_obRec[memoryIndex]);
         continue;
        }
      g_obSeq[keep] = g_obSeq[memoryIndex];
      g_obRec[keep] = g_obRec[memoryIndex];
      keep++;
     }
   g_obCount = keep;
   ArrayResize(g_obSeq, keep);
   ArrayResize(g_obRec, keep);
   g_ackedSeq = ackedSeq;
   return(true);
  }

//--- pending results (written before the network call that carries them) ----
int finaticResultFind(string commandId)
  {
   for(int index = 0; index < g_resCount; index++)
      if(g_resId[index] == commandId)
         return(index);
   return(-1);
  }

void finaticResultsLoad()
  {
   g_resCount = 0;
   string lines[];
   int lineCount = finaticReadLines(finaticFileName("results"), lines);
   if(lineCount < 0)
      return;
   for(int index = 0; index < lineCount; index++)
     {
      if(!finaticLineComplete(lines[index]))
         continue;
      string fields[];
      if(finaticSplitFields(finaticLineBody(lines[index]), 3, fields) != 3 || fields[0] != "R")
         continue;
      if(finaticResultFind(fields[1]) >= 0)
         continue;
      ArrayResize(g_resId, g_resCount + 1);
      ArrayResize(g_resJson, g_resCount + 1);
      g_resId[g_resCount] = fields[1];
      g_resJson[g_resCount] = finaticUnescapeLine(fields[2]);
      g_resCount++;
     }
  }

bool finaticResultAdd(string commandId, string resultJson)
  {
   if(g_journalAppendBlocked)
      return(false);
   if(finaticResultFind(commandId) >= 0)
      return(true);
   if(!finaticAppendLine(finaticFileName("results"), "R|" + commandId + "|" + finaticEscapeLine(resultJson) + "|#"))
      return(false);
   ArrayResize(g_resId, g_resCount + 1);
   ArrayResize(g_resJson, g_resCount + 1);
   g_resId[g_resCount] = commandId;
   g_resJson[g_resCount] = resultJson;
   g_resCount++;
   return(true);
  }

bool finaticResultsDrop(string &ackedIds[], int ackedCount)
  {
   if(g_journalAppendBlocked)
      return(false);
   if(ackedCount < 1)
      return(true);
   int retained[];
   string lines[];
   ArrayResize(retained, g_resCount);
   ArrayResize(lines, g_resCount);
   int keep = 0;
   for(int index = 0; index < g_resCount; index++)
     {
      bool acked = false;
      for(int a = 0; a < ackedCount; a++)
         if(ackedIds[a] == g_resId[index])
            acked = true;
      if(acked)
         continue;
      retained[keep] = index;
      lines[keep] = "R|" + g_resId[index] + "|" + finaticEscapeLine(g_resJson[index]) + "|#";
      keep++;
     }
   if(keep == g_resCount)
      return(true);
   if(!finaticRewriteLines(finaticFileName("results"), lines, keep))
      return(false);
   for(int memoryIndex = 0; memoryIndex < keep; memoryIndex++)
     {
      g_resId[memoryIndex] = g_resId[retained[memoryIndex]];
      g_resJson[memoryIndex] = g_resJson[retained[memoryIndex]];
     }
   g_resCount = keep;
   ArrayResize(g_resId, keep);
   ArrayResize(g_resJson, keep);
   return(true);
  }

//--- command dedupe store: id -> P (started, outcome unknown) | S (result stored) ---
int finaticSeenFind(string commandId)
  {
   for(int index = 0; index < g_seenCount; index++)
      if(g_seenId[index] == commandId)
         return(index);
   return(-1);
  }

bool finaticSeenRewrite()
  {
   // Never evict unresolved commands, even when older than the completed window.
   int completed = 0;
   for(int scan = 0; scan < g_seenCount; scan++)
      if(g_seenState[scan] == "S")
         completed++;
   int discard = MathMax(0, completed - FINATIC_MAX_SEEN);
   string lines[];
   int retained[];
   ArrayResize(lines, g_seenCount);
   ArrayResize(retained, g_seenCount);
   int keep = 0;
   for(int index = 0; index < g_seenCount; index++)
     {
      if(g_seenState[index] == "S" && discard > 0)
        {
         discard--;
         continue;
        }
      retained[keep] = index;
      lines[keep] = "S|" + g_seenId[index] + "|" + g_seenState[index] + "|" + finaticEscapeLine(g_seenResult[index]) + "|#";
      keep++;
     }
   if(!finaticRewriteLines(finaticFileName("seen"), lines, keep))
      return(false);
   for(int memoryIndex = 0; memoryIndex < keep; memoryIndex++)
     {
      int sourceIndex = retained[memoryIndex];
      g_seenId[memoryIndex] = g_seenId[sourceIndex];
      g_seenState[memoryIndex] = g_seenState[sourceIndex];
      g_seenResult[memoryIndex] = g_seenResult[sourceIndex];
     }
   g_seenCount = keep;
   ArrayResize(g_seenId, keep);
   ArrayResize(g_seenState, keep);
   ArrayResize(g_seenResult, keep);
   g_seenFileLines = keep;
   return(true);
  }

void finaticSeenLoad()
  {
   g_seenCount = 0;
   g_seenFileLines = 0;
   string lines[];
   int lineCount = finaticReadLines(finaticFileName("seen"), lines);
   if(lineCount < 0)
      return;
   for(int index = 0; index < lineCount; index++)
     {
      if(!finaticLineComplete(lines[index]))
         continue;
      string fields[];
      if(finaticSplitFields(finaticLineBody(lines[index]), 4, fields) != 4 || fields[0] != "S")
         continue;
      g_seenFileLines++;
      int existing = finaticSeenFind(fields[1]);
      if(existing >= 0)
        {
         g_seenState[existing] = fields[2];
         g_seenResult[existing] = finaticUnescapeLine(fields[3]);
         continue;
        }
      ArrayResize(g_seenId, g_seenCount + 1);
      ArrayResize(g_seenState, g_seenCount + 1);
      ArrayResize(g_seenResult, g_seenCount + 1);
      g_seenId[g_seenCount] = fields[1];
      g_seenState[g_seenCount] = fields[2];
      g_seenResult[g_seenCount] = finaticUnescapeLine(fields[3]);
      g_seenCount++;
     }
   if(g_seenCount > FINATIC_MAX_SEEN)
      finaticSeenRewrite();
  }

bool finaticSeenMark(string commandId, string state, string resultJson)
  {
   int existing = finaticSeenFind(commandId);
   if(existing < 0 && state == "P")
     {
      int unresolved = 0;
      for(int pendingIndex = 0; pendingIndex < g_seenCount; pendingIndex++)
         if(g_seenState[pendingIndex] != "S")
            unresolved++;
      if(unresolved >= FINATIC_MAX_SEEN)
         return(false); // backpressure before broker dispatch; never discard P
     }
   if(!finaticAppendLine(finaticFileName("seen"), "S|" + commandId + "|" + state + "|" + finaticEscapeLine(resultJson) + "|#"))
      return(false);
   if(existing >= 0)
     {
      g_seenState[existing] = state;
      g_seenResult[existing] = resultJson;
     }
   else
     {
      ArrayResize(g_seenId, g_seenCount + 1);
      ArrayResize(g_seenState, g_seenCount + 1);
      ArrayResize(g_seenResult, g_seenCount + 1);
      g_seenId[g_seenCount] = commandId;
      g_seenState[g_seenCount] = state;
      g_seenResult[g_seenCount] = resultJson;
      g_seenCount++;
     }
   g_seenFileLines++;
   if(g_seenFileLines > FINATIC_MAX_SEEN * 2)
      return(finaticSeenRewrite());
   return(true);
  }

//--- command results --------------------------------------------------------
string finaticBuildCommandResult(string commandId, bool accepted, string status, long ticket, long retcode, string commentText)
  {
   string escapedComment = finaticJsonEscape(commentText);
   string eaResult =
      "{\"retcode\":" + IntegerToString(retcode) +
      ",\"comment\":\"" + escapedComment + "\"";
   if(ticket > 0)
      eaResult += ",\"ticket\":" + IntegerToString(ticket) +
                  ",\"order_id\":\"" + IntegerToString(ticket) + "\"";
   eaResult += "}";
   return(
      "{\"command_id\":\"" + finaticJsonEscape(commandId) +
      "\",\"accepted\":" + (accepted ? "true" : "false") +
      ",\"executed\":" + (accepted ? "true" : "false") +
      ",\"status\":\"" + status +
      "\",\"retcode\":" + IntegerToString(retcode) +
      ",\"ea_result\":" + eaResult + "}"
   );
  }

// Persist the final result for a command id (dedupe store + outbox of results).
bool finaticRecordCommandResult(string commandId, string resultJson)
  {
   if(!finaticSeenMark(commandId, "S", resultJson))
      return(false);
   return(finaticResultAdd(commandId, resultJson));
  }

// Name kept from the legacy EA: the executors call this with the broker-native retcode
// (MT5 trade server retcode, or MT4 GetLastError code) and the broker comment.
void finaticPostCommandResultDetailed(string commandIdentifier, bool accepted, long ticket, uint retcode, string commentText)
  {
   if(StringLen(commandIdentifier) < 1)
      return;
   finaticRecordCommandResult(
      commandIdentifier,
      finaticBuildCommandResult(commandIdentifier, accepted, accepted ? "ok" : "error", ticket, (long)retcode, commentText)
   );
  }

//--- response parsing -------------------------------------------------------
// Raw text of a direct member's value (object, array, string incl. quotes, number, literal).
string finaticDirectValueText(string jsonObjectText, string fieldName)
  {
   int valuePosition = -1;
   if(!finaticFindDirectJsonFieldValue(jsonObjectText, fieldName, valuePosition))
      return("");
   int valueEnd = finaticSkipJsonValue(jsonObjectText, valuePosition);
   if(valueEnd < 0)
      return("");
   return(StringSubstr(jsonObjectText, valuePosition, valueEnd - valuePosition));
  }

long finaticDirectInteger(string jsonObjectText, string fieldName, long defaultValue)
  {
   long parsed = 0;
   if(!finaticExtractJsonNonnegativeIntegerField(jsonObjectText, fieldName, FINATIC_MAX_JSON_INT, parsed))
      return(defaultValue);
   return(parsed);
  }

// Elements of a JSON array of strings (no escapes expected: command ids).
int finaticParseStringArray(string arrayText, string &items[])
  {
   ArrayResize(items, 0);
   int count = 0;
   int length = StringLen(arrayText);
   int position = 0;
   while(position < length)
     {
      if(StringGetCharacter(arrayText, position) != '"')
        {
         position++;
         continue;
        }
      int closing = StringFind(arrayText, "\"", position + 1);
      if(closing < 0)
         break;
      ArrayResize(items, count + 1);
      items[count] = StringSubstr(arrayText, position + 1, closing - position - 1);
      count++;
      position = closing + 1;
     }
   return(count);
  }

// Objects of a JSON array of objects. Returns the number of objects found.
int finaticParseObjectArray(string arrayText, string &objects[])
  {
   ArrayResize(objects, 0);
   int count = 0;
   int length = StringLen(arrayText);
   int position = finaticSkipJsonWhitespace(arrayText, 0);
   if(position >= length || StringGetCharacter(arrayText, position) != '[')
      return(0);
   position++;
   while(position < length)
     {
      position = finaticSkipJsonWhitespace(arrayText, position);
      if(position >= length)
         break;
      int character = StringGetCharacter(arrayText, position);
      if(character == ']')
         break;
      if(character == ',')
        {
         position++;
         continue;
        }
      int valueEnd = finaticSkipJsonValue(arrayText, position);
      if(valueEnd < 0)
         break;
      if(character == '{')
        {
         ArrayResize(objects, count + 1);
         objects[count] = StringSubstr(arrayText, position, valueEnd - position);
         count++;
        }
      position = valueEnd;
     }
   return(count);
  }

long finaticServerNowMs()
  {
   return((long)TimeGMT() * 1000 + g_serverOffsetMs);
  }

//--- command handling -------------------------------------------------------
void finaticDispatchCommand(string commandObject, string commandId)
  {
   string commandKind = finaticExtractJsonStringField(commandObject, "kind");
   if(StringLen(commandKind) < 1)
      commandKind = finaticExtractJsonStringField(commandObject, "op");
   if(commandKind == "sync_history")
      finaticExecuteSyncHistoryCommand(commandObject);
   else if(commandKind == "place_order")
      finaticExecutePlaceOrderCommand(commandObject);
   else if(commandKind == "cancel_order")
      finaticExecuteCancelOrderCommand(commandObject);
   else if(commandKind == "modify_order")
      finaticExecuteModifyOrderCommand(commandObject);
   else
      finaticPostCommandResultDetailed(commandId, false, 0, 0, "unsupported command kind");
  }

bool finaticRecordIndeterminate(string commandId, string resultJson)
  {
   // Reporting uncertainty is not resolution. Keep a permanent execution fence.
   if(!finaticSeenMark(commandId, "I", resultJson))
      return(false);
   return(finaticResultAdd(commandId, resultJson));
  }

void finaticHandleCommand(string commandObject)
  {
   if(g_journalAppendBlocked)
      return;
#ifdef FINATIC_DURABLE_MT4
   if(!finaticMt4ScopeValid())
      return;
#endif
   string commandId = finaticExtractJsonStringField(commandObject, "command_id");
   if(StringLen(commandId) < 1)
      commandId = finaticExtractJsonStringField(commandObject, "id");
   if(StringLen(commandId) < 1)
     {
      Print("Finatic: command without id ignored.");
      return;
     }

#ifdef FINATIC_DURABLE_MT4
   if(finaticMt4HandleHistoryCommand(commandObject, commandId))
      return;
#endif
   // Idempotency: a command id is executed at most once, ever (within the store window).
   int seenIndex = finaticSeenFind(commandId);
   if(seenIndex >= 0)
     {
      if(g_seenState[seenIndex] == "S" || g_seenState[seenIndex] == "I")
         finaticResultAdd(commandId, g_seenResult[seenIndex]); // re-report the stored result
      else
         // Started earlier but no stored result: the terminal stopped mid-command. Never
         // re-execute; report an indeterminate outcome so the server reconciles.
         finaticRecordIndeterminate(
            commandId,
            finaticBuildCommandResult(commandId, false, "indeterminate", 0, 0, "terminal stopped during execution; outcome unknown, reconcile before retrying")
         );
      return;
     }

   // Expiry: never execute (or report as executed) a command past its TTL. The server
   // always stamps expires_at_ms; a command without a readable one fails closed.
   long expiresAtMs = 0;
   if(!finaticExtractJsonNonnegativeIntegerField(commandObject, "expires_at_ms", FINATIC_MAX_JSON_INT, expiresAtMs) || expiresAtMs <= 0)
     {
      finaticRecordCommandResult(
         commandId,
         finaticBuildCommandResult(commandId, false, "rejected", 0, 0, "missing or unreadable expires_at_ms; not executed")
      );
      return;
     }
   if(finaticServerNowMs() >= expiresAtMs)
     {
      finaticRecordCommandResult(
         commandId,
         finaticBuildCommandResult(commandId, false, "expired", 0, 0, "expired before execution")
      );
      return;
     }

   if(!finaticSeenMark(commandId, "P", "")) // persisted BEFORE the trade call
      return;
#ifdef FINATIC_DURABLE_MT4
   if(!finaticMt4ScopeValid())
      return;
#endif
   finaticDispatchCommand(commandObject, commandId);
   if(g_journalAppendBlocked)
      return;
   int afterIndex = finaticSeenFind(commandId);
   if(afterIndex >= 0 && g_seenState[afterIndex] != "S")
      finaticRecordIndeterminate(
         commandId,
         finaticBuildCommandResult(commandId, false, "indeterminate", 0, 0, "executor returned without a result")
      );
  }

//--- sync request / response ------------------------------------------------
string finaticSyncCapsJson()
  {
   return("[\"sync_history\",\"place_order\",\"modify_order\",\"cancel_order\"]");
  }

bool finaticSnapshotDue()
  {
   return(g_snapshotPending && (int)(GetTickCount() - g_snapshotNextTick) >= 0);
  }

// Builds the signed body. Sets what it included so the response can be matched to it.
string finaticBuildSyncBody(int holdMs, bool &includesSnapshot)
  {

#ifdef FINATIC_DURABLE_MT4
   if(!finaticMt4ScopeValid() || g_journalAppendBlocked)
      return("");
#endif
   string eventsJson = "";
   int eventCount = 0;
   int eventBytes = 0;
   for(int index = 0; !g_runnerStandby && index < g_obCount && eventCount < FINATIC_MAX_BATCH_EVENTS; index++)
     {
#ifdef FINATIC_DURABLE_MT4
      if(!finaticDurableReady(g_obSeq[index]))
         break;
#endif
      string record = g_obRec[index];
      if(eventCount > 0 && eventBytes + StringLen(record) > FINATIC_MAX_BATCH_BYTES)
         break;
      // Inject "seq" as the first member of the stored record object.
      string withSeq = "{\"seq\":" + IntegerToString(g_obSeq[index]) + "," + StringSubstr(record, 1);
      if(eventCount > 0)
         eventsJson += ",";
      eventsJson += withSeq;
      eventBytes += StringLen(withSeq);
      eventCount++;
#ifdef FINATIC_DURABLE_MT4
      g_lastSentSeq = MathMax(g_lastSentSeq, g_obSeq[index]);
#endif
     }

   string resultsJson = "";
   for(int resultIndex = 0; resultIndex < g_resCount && resultIndex < FINATIC_MAX_BATCH_RESULTS; resultIndex++)
     {
      if(resultIndex > 0)
         resultsJson += ",";
      resultsJson += g_resJson[resultIndex];
     }

   includesSnapshot = !g_runnerStandby && finaticSnapshotDue();
   string snapshotPayload = "";
   if(includesSnapshot)
     {
      g_snapshotNextTick = GetTickCount() + 30000;
      snapshotPayload = finaticBuildSnapshotInnerPayload();
      includesSnapshot = (StringLen(snapshotPayload) > 0);
     }
   string body =
      "{\"proto\":" + IntegerToString(FINATIC_PROTO) +
      ",\"connector_version\":\"" + FINATIC_CONNECTOR_VERSION +
      "\",\"build\":" + IntegerToString(finaticTerminalBuild()) +
      ",\"platform\":\"" + FINATIC_PLATFORM +
      "\",\"epoch\":\"" + g_epoch +
      "\",\"caps\":" + finaticSyncCapsJson() +
      ",\"hold_ms\":" + IntegerToString(holdMs) +
      ",\"outbox_dropped\":" + IntegerToString(g_obDropped) +
      ",\"events\":[" + eventsJson + "]" +
      ",\"results\":[" + resultsJson + "]";
   if(includesSnapshot)
      body += ",\"snapshot\":" + snapshotPayload;
   body += "}";
   return(body);
  }

int finaticHttpPostSync(string body, int timeoutMs, string &responseText, int &errorCode)
  {
   FINATIC_BYTE postData[];
   finaticStringToBytes(body, postData);
   string httpHeaders = "Content-Type: application/json\r\n";
   httpHeaders += "X-Finatic-Connector-Id: " + FinaticConnectorId + "\r\n";
   httpHeaders += "X-Finatic-Scheme-Version: 1\r\n";
   httpHeaders += "X-Finatic-Timestamp: " + IntegerToString((long)TimeGMT()) + "\r\n";
   httpHeaders += "X-Finatic-Signature: " + finaticHmacSha256Hex(FinaticConnectorSecret, body) + "\r\n";
   if(StringLen(FinaticRunnerToken) > 0)
      httpHeaders += "X-Finatic-Runner-Token: " + FinaticRunnerToken + "\r\n";
   FINATIC_BYTE responseData[];
   string responseHeaders;
   ResetLastError();
   int httpCode = WebRequest("POST", g_syncUrl, httpHeaders, timeoutMs, postData, responseData, responseHeaders);
   if(httpCode == -1)
     {
      errorCode = GetLastError();
      return(-1);
     }
   responseText = finaticBytesToString(responseData);
   return(httpCode);
  }

void finaticApplyNextDelay(int delayMs)
  {
   if(delayMs < FINATIC_MIN_NEXT_MS)
      delayMs = FINATIC_MIN_NEXT_MS;
   if(delayMs > FINATIC_MAX_NEXT_MS)
      delayMs = FINATIC_MAX_NEXT_MS;
   g_nextDueTick = GetTickCount() + (uint)delayMs;
  }

void finaticFailureBackoff(int httpCode)
  {
   g_failCount++;
   int shift = MathMin(g_failCount, 6);
   int delayMs = MathMin(FINATIC_MAX_BACKOFF_MS, 500 * (1 << shift));
   if(httpCode == 404)
      delayMs = FINATIC_MAX_BACKOFF_MS; // route not enabled on this server: poll rarely
   finaticApplyNextDelay(delayMs);
  }

// Reads the additive "runner" field. Missing (older server) = active.
void finaticUpdateRunnerRole(string body)
  {
   bool standby = (finaticExtractJsonStringField(body, "runner") == "standby");
   if(standby == g_runnerStandby)
      return;
   g_runnerStandby = standby;
   if(standby)
     {
      // The cloud terminal ingests this account; drop the local backlog instead of
      // replaying stale events later. A fresh snapshot is sent on resume.
#ifndef FINATIC_DURABLE_MT4
      finaticOutboxAck(g_nextSeq - 1);
#endif
      // Durable MT4 fill obligations are never dropped: they stay in the journal unsent
      // during standby and are delivered (server-deduplicated) if this EA becomes active.
      Print("Finatic is running this account in the cloud; this EA is on standby (no orders, no data sent).");
      Comment("Finatic is running this account in the cloud; this EA is on standby.");
     }
   else
     {
      g_snapshotPending = true;
      g_snapshotNextTick = GetTickCount();
      Print("Finatic: this EA is the active connector again; resuming.");
      Comment("");
     }
  }

bool finaticProcessSyncResponse(string responseText, bool sentSnapshot)
  {
   if(g_journalAppendBlocked)
      return(false);
#ifdef FINATIC_DURABLE_MT4
   if(!finaticMt4ScopeValid())
      return(false);
#endif
   string body = responseText;
   StringTrimLeft(body);
   StringTrimRight(body);
   if(!finaticIsExactJsonObject(body))
     {
      Print("Finatic: malformed sync response ignored.");
      return(false);
     }

   long serverNowMs = finaticDirectInteger(body, "server_time_ms", 0);
   if(serverNowMs > 0)
      g_serverOffsetMs = serverNowMs - (long)TimeGMT() * 1000;

   long minProto = finaticDirectInteger(body, "min_ea_proto", 1);
   if(minProto > FINATIC_PROTO)
      Print("Finatic: server requires EA protocol ", minProto, " (this EA speaks ", FINATIC_PROTO, "); update the connector.");

   long ackedSeq = finaticDirectInteger(body, "acked_seq", -1);
   if(ackedSeq >= 0 && !finaticOutboxAck(ackedSeq))
      return(false);
   finaticUpdateRunnerRole(body);

   string ackedIds[];
   int ackedCount = finaticParseStringArray(finaticDirectValueText(body, "result_acks"), ackedIds);
   if(!finaticResultsDrop(ackedIds, ackedCount))
      return(false);

   if(sentSnapshot && finaticDirectValueText(body, "snapshot_accepted") == "true")
      g_snapshotPending = false;
   if(finaticDirectValueText(body, "should_send_snapshot") == "true")
      g_snapshotPending = true;

   long holdMs = finaticDirectInteger(body, "hold_ms", g_holdMs);
   g_holdMs = (int)MathMin(MathMax(holdMs, 0), 5000);
   g_nextMs = (int)MathMin(MathMax(finaticDirectInteger(body, "next_ms", g_nextMs), 0), FINATIC_MAX_NEXT_MS);
   if(finaticDirectValueText(body, "busy") == "true")
      g_nextMs = MathMax(g_nextMs, 500);

   string commandObjects[];
   int commandCount = 0;
   if(!g_runnerStandby) // standby: never execute commands (the server withholds them too)
      commandCount = finaticParseObjectArray(finaticDirectValueText(body, "commands"), commandObjects);
   for(int index = 0; index < commandCount; index++)
     {
      finaticHandleCommand(commandObjects[index]);
      if(g_journalAppendBlocked)
         return(false);
     }

   // A command just executed -> its result is already queued; report it without waiting.
   finaticApplyNextDelay(commandCount > 0 ? 0 : g_nextMs);
   return(true);
  }

void finaticSyncOnce()
  {
   bool backlog = (g_obCount > 0 || g_resCount > 0 || finaticSnapshotDue());
   int holdRequested = backlog ? 0 : g_holdMs;
   bool includesSnapshot = false;
   string body = finaticBuildSyncBody(holdRequested, includesSnapshot);
   if(StringLen(body) == 0)
      return;
#ifdef FINATIC_DURABLE_MT4
   if(g_lastSentSeq != g_savedSentSeq && !finaticDurableSave())
      return;
#endif
   string responseText = "";
   int errorCode = 0;
   // EA timeout must exceed the server hold by a margin.
   int httpCode = finaticHttpPostSync(body, holdRequested + 5000, responseText, errorCode);
   if(httpCode == -1)
     {
      Print("Finatic sync WebRequest failed err=", errorCode);
      if(!g_urlHintPrinted)
        {
         finaticWebRequestFailureHint(errorCode);
         g_urlHintPrinted = true;
        }
      finaticFailureBackoff(-1);
      return;
     }
   if(httpCode >= 200 && httpCode <= 299)
     {
      g_failCount = 0;
      g_notFoundCount = 0;
      if(!finaticProcessSyncResponse(responseText, includesSnapshot))
         finaticFailureBackoff(httpCode);
      return;
     }
   if(httpCode == 404)
     {
      g_notFoundCount++;
      if(g_notFoundCount == 1 || g_notFoundCount % 20 == 0)
         Print("Finatic: sync route returned 404 (not enabled on this server?). Backing off.");
     }
   else
      Print("Finatic sync HTTP status=", httpCode, " body=", StringSubstr(responseText, 0, 160));
   finaticFailureBackoff(httpCode);
  }

// Called from OnTimer. One request in flight; never re-entrant.
void finaticSyncTick()
  {
   if(g_syncBusy || g_journalAppendBlocked)
      return;
   if((int)(GetTickCount() - g_nextDueTick) < 0)
      return;
   g_syncBusy = true;
   finaticSyncOnce();
   g_syncBusy = false;
  }

//--- init -------------------------------------------------------------------
bool finaticSyncInit(string baseUrl)
  {
#ifdef FINATIC_DURABLE_MT4
   if(!finaticMt4StorageInit())
      return(false);
#else
   string idPrefix = StringSubstr(FinaticConnectorId, 0, 8);
   g_filePrefix = "finatic_" + idPrefix;
#endif
   g_syncUrl = baseUrl + "/sync";
   // Validate before loaders discard partial lines or create an epoch.
   // Never clear the latch in-process: reconcile on disk, then restart.
   if(g_journalAppendBlocked || !finaticJournalTailComplete(finaticFileName("outbox")) ||
      !finaticJournalTailComplete(finaticFileName("results")) ||
      !finaticJournalTailComplete(finaticFileName("seen")))
     {
      g_journalAppendBlocked = true;
      Print("{\"event\":\"journal_append_blocked\",\"reason\":\"startup_tail\"}");
      return(false);
     }
   finaticOutboxLoad();
   if(g_journalAppendBlocked)
      return(false);
   finaticResultsLoad();
   if(g_journalAppendBlocked)
      return(false);
   finaticSeenLoad();
   if(g_journalAppendBlocked)
      return(false);
#ifdef FINATIC_DURABLE_MT4
   if(!finaticDurableLoad())
      return(false);
#endif
   g_snapshotPending = true;
   g_nextDueTick = GetTickCount();
   return(true);
  }

// Pure-function checks run at OnInit (no I/O, no network).
bool finaticSyncSelfTest()
  {
   string sample =
      "{\"server_proto\":1,\"min_ea_proto\":1,\"acked_seq\":5,\"commands\":[{\"command_id\":\"c1\",\"kind\":\"sync_history\"," +
      "\"payload\":{\"a\":[1,2],\"b\":\"x}\"},\"expires_at_ms\":1700000000000},{\"command_id\":\"c2\",\"kind\":\"place_order\"}]," +
      "\"result_acks\":[\"r1\",\"r2\"],\"snapshot_accepted\":null,\"next_ms\":250,\"hold_ms\":1000,\"server_time_ms\":1700000000123}";
   if(!finaticIsExactJsonObject(sample))
      return(false);
   if(finaticDirectInteger(sample, "acked_seq", -1) != 5 || finaticDirectInteger(sample, "next_ms", -1) != 250)
      return(false);
   if(finaticDirectInteger(sample, "server_time_ms", -1) != 1700000000123)
      return(false);
   if(finaticDirectValueText(sample, "snapshot_accepted") != "null")
      return(false);
   string commands[];
   if(finaticParseObjectArray(finaticDirectValueText(sample, "commands"), commands) != 2)
      return(false);
   if(finaticExtractJsonStringField(commands[0], "command_id") != "c1")
      return(false);
   long expires = 0;
   if(!finaticExtractJsonNonnegativeIntegerField(commands[0], "expires_at_ms", FINATIC_MAX_JSON_INT, expires) || expires != 1700000000000)
      return(false);
   string ids[];
   if(finaticParseStringArray(finaticDirectValueText(sample, "result_acks"), ids) != 2 || ids[1] != "r2")
      return(false);
   string raw = "a|b%\r\nc";
   if(finaticUnescapeLine(finaticEscapeLine(raw)) != raw)
      return(false);
   string fields[];
   if(finaticSplitFields("E|7|{\"x\":\"a|b\"}", 3, fields) != 3 || fields[2] != "{\"x\":\"a|b\"}")
      return(false);
   return(true);
  }

#endif
