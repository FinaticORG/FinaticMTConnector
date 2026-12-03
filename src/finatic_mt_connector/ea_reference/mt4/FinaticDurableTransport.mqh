// MT4 transport recovery, not business-event deduplication. Process-restart model.
#ifndef FINATIC_DURABLE_TRANSPORT_MQH
#define FINATIC_DURABLE_TRANSPORT_MQH
#define FINATIC_MAX_DURABLE_RECORDS 5000
struct FinaticDurableRecord
  {
   string identity;
   long sequence;
   string state;
   string policyVersion;
   string policyDigest;
   string payload;
  };
FinaticDurableRecord g_durable[];
int g_durableCount = 0;
int g_durablePending = -1;
long g_lastSentSeq = 0;
long g_savedSentSeq = 0;
int g_scopeLock = INVALID_HANDLE;
string g_scopeServer = "";
long g_scopeAccount = 0;
string g_scopeConnector = "";

bool finaticStorageFailure()
  {
   g_journalAppendBlocked = true;
   Print("{\"event\":\"durable_storage_unresolved\"}");
   return(false);
  }

string finaticStateDigest(string value)
  {
   // Exact UTF-16LE bytes, independent of terminal ANSI code page. Check every
   // allocation and the native hash result; this is framing, not policy trust.
   int length = StringLen(value);
   if(length > 32000000)
     {
      finaticStorageFailure();
      return("");
     }
   char bytes[];
   if(ArrayResize(bytes, length * 2) != length * 2)
     {
      finaticStorageFailure();
      return("");
     }
   for(int index = 0; index < length; index++)
     {
      int codeUnit = StringGetCharacter(value, index);
      bytes[index * 2] = (char)(codeUnit & 255);
      bytes[index * 2 + 1] = (char)(codeUnit >> 8);
     }
   char empty[];
   char hash[];
   if(CryptEncode(CRYPT_HASH_SHA256, bytes, empty, hash) != 32 || ArraySize(hash) != 32)
     {
      finaticStorageFailure();
      return("");
     }
   string digest = "";
   for(int hashIndex = 0; hashIndex < 32; hashIndex++)
      digest += StringFormat("%02x", (int)hash[hashIndex] & 255);
   return(digest);
  }

string finaticCheckedFrame(string body)
  {
   return(body + "|" + finaticStateDigest(body) + "|#");
  }

bool finaticCheckedBody(string line, string &body)
  {
   body = "";
   if(!finaticLineComplete(line))
      return(false);
   string content = finaticLineBody(line);
   int size = StringLen(content);
   if(size < 66 || StringSubstr(content, size - 65, 1) != "|")
      return(false);
   body = StringSubstr(content, 0, size - 65);
   return(StringSubstr(content, size - 64) == finaticStateDigest(body));
  }

bool finaticMt4ScopeValid()
  {
   if(AccountServer() != g_scopeServer || AccountNumber() != g_scopeAccount || FinaticConnectorId != g_scopeConnector)
      return(finaticStorageFailure());
   return(g_scopeLock != INVALID_HANDLE);
  }

bool finaticMt4StorageInit()
  {
   g_scopeServer = AccountServer();
   g_scopeAccount = AccountNumber();
   g_scopeConnector = FinaticConnectorId;
   if(StringLen(g_scopeServer) == 0 || g_scopeAccount <= 0 || StringLen(g_scopeConnector) == 0)
      return(false);
   string scope = IntegerToString(StringLen(g_scopeServer)) + ":" + g_scopeServer + ":" + IntegerToString(g_scopeAccount) + ":" + g_scopeConnector;
   string scopeDigest = finaticStateDigest(scope);
   if(g_journalAppendBlocked || StringLen(scopeDigest) != 64)
      return(false);
   g_filePrefix = "finatic_v2_" + scopeDigest;
   // Never silently migrate/reset an older connector-only identity.
   string legacy = "finatic_" + StringSubstr(FinaticConnectorId, 0, 8);
   if(FileIsExist(legacy + ".outbox") || FileIsExist(legacy + ".seen") || FileIsExist(legacy + ".results"))
     {
      Print("{\"event\":\"state_migration_required\"}");
      return(false);
     }
   // FILE_COMMON + no sharing flags gives one OS-owned writer across terminals.
   bool priorScope = FileIsExist(finaticFileName("lock"), FILE_COMMON);
   g_scopeLock = FileOpen(finaticFileName("lock"), FILE_READ | FILE_WRITE | FILE_BIN | FILE_COMMON);
   if(g_scopeLock == INVALID_HANDLE)
      return(false);
   if(!FileIsExist(finaticFileName("outbox"), FILE_COMMON) &&
      (priorScope || FileIsExist(finaticFileName("durable"), FILE_COMMON) || FileIsExist(finaticFileName("pool"), FILE_COMMON) || FileIsExist(finaticFileName("observed"), FILE_COMMON)))
      return(finaticStorageFailure());
   return(true);
  }

void finaticMt4StorageClose()
  {
   if(g_scopeLock != INVALID_HANDLE)
      FileClose(g_scopeLock);
   g_scopeLock = INVALID_HANDLE;
  }

int finaticDurableFind(string identity)
  {
   for(int index = 0; index < g_durableCount; index++)
      if(g_durable[index].identity == identity)
         return(index);
   return(-1);
  }

bool finaticDurableSave()
  {
   string lines[];
   if(ArrayResize(lines, g_durableCount + 1) != g_durableCount + 1)
      return(finaticStorageFailure());
   lines[0] = finaticCheckedFrame("V2|" + g_epoch + "|" + IntegerToString(g_lastSentSeq));
   for(int index = 0; index < g_durableCount; index++)
      lines[index + 1] = finaticCheckedFrame("D|" + g_durable[index].identity + "|" + IntegerToString(g_durable[index].sequence) + "|" + g_durable[index].state + "|" + finaticEscapeLine(g_durable[index].policyVersion) + "|" + finaticEscapeLine(g_durable[index].policyDigest) + "|" + finaticEscapeLine(g_durable[index].payload));
   if(!finaticRewriteLines(finaticFileName("durable"), lines, g_durableCount + 1))
      return(false);
   g_savedSentSeq = g_lastSentSeq;
   return(true);
  }

bool finaticDurableReady(long sequence)
  {
   for(int index = 0; index < g_durableCount; index++)
      if(g_durable[index].sequence == sequence)
         return(g_durable[index].state == "R");
   return(false);
  }

bool finaticDurableFinish(int index)
  {
   if(g_journalAppendBlocked || !finaticMt4ScopeValid())
      return(false);
   if(g_durable[index].state == "R" || g_durable[index].state == "A")
      return(true);
   long seq = g_durable[index].sequence;
   int found = -1;
   for(int item = 0; item < g_obCount; item++)
      if(g_obSeq[item] == seq)
         found = item;
   if(found >= 0)
     {
      if(g_obRec[found] != g_durable[index].payload || g_nextSeq != seq + 1)
         return(finaticStorageFailure());
     }
   else
     {
      if(g_nextSeq != seq || seq <= g_ackedSeq)
         return(finaticStorageFailure());
      if(!finaticOutboxAppendRaw(g_durable[index].payload))
         return(false);
     }
   g_durable[index].state = "R";
   if(!finaticDurableSave())
     {
      g_durable[index].state = "P";
      return(false);
     }
   g_durablePending = -1;
   return(true);
  }

bool finaticDurableEnqueue(string identity, string record, string policyVersion, string policyDigest)
  {
   if(g_journalAppendBlocked || !finaticMt4ScopeValid())
      return(false);
   string key = finaticStateDigest(identity);
   int existing = finaticDurableFind(key);
   // Prepared bytes win across policy upgrades. Callers must reuse stable identities.
   if(existing >= 0)
     {
      if(g_durable[existing].policyVersion == policyVersion && g_durable[existing].policyDigest == policyDigest && g_durable[existing].payload != record)
         return(finaticStorageFailure());
      return(finaticDurableFinish(existing));
     }
   if(g_durablePending >= 0 || g_durableCount >= FINATIC_MAX_DURABLE_RECORDS ||
      g_obCount >= FINATIC_MAX_OUTBOX_EVENTS || g_obBytes + StringLen(record) > FINATIC_MAX_OUTBOX_BYTES ||
      g_nextSeq < 1 || g_nextSeq >= FINATIC_MAX_JSON_INT || StringLen(record) < 2)
      return(false);
   if(ArrayResize(g_durable, g_durableCount + 1) != g_durableCount + 1)
      return(finaticStorageFailure());
   long retainedBytes = StringLen(record);
   for(int retainedIndex = 0; retainedIndex < g_durableCount; retainedIndex++)
      retainedBytes += StringLen(g_durable[retainedIndex].payload);
   if(retainedBytes > FINATIC_MAX_OUTBOX_BYTES)
      return(false);
   int index = g_durableCount;
   g_durable[index].identity = key;
   g_durable[index].sequence = g_nextSeq;
   g_durable[index].state = "P";
   g_durable[index].policyVersion = policyVersion;
   g_durable[index].policyDigest = policyDigest;
   g_durable[index].payload = record;
   g_durableCount++;
   g_durablePending = index;
   if(!finaticDurableSave())
      return(false);
   return(finaticDurableFinish(index));
  }

bool finaticDurableAck(long sequence)
  {
   if(sequence > g_lastSentSeq || sequence >= g_nextSeq)
      return(false);
   for(int index = 0; index < g_durableCount; index++)
      if(g_durable[index].sequence <= sequence)
        {
         if(g_durable[index].state == "P")
            return(finaticStorageFailure());
         g_durable[index].state = "A";
        }
   // Retain identities and original payloads: no rediscovery after outbox compaction.
   return(finaticDurableSave());
  }

bool finaticDurableLoad()
  {
   g_durableCount = 0;
   g_durablePending = -1;
   g_lastSentSeq = g_ackedSeq;
   string lines[];
   int count = finaticReadLines(finaticFileName("durable"), lines);
   if(count < 0 || count > FINATIC_MAX_DURABLE_RECORDS + 1 || !finaticJournalTailComplete(finaticFileName("durable")))
      return(finaticStorageFailure());
   if(count == 0)
     {
      if(g_obCount > 0 || g_nextSeq != 1 || FileIsExist(finaticFileName("durable"), FILE_COMMON))
         return(finaticStorageFailure());
      return(finaticDurableSave());
     }
   string header;
   string headerFields[];
   if(!finaticCheckedBody(lines[0], header) || finaticSplitFields(header, 3, headerFields) != 3 || headerFields[0] != "V2" || headerFields[1] != g_epoch)
      return(finaticStorageFailure());
   g_lastSentSeq = StringToInteger(headerFields[2]);
   g_savedSentSeq = g_lastSentSeq;
   if(g_lastSentSeq < 0 || IntegerToString(g_lastSentSeq) != headerFields[2])
      return(finaticStorageFailure());
   if(ArrayResize(g_durable, count - 1) != count - 1)
      return(finaticStorageFailure());
   long previous = 0;
   long retired = 0;
   for(int index = 1; index < count; index++)
     {
      string body;
      string fields[];
      if(!finaticCheckedBody(lines[index], body) || finaticSplitFields(body, 7, fields) != 7 || fields[0] != "D")
         return(finaticStorageFailure());
      long seq = StringToInteger(fields[2]);
      if(seq != previous + 1 || seq >= FINATIC_MAX_JSON_INT || IntegerToString(seq) != fields[2] || StringLen(fields[1]) != 64 || finaticDurableFind(fields[1]) >= 0 ||
         (fields[3] != "P" && fields[3] != "R" && fields[3] != "A"))
         return(finaticStorageFailure());
      if(fields[3] == "P")
        {
         if(index != count - 1)
            return(finaticStorageFailure());
         g_durablePending = index - 1;
        }
      if(fields[3] == "A")
        {
         if(retired != seq - 1)
            return(finaticStorageFailure());
         retired = seq;
        }
      int target = index - 1;
      g_durable[target].identity = fields[1];
      g_durable[target].sequence = seq;
      g_durable[target].state = fields[3];
      g_durable[target].policyVersion = finaticUnescapeLine(fields[4]);
      g_durable[target].policyDigest = finaticUnescapeLine(fields[5]);
      g_durable[target].payload = finaticUnescapeLine(fields[6]);
      g_durableCount++;
      previous = seq;
     }
   if(g_lastSentSeq > previous || g_lastSentSeq < retired || (g_durablePending >= 0 && g_lastSentSeq >= g_durable[g_durablePending].sequence))
      return(finaticStorageFailure());
   if(g_ackedSeq > retired)
      return(finaticStorageFailure());
   for(int item = 0; item < g_obCount; item++)
     {
      long outboxSeq = g_obSeq[item];
      if(outboxSeq > g_durableCount || g_obRec[item] != g_durable[(int)outboxSeq - 1].payload)
         return(finaticStorageFailure());
     }
   if(g_durablePending >= 0 && !finaticDurableFinish(g_durablePending))
      return(false);
   if(g_nextSeq != previous + 1)
      return(finaticStorageFailure());
   if(retired > g_ackedSeq)
     {
      g_lastSentSeq = MathMax(g_lastSentSeq, retired);
      if(!finaticOutboxAck(retired))
         return(false);
     }
   return(true);
  }
#endif
