// Reviewed compile-time packages only. The production allowlist is deliberately EMPTY.
// An observation of one quote is not evidence of a validity interval.
#ifndef FINATIC_VERIFIED_POLICY_MQH
#define FINATIC_VERIFIED_POLICY_MQH
#include "FinaticUtcPolicy.mqh"

FinaticUtcPeriod g_policyPeriods[];
string g_policyVersion = "";
string g_policyDigest = "";
string g_policyProvenance = "";
string g_policyEvidenceDate = "";
string g_policyServer = "";
string g_policyConnector = "";
long g_policyAccount = 0;
bool g_policyInitialized = false;
bool g_policyReady = false;
string g_policyDiagnostic = "policy_missing";

bool finaticMt4PolicyScopeValid()
  {
   if(!g_policyReady)
      return(false);
   if(AccountServer() != g_policyServer || AccountNumber() != g_policyAccount ||
      FinaticConnectorId != g_policyConnector)
     {
      g_policyDiagnostic = "policy_wrong_scope";
      return(false);
     }
   return(true);
  }

bool finaticMt4PolicyInit()
  {
   if(g_policyInitialized)
      return(finaticMt4PolicyScopeValid());
   g_policyInitialized = true;
   g_policyServer = AccountServer();
   g_policyAccount = AccountNumber();
   g_policyConnector = FinaticConnectorId;
   // REAL PACKAGE ALLOWLIST: EMPTY. Activation requires reviewed source changes
   // binding exact server/account/connector, version, SHA-256 of canonical content,
   // provenance and evidence date. Never load policy from inputs/files/network.
   g_policyDiagnostic = "policy_missing";
   return(false);
  }

// Synthetic-only seam, absent from production compilation. Deliberately no
// generic production installer: a future real package must receive source review.
#ifdef FINATIC_UTC_SYNTHETIC_TEST
bool finaticMt4SyntheticPolicyInit(string server, long account, string connector,
                                 string version, string digest, string provenance,
                                 string evidenceDate, FinaticUtcPeriod &periods[])
  {
   if(g_policyInitialized)
      return(false);
   g_policyInitialized = true;
   g_policyDiagnostic = "policy_invalid";
   int count = ArraySize(periods);
   if(server == "" || account <= 0 || connector == "" || version == "" ||
      StringLen(digest) != 64 || provenance == "" || evidenceDate == "" || count == 0)
      return(false);
   for(int i = 0; i < count; i++)
     {
      if(periods[i].startUtc <= 0 || periods[i].endUtc <= periods[i].startUtc ||
         periods[i].endUtc > FINATIC_UTC_MAX_SECONDS ||
         periods[i].offsetSeconds < FINATIC_UTC_MIN_OFFSET ||
         periods[i].offsetSeconds > FINATIC_UTC_MAX_OFFSET ||
         (i > 0 && periods[i].startUtc < periods[i-1].endUtc))
         return(false);
     }
   if(ArrayResize(g_policyPeriods, count) != count)
      return(false);
   for(int j = 0; j < count; j++)
      g_policyPeriods[j] = periods[j];
   g_policyServer = server;
   g_policyAccount = account;
   g_policyConnector = connector;
   g_policyVersion = version;
   g_policyDigest = digest;
   g_policyProvenance = provenance;
   g_policyEvidenceDate = evidenceDate;
   g_policyReady = true;
   g_policyDiagnostic = "ok";
   return(finaticMt4PolicyScopeValid());
  }
#endif

// Diagnostics only: the existing primitive remains the sole conversion authority.
string finaticMt4UtcFailure(long wall)
  {
   int count = ArraySize(g_policyPeriods);
   if(count <= 0)
      return("policy_missing");
   if(wall <= FINATIC_UTC_MAX_OFFSET || wall > FINATIC_UTC_MAX_SECONDS + FINATIC_UTC_MIN_OFFSET)
      return("time_invalid");
   long covered = wall - FINATIC_UTC_MAX_OFFSET;
   int matches = 0;
   for(int i = 0; i < count; i++)
     {
      long start = g_policyPeriods[i].startUtc;
      long end = g_policyPeriods[i].endUtc;
      long offset = g_policyPeriods[i].offsetSeconds;
      if(start <= 0 || end <= start || end > FINATIC_UTC_MAX_SECONDS ||
         offset < FINATIC_UTC_MIN_OFFSET || offset > FINATIC_UTC_MAX_OFFSET ||
         (i > 0 && start < g_policyPeriods[i-1].endUtc))
         return("policy_invalid");
      if(start <= covered && end > covered)
         covered = end;
      long candidate = wall - offset;
      if(candidate >= start && candidate < end)
         matches++;
     }
   if(covered <= wall - FINATIC_UTC_MIN_OFFSET)
      return("policy_incomplete_coverage");
   if(matches > 1)
      return("time_fold");
   if(matches == 0)
      return("time_gap");
   return("policy_invalid");
  }

bool finaticMt4UtcMilliseconds(datetime serverTime, bool allowZeroSentinel, long &milliseconds)
  {
   milliseconds = 0;
   // Metadata zero means 'not specified', not a broker wall time.
   if(serverTime == 0 && allowZeroSentinel)
      return(true);
   if(!finaticMt4PolicyScopeValid())
      return(false);
   if(!finaticVerifiedUtcMilliseconds((long)serverTime, g_policyPeriods,
                                     ArraySize(g_policyPeriods), false, milliseconds))
     {
      g_policyDiagnostic = finaticMt4UtcFailure((long)serverTime);
      return(false);
     }
   g_policyDiagnostic = "ok";
   return(true);
  }
#endif
