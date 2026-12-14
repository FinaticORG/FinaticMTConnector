// Scoped durable observation/checkpoint. No financial normalization or business dedupe.
#ifndef FINATIC_MT4_OBLIGATIONS_MQH
#define FINATIC_MT4_OBLIGATIONS_MQH
#define FINATIC_MAX_OBSERVATIONS 5000
struct FinaticPoolRecord
  {
   int ticket;
   int type;
   double lots;
   string symbol;
  };
struct FinaticFillObligation
  {
   int ticket;
   int type;
   double lots;
   string symbol;
   string kind;
   bool ready;
   string evidence;
  };
FinaticPoolRecord g_checkpoint[];
int g_checkpointCount = 0;
FinaticFillObligation g_observed[];
int g_observedCount = 0;
int g_observationCursor = 0;
uint g_observationNextTick = 0;
uint g_poolNextTick = 0;
int g_fillRetryRound = 0;
bool g_observationPolicyHeld[];

string finaticFillIdentity(int ticket, string kind)
  {
   return("fill:" + IntegerToString(ticket) + ":" + kind);
  }

int finaticObservationFind(int ticket, string kind)
  {
   for(int index = 0; index < g_observedCount; index++)
      if(g_observed[index].ticket == ticket && g_observed[index].kind == kind)
         return(index);
   return(-1);
  }

bool finaticObservationsSave()
  {
   string lines[];
   int count = 1 + g_checkpointCount + g_observedCount;
   if(ArrayResize(lines, count) != count)
      return(finaticStorageFailure());
   lines[0] = finaticCheckedFrame("OBS2|" + g_epoch);
   for(int poolIndex = 0; poolIndex < g_checkpointCount; poolIndex++)
      lines[poolIndex + 1] = finaticCheckedFrame("C|" + IntegerToString(g_checkpoint[poolIndex].ticket) + "|" + IntegerToString(g_checkpoint[poolIndex].type) + "|" + DoubleToString(g_checkpoint[poolIndex].lots, 8) + "|" + finaticEscapeLine(g_checkpoint[poolIndex].symbol));
   for(int index = 0; index < g_observedCount; index++)
      lines[g_checkpointCount + index + 1] = finaticCheckedFrame("O|" + IntegerToString(g_observed[index].ticket) + "|" + IntegerToString(g_observed[index].type) + "|" + DoubleToString(g_observed[index].lots, 8) + "|" + finaticEscapeLine(g_observed[index].symbol) + "|" + g_observed[index].kind + "|" + (g_observed[index].ready ? "R" : "O") + "|" + finaticEscapeLine(g_observed[index].evidence));
   // Observation and advanced pool checkpoint are one validated replacement.
   return(finaticRewriteLines(finaticFileName("observed"), lines, count));
  }

bool finaticObservationsInit()
  {
   g_checkpointCount = 0;
   g_observedCount = 0;
   string lines[];
   int count = finaticReadLines(finaticFileName("observed"), lines);
   if(count < 0 || count > FINATIC_MAX_OBSERVATIONS * 2 + 1 || !finaticJournalTailComplete(finaticFileName("observed")))
      return(finaticStorageFailure());
   if(count == 0)
     {
      if(FileIsExist(finaticFileName("observed"), FILE_COMMON) || g_durableCount > 0)
         return(finaticStorageFailure());
      return(finaticObservationsSave());
     }
   string header;
   if(!finaticCheckedBody(lines[0], header) || header != "OBS2|" + g_epoch)
      return(finaticStorageFailure());
   if(ArrayResize(g_checkpoint, count) != count || ArrayResize(g_observed, count) != count || ArrayResize(g_observationPolicyHeld, count) != count)
      return(finaticStorageFailure());
   for(int index = 1; index < count; index++)
     {
      string body;
      string fields[];
      if(!finaticCheckedBody(lines[index], body))
         return(finaticStorageFailure());
      bool pool = StringSubstr(body, 0, 2) == "C|";
      int parts = pool ? 5 : 8;
      if(finaticSplitFields(body, parts, fields) != parts || (!pool && fields[0] != "O"))
         return(finaticStorageFailure());
      int ticket = (int)StringToInteger(fields[1]);
      int type = (int)StringToInteger(fields[2]);
      double lots = StringToDouble(fields[3]);
      string symbol = finaticUnescapeLine(fields[4]);
      if(ticket <= 0 || IntegerToString(ticket) != fields[1] || type < OP_BUY || type > OP_SELLSTOP || lots <= 0 || !MathIsValidNumber(lots) || StringLen(symbol) == 0)
         return(finaticStorageFailure());
      if(pool)
        {
         for(int prior = 0; prior < g_checkpointCount; prior++)
            if(g_checkpoint[prior].ticket == ticket)
               return(finaticStorageFailure());
         g_checkpoint[g_checkpointCount].ticket = ticket;
         g_checkpoint[g_checkpointCount].type = type;
         g_checkpoint[g_checkpointCount].lots = lots;
         g_checkpoint[g_checkpointCount].symbol = symbol;
         g_checkpointCount++;
        }
      else
        {
         if((fields[5] != "open" && fields[5] != "close" && fields[5] != "partial") ||
            (fields[6] != "R" && fields[6] != "O") || finaticObservationFind(ticket, fields[5]) >= 0)
            return(finaticStorageFailure());
         g_observed[g_observedCount].ticket = ticket;
         g_observed[g_observedCount].type = type;
         g_observed[g_observedCount].lots = lots;
         g_observed[g_observedCount].symbol = symbol;
         g_observed[g_observedCount].kind = fields[5];
         g_observed[g_observedCount].ready = fields[6] == "R";
         g_observed[g_observedCount].evidence = finaticUnescapeLine(fields[7]);
         g_observationPolicyHeld[g_observedCount] = false;
         if(fields[6] == "R" && finaticDurableFind(finaticStateDigest(finaticFillIdentity(ticket, fields[5]))) < 0)
            return(finaticStorageFailure());
         g_observedCount++;
        }
     }
   return(g_checkpointCount <= FINATIC_MAX_OBSERVATIONS && g_observedCount <= FINATIC_MAX_OBSERVATIONS);
  }

bool finaticObserveFill(FinaticPoolRecord &record, string kind)
  {
   if(finaticObservationFind(record.ticket, kind) >= 0)
      return(true);
   if(g_observedCount >= FINATIC_MAX_OBSERVATIONS)
      return(false);
   if(ArrayResize(g_observed, g_observedCount + 1) != g_observedCount + 1 || ArrayResize(g_observationPolicyHeld, g_observedCount + 1) != g_observedCount + 1)
      return(finaticStorageFailure());
   g_observed[g_observedCount].ticket = record.ticket;
   g_observed[g_observedCount].type = record.type;
   g_observed[g_observedCount].lots = record.lots;
   g_observed[g_observedCount].symbol = record.symbol;
   g_observed[g_observedCount].kind = kind;
   g_observed[g_observedCount].ready = false;
   g_observed[g_observedCount].evidence = "";
   g_observationPolicyHeld[g_observedCount] = false;
   g_observedCount++;
   return(true);
  }

bool finaticObservePool()
  {
   if(!finaticMt4ScopeValid() || g_journalAppendBlocked)
      return(false);
   int total = OrdersTotal();
   if(total < 0 || total > FINATIC_MAX_OBSERVATIONS)
      return(false);
   FinaticPoolRecord current[];
   if(ArrayResize(current, total) != total)
      return(finaticStorageFailure());
   int count = 0;
   for(int index = 0; index < total; index++)
     {
      if(!OrderSelect(index, SELECT_BY_POS, MODE_TRADES))
         return(false); // incomplete enumeration never means disappearance
      int type = OrderType();
      if(!finaticIsTradeHistoryOrderType(type))
         continue;
      if(OrderTicket() <= 0 || OrderLots() <= 0 || !MathIsValidNumber(OrderLots()) || StringLen(OrderSymbol()) == 0)
         return(false);
      for(int duplicate = 0; duplicate < count; duplicate++)
         if(current[duplicate].ticket == OrderTicket())
            return(false);
      current[count].ticket = OrderTicket();
      current[count].type = type;
      current[count].lots = OrderLots();
      current[count].symbol = OrderSymbol();
      count++;
     }
   if(OrdersTotal() != total || !finaticMt4ScopeValid())
      return(false);
   bool changed = (count != g_checkpointCount);
   int originalObserved = g_observedCount;
   for(int nowIndex = 0; nowIndex < count; nowIndex++)
     {
      int previous = -1;
      for(int oldIndex = 0; oldIndex < g_checkpointCount; oldIndex++)
         if(g_checkpoint[oldIndex].ticket == current[nowIndex].ticket)
            previous = oldIndex;
      bool market = finaticIsMarketPositionOrderType(current[nowIndex].type);
      if(previous < 0 || (market && !finaticIsMarketPositionOrderType(g_checkpoint[previous].type)))
        {
         changed = true;
         if(market && !finaticObserveFill(current[nowIndex], "open"))
           {
            g_observedCount = originalObserved;
            return(false);
           }
        }
      else if(g_checkpoint[previous].lots != current[nowIndex].lots || g_checkpoint[previous].type != current[nowIndex].type || g_checkpoint[previous].symbol != current[nowIndex].symbol)
        {
         changed = true;
         if(market && !finaticObserveFill(g_checkpoint[previous], "partial"))
           {
            g_observedCount = originalObserved;
            return(false);
           }
        }
     }
   for(int departed = 0; departed < g_checkpointCount; departed++)
     {
      bool present = false;
      for(int matchIndex = 0; matchIndex < count; matchIndex++)
         if(current[matchIndex].ticket == g_checkpoint[departed].ticket)
            present = true;
      if(!present)
        {
         changed = true;
         if(finaticIsMarketPositionOrderType(g_checkpoint[departed].type) && !finaticObserveFill(g_checkpoint[departed], "close"))
           {
            g_observedCount = originalObserved;
            return(false);
           }
        }
     }
   if(!changed)
      return(true);
   if(ArrayResize(g_checkpoint, count) != count)
      return(finaticStorageFailure());
   for(int copyIndex = 0; copyIndex < count; copyIndex++)
      g_checkpoint[copyIndex] = current[copyIndex];
   g_checkpointCount = count;
   if(!finaticObservationsSave())
      return(false); // latched: old on-disk checkpoint remains the recovery source
   g_snapshotPending = true;
   return(true);
  }

bool finaticResolveFill(int index)
  {
   if(g_observed[index].ready)
      return(true);
   int ticket = g_observed[index].ticket;
   string kind = g_observed[index].kind;
   string identity = finaticFillIdentity(ticket, kind);
   int prepared = finaticDurableFind(finaticStateDigest(identity));
   if(prepared >= 0)
     {
      if(!finaticDurableFinish(prepared))
         return(false);
      g_observed[index].ready = true;
      return(finaticObservationsSave());
     }
   if(g_observationPolicyHeld[index])
      return(false);
   if(kind == "partial" || finaticObservationFind(ticket, "partial") >= 0)
     {
      Print("{\"event\":\"fill_unresolved\",\"reason\":\"partial_close_ambiguity\"}");
      g_observationPolicyHeld[index] = true;
      return(false);
     }
   if(!finaticMt4ScopeValid() || !OrderSelect(ticket, SELECT_BY_TICKET) || OrderTicket() != ticket ||
      !finaticIsMarketPositionOrderType(OrderType()) || OrderType() != g_observed[index].type ||
      OrderSymbol() != g_observed[index].symbol || StringLen(OrderSymbol()) == 0 ||
      !MathIsValidNumber(OrderLots()) || OrderLots() <= 0 || MathAbs(OrderLots() - g_observed[index].lots) > 0.00000001)
     {
      Print("{\"event\":\"fill_unresolved\",\"reason\":\"broker_evidence_missing_or_mismatched\"}");
      return(false);
     }
   // A replacement/partial-close comment is broker evidence of ambiguity, not a full fill.
   if(StringFind(OrderComment(), "from #") >= 0 || StringFind(OrderComment(), "to #") >= 0)
      return(false);
   datetime when = kind == "close" ? OrderCloseTime() : OrderOpenTime();
   double price = kind == "close" ? OrderClosePrice() : OrderOpenPrice();
   if(when <= 0 || price <= 0 || !MathIsValidNumber(price) || (kind == "close" && OrderCloseTime() <= 0))
     {
      Print("{\"event\":\"fill_unresolved\",\"reason\":\"execution_time_or_price_missing\"}");
      return(false);
     }
   string side = finaticMt4OrderSide(OrderType());
   if(kind == "close")
      side = side == "buy" ? "sell" : "buy";
   string record = finaticMt4FillEvent(IntegerToString(ticket) + (kind == "close" ? "-close" : ""), ticket, OrderSymbol(), OrderLots(), price, side, when, IntegerToString(g_scopeAccount));
   if(StringLen(record) == 0)
     {
      g_observationPolicyHeld[index] = true; // immutable policy cannot heal on another timer tick
      return(false);
     }
   g_observed[index].evidence = IntegerToString((long)when) + ":" + DoubleToString(price, 8) + ":" + side;
   if(!finaticObservationsSave())
      return(false);
   if(!finaticDurableEnqueue(identity, record, g_policyVersion, g_policyDigest))
      return(false);
   g_observed[index].ready = true;
   return(finaticObservationsSave());
  }

void finaticObligationsTick()
  {
   if(g_journalAppendBlocked || !finaticMt4ScopeValid())
      return;
   if((int)(GetTickCount() - g_poolNextTick) >= 0)
     {
      g_poolNextTick = GetTickCount() + 250;
      if(!finaticObservePool())
         return;
     }
   if((int)(GetTickCount() - g_observationNextTick) < 0)
      return;
   g_fillRetryRound = MathMin(g_fillRetryRound + 1, 6);
   g_observationNextTick = GetTickCount() + (uint)MathMin(30000, 500 * (1 << g_fillRetryRound));
   // Reconcile non-fill changes (SL/TP, pending-order edits) without inventing events.
   g_snapshotPending = true;
   int work = MathMin(16, g_observedCount);
   for(int step = 0; step < work; step++)
     {
      if(g_observationCursor >= g_observedCount)
         g_observationCursor = 0;
      finaticResolveFill(g_observationCursor);
      g_observationCursor++;
      if(g_journalAppendBlocked)
         return;
     }
  }
#endif
