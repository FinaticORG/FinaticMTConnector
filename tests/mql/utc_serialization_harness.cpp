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
bool race=false;
long opens[2]={1700000000,1700000000};
int OrdersTotal(){return race && ++totalCalls>1?3:2;}
bool OrderSelect(int i,int,int){selected=i;return i!=selectionFail;}
long OrderOpenTime(){return opens[selected];}
string OrderSymbol(){return "SYNTH";}
double OrderLots(){return 1;}
int OrderTicket(){return selected+1;}
int OrderType(){return selected==1?OP_BUY:OP_BUYLIMIT;}
double OrderOpenPrice(){return 2;}
double OrderStopLoss(){return 0;}
double OrderTakeProfit(){return 0;}
unsigned int tick=0;
unsigned int GetTickCount(){return tick;}
long currentMs=2000;
int historyTotal=2;
int OrdersHistoryTotal(){return historyTotal;}
long TimeCurrent(){return 1700000010;}
long OrderCloseTime(){return opens[selected]+60;}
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
bool finaticJournalTailComplete(string){return tailComplete;}
int finaticReadLines(string name,std::vector<string>& lines){lines=name=="scoped.history-deferred"?disk:frozenDisk[name];return lines.size();}
bool finaticAppendLine(string,string line){if(appendFail)return false;disk.push_back(line);return true;}
string finaticExtractJsonStringField(string s,string key){string token="\""+key+"\":\"";auto p=s.find(token);if(p==s.npos)return "";p+=token.size();return s.substr(p,s.find('"',p)-p);}
string finaticExtractJsonObjectField(string s,string key){string token="\""+key+"\":{";auto p=s.find(token);if(p==s.npos)return "";p+=token.size()-1;int depth=0;for(size_t i=p;i<s.size();i++){if(s[i]=='{')depth++;else if(s[i]=='}'&&--depth==0)return s.substr(p,i-p+1);}return "";}
std::vector<string> g_seenId,g_seenState,g_seenResult;std::map<string,string> results;bool recordFail=false;
int finaticSeenFind(string id){for(int i=0;i<(int)g_seenId.size();i++)if(g_seenId[i]==id)return i;return -1;}
bool finaticResultAdd(string id,string json){if(results.count(id))return true;results[id]=json;resultCount++;return true;}
bool finaticRecordCommandResult(string id,string json){if(recordFail)return false;g_seenId.push_back(id);g_seenState.push_back("S");g_seenResult.push_back(json);return finaticResultAdd(id,json);}
// PRODUCTION_SOURCE
int main(int argc,char **argv){
 string mode=argv[1]; long ms=99;
 if(mode.rfind("scan",0)==0){
  // Server-issued scan identity v1 echo fields; a redelivery follows a lost ACK and restart.
  string payload="{\"history_phase\":\"deals\",\"deal_offset\":80,\"scan_id\":\"0b6c2f3e-1d2a-4c5b-9e8f-7a6b5c4d3e2f\",\"scan_generation\":2,\"page_seq\":1,\"page_attempt\":3}";
  if(mode=="scan-partial")payload="{\"deal_offset\":80,\"scan_id\":\"s1\",\"scan_generation\":2,\"page_seq\":1}";
  if(mode=="scan-token")payload="{\"scan_id\":\"bad id\",\"scan_generation\":2,\"page_seq\":1,\"page_attempt\":1}";
  string expiry=mode=="scan-expired"?"\"expires_at_ms\":1000,":mode=="scan-missing-expiry"?"":"\"expires_at_ms\":9000,";
  string cmd="{\"command_id\":\"c1\",\"kind\":\"sync_history\","+expiry+"\"payload\":"+payload+"}";
  std::vector<FinaticUtcPeriod> scanPeriods={{1699800000,1700200000,7200}};
  if(mode=="scan-verified")finaticMt4SyntheticPolicyInit(server,account,FinaticConnectorId,"synthetic-v1",string(64,'a'),"synthetic-fixture","2026-12-03",scanPeriods);
  if(mode=="scan-scope")finaticMt4SyntheticPolicyInit(server+"-other",account,FinaticConnectorId,"synthetic-v1",string(64,'a'),"synthetic-fixture","2026-12-03",scanPeriods);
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
  if(mode=="scan-redeliver-verified"||mode=="scan-redeliver-both")finaticMt4SyntheticPolicyInit(server,account,FinaticConnectorId,"synthetic-v1",string(64,'a'),"synthetic-fixture","2026-12-03",scanPeriods);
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
 finaticMt4SyntheticPolicyInit(server,account,FinaticConnectorId,"synthetic-v1",string(64,'a'),"synthetic-fixture","2026-12-03",periods);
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
