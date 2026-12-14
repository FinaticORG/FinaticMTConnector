// Native API shim only; production functions are injected unchanged except arrays.
#include <string>
#include <vector>
#include <iostream>
#include <sstream>
#include <iomanip>
#include <ctime>
#include <cstdio>
#include <map>
#include <cmath>
bool MathIsValidNumber(double n){return std::isfinite(n);}
using string = std::string;
using datetime = long;
#define FINATIC_UTC_SYNTHETIC_TEST
#define ArraySize(v) ((int)(v).size())
static_assert(sizeof(long) == 8);
bool allocationFail=false, structFail=false, appendFail=false, tailComplete=true;
int StringLen(string s) { return s.size(); }
int StringFind(string s,string sub,int from=0) { auto n=s.find(sub,from); return n==s.npos?-1:(int)n; }
string StringSubstr(string s,int start,int count=-1) { return s.substr(start,count<0?s.npos:count); }
int StringGetCharacter(string s,int at) { return s.at(at); }
void StringReplace(string &s,string from,string to) { size_t p=0; while((p=s.find(from,p))!=s.npos){s.replace(p,from.size(),to);p+=to.size();} }
template<class T> int ArrayResize(std::vector<T>& v,int n) { if(allocationFail)return -1;v.resize(n);return n; }
string IntegerToString(long n){return std::to_string(n);}
string DoubleToString(double n,int digits){std::ostringstream o;o<<std::fixed<<std::setprecision(digits)<<n;return o.str();}
template<class... T> string StringFormat(const char *f,T... args){char out[200];snprintf(out,sizeof(out),f,args...);return out;}
template<class... T> void Print(T... args){}
string server="synthetic-server", FinaticConnectorId="synthetic-connector";
long account=17;
string AccountServer(){return server;}
long AccountNumber(){return account;}
string AccountCurrency(){return "USD";}
double AccountBalance(){return 10;}
double AccountEquity(){return 10;}
double AccountMargin(){return 0;}
double AccountFreeMargin(){return 10;}
struct MqlDateTime{int year,mon,day,hour,min,sec;};
bool TimeToStruct(long t,MqlDateTime &p){if(structFail)return false;auto tm=*gmtime(&t);p={tm.tm_year+1900,tm.tm_mon+1,tm.tm_mday,tm.tm_hour,tm.tm_min,tm.tm_sec};return true;}
string finaticJsonEscape(string s){return s;}
#define OP_BUY 0
#define OP_SELL 1
#define OP_BUYLIMIT 2
#define OP_SELLLIMIT 3
#define OP_BUYSTOP 4
#define OP_SELLSTOP 5
#define SELECT_BY_POS 0
#define MODE_TRADES 0
#define MODE_HISTORY 1
#define FINATIC_STORAGE_FLAGS 0
#define FINATIC_MAX_JSON_INT 9007199254740991
int selected=0, selectionFail=-1, totalCalls=0;
// Synthetic closed-history inventory (page modes only): live terminal order is
// deliberately NOT ticket order.
bool useInv=false;
std::vector<long> invTicket, invOpen, invClose; std::vector<int> invType;
bool race=false;
long opens[2]={1700000000,1700000000};
int OrdersTotal(){return race && ++totalCalls>1?3:2;}
int historyReads=0;bool historyRace=false;
// contentRace: the second (verification) observation sees a changed volume for an
// unchanged ticket and unchanged open/close times.
bool contentRace=false;
bool OrderSelect(int i,int,int pool){selected=i;if(pool==MODE_HISTORY&&(historyRace||contentRace))historyReads++;if(historyRace&&historyReads==(int)invTicket.size()+1)invOpen[0]++;return i!=selectionFail;}
long OrderOpenTime(){return useInv?invOpen[selected]:opens[selected];}
string OrderSymbol(){return useInv&&invType[selected]==6?"":"SYNTH";}
double OrderLots(){return contentRace&&historyReads>(int)invTicket.size()?2:1;}
long OrderTicket(){return useInv?invTicket[selected]:selected+1;}
int OrderType(){return useInv?invType[selected]:(selected==1?OP_BUY:OP_BUYLIMIT);}
double OrderOpenPrice(){return 2;}
double OrderStopLoss(){return 0;}
double OrderTakeProfit(){return 0;}
unsigned int tick=0;
unsigned int GetTickCount(){return tick;}
long currentMs=2000;
int historyTotal=2;
int OrdersHistoryTotal(){return useInv?(int)invTicket.size():historyTotal;}
long brokerNow=1700000010;
long TimeCurrent(){return brokerNow;}
long OrderCloseTime(){return useInv?invClose[selected]:opens[selected]+60;}
double OrderClosePrice(){return 3;}
double OrderProfit(){return 1;}
string OrderComment(){return "synthetic";}
long finaticServerNowMs(){return currentMs;}
bool finaticExtractJsonNonnegativeIntegerField(string s,string key,long,long &out){auto p=s.find("\""+key+"\":");if(p==s.npos)return false;out=std::stol(s.substr(p+key.size()+3));return out>=0;}
bool g_journalAppendBlocked=false;
std::vector<string> disk;
std::map<string,std::vector<string>> frozenDisk;
bool rewriteFail=false;
int existsChecks=0;
bool FileIsExist(string name,int){existsChecks++;return frozenDisk.count(name);}
string finaticStateDigest(string s){return string(48,'a')+StringFormat("%016lx",std::hash<string>{}(s));}
bool finaticRewriteLines(string name,std::vector<string>& rows,int){if(rewriteFail)return false;frozenDisk[name]=rows;return true;}
int eventCount=0,resultCount=0;
string finaticFileName(string kind){return "scoped."+kind;}
bool FileDelete(string name,int){frozenDisk.erase(name);return true;}
long StringToInteger(string s){try{return std::stol(s);}catch(...){return 0;}}
// Raw text of a direct member value (flat synthetic payloads only).
string finaticDirectValueText(string s,string key){string token="\""+key+"\":";auto p=s.find(token);if(p==s.npos)return "";p+=token.size();size_t e=p;if(s[p]=='"'){e=s.find('"',p+1)+1;}else{while(e<s.size()&&s[e]!=','&&s[e]!='}')e++;}return s.substr(p,e-p);}
// Real SHA-256 so the canonical package digest is checked end to end.
#define CRYPT_HASH_SHA256 1
bool cryptFail=false;
static const unsigned int K256[64]={0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
static unsigned int rotr(unsigned int x,int n){return (x>>n)|(x<<(32-n));}
int CryptEncode(int,std::vector<char>& data,std::vector<char>&,std::vector<char>& out){
 if(cryptFail)return 0;
 std::vector<unsigned char> m(data.begin(),data.end());unsigned long long bits=(unsigned long long)m.size()*8;
 m.push_back(0x80);while(m.size()%64!=56)m.push_back(0);for(int i=7;i>=0;i--)m.push_back((bits>>(i*8))&255);
 unsigned int h[8]={0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
 for(size_t c=0;c<m.size();c+=64){unsigned int w[64];for(int i=0;i<16;i++)w[i]=((unsigned int)m[c+4*i]<<24)|(m[c+4*i+1]<<16)|(m[c+4*i+2]<<8)|m[c+4*i+3];
  for(int i=16;i<64;i++){unsigned int s0=rotr(w[i-15],7)^rotr(w[i-15],18)^(w[i-15]>>3),s1=rotr(w[i-2],17)^rotr(w[i-2],19)^(w[i-2]>>10);w[i]=w[i-16]+s0+w[i-7]+s1;}
  unsigned int a=h[0],b=h[1],cc=h[2],d=h[3],e=h[4],f=h[5],g=h[6],hh=h[7];
  for(int i=0;i<64;i++){unsigned int S1=rotr(e,6)^rotr(e,11)^rotr(e,25),ch=(e&f)^(~e&g),t1=hh+S1+ch+K256[i]+w[i],S0=rotr(a,2)^rotr(a,13)^rotr(a,22),mj=(a&b)^(a&cc)^(b&cc),t2=S0+mj;hh=g;g=f;f=e;e=d+t1;d=cc;cc=b;b=a;a=t1+t2;}
  h[0]+=a;h[1]+=b;h[2]+=cc;h[3]+=d;h[4]+=e;h[5]+=f;h[6]+=g;h[7]+=hh;}
 out.clear();for(int i=0;i<8;i++)for(int j=3;j>=0;j--)out.push_back((char)((h[i]>>(j*8))&255));return 32;}
// Durable prepared-record seam (the queue itself has its own behavior suite).
struct DurableShim{string key,record,version,digest;};
std::vector<DurableShim> durable;bool durableFail=false;
int finaticDurableFind(string key){for(int i=0;i<(int)durable.size();i++)if(durable[i].key==key)return i;return -1;}
bool finaticDurableFinish(int){return !durableFail;}
bool finaticDurableEnqueue(string identity,string record,string version,string digest){
 if(durableFail)return false;string key=finaticStateDigest(identity);int existing=finaticDurableFind(key);
 if(existing>=0){if(durable[existing].version==version&&durable[existing].digest==digest&&durable[existing].record!=record){g_journalAppendBlocked=true;return false;}return true;}
 durable.push_back({key,record,version,digest});eventCount++;return true;}
bool finaticJournalTailComplete(string){return tailComplete;}
int finaticReadLines(string name,std::vector<string>& lines){lines=name=="scoped.history-deferred"?disk:frozenDisk[name];return lines.size();}
bool finaticAppendLine(string,string line){if(appendFail)return false;disk.push_back(line);return true;}
string finaticExtractJsonStringField(string s,string key){string token="\""+key+"\":\"";auto p=s.find(token);if(p==s.npos)return "";p+=token.size();return s.substr(p,s.find('"',p)-p);}
string finaticExtractJsonObjectField(string s,string key){string token="\""+key+"\":{";auto p=s.find(token);if(p==s.npos)return "";p+=token.size()-1;int depth=0;for(size_t i=p;i<s.size();i++){if(s[i]=='{')depth++;else if(s[i]=='}'&&--depth==0)return s.substr(p,i-p+1);}return "";}
std::vector<string> g_seenId,g_seenState,g_seenResult;std::map<string,string> results;bool recordFail=false;
int finaticSeenFind(string id){for(int i=0;i<(int)g_seenId.size();i++)if(g_seenId[i]==id)return i;return -1;}
bool finaticResultAdd(string id,string json){if(results.count(id))return true;results[id]=json;resultCount++;return true;}
bool finaticRecordCommandResult(string id,string json){if(recordFail)return false;g_seenId.push_back(id);g_seenState.push_back("S");g_seenResult.push_back(json);return finaticResultAdd(id,json);}
// v1.0.4 snapshot trade mode/server (the snapshot builder shares this source section).
enum ENUM_ACCOUNT_TRADE_MODE{ACCOUNT_TRADE_MODE_DEMO,ACCOUNT_TRADE_MODE_CONTEST,ACCOUNT_TRADE_MODE_REAL};
enum{ACCOUNT_TRADE_MODE};
long AccountInfoInteger(int){return ACCOUNT_TRADE_MODE_DEMO;}
// PRODUCTION_SOURCE
// Synthetic package whose declared digest is computed by the production
// canonical serializer (Python checks those bytes independently with hashlib).
bool synthPolicy(string srv,string version,std::vector<FinaticUtcPeriod> periods){
 string digest=finaticMt4PolicyContentDigest(finaticMt4PolicyCanonical(srv,account,FinaticConnectorId,version,"synthetic-fixture","2026-12-03",periods));
 return finaticMt4SyntheticPolicyInit(srv,account,FinaticConnectorId,version,digest,"synthetic-fixture","2026-12-03",periods);
}
void restart(){
 // Process restart: in-memory caches are gone; journals (seen store, durable
 // records, scan inventories on disk) survive.
 g_scanKey="";g_historyInitialized=false;g_historyObligationCount=0;g_historyObligationIds.clear();g_historyObligationCommands.clear();
 results.clear();finaticMt4HistoryInit();
}
string scanCmd(string id,int seq,int attempt,string fields,long expires=9000){
 return "{\"command_id\":\""+id+"\",\"kind\":\"sync_history\",\"expires_at_ms\":"+std::to_string(expires)+",\"payload\":{"+fields+
  ",\"scan_id\":\"0b6c2f3e-1d2a-4c5b-9e8f-7a6b5c4d3e2f\",\"scan_generation\":4,\"page_seq\":"+std::to_string(seq)+",\"page_attempt\":"+std::to_string(attempt)+"}}";
}
string answer(string cmd,string id){finaticMt4HandleHistoryCommand(cmd,id);return results.count(id)?results[id]:"";}
int pageMode(string mode){
 useInv=true;
 // Terminal order 30,10,20,40. 20 is a balance row; 40 has the zero close sentinel.
 invTicket={30,10,20,40};invType={OP_SELL,OP_BUY,6,OP_BUYLIMIT};
 invOpen={1700050000,1700000000,1699990000,1700060000};invClose={1700050600,1700003600,1699990000,0};
 std::vector<FinaticUtcPeriod> periods={{1699800000,1700200000,7200}};
 if(mode=="page-unresolved")periods={{1699800000,1700040000,7200}};
 if(mode=="page-empty"){invTicket.clear();invType.clear();invOpen.clear();invClose.clear();}
 if(mode=="page-duplicate")invTicket[0]=10;
 if(mode=="page-select-fail")selectionFail=0;
 if(mode=="page-race")historyRace=true;
 if(mode=="page-row-content-race")contentRace=true;
 if(mode=="page-storage-fail")rewriteFail=true;
 if(mode=="page-row-zero")invOpen[3]=0;
 if(mode=="page-minimum"){
  periods={{1,100000,-43200},{100000,100100,7200},{100100,100200,-7200},{100200,250000,50400}};
  invTicket={10,20};invType={OP_BUY,OP_BUY};invOpen={107250,92950};invClose={107250,92950};
 }
 if(mode=="page-local"){
  periods={{1699700000,1700000000,7200},{1700000000,1700300000,10800}};
  // Cutoff wall 1700009000 is in the DST gap: unresolved as UTC, but it
  // remains the legacy server-local filter anchor; the whole page defers.
  brokerNow=1700095400;
 }
 if(mode=="page-local-filter"){
  periods={{1699700000,1700000000,7200},{1700000000,1700300000,10800}};
  brokerNow=1700099000; // local cutoff = 1700012600 -> UTC 1700001800
  invTicket={10,20,30};invType={OP_BUY,OP_BUY,OP_BUY};
  invOpen={1700005000,1700012000,1700013000};invClose={1700005060,1700012060,1700013060};
 }
 if(mode=="page-unresolved-row"){
  periods={{1699800000,1700000000,10800},{1700000000,1700200000,7200}};
  // open is ambiguous, close is not: minimum resolves, but row conversion
  // must still withhold the WHOLE page, even with a resolved earlier row.
  invTicket={10,20};invType={OP_BUY,OP_BUY};
  invOpen={1699900000,1700009000};invClose={1699900060,1700020000};
 }
 if(mode=="page-policy-off")return std::cout<<finaticMt4HistoryInit()<<" "<<answer(scanCmd("c1",0,1,"\"initial\":true,\"max_rows\":2,\"history_phase\":\"orders\",\"deal_offset\":0,\"order_offset\":0"),"c1")<<"\n",0;
 synthPolicy(server,"synthetic-v1",periods);
 finaticMt4HistoryInit();
 string first="\"initial\":true,\"max_rows\":2,\"lookback_days\":365,\"history_phase\":\"orders\",\"deal_offset\":0,\"order_offset\":0";
 if(mode=="page-legacy-total")first+=",\"order_total\":7";
 if(mode=="page-deal-total")first+=",\"deal_total\":3"; // MT4 has no deals
 if(mode=="page-offset")first="\"initial\":true,\"max_rows\":2,\"history_phase\":\"orders\",\"deal_offset\":0,\"order_offset\":9";
 if(mode=="page-incremental" || mode=="page-local" || mode=="page-local-filter")first="\"initial\":false,\"max_rows\":3,\"lookback_days\":1,\"from_timestamp_ms\":1700045000000";
 if(mode=="page-late-freeze"){std::cout<<answer(scanCmd("c2",1,1,"\"initial\":true,\"max_rows\":2,\"history_phase\":\"orders\",\"deal_offset\":0,\"order_offset\":2,\"order_total\":4"),"c2")<<"\n"<<eventCount<<" "<<frozenDisk.size()<<"\n";return 0;}
 if(mode=="page-crash"){
  recordFail=true;
  string lost=answer(scanCmd("c1",0,1,first),"c1");
  std::cout<<g_journalAppendBlocked<<" "<<eventCount<<" "<<(lost=="")<<"\n";
  // Restart with the latch cleared by operator recovery, policy no longer
  // resolvable: the prepared page still answers "ok" with its original bytes.
  g_journalAppendBlocked=false;recordFail=false;g_policyReady=false;restart();
  string again=answer(scanCmd("c1",0,1,first),"c1");
  std::cout<<again<<"\n"<<durable.size()<<" "<<eventCount<<"\n"<<durable[0].record<<"\n";return 0;
 }
 string r0=answer(scanCmd("c1",0,1,first),"c1");
 std::cout<<r0<<"\n"<<(durable.empty()?"":durable.back().record)<<"\n";
 if(mode!="page-flow"&&mode!="page-policy-change"&&mode!="page-corrupt"&&mode!="page-window-change"&&mode!="page-redelivery"){
  int inventories=0;for(auto &f:frozenDisk)if(f.first.find("history-scan-")!=string::npos&&f.first.find("history-scan-index")==string::npos)inventories++;
  std::cout<<eventCount<<" "<<g_journalAppendBlocked<<"\n";
  if(mode=="page-row-content-race"||mode=="page-deal-total")std::cout<<inventories<<"\n";
  return 0;}
 // The live terminal changes between pages: a new older-ticket row, moved times,
 // reversed order. Later pages must still come from the frozen inventory.
 invTicket={5,40,20,10,30};invType={OP_BUY,OP_BUYLIMIT,6,OP_BUY,OP_SELL};
 invOpen={1700070000,1700060000,1699990000,1700000000,1700050000};invClose={1700070060,0,1699990000,1700003600,1700099999};
 if(mode=="page-policy-change"){
  // A rebuilt EA with a different reviewed package mid-scan.
  g_policyInitialized=false;g_policyReady=false;synthPolicy(server,"synthetic-v2",periods);
 }
 if(mode=="page-corrupt"){for(auto &f:frozenDisk)if(f.first.find("history-scan-")!=string::npos&&f.first.find("index")==string::npos)f.second[1]+="x";}
 restart();
 string next="\"initial\":true,\"max_rows\":2,\"lookback_days\":365,\"history_phase\":\"orders\",\"deal_offset\":0,\"order_offset\":2,\"order_total\":4";
 if(mode=="page-window-change")next="\"initial\":true,\"max_rows\":3,\"history_phase\":\"orders\",\"deal_offset\":0,\"order_offset\":2,\"order_total\":4";
 if(mode=="page-redelivery"){
  // Change policy, inventory AND expiry between delivery and redelivery.
  g_policyInitialized=false;g_policyReady=false;periods[0].offsetSeconds=10800;synthPolicy(server,"synthetic-v2",periods);currentMs=10000;
  string replay=answer(scanCmd("c1",0,1,first),"c1");
  std::cout<<(r0==replay)<<" "<<durable.size()<<" "<<eventCount<<" "<<g_journalAppendBlocked<<"\n"<<replay<<"\n";return 0;
 }
 string r1=answer(scanCmd("c2",1,1,next),"c2");
 std::cout<<r1<<"\n"<<(durable.size()>1?durable.back().record:"")<<"\n";
 // Lost ACK + restart: the stored answer and the prepared page are re-reported, not rebuilt.
 restart();
 string again=answer(scanCmd("c2",1,1,next),"c2");
 std::cout<<(again==r1)<<" "<<durable.size()<<" "<<eventCount<<" "<<g_journalAppendBlocked<<"\n";
 return 0;
}
int main(int argc,char **argv){
 string mode=argv[1]; long ms=99;
 if(mode.rfind("page",0)==0)return pageMode(mode);
 if(mode.rfind("policy-digest",0)==0){
  std::vector<FinaticUtcPeriod> periods={{1699800000,1700000000,10800},{1700000000,1700200000,7200}};
  string canonical=finaticMt4PolicyCanonical("Synthetic-Server",17,"synthetic-connector","synthetic-v1","synthetic-fixture","2026-12-03",periods);
  string digest=finaticMt4PolicyContentDigest(canonical);
  if(mode=="policy-digest"){std::cout<<digest<<"\n"<<canonical;return 0;}
  server="Synthetic-Server";
  string declared=digest;string version="synthetic-v1";
  if(mode=="policy-digest-wrong")declared[0]=declared[0]=='0'?'1':'0';
  if(mode=="policy-digest-field")version="synthetic-v2"; // digest of v1 content
  if(mode=="policy-digest-text")server="Synthetic-Server\n";
  if(mode=="policy-digest-crypt")cryptFail=true;
  std::cout<<finaticMt4SyntheticPolicyInit(server,17,"synthetic-connector",version,declared,"synthetic-fixture","2026-12-03",periods)<<" "<<g_policyReady<<" "<<g_policyDiagnostic<<"\n";return 0;
 }
 if(mode.rfind("scan",0)==0){
  // Server-issued scan identity v1 echo fields; a redelivery follows a lost ACK and restart.
  string payload="{\"history_phase\":\"deals\",\"deal_offset\":80,\"scan_id\":\"0b6c2f3e-1d2a-4c5b-9e8f-7a6b5c4d3e2f\",\"scan_generation\":2,\"page_seq\":1,\"page_attempt\":3}";
  if(mode=="scan-partial")payload="{\"deal_offset\":80,\"scan_id\":\"s1\",\"scan_generation\":2,\"page_seq\":1}";
  if(mode=="scan-token")payload="{\"scan_id\":\"bad id\",\"scan_generation\":2,\"page_seq\":1,\"page_attempt\":1}";
  string expiry=mode=="scan-expired"?"\"expires_at_ms\":1000,":mode=="scan-missing-expiry"?"":"\"expires_at_ms\":9000,";
  string cmd="{\"command_id\":\"c1\",\"kind\":\"sync_history\","+expiry+"\"payload\":"+payload+"}";
  std::vector<FinaticUtcPeriod> scanPeriods={{1699800000,1700200000,7200}};
  if(mode=="scan-verified")synthPolicy(server,"synthetic-v1",scanPeriods);
  if(mode=="scan-scope")synthPolicy(server+"-other","synthetic-v1",scanPeriods);
  if(mode=="scan-record-fail")recordFail=true;
  bool initialized=finaticMt4HistoryInit();
  bool handled=finaticMt4HandleHistoryCommand(cmd,"c1");
  string first=results.count("c1")?results["c1"]:"";
  results.erase("c1");
  g_historyInitialized=false;g_historyObligationCount=0;g_historyObligationIds.clear();g_historyObligationCommands.clear();
  bool reinit=finaticMt4HistoryInit();
  // State changes between answer and redelivery: only the seen-store fence can
  // keep the answer byte-identical (a fresh decision would differ or hold).
  if(mode=="scan-redeliver-expired"||mode=="scan-redeliver-both")currentMs=10000;
  if(mode=="scan-redeliver-verified"||mode=="scan-redeliver-both")synthPolicy(server,"synthetic-v1",scanPeriods);
  bool again=finaticMt4HandleHistoryCommand(cmd,"c1");
  finaticMt4HistoryTick();
  string second=results.count("c1")?results["c1"]:"";
  std::cout<<initialized<<" "<<handled<<" "<<reinit<<" "<<again<<" "<<disk.size()<<" "<<g_historyObligationCount<<" "<<resultCount<<" "<<eventCount<<" "<<g_journalAppendBlocked<<" "<<(first==second)<<"\n"<<first<<"\n";
  if(mode.rfind("scan-redeliver",0)==0)std::cout<<g_seenId.size()<<" "<<second<<"\n";
  return 0;
 }
 if(mode.rfind("history",0)==0){
  string cmd="{\"command_id\":\"h1\",\"kind\":\"sync_history\",\"expires_at_ms\":1,\"payload\":{\"order_offset\":0}}";
  if(mode=="history-cadence" || mode.rfind("history-freeze",0)==0)cmd="{\"command_id\":\"h1\",\"kind\":\"sync_history\",\"expires_at_ms\":9000}";
  if(mode=="history-tail")tailComplete=false;
  bool initialized=finaticMt4HistoryInit();
  if(mode=="history-allocation")allocationFail=true;
  if(mode=="history-append")appendFail=true;
  if(mode=="history-scope")account++;
  bool handled=finaticMt4HandleHistoryCommand(cmd,"h1");
  if(mode=="history-cadence"){
   finaticMt4HistoryTick();int first=existsChecks;
   for(int i=0;i<100;i++){tick+=100;finaticMt4HistoryTick();}
   tick+=60000;finaticMt4HistoryTick();
   std::cout<<first<<" "<<existsChecks<<" "<<frozenDisk.size()<<" "<<g_historyRetryMs<<"\n";return 0;
  }
  if(mode=="history-backoff"){
   finaticMt4HistoryTick();tick=1999;finaticMt4HistoryTick();tick=2000;finaticMt4HistoryTick();std::cout<<existsChecks<<" "<<g_historyRetryMs/1000<<" ";
   for(int i=0;i<10;i++){tick+=60000;finaticMt4HistoryTick();}
   std::cout<<g_historyRetryMs<<"\n";return 0;
  }
  if(mode.rfind("history-freeze",0)==0){
   string first,second;
   if(mode=="history-freeze-selection")selectionFail=0;
   if(mode=="history-freeze-append")rewriteFail=true;
   if(mode=="history-freeze-expiry")currentMs=9999;
   bool a=finaticMt4HistoryFreeze(0,first);
   if(mode=="history-freeze-corrupt" && !frozenDisk.empty())frozenDisk.begin()->second[0]+="x";
   opens[0]+=999;historyTotal=1;currentMs=9999;
   if(mode=="history-freeze"){g_historyInitialized=false;g_historyObligationCount=0;g_historyObligationIds.clear();g_historyObligationCommands.clear();if(!finaticMt4HistoryInit())return 2;}
   bool b=finaticMt4HistoryFreeze(0,second);
   std::cout<<a<<" "<<b<<" "<<(first==second)<<" "<<frozenDisk.size()<<" "<<g_journalAppendBlocked<<"\n";
   if(mode=="history-freeze")std::cout<<first<<"\n";return 0;
  }
  finaticMt4HistoryTick();
  if(mode=="history-conflict")finaticMt4HandleHistoryCommand(cmd+" ","h1");
  if(mode!="history"){std::cout<<g_journalAppendBlocked<<" "<<eventCount<<" "<<resultCount<<"\n";return 0;}
  finaticMt4HandleHistoryCommand(cmd,"h1");
  std::cout<<initialized<<" "<<handled<<" "<<disk.size()<<" "<<g_historyObligationCount<<" "<<eventCount<<" "<<resultCount<<"\n";
  g_historyInitialized=false;g_historyObligationCount=0;g_historyObligationIds.clear();g_historyObligationCommands.clear();
  bool recovered=finaticMt4HistoryInit();finaticMt4HandleHistoryCommand(cmd,"h1");
  finaticMt4HistoryTick();
  std::cout<<recovered<<" "<<disk.size()<<" "<<g_historyObligationCount<<" "<<g_journalAppendBlocked<<"\n";return 0;
 }
 if(mode=="missing"){
  bool initialized=finaticMt4PolicyInit();bool ok=finaticMt4UtcMilliseconds(1700000000,false,ms);long zero=99;bool sentinel=finaticMt4UtcMilliseconds(0,true,zero);
  std::cout<<initialized<<" "<<ok<<" "<<ms<<" "<<sentinel<<" "<<zero<<" "<<g_policyDiagnostic<<"\n"<<finaticUtcIso(1700000000)<<"\n";return 0;
 }
 std::vector<FinaticUtcPeriod> periods={{1699800000,1700200000,7200}};
 long wall=1700000000;
 if(mode=="fold" || mode=="metadata-fold") {periods={{1699800000,1700000000,10800},{1700000000,1700200000,7200}};wall+=9000;}
 if(mode=="gap") {periods={{1699800000,1700000000,7200},{1700000000,1700200000,10800}};wall+=9000;}
 if(mode=="partial")periods={{1699950000,1700050000,7200}};
 if(mode=="invalid")periods[0].offsetSeconds=60000;
 if(mode=="allocation")allocationFail=true;
 synthPolicy(server,"synthetic-v1",periods);
 if(mode.rfind("fill",0)==0){
  if(mode=="fill-zero")wall=0;
  if(mode=="fill-missing-policy")g_policyReady=false;
  string symbol=mode=="fill-symbol"?"":"SYNTH";
  double price=mode=="fill-price"?0:1.23456789;
  std::cout<<finaticMt4FillEvent("1",1,symbol,0.12345678,price,"sell",wall,"17")<<"\n";return 0;
 }
 if(mode.rfind("metadata",0)==0){
  std::vector<datetime> op={1700086400,1700000000},cl={1700086460,0};string metadata;
  if(mode=="metadata-fold"){op={wall};cl={0};std::cout<<finaticMt4HistoryMetadata(0,op,cl,metadata)<<" "<<metadata<<"\n";return 0;}
  std::cout<<finaticMt4HistoryMetadata(0,op,cl,metadata)<<" "<<metadata<<"\n";
  op.clear();cl.clear();std::cout<<finaticMt4HistoryMetadata(0,op,cl,metadata)<<" "<<metadata<<"\n";
  op={1700000000,0};cl={0,0};std::cout<<finaticMt4HistoryMetadata(0,op,cl,metadata)<<" "<<metadata<<"\n";return 0;
 }
 if(mode=="server")server+="-wrong";
 if(mode=="account")account++;
 if(mode=="connector")FinaticConnectorId+="-wrong";
 if(mode=="frozen"){
  periods[0].offsetSeconds=1234;
  std::cout<<finaticMt4SyntheticPolicyInit(server,account,FinaticConnectorId,"v2",string(64,'b'),"fixture","2026-12-03",periods)<<" ";
 }
 if(mode.rfind("snapshot",0)==0){
  if(mode=="snapshot-zero")opens[0]=0;
  if(mode=="snapshot-selection")selectionFail=0;
  if(mode=="snapshot-struct")structFail=true;
  if(mode=="snapshot-race")race=true;
  std::cout<<finaticBuildSnapshotInnerPayload()<<"\n";return 0;
 }
 bool ok=finaticMt4UtcMilliseconds(wall,false,ms);
 std::cout<<ok<<" "<<ms<<" "<<g_policyDiagnostic<<"\n"<<finaticUtcIso(wall)<<"\n";
}
