// Synthetic MQL filesystem API only. Production functions are inserted below.
#include <cassert>
#include <cstdint>
#include <map>
#include <string>
#include <vector>
#include <algorithm>
using string = std::u16string;
using uint = unsigned int;
using ulong = unsigned long;
constexpr int FILE_READ=1, FILE_WRITE=2, FILE_TXT=4, FILE_UNICODE=8,
 FILE_SHARE_READ=16, FILE_SHARE_WRITE=32, FILE_BIN=64, FILE_REWRITE=128,
 INVALID_HANDLE=-1;
constexpr int FINATIC_STORAGE_FLAGS=0;
// SEEK_END comes from the C runtime, as in the MQL API.
constexpr int FINATIC_MAX_OUTBOX_EVENTS=5000, FINATIC_MAX_OUTBOX_BYTES=8000000;
std::map<string, std::vector<unsigned char>> disk;
struct Handle { string name; int flags; long pos; };
std::map<int,Handle> handles;
int nextHandle=1, writes=0, flushes=0, syncs=0, loads=0, error=0;
bool failOpen=false, failSeek=false, failRead=false, failSize=false;
long shortWrite=-1;
int failWriteAt=0, dispatches=0, timers=0;
bool failMove=false, failTextRead=false;
long responseAck=-1;
std::vector<string> responseCommands={u"c1",u"c2"}, responseResultAcks;
long g_ackedSeq=0, g_serverOffsetMs=0;
int g_resCount=0, g_seenCount=0, g_seenFileLines=0, g_holdMs=0, g_nextMs=0;
string g_epoch=u"epoch";
std::vector<string> g_resId, g_resJson, g_seenId, g_seenState, g_seenResult;
constexpr int FINATIC_MAX_SEEN=500, FINATIC_PROTO=1, FINATIC_MAX_NEXT_MS=30000;
constexpr long FINATIC_MAX_JSON_INT=9007199254740990;
constexpr int INIT_FAILED=1, INIT_SUCCEEDED=0, FINATIC_TIMER_MS=100;
string FINATIC_CONNECTOR_VERSION=u"fixture", FinaticIngestUrl=u"https://fixture", g_webRequestAllowlistOrigin;
#define MathMax(a,b) ((a)>(b)?(a):(b))
#define MathMin(a,b) ((a)<(b)?(a):(b))
void MathSrand(int) {}
int MathRand() {return 7;}
long TimeGMT() {return 1;}
long finaticServerNowMs() {return 1000;}
// Lifecycle integration is exercised by separate durable/UTC suites.
bool finaticMt4PolicyInit() {return false;}
bool finaticObservationsInit() {return true;}
bool finaticMt4HistoryInit() {return true;}
void finaticMt4StorageClose() {}
bool finaticSyncSelfTest() {return true;}
bool finaticValidateConfiguration() {return true;}
string finaticTrimBaseUrl(string s) {return s;}
string finaticExtractWebRequestAllowlistOrigin(string s) {return s;}
void finaticWarnIfIngestUrlUsesCustomPort() {}
bool EventSetMillisecondTimer(int) {timers++;return true;}
void EventSetTimer(int) {timers++;}
void finaticDispatchCommand(string commandObject,string commandId);
string finaticJsonEscape(string s) {return s;}
string finaticExtractJsonStringField(string object,string field) {return object;}
bool finaticExtractJsonNonnegativeIntegerField(string,string,long,long &value) {value=100000;return true;}
void StringTrimLeft(string&) {}
void StringTrimRight(string&) {}
bool finaticIsExactJsonObject(string) {return true;}
long finaticDirectInteger(string,string key,long fallback) {return key==u"acked_seq" ? responseAck:fallback;}
string finaticDirectValueText(string,string key) {return key;}
int finaticParseStringArray(string,std::vector<string> &a) {a=responseResultAcks;return a.size();}
int finaticParseObjectArray(string,std::vector<string> &a) {a=responseCommands;return a.size();}
void finaticApplyNextDelay(int) {}
long StringToInteger(string s) {return std::stol(std::string(s.begin(),s.end()));}
long g_nextSeq=1, g_obBytes=0, g_obDropped=0;
int g_obCount=0;
bool g_snapshotPending=false, g_syncBusy=false, g_journalAppendBlocked=false;
uint g_nextDueTick=0;
string g_filePrefix=u"finatic_testconn", g_syncUrl=u"", FinaticConnectorId=u"testconn";
std::vector<long> g_obSeq;
std::vector<string> g_obRec;
int StringLen(const string &s) {return s.size();}
int StringGetCharacter(const string &s,int i) {return s.at(i);}
int StringFind(const string &s,const string &q,int start=0) {
 auto n=s.find(q,start); return n==string::npos ? -1 : n;
}
string StringSubstr(const string &s,int start,int len=-1) {return s.substr(start,len);}
void StringReplace(string &s,const string &from,const string &to) {
 size_t p=0; while((p=s.find(from,p))!=string::npos) {s.replace(p,from.size(),to); p+=to.size();}
}
string IntegerToString(long n) {auto s=std::to_string(n); return string(s.begin(),s.end());}
template<class... T> void Print(T...) {}
template<class T> int ArrayResize(std::vector<T> &a,int n) {a.resize(n);return n;}
void ResetLastError() {error=0;}
int GetLastError() {return error;}
uint GetTickCount() {return 100;}
bool FileIsExist(const string &n,int flags=0) {return disk.count(n);}
int FileOpen(const string &n,int flags) {
 if(failOpen || (!(flags&FILE_WRITE) && !disk.count(n))) return INVALID_HANDLE;
 if((flags&FILE_WRITE) && !(flags&FILE_READ)) disk[n].clear();
 if(!disk.count(n)) disk[n]={};
 int h=nextHandle++; handles[h]={n,flags,0};
 if((flags&FILE_TXT) && disk[n].size()>=2 && disk[n][0]==255 && disk[n][1]==254) handles[h].pos=2;
 return h;
}
ulong FileSize(int h) {if(failSize) {error=1;return 0;} return disk[handles.at(h).name].size();}
bool FileSeek(int h,long offset,int origin) {
 if(failSeek) return false;
 auto &v=handles.at(h); long p=(origin==SEEK_END ? disk[v.name].size():0)+offset;
 if(p<0) return false; v.pos=p; return true;
}
bool FileIsEnding(int h) {return handles.at(h).pos>=(long)disk[handles.at(h).name].size();}
string FileReadString(int h,int count=0) {
 if(failRead || (failTextRead && (handles.at(h).flags&FILE_TXT))) {
  error=1; handles.at(h).pos=disk[handles.at(h).name].size();return u"";
 }
 auto &v=handles.at(h); auto &b=disk[v.name]; string result;
 if(v.flags&FILE_TXT) {
  while(v.pos+1<(long)b.size()) {
   char16_t ch=b[v.pos] | (b[v.pos+1]<<8); v.pos+=2;
   if(ch==10) break; if(ch!=13) result+=ch;
  }
  if(v.pos<(long)b.size() && v.pos+1==(long)b.size()) {v.pos++;error=1;}
  return result;
 }
 for(int i=0;i<count && v.pos+1<(long)b.size();i++,v.pos+=2)
  result+=char16_t(b[v.pos] | (b[v.pos+1]<<8));
 return result;
}
uint FileWriteString(int h,const string &s) {
 writes++; auto &v=handles.at(h); auto &b=disk[v.name];
 std::vector<unsigned char> bytes;
 for(char16_t ch:s) {bytes.push_back(ch&255); bytes.push_back(ch>>8);}
 long limit=failWriteAt==writes ? 3:shortWrite;
 size_t n=limit<0 ? bytes.size():std::min(bytes.size(),size_t(limit));
 if(v.pos+(long)n>(long)b.size()) b.resize(v.pos+n);
 std::copy(bytes.begin(),bytes.begin()+n,b.begin()+v.pos); v.pos+=n;
 return n;
}
void FileFlush(int) {flushes++;}
void FileClose(int h) {assert(handles.erase(h)==1);}
bool FileMove(const string &a,int,const string &b,int) {if(failMove)return false;disk[b]=disk[a];disk.erase(a);return true;}
void finaticSyncOnce() {syncs++;}
// Single-runner standby (#103): production finaticUpdateRunnerRole runs; fixtures answer active.
bool g_runnerStandby=false;
uint g_snapshotNextTick=0;
template<class...T> void Comment(T...){}
// INSERT_PRODUCTION_FUNCTIONS
void finaticDispatchCommand(string commandObject,string commandId) {
 dispatches++;
 // A broker effect must observe its exact persisted P marker before it runs.
 auto &b=disk[g_filePrefix+u".seen"];string decoded;
 for(size_t i=0;i+1<b.size();i+=2) decoded+=char16_t(b[i] | (b[i+1]<<8));
 assert(decoded.find(u"S|"+commandId+u"|P||#\r\n")!=string::npos);
 finaticRecordCommandResult(commandId,u"ok");
}
void seed(const string &name,const string &s) {
 auto &b=disk[name]; b.clear(); for(char16_t ch:s) {b.push_back(ch&255);b.push_back(ch>>8);}
}
void unchanged() {
 assert(g_nextSeq==1 && g_obCount==0 && g_obBytes==0);
 assert(g_obSeq.empty() && g_obRec.empty() && handles.empty());
}
int main(int argc,char **argv) {
 assert(argc==2); std::string test=argv[1]; string file=g_filePrefix+u".outbox";
 if(test=="open") {failOpen=true;assert(!finaticOutboxEnqueue(u"{}"));unchanged();assert(writes==0);}
 else if(test=="seek") {
  failSeek=true;assert(!finaticOutboxEnqueue(u"{}"));unchanged();assert(writes==0);
  failSeek=false;assert(!finaticOutboxEnqueue(u"{}"));
  g_journalAppendBlocked=false; // restart after resolving pre-write failure
  assert(finaticOutboxEnqueue(u"{}"));assert(g_nextSeq==2 && g_obSeq[0]==1);
 }
 else if(test=="short" || test=="zero") {
  seed(file,u"H|epoch|1|#\r\n");
  shortWrite=test=="zero" ? 0:7;
  assert(!finaticOutboxEnqueue(u"{}"));unchanged();auto before=disk;
  shortWrite=-1;assert(!finaticOutboxEnqueue(u"{}"));assert(disk==before);unchanged();
  std::vector<string> lines={u"H|epoch|1|#"};
  assert(!finaticRewriteLines(file,lines,1));assert(disk==before);
  finaticSyncTick();assert(syncs==0);assert(!finaticSyncInit(u"https://fixture"));assert(loads==0);
  if(test=="short") {
   g_journalAppendBlocked=false; // simulate a fresh process with the actual partial bytes
   assert(!finaticSyncInit(u"https://fixture"));assert(loads==0 && disk==before);
  }
 }
 else if(test=="success") {
  seed(file,u"H|epoch|1|#\r\n");
  assert(finaticOutboxEnqueue(u"{\"symbol\":\"\u03a9\U0001f600\"}"));
  assert(g_nextSeq==2 && g_obCount==1 && g_obSeq[0]==1 && g_obBytes>0);
  assert(writes==1 && flushes==1 && handles.empty());
  assert(finaticOutboxEnqueue(u"{}"));assert(g_nextSeq==3 && g_obSeq[1]==2);
 }
 else if(test=="restart_tail" || test=="missing_newline" || test=="odd_tail") {
  seed(file,u"H|epoch|1|#\r\nE|1|partial");
  if(test=="missing_newline") seed(file,u"H|epoch|1|#");
  if(test=="odd_tail") disk[file].push_back(0);
  auto before=disk;
  assert(!finaticSyncInit(u"https://fixture"));assert(loads==0);
  assert(!finaticOutboxEnqueue(u"{}"));finaticSyncTick();assert(syncs==0);
  assert(disk==before);unchanged();
  // Explicit fixture-only operator repair plus process restart, not a production reset.
  seed(file,u"H|epoch|1|#\r\n");g_journalAppendBlocked=false;
  assert(finaticSyncInit(u"https://fixture"));assert(g_epoch==u"epoch" && g_nextSeq==1);
 }
 else if(test=="results_tail" || test=="seen_tail" || test=="append_tail") {
  string name=g_filePrefix+(test=="results_tail" ? u".results" : u".seen");
  if(test=="append_tail") name=file;
  seed(name,u"partial");auto before=disk;
  if(test=="append_tail") assert(!finaticOutboxEnqueue(u"{}"));
  else assert(!finaticSyncInit(u"https://fixture"));
  assert(loads==0 && writes==0 && disk==before);unchanged();
 }
 else if(test=="read" || test=="size") {
  seed(file,u"H|epoch|1|#\r\n");failRead=test=="read";failSize=test=="size";
  assert(!finaticOutboxEnqueue(u"{}"));unchanged();assert(writes==0);
 }
 else if(test=="invalid_line") {
  assert(!finaticAppendLine(file,u"E|raw\nvalue|#"));assert(writes==0);unchanged();
 }
 else if(test=="capacity") {
  g_obCount=FINATIC_MAX_OUTBOX_EVENTS;assert(!finaticOutboxEnqueue(u"{}"));
  assert(writes==0 && g_nextSeq==1 && g_obDropped==1 && g_snapshotPending);
 }
 else if(test.rfind("command_",0)==0) {
  if(test=="command_p_open") failOpen=true;
  if(test=="command_p_short") failWriteAt=1;
  if(test=="command_s_short") failWriteAt=2;
  if(test=="command_r_short") failWriteAt=3;
  bool ok=finaticProcessSyncResponse(u"fixture",false);
  if(test=="command_success") {
   assert(ok && dispatches==2 && g_seenCount==2 && g_resCount==2);
   assert(g_seenState[0]==u"S" && g_seenState[1]==u"S");
   finaticProcessSyncResponse(u"fixture",false);assert(dispatches==2);
  } else {
   assert(!ok && g_journalAppendBlocked && g_resCount==0);
   assert(dispatches==(test=="command_p_open" || test=="command_p_short" ? 0:1));
   assert(finaticSeenFind(u"c2")==-1);
   if(dispatches==0) assert(g_seenCount==0 && g_seenFileLines==0);
   else assert(g_seenState[0]==(test=="command_s_short" ? u"P":u"S"));
   finaticHandleCommand(u"c3");assert(finaticSeenFind(u"c3")==-1);
   if(test=="command_r_short") {
    // Complete S survived; repair only the failed result journal in this fixture.
    disk.erase(g_filePrefix+u".results");g_journalAppendBlocked=false;failWriteAt=0;
    finaticSeenLoad();finaticHandleCommand(u"c1");
    assert(dispatches==1 && g_resCount==1 && g_resJson[0]==u"ok");
   }
  }
 }
 else if(test=="predispatch_compact_failure") {
  g_seenFileLines=1000;failMove=true;
  assert(!finaticProcessSyncResponse(u"fixture",false));
  assert(dispatches==0 && g_journalAppendBlocked && g_seenCount==1);
  assert(g_seenState[0]==u"P" && g_resCount==0);
 }
 else if(test=="seen_pending_capacity") {
  for(int i=0;i<FINATIC_MAX_SEEN;i++) assert(finaticSeenMark(IntegerToString(i),u"P",u""));
  auto before=disk;
  finaticHandleCommand(u"overflow");
  assert(dispatches==0 && disk==before && g_seenCount==FINATIC_MAX_SEEN);
  assert(finaticSeenMark(u"0",u"S",u"resolved"));
  assert(finaticSeenMark(u"new",u"P",u""));
 }
 else if(test=="seen_pending_retention") {
  assert(finaticSeenMark(u"pending",u"P",u""));
  for(int i=0;i<FINATIC_MAX_SEEN+10;i++)
   assert(finaticSeenMark(IntegerToString(i),u"S",u"ok"));
  assert(finaticSeenRewrite());
  assert(g_seenCount==FINATIC_MAX_SEEN+1 && g_seenId[0]==u"pending" && g_seenState[0]==u"P");
  finaticSeenLoad();
  assert(g_seenCount==FINATIC_MAX_SEEN+1 && g_seenId[0]==u"pending" && g_seenState[0]==u"P");
  finaticHandleCommand(u"pending");assert(dispatches==0);
 }
 else if(test=="seen_compact_failure") {
  for(int i=0;i<FINATIC_MAX_SEEN+1;i++) {
   g_seenId.push_back(IntegerToString(i));g_seenState.push_back(u"S");g_seenResult.push_back(u"ok");
  }
  g_seenCount=FINATIC_MAX_SEEN+1;g_seenFileLines=1000;
  auto ids=g_seenId;failMove=true;finaticSeenRewrite();
  assert(g_journalAppendBlocked && g_seenId==ids && g_seenCount==501 && g_seenFileLines==1000);
 }
 else if(test.rfind("rewrite_",0)==0) {
  seed(file,u"H|epoch|1|#\r\n");auto before=disk[file];
  if(test=="rewrite_short") shortWrite=3;
  if(test=="rewrite_open") failOpen=true;
  if(test=="rewrite_move") failMove=true;
  std::vector<string> lines={u"H|epoch|2|#"};
  if(test=="rewrite_success") {
   assert(finaticRewriteLines(file,lines,1));finaticOutboxLoad();
   assert(g_nextSeq==2 && g_epoch==u"epoch" && !g_journalAppendBlocked);
  } else {
   assert(!finaticRewriteLines(file,lines,1));
   assert(disk[file]==before && g_journalAppendBlocked && handles.empty());
  }
 }
 else if(test=="outbox_ack_failure" || test=="response_ack_failure") {
  finaticOutboxEnqueue(u"{}");auto before=disk[file];auto seq=g_obSeq;auto bytes=g_obBytes;
  failMove=true;
  if(test=="outbox_ack_failure") finaticOutboxAck(1);
  else {responseAck=1;assert(!finaticProcessSyncResponse(u"fixture",false));}
  assert(g_journalAppendBlocked && g_ackedSeq==0 && g_obCount==1 && g_obSeq==seq && g_obBytes==bytes);
  assert(disk[file]==before && dispatches==0);
 }
 else if(test=="results_ack_failure") {
  finaticResultAdd(u"c1",u"ok");finaticResultAdd(u"c2",u"ok");
  auto before=disk[g_filePrefix+u".results"];failMove=true;
  responseResultAcks={u"c1"};assert(!finaticProcessSyncResponse(u"fixture",false));
  assert(g_journalAppendBlocked && g_resCount==2 && g_resId[0]==u"c1" && g_resId[1]==u"c2");
  assert(disk[g_filePrefix+u".results"]==before && dispatches==0);
 }
 else if(test=="ack_success") {
  finaticOutboxEnqueue(u"one");finaticOutboxEnqueue(u"two");
  finaticOutboxAck(1);assert(g_ackedSeq==1 && g_obCount==1 && g_obSeq[0]==2);
  finaticOutboxLoad();assert(g_nextSeq==3 && g_obCount==1 && g_obRec[0]==u"two");
  finaticResultAdd(u"c1",u"ok1");finaticResultAdd(u"c2",u"ok2");
  std::vector<string> acks={u"c1"};finaticResultsDrop(acks,1);
  finaticResultsLoad();assert(g_resCount==1 && g_resId[0]==u"c2" && g_resJson[0]==u"ok2");
  for(int i=0;i<501;i++) finaticSeenMark(IntegerToString(i),u"S",u"ok");
  finaticSeenRewrite();finaticSeenLoad();
  assert(g_seenCount==500 && g_seenId[0]==u"1" && g_seenId[499]==u"500");
 }
 else if(test=="bom_only_results") {
  seed(file,u"H|epoch|1|#\r\n");seed(g_filePrefix+u".results",u"\ufeff");
  assert(finaticSyncInit(u"https://fixture"));assert(g_resCount==0 && g_epoch==u"epoch");
  finaticResultAdd(u"c1",u"ok");finaticResultsLoad();
  assert(g_resCount==1 && g_resId[0]==u"c1");
 }
 else if(test=="identity_corrupt" || test=="identity_empty" || test=="identity_missing" || test=="identity_duplicate" || test=="identity_gap" || test=="sequence_exhausted") {
  if(test=="identity_corrupt") seed(file,u"X|epoch|1|#\r\n");
  if(test=="identity_empty") seed(file,u"");
  if(test=="identity_missing") seed(g_filePrefix+u".seen",u"S|pending|P||#\r\n");
  if(test=="identity_duplicate") seed(file,u"H|epoch|1|#\r\nE|1|one|#\r\nE|1|two|#\r\n");
  if(test=="identity_gap") seed(file,u"H|epoch|1|#\r\nE|1|one|#\r\nE|3|three|#\r\n");
  auto before=disk;
  if(test=="sequence_exhausted") {g_nextSeq=FINATIC_MAX_JSON_INT;assert(!finaticOutboxEnqueue(u"{}"));}
  else assert(!finaticSyncInit(u"https://fixture"));
  assert(disk==before && writes==0);
 }
 else if(test=="startup_success") {
  assert(test_mt4_init()==INIT_SUCCEEDED);assert(timers==1 && !g_journalAppendBlocked);
  auto epoch=g_epoch;assert(test_mt5_init()==INIT_SUCCEEDED);assert(timers==2 && g_epoch==epoch);
 }
 else if(test=="startup_header_failure") {
  failMove=true;assert(!finaticSyncInit(u"https://fixture"));assert(g_journalAppendBlocked);
  assert(!disk.count(file));
 }
 else if(test=="startup_read_failure") {
  seed(file,u"H|epoch|1|#\r\n");auto before=disk;failTextRead=true;
  assert(!finaticSyncInit(u"https://fixture"));assert(g_journalAppendBlocked && disk==before && writes==0);
 }
 else if(test=="startup_mt4" || test=="startup_mt5") {
  seed(file,u"partial");
  assert((test=="startup_mt4" ? test_mt4_init():test_mt5_init())==INIT_FAILED);
  assert(timers==0 && writes==0 && g_journalAppendBlocked);
 }
 else {assert(false);}
}
