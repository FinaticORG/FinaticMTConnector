// Mechanical conversion only. The caller supplies a verified, scoped, immutable
// table. No broker policy is inferred here. Empty/partial/ambiguous tables fail.
#ifndef FINATIC_UTC_POLICY_MQH
#define FINATIC_UTC_POLICY_MQH

#define FINATIC_UTC_MAX_SECONDS 32535215999
#define FINATIC_UTC_MIN_OFFSET -43200
#define FINATIC_UTC_MAX_OFFSET 50400

struct FinaticUtcPeriod
  {
   long startUtc;
   long endUtc;
   long offsetSeconds;
  };

// Require the complete possible-UTC window, not merely one matching period.
// Otherwise a missing adjacent DST period can hide a second valid candidate.
bool finaticResolveVerifiedUtc(long serverSeconds, FinaticUtcPeriod &periods[], int count, long &utcSeconds)
  {
   utcSeconds = 0;
   if(count <= 0 || count != ArraySize(periods) || serverSeconds <= FINATIC_UTC_MAX_OFFSET ||
      serverSeconds > FINATIC_UTC_MAX_SECONDS + FINATIC_UTC_MIN_OFFSET)
      return(false);
   long windowStart = serverSeconds - FINATIC_UTC_MAX_OFFSET;
   long windowEnd = serverSeconds - FINATIC_UTC_MIN_OFFSET;
   long coveredUntil = windowStart;
   int matches = 0;
   long candidate = 0;
   for(int index = 0; index < count; index++)
     {
      long start = periods[index].startUtc;
      long end = periods[index].endUtc;
      long offset = periods[index].offsetSeconds;
      if(start <= 0 || end <= start || end > FINATIC_UTC_MAX_SECONDS ||
         offset < FINATIC_UTC_MIN_OFFSET || offset > FINATIC_UTC_MAX_OFFSET)
         return(false);
      if(index > 0 && start < periods[index - 1].endUtc)
         return(false); // includes unsorted or overlapping periods
      if(start <= coveredUntil && end > coveredUntil)
         coveredUntil = end;
      long possibleUtc = serverSeconds - offset;
      if(possibleUtc >= start && possibleUtc < end)
        {
         matches++;
         candidate = possibleUtc;
        }
     }
   if(coveredUntil <= windowEnd || matches != 1)
      return(false);
   utcSeconds = candidate;
   return(true);
  }

bool finaticVerifiedUtcMilliseconds(long serverSeconds, FinaticUtcPeriod &periods[], int count, bool allowZeroSentinel, long &milliseconds)
  {
   milliseconds = 0;
   if(serverSeconds == 0 && allowZeroSentinel)
      return(true);
   long utcSeconds = 0;
   if(!finaticResolveVerifiedUtc(serverSeconds, periods, count, utcSeconds))
      return(false);
   // Bounded above by FINATIC_UTC_MAX_SECONDS, so signed 64-bit ms cannot overflow.
   milliseconds = utcSeconds * 1000;
   return(true);
  }
#endif
