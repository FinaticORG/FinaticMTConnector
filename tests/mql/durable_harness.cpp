// Synthetic process-restart model, NOT a native MQL filesystem guarantee.
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>
#include <algorithm>
using string=std::u16string;
using uint=unsigned int;
using ulong=unsigned long;
using datetime=long;
constexpr int FILE_READ=1,FILE_WRITE=2,FILE_TXT=4,FILE_UNICODE=8,FILE_SHARE_READ=16,FILE_SHARE_WRITE=32,FILE_BIN=64,FILE_REWRITE=128,FILE_COMMON=256,INVALID_HANDLE=-1;
#define FINATIC_STORAGE_FLAGS FILE_COMMON
#define FINATIC_DURABLE_MT4
#define FINATIC_PLATFORM u"mt4"
#define FINATIC_CONNECTOR_VERSION u"fixture"
#define MathMax(a,b) ((a)>(b)?(a):(b))
#define MathMin(a,b) ((a)<(b)?(a):(b))
#define MathAbs std::abs
#define MathIsValidNumber std::isfinite
constexpr int FINATIC_MAX_OUTBOX_EVENTS=5000,FINATIC_MAX_OUTBOX_BYTES=8000000,FINATIC_MAX_BATCH_EVENTS=50,FINATIC_MAX_BATCH_BYTES=200000,FINATIC_MAX_BATCH_RESULTS=25,FINATIC_PROTO=1;
constexpr long FINATIC_MAX_JSON_INT=9007199254740990;
long g_nextSeq=1,g_ackedSeq=0,g_obBytes=0,g_obDropped=0;
int g_obCount=0,g_resCount=0;
bool g_snapshotPending=false,g_journalAppendBlocked=false;
uint g_snapshotNextTick=0;
string g_filePrefix,g_epoch,FinaticConnectorId=u"connector-A",g_policyVersion=u"v1",g_policyDigest=u"digest-v1";
std::vector<long> g_obSeq;
std::vector<string> g_obRec,g_resJson;
int StringLen(const string&s){return s.size();}
int StringGetCharacter(const string&s,int i){return s.at(i);}
int StringFind(const string&s,const string&q,int start=0){auto p=s.find(q,start);return p==string::npos?-1:p;}
string StringSubstr(const string&s,int start,int length=-1){return s.substr(start,length);}
void StringReplace(string&s,const string&from,const string&to){size_t p=0;while((p=s.find(from,p))!=string::npos){s.replace(p,from.size(),to);p+=to.size();}}
std::string narrow(const string&s){return {s.begin(),s.end()};}
string wide(const std::string&s){return {s.begin(),s.end()};}
string IntegerToString(long n){return wide(std::to_string(n));}
long StringToInteger(string s){try{return std::stol(narrow(s));}catch(...){return 0;}}
double StringToDouble(string s){try{return std::stod(narrow(s));}catch(...){return 0;}}
string DoubleToString(double n,int precision){std::ostringstream o;o<<std::fixed<<std::setprecision(precision)<<n;return wide(o.str());}
template<class T> int ArrayResize(std::vector<T>&a,int n){a.resize(n);return n;}
template<class...T> void Print(T...){}
void MathSrand(int){} int MathRand(){return 7;} long TimeGMT(){return 1700000000;} uint GetTickCount(){return 100;}
int finaticTerminalBuild(){return 1440;} string finaticBuildSnapshotInnerPayload(){return u"{}";}
// Deterministic fake digest; cryptographic correctness is NOT claimed.
string finaticHmacSha256Hex(string key,string value){uint64_t h=1469598103934665603ULL;for(auto c:key+value){h^=c;h*=1099511628211ULL;}std::ostringstream o;for(int i=0;i<4;i++){h^=h>>13;h*=1099511628211ULL;o<<std::hex<<std::setw(16)<<std::setfill('0')<<h;}return wide(o.str());}
long account=101;string server=u"broker-A";
long AccountNumber(){return account;}string AccountServer(){return server;}
constexpr int OP_BUY=0,OP_SELL=1,OP_BUYLIMIT=2,OP_SELLLIMIT=3,OP_BUYSTOP=4,OP_SELLSTOP=5,SELECT_BY_POS=0,SELECT_BY_TICKET=1,MODE_TRADES=0,MODE_HISTORY=1;
struct Order{int ticket=77,type=OP_BUY;double lots=1,openPrice=1.2,closePrice=1.3;string symbol=u"EURUSD",comment;long openTime=1700000000,closeTime=0;};
std::vector<Order> trades,history;Order selected;bool selectionMissing=false,wrongSelectedTicket=false,validPolicy=true;int fillBuilds=0;
int OrdersTotal(){return trades.size();}
bool OrderSelect(int key,int how,int pool=MODE_TRADES){if(selectionMissing)return false;auto &list=pool==MODE_TRADES?trades:history;if(how==SELECT_BY_POS){if(key<0||key>=(int)list.size())return false;selected=list[key];return true;}for(auto *v:{&trades,&history})for(auto&o:*v)if(o.ticket==key){selected=o;if(wrongSelectedTicket)selected.ticket++;return true;}return false;}
int OrderTicket(){return selected.ticket;}int OrderType(){return selected.type;}double OrderLots(){return selected.lots;}string OrderSymbol(){return selected.symbol;}string OrderComment(){return selected.comment;}long OrderOpenTime(){return selected.openTime;}long OrderCloseTime(){return selected.closeTime;}double OrderOpenPrice(){return selected.openPrice;}double OrderClosePrice(){return selected.closePrice;}
bool finaticIsTradeHistoryOrderType(int t){return t>=0&&t<=5;}bool finaticIsMarketPositionOrderType(int t){return t==0||t==1;}string finaticMt4OrderSide(int t){return t==0?u"buy":u"sell";}
string finaticMt4FillEvent(string,int,string,double,double,string,long,string){fillBuilds++;return validPolicy?u"{\"synthetic\":\""+g_policyVersion+u"\"}":u"";}
std::map<string,std::vector<unsigned char>> disk;
struct Handle{string name;int flags;long pos;};std::map<int,Handle> handles;
int nextHandle=1,error=0,writes=0,moves=0;
bool failOpen=false,failMove=false,failRead=false,failSeek=false,failSize=false,tornAppend=false;long shortWrite=-1;
// Sync-loop scope fixture: change one scope component at a chosen protocol point.
std::string flipAtSend,flipAtFence;
void flipScope(const std::string&what){if(what=="account")account++;else if(what=="server")server=u"broker-B";else if(what=="connector")FinaticConnectorId=u"connector-B";else assert(what.empty());}
std::string image,crashAt;int boundary=0;
void saveImage(){if(image.empty())return;std::ofstream out(image,std::ios::binary|std::ios::trunc);uint64_t n=disk.size();out.write((char*)&n,8);for(auto &entry:disk){uint64_t k=entry.first.size(),v=entry.second.size();out.write((char*)&k,8);out.write((char*)entry.first.data(),k*2);out.write((char*)&v,8);out.write((char*)entry.second.data(),v);}out.close();assert(out);}
void loadImage(){std::ifstream in(image,std::ios::binary);if(!in)return;uint64_t n;in.read((char*)&n,8);assert(n<10000);while(n--){uint64_t k,v;in.read((char*)&k,8);assert(k<10000);string key(k,0);in.read((char*)key.data(),k*2);in.read((char*)&v,8);assert(v<100000000);auto &b=disk[key];b.resize(v);in.read((char*)b.data(),v);}assert(in);}
void fault(const char *op,const string&name){boundary++;std::cout<<boundary<<":"<<op<<":"<<narrow(name)<<"\n";if(!crashAt.empty()&&boundary==std::stoi(crashAt)){saveImage();std::_Exit(77);}}
string fileKey(string n,int flags){return (flags&FILE_COMMON?u"common/":u"local/")+n;}
void ResetLastError(){error=0;}int GetLastError(){return error;}
bool FileIsExist(string n,int flags=0){return disk.count(fileKey(n,flags));}
int FileOpen(string n,int flags){n=fileKey(n,flags);if(failOpen||(!(flags&FILE_WRITE)&&!disk.count(n)))return INVALID_HANDLE;
 for(auto &p:handles)if(p.second.name==n){int old=p.second.flags;if(((flags&FILE_READ)&&!(old&FILE_SHARE_READ))||((flags&FILE_WRITE)&&!(old&FILE_SHARE_WRITE))||((old&FILE_READ)&&!(flags&FILE_SHARE_READ))||((old&FILE_WRITE)&&!(flags&FILE_SHARE_WRITE)))return INVALID_HANDLE;}
 if((flags&FILE_WRITE)&&!(flags&FILE_READ))disk[n].clear();if(!disk.count(n))disk[n]={};int h=nextHandle++;handles[h]={n,flags,0};auto &b=disk[n];if((flags&FILE_TXT)&&b.size()>=2&&b[0]==255&&b[1]==254)handles[h].pos=2;return h;}
ulong FileSize(int h){if(failSize){error=1;return 0;}return disk[handles.at(h).name].size();}
bool FileSeek(int h,long offset,int origin){if(failSeek)return false;auto &v=handles.at(h);long p=(origin==SEEK_END?disk[v.name].size():0)+offset;if(p<0)return false;v.pos=p;return true;}
bool FileIsEnding(int h){return handles.at(h).pos>=(long)disk[handles.at(h).name].size();}
string FileReadString(int h,int count=0){auto &v=handles.at(h);auto &b=disk[v.name];if(failRead){error=1;v.pos=b.size();return u"";}string result;if(v.flags&FILE_TXT){while(v.pos+1<(long)b.size()){char16_t c=b[v.pos]|(b[v.pos+1]<<8);v.pos+=2;if(c==10)break;if(c!=13)result+=c;}if(v.pos<(long)b.size()&&v.pos+1==(long)b.size()){v.pos++;error=1;}return result;}for(int i=0;i<count&&v.pos+1<(long)b.size();i++,v.pos+=2)result+=char16_t(b[v.pos]|(b[v.pos+1]<<8));return result;}
uint FileWriteString(int h,const string&s){auto &v=handles.at(h);fault("before-write",v.name);writes++;auto &b=disk[v.name];std::vector<unsigned char> bytes;for(char16_t c:s){bytes.push_back(c&255);bytes.push_back(c>>8);}long limit=tornAppend&&v.name.size()>=7&&v.name.substr(v.name.size()-7)==u".outbox"?7:shortWrite;size_t n=limit<0?bytes.size():std::min(bytes.size(),size_t(limit));if(v.pos+(long)n>(long)b.size())b.resize(v.pos+n);std::copy(bytes.begin(),bytes.begin()+n,b.begin()+v.pos);v.pos+=n;fault("after-write",v.name);
 // The P fence is on disk; the account/server/connector changes before broker dispatch.
 if(!flipAtFence.empty()&&v.name.size()>=5&&v.name.substr(v.name.size()-5)==u".seen"&&s.find(u"|P||#")!=string::npos){flipScope(flipAtFence);flipAtFence.clear();}
 return n;}
void FileFlush(int){}void FileClose(int h){assert(handles.erase(h)==1);}
bool FileMove(string a,int flags,string b,int destFlags){assert((flags&FILE_COMMON)&&(destFlags&FILE_COMMON));a=fileKey(a,flags);b=fileKey(b,destFlags);fault("before-replace",b);if(failMove)return false;assert(disk.count(a));disk[b]=disk[a];disk.erase(a);moves++;fault("after-replace",b);return true;}
bool finaticDurableEnqueue(string,string,string,string);bool finaticDurableAck(long);bool finaticDurableReady(long);
// Native crypto is a fixture boundary; production allocation/hash-result checks execute.
#define ArraySize(v) ((int)(v).size())
constexpr int CRYPT_HASH_SHA256=1;
int CryptEncode(int,std::vector<char>& input,std::vector<char>&,std::vector<char>& output){
 uint64_t h=1469598103934665603ULL;
 for(unsigned char c:input){h^=c;h*=1099511628211ULL;}
 output.resize(32);
 for(int i=0;i<32;i++){h^=i;h*=1099511628211ULL;output[i]=(char)(h>>((i%8)*8));}
 return 32;
}
string StringFormat(const string &format,int value){
 std::ostringstream out;out<<std::hex<<std::setw(format==u"%04x"?4:2)<<std::setfill('0')<<value;
 return wide(out.str());
}
// Core sync-loop globals and protocol boundaries (JSON parsing, WebRequest and
// broker executors are fixtures; scope, journals and durable transport are production).
constexpr int FINATIC_MAX_SEEN=500,FINATIC_MIN_NEXT_MS=0,FINATIC_MAX_NEXT_MS=30000,FINATIC_MAX_BACKOFF_MS=30000;
std::vector<string> g_resId,g_seenId,g_seenState,g_seenResult;
int g_seenCount=0,g_seenFileLines=0,g_holdMs=1000,g_nextMs=250,g_failCount=0,g_notFoundCount=0;
long g_serverOffsetMs=0;uint g_nextDueTick=0;bool g_syncBusy=false,g_urlHintPrinted=false;string g_syncUrl=u"https://fixture/sync";
int brokerCalls=0,httpCalls=0;long responseAck=-1;std::vector<string> responseCommands,responseResultAcks;
bool checkWatermarkAtSend=false,crashAtSend=false;std::map<string,std::vector<unsigned char>> diskAtSend;
string finaticJsonEscape(string s){return s;}
string finaticExtractJsonStringField(string object,string field){return field==u"kind"?u"place_order":object;}
bool finaticExtractJsonNonnegativeIntegerField(string,string field,long,long &value){
 if(field==u"expires_at_ms"){value=FINATIC_MAX_JSON_INT;return true;}
 if(field==u"server_time_ms"){value=1700000000500;return true;}
 if(field==u"acked_seq"&&responseAck>=0){value=responseAck;return true;}
 return false;}
bool finaticIsExactJsonObject(string){return true;}
void StringTrimLeft(string&){} void StringTrimRight(string&){}
string finaticDirectValueText(string,string key){return key;}
int finaticParseStringArray(string,std::vector<string>&a){a=responseResultAcks;return a.size();}
int finaticParseObjectArray(string,std::vector<string>&a){a=responseCommands;return a.size();}
bool finaticMt4HandleHistoryCommand(string,string){return false;}
void finaticExecuteSyncHistoryCommand(string){brokerCalls++;}
void finaticExecutePlaceOrderCommand(string){brokerCalls++;}
void finaticExecuteCancelOrderCommand(string){brokerCalls++;}
void finaticExecuteModifyOrderCommand(string){brokerCalls++;}
void finaticWebRequestFailureHint(int){}
int finaticHttpPostSync(string body,int timeoutMs,string &responseText,int &errorCode);
// Single-runner standby (#103): production finaticUpdateRunnerRole runs; fixtures answer active.
bool g_runnerStandby=false;
template<class...T> void Comment(T...){}
// INSERT_PRODUCTION_FUNCTIONS

int finaticHttpPostSync(string body,int,string &responseText,int &){
 httpCalls++;
 if(checkWatermarkAtSend){
  // An independent read of the durable file must already cover every sent sequence.
  std::vector<string> lines;assert(finaticReadLines(finaticFileName(u"durable"),lines)>0);
  string header;assert(finaticCheckedBody(lines[0],header));
  assert(g_lastSentSeq>=1&&body.find(u"\"seq\":"+IntegerToString(g_lastSentSeq))!=string::npos);
  assert(header==u"V2|"+g_epoch+u"|"+IntegerToString(g_lastSentSeq));
 }
 if(crashAtSend){saveImage();std::_Exit(77);} // delivered; process lost before the response
 flipScope(flipAtSend);diskAtSend=disk;responseText=u"{}";return 200;
}

void boot(){assert(finaticMt4StorageInit());assert(finaticJournalTailComplete(finaticFileName(u"outbox")));finaticOutboxLoad();assert(!g_journalAppendBlocked);assert(finaticDurableLoad());assert(finaticObservationsInit());}
void resetStream(){g_nextSeq=1;g_ackedSeq=0;g_obBytes=0;g_obCount=0;g_obSeq.clear();g_obRec.clear();g_durableCount=0;g_durable.clear();g_durablePending=-1;g_checkpointCount=0;g_observedCount=0;g_journalAppendBlocked=false;}
void openObservation(){trades={Order{}};assert(finaticObservePool());assert(g_observedCount==1&&g_observed[0].ticket==77);}
int physicalEvents(){std::vector<string> lines;assert(finaticReadLines(finaticFileName(u"outbox"),lines)>=0);int n=0;for(auto &s:lines)if(s.find(u"E|")==0)n++;return n;}
void assertOne(){assert(g_durableCount==1);assert(g_durable[0].sequence==1);assert(g_durable[0].identity==finaticStateDigest(finaticFillIdentity(77,u"open")));assert(g_nextSeq==2);assert(g_obCount<=1);assert(physicalEvents()==g_obCount);}
int main(int argc,char **argv){assert(argc>=2);std::cout.setf(std::ios::unitbuf);std::string mode=argv[1];if(argc>2){image=argv[2];loadImage();}if(argc>3)crashAt=argv[3];
 if(mode=="torn-append"){boot();openObservation();tornAppend=true;assert(!finaticResolveFill(0));assert(g_journalAppendBlocked&&g_durableCount==1&&g_durable[0].state==u"P");saveImage();return 0;}
 if(mode=="reject-torn-restart"){assert(finaticMt4StorageInit());auto before=disk;assert(!finaticJournalTailComplete(finaticFileName(u"outbox")));finaticOutboxLoad();assert(g_journalAppendBlocked);assert(!finaticDurableEnqueue(u"other",u"{}",u"",u""));assert(disk==before);return 0;}
 if(mode=="bootstrap"){boot();saveImage();return 0;}
 if(mode=="flow"||mode=="resume"){boot();trades={Order{}};if(mode=="resume"){g_policyVersion=u"v2";g_policyDigest=u"digest-v2";}assert(finaticObservePool());assert(finaticResolveFill(0));assertOne();assert(g_durable[0].state==u"R"||g_durable[0].state==u"A");saveImage();std::cout<<"PAYLOAD="<<narrow(g_durable[0].payload)<<"\n";return 0;}
 if(mode=="ack"||mode=="resume-ack"){boot();assertOne();bool snapshot=false;string body=finaticBuildSyncBody(0,snapshot);if(g_ackedSeq<1){assert(body.find(u"\"seq\":1")!=string::npos);assert(finaticOutboxAck(1));}assert(g_ackedSeq==1&&g_obCount==0&&g_durable[0].state==u"A");assert(finaticDurableEnqueue(finaticFillIdentity(77,u"open"),u"{\"new\":true}",u"v2",u"new"));assertOne();saveImage();return 0;}
 boot();boundary=0;
 if(mode=="ready-gate"){openObservation();assert(finaticResolveFill(0));g_durable[0].state=u"P";bool snapshot=false;string body=finaticBuildSyncBody(0,snapshot);assert(body.find(u"\"events\":[]")!=string::npos);assert(g_lastSentSeq==0);assert(!finaticOutboxAck(1));g_durable[0].state=u"R";body=finaticBuildSyncBody(0,snapshot);assert(body.find(u"\"seq\":1")!=string::npos);assert(g_lastSentSeq==1);}
 else if(mode=="pending"){g_durablePending=0;auto before=disk;assert(!finaticDurableEnqueue(u"id",u"{}",u"",u""));assert(disk==before&&g_nextSeq==1);}
 else if(mode=="capacity"||mode=="byte-capacity"||mode=="durable-capacity"||mode=="sequence"){if(mode=="capacity")g_obCount=FINATIC_MAX_OUTBOX_EVENTS;if(mode=="byte-capacity")g_obBytes=FINATIC_MAX_OUTBOX_BYTES;if(mode=="durable-capacity"){g_durableCount=FINATIC_MAX_DURABLE_RECORDS;g_durable.resize(g_durableCount);}if(mode=="sequence")g_nextSeq=FINATIC_MAX_JSON_INT;auto before=disk;long next=g_nextSeq;assert(!finaticDurableEnqueue(u"id",u"{}",u"",u""));assert(disk==before&&g_nextSeq==next);}
 else if(mode=="disk-open"||mode=="disk-short"||mode=="disk-move"||mode=="disk-read"){openObservation();failOpen=mode=="disk-open";shortWrite=mode=="disk-short"?3:-1;failMove=mode=="disk-move";failRead=mode=="disk-read";assert(!finaticResolveFill(0));assert(g_journalAppendBlocked&&g_nextSeq==1&&g_obCount==0);auto before=disk;failOpen=failRead=failMove=false;shortWrite=-1;assert(!finaticDurableEnqueue(u"another",u"{}",u"",u""));assert(disk==before);}
 else if(mode=="torn-durable"||mode=="torn-observed"||mode=="torn-outbox"){string kind=mode=="torn-durable"?u"durable":mode=="torn-observed"?u"observed":u"outbox";disk[fileKey(finaticFileName(kind),FILE_COMMON)].push_back(0);auto before=disk;if(kind==u"durable")assert(!finaticDurableLoad());else if(kind==u"observed")assert(!finaticObservationsInit());else assert(!finaticDurableEnqueue(u"id",u"{}",u"",u""));assert(g_journalAppendBlocked);if(kind!=u"outbox")assert(disk==before);}
 else if(mode=="isolation"){openObservation();assert(finaticResolveFill(0));string first=g_filePrefix;finaticMt4StorageClose();account++;assert(finaticMt4StorageInit());string second=g_filePrefix;assert(first!=second);assert(!FileIsExist(finaticFileName(u"durable"),FILE_COMMON));resetStream();finaticOutboxLoad();assert(!g_journalAppendBlocked);assert(finaticDurableLoad());assert(finaticObservationsInit());openObservation();assert(finaticResolveFill(0));assertOne();finaticMt4StorageClose();server=u"broker-B";assert(finaticMt4StorageInit());string third=g_filePrefix;assert(third!=second&&third!=first);resetStream();finaticOutboxLoad();assert(!g_journalAppendBlocked);assert(finaticDurableLoad());assert(finaticObservationsInit());openObservation();assert(finaticResolveFill(0));assertOne();finaticMt4StorageClose();FinaticConnectorId=u"connector-B";assert(finaticMt4StorageInit());assert(g_filePrefix!=third&&g_filePrefix!=first);resetStream();finaticOutboxLoad();assert(!g_journalAppendBlocked);assert(finaticDurableLoad());assert(finaticObservationsInit());openObservation();assert(finaticResolveFill(0));assertOne();}
 else if(mode=="scope-change"){account++;auto before=disk;assert(!finaticDurableEnqueue(u"id",u"{}",u"",u""));assert(g_journalAppendBlocked&&disk==before);}
 else if(mode=="single-writer"){int owner=g_scopeLock;string prefix=g_filePrefix;assert(!finaticMt4StorageInit());assert(handles.count(owner)==1);assert(FileOpen(prefix+u".lock",FILE_READ|FILE_WRITE|FILE_BIN|FILE_COMMON)==INVALID_HANDLE);FileClose(owner);assert(finaticMt4StorageInit());}
 else if(mode=="enumeration-missing"){openObservation();selectionMissing=true;auto before=disk;assert(!finaticObservePool());assert(g_checkpointCount==1&&g_observedCount==1&&disk==before);}
 else if(mode=="pending-cancel"){Order p;p.type=OP_BUYLIMIT;trades={p};assert(finaticObservePool());assert(g_checkpointCount==1&&g_observedCount==0);trades.clear();history={p};history[0].closeTime=1700000010;assert(finaticObservePool());assert(g_observedCount==0&&g_obCount==0);}
 else if(mode=="partial"){openObservation();trades[0].lots=0.5;assert(finaticObservePool());assert(g_observedCount==2);assert(!finaticResolveFill(0));assert(!finaticResolveFill(1));trades.clear();Order closed;closed.lots=0.5;closed.closeTime=1700000010;history={closed};assert(finaticObservePool());assert(!finaticResolveFill(2));assert(g_obCount==0);}
 else if(mode=="delayed-history"){openObservation();assert(finaticResolveFill(0));trades.clear();assert(finaticObservePool());assert(g_observedCount==2);assert(!finaticResolveFill(1));assert(g_obCount==1);Order closed;closed.closeTime=1700000010;history={closed};assert(finaticResolveFill(1));assert(g_obCount==2&&g_observed[1].ready);}
 else if(mode=="policy-held"){openObservation();validPolicy=false;assert(!finaticResolveFill(0));validPolicy=true;assert(!finaticResolveFill(0));assert(fillBuilds==1&&g_obCount==0);}
 else if(mode=="wrong-ticket"||mode=="wrong-type"||mode=="wrong-symbol"||mode=="wrong-qty"||mode=="zero-price"||mode=="nan-price"||mode=="zero-time"||mode=="selection-missing"||mode=="partial-comment"){openObservation();if(mode=="wrong-ticket")wrongSelectedTicket=true;if(mode=="wrong-type")trades[0].type=OP_SELL;if(mode=="wrong-symbol")trades[0].symbol=u"GBPUSD";if(mode=="wrong-qty")trades[0].lots=0.5;if(mode=="zero-price")trades[0].openPrice=0;if(mode=="nan-price")trades[0].openPrice=NAN;if(mode=="zero-time")trades[0].openTime=0;if(mode=="selection-missing")selectionMissing=true;if(mode=="partial-comment")trades[0].comment=u"from #76";auto before=disk;assert(!finaticResolveFill(0));assert(!g_observed[0].ready&&g_obCount==0&&g_durableCount==0&&disk==before&&fillBuilds==0);}
 else if(mode.rfind("response-scope-",0)==0){
  // Request built and sent under scope A; the response arrives after a scope change.
  openObservation();assert(finaticResolveFill(0));assert(finaticResultAdd(u"r1",u"{}"));
  responseAck=1;responseResultAcks={u"r1"};responseCommands={u"c1"};flipAtSend=mode.substr(15);
  finaticSyncOnce();assert(httpCalls==1&&g_lastSentSeq==1);
  assert(g_journalAppendBlocked&&disk==diskAtSend);
  assert(g_ackedSeq==0&&g_obCount==1&&g_durable[0].state==u"R"&&g_resCount==1);
  assert(g_serverOffsetMs==0&&g_seenCount==0&&brokerCalls==0);}
 else if(mode.rfind("dispatch-scope-",0)==0){
  responseCommands={u"c1"};flipAtFence=mode.substr(15);
  finaticSyncOnce();assert(httpCalls==1&&flipAtFence.empty());
  assert(brokerCalls==0&&g_journalAppendBlocked);
  assert(g_seenCount==1&&g_seenState[0]==u"P"&&g_resCount==0);
  saveImage();}
 else if(mode=="dispatch-restart"){
  // Fresh process under the original scope: the retained fence is never executed.
  finaticResultsLoad();finaticSeenLoad();assert(!g_journalAppendBlocked);
  assert(g_seenCount==1&&g_seenState[0]==u"P");
  responseCommands={u"c1"};finaticSyncOnce();
  assert(brokerCalls==0&&g_seenState[0]==u"I"&&g_resCount==1&&!g_journalAppendBlocked);}
 else if(mode=="send-crash"){openObservation();assert(finaticResolveFill(0));checkWatermarkAtSend=crashAtSend=true;finaticSyncOnce();return 3;}
 else if(mode=="send-restart"){
  assertOne();assert(g_durable[0].state==u"R"&&g_obCount==1);
  assert(g_lastSentSeq==1&&g_savedSentSeq==1);
  // A late ACK for the delivered batch is valid before any resend.
  responseAck=1;assert(finaticProcessSyncResponse(u"{}",false));
  assert(g_ackedSeq==1&&g_obCount==0&&g_durable[0].state==u"A"&&!g_journalAppendBlocked);}
 else {std::cerr<<"unknown case "<<mode;return 2;}
 return 0;
}
