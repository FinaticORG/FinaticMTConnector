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

// Package content binding (format v1). The declared package digest is the
// lowercase hex SHA-256 of these exact ASCII bytes; one LF ends every line:
//   finatic-mt4-utc-policy/v1
//   server=<s> account=<n> connector=<c> version=<v> provenance=<p> evidence_date=<d>
//   (one key per line, in that order), then one line per period, ascending:
//   period=<start_utc_s>,<end_utc_s>,<offset_s>
// Text fields: printable ASCII (0x20-0x7E), non-empty. Anything else: no package.
bool finaticMt4PolicyTextField(string value)
  {
   int length = StringLen(value);
   if(length < 1 || length > 256)
      return(false);
   for(int position = 0; position < length; position++)
     {
      int character = StringGetCharacter(value, position);
      if(character < 32 || character > 126)
         return(false);
     }
   return(true);
  }

string finaticMt4PolicyCanonical(string server, long account, string connector,
                                 string version, string provenance, string evidenceDate,
                                 FinaticUtcPeriod &periods[])
  {
   int count = ArraySize(periods);
   if(!finaticMt4PolicyTextField(server) || account <= 0 || !finaticMt4PolicyTextField(connector) ||
      !finaticMt4PolicyTextField(version) || !finaticMt4PolicyTextField(provenance) ||
      !finaticMt4PolicyTextField(evidenceDate) || count < 1)
      return("");
   string canonical = "finatic-mt4-utc-policy/v1\n";
   canonical += "server=" + server + "\n";
   canonical += "account=" + IntegerToString(account) + "\n";
   canonical += "connector=" + connector + "\n";
   canonical += "version=" + version + "\n";
   canonical += "provenance=" + provenance + "\n";
   canonical += "evidence_date=" + evidenceDate + "\n";
   for(int index = 0; index < count; index++)
      canonical += "period=" + IntegerToString(periods[index].startUtc) + "," +
                   IntegerToString(periods[index].endUtc) + "," +
                   IntegerToString(periods[index].offsetSeconds) + "\n";
   return(canonical);
  }

// Lowercase hex SHA-256 of the canonical ASCII bytes; "" when not computable.
string finaticMt4PolicyContentDigest(string canonical)
  {
   int length = StringLen(canonical);
   if(length < 1 || length > 1000000)
      return("");
   char bytes[];
   if(ArrayResize(bytes, length) != length)
      return("");
   for(int index = 0; index < length; index++)
     {
      int character = StringGetCharacter(canonical, index);
      if(character != 10 && (character < 32 || character > 126))
         return("");
      bytes[index] = (char)character;
     }
   char empty[];
   char hash[];
   if(CryptEncode(CRYPT_HASH_SHA256, bytes, empty, hash) != 32 || ArraySize(hash) != 32)
      return("");
   string digest = "";
   for(int hashIndex = 0; hashIndex < 32; hashIndex++)
      digest += StringFormat("%02x", (int)hash[hashIndex] & 255);
   return(digest);
  }

// Synthetic-only seam, absent from production compilation. Deliberately no
// generic production installer: a future real package must receive source review
// and must pass the same canonical-content digest check before it is trusted.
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
   // The declared digest must bind the exact canonical package content.
   string canonical = finaticMt4PolicyCanonical(server, account, connector, version,
                                                provenance, evidenceDate, periods);
   if(canonical == "" || digest != finaticMt4PolicyContentDigest(canonical))
      return(false);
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
