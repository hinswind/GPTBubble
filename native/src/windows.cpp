#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <appmodel.h>
#include <tlhelp32.h>
#include <wtsapi32.h>
#include <restartmanager.h>
#include <iphlpapi.h>
#include <wbemidl.h>
#include <wrl/client.h>
#include <dwmapi.h>
#include <commctrl.h>
#include <algorithm>
#include <string>
#include <vector>
#include <atomic>
#include <thread>
#include <memory>
#include <cwctype>
#include <cstdint>
#include <cmath>

using Microsoft::WRL::ComPtr;
using std::wstring;
using u64 = unsigned long long;
static const wchar_t family[] = L"OpenAI.Codex_2p2nqsd0c76g0";
static const wchar_t appId[] = L"OpenAI.Codex_2p2nqsd0c76g0!App";
static const wchar_t trayClass[] = L"OwlElectron_NotifyIconHostWindow";
static constexpr GUID trayGuid = {0xe5768d8b,0x6936,0x4f45,{0xb1,0xad,0x4c,0x5f,0xb4,0x14,0xcb,0x35}};
struct Handle {
    HANDLE h;
    explicit Handle(HANDLE h=nullptr): h(h) {}
    ~Handle(){ if(h && h!=INVALID_HANDLE_VALUE) CloseHandle(h); }
    Handle(const Handle&)=delete;
};
static DWORD session() {
    DWORD s=0xffffffff;
    ProcessIdToSessionId(GetCurrentProcessId(),&s);
    return s;
}
static u64 ticks(FILETIME f){ return (u64(f.dwHighDateTime)<<32) | f.dwLowDateTime; }
static u64 now(){ FILETIME f; GetSystemTimeAsFileTime(&f); return ticks(f); }
static u64 birth(HANDLE h){
    FILETIME f,x,y,z;
    return GetProcessTimes(h,&f,&x,&y,&z)?ticks(f):0;
}
static bool sameSession(DWORD pid){
    DWORD s;
    return ProcessIdToSessionId(pid,&s) && s==session();
}
static bool alive(HANDLE h) { return h && WaitForSingleObject(h,0)==WAIT_TIMEOUT; }
static wstring image(HANDLE h){
    wchar_t buf[32768]; DWORD n=_countof(buf);
    return QueryFullProcessImageNameW(h,0,buf,&n) ? wstring(buf,n) : L"";
}
static wstring package(HANDLE h) {
    wchar_t name[256]; UINT32 n=_countof(name);
    if(GetPackageFamilyName(h,&n,name)!=ERROR_SUCCESS || _wcsicmp(name,family)) return {};
    n=_countof(name);
    if(GetPackageFullName(h,&n,name)!=ERROR_SUCCESS) return {};
    wchar_t path[32768]; n=_countof(path);
    if(GetPackagePathByFullName(name,&n,path)!=ERROR_SUCCESS) return {};
    if(_wcsicmp(image(h).c_str(),(wstring(path)+L"\\app\\ChatGPT.exe").c_str()))return {};
    return name;
}
static bool identity(HANDLE h, DWORD pid, u64 born){
    return alive(h) && GetProcessId(h)==pid && sameSession(pid) && born && birth(h)==born && !package(h).empty();
}
extern "C" u64 creation(DWORD pid) {
    Handle p(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION|SYNCHRONIZE,FALSE,pid));
    return alive(p.h)&&sameSession(pid)?birth(p.h):0;
}
extern "C" u64 clock_filetime(){ return now(); }
extern "C" u64 login_time() {
    LPWSTR b=nullptr; DWORD n=0;
    if(!WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE,WTS_CURRENT_SESSION,WTSSessionInfo,&b,&n))return 0;
    u64 t=n>=sizeof(WTSINFOW)?reinterpret_cast<WTSINFOW*>(b)->LogonTime.QuadPart:0;
    WTSFreeMemory(b);
    return t;
}
extern "C" int has_client() {
    Handle snap(CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS,0));
    if(snap.h==INVALID_HANDLE_VALUE)return -1;
    PROCESSENTRY32W e{};e.dwSize=sizeof(e);
    if(!Process32FirstW(snap.h,&e))return -1;
    do {if(!_wcsicmp(e.szExeFile,L"ChatGPT.exe") && sameSession(e.th32ProcessID))return 1;}
    while(Process32NextW(snap.h,&e));
    return 0;
}
static bool token(const wstring& t) {
    if(t.empty() || !(iswalnum(t[0]) || t[0]=='_' || t[0]=='{'))return false;
    for(auto c:t) if(c>127 || !(iswalnum(c) || wcschr(L"_.{}-",c))) return false;
    return true;
}
// Only the exact plain shortcut and the Store updater can be candidates.
// Never retain or forward updater arguments, links or filenames.
enum Kind:DWORD {Other, Plain, Update, Enhanced};
static Kind classify(const wstring& exe, const wstring& line) {
    wstring quoted=L"\""+exe+L"\"";
    size_t n=quoted.size();
    if(_wcsnicmp(line.c_str(),quoted.c_str(),n)) {
        n=exe.size(); if(_wcsnicmp(line.c_str(),exe.c_str(),n))return Other;
    }
    if(line.size()==n) return Plain;
    if(!iswspace(line[n]))return Other;
    wstring s=line.substr(n);
    s.erase(0,s.find_first_not_of(L" \t"));
    const wstring update=L"--codex-update-attempt";
    const wstring debug=L"--remote-debugging-address=127.0.0.1 --remote-debugging-port=";
    if(s.find(debug)==0 && s.size()>debug.size() && s.find_first_not_of(L"0123456789",debug.size())==wstring::npos) return Enhanced;
    if(s==update)return Update;
    if(s.find(update)!=0 || (s[update.size()]!='=' && !iswspace(s[update.size()])))return Other;
    s=s.substr(update.size()+1);s.erase(0,s.find_first_not_of(L" \t"));
    if(s.size()>1 && s.front()=='"' && s.back()=='"')s=s.substr(1,s.size()-2);
    return token(s)?Update:Other;
}
struct Root { u64 born; DWORD pid,kind,port; wchar_t build[256]; };
static ComPtr<IWbemServices> wmi;
struct BStr {
    BSTR str;
    explicit BStr(const wchar_t* v):str(SysAllocString(v)){}
    ~BStr(){SysFreeString(str);}
};
static int roots(Root* out,int capacity) {
    if(!wmi){
        ComPtr<IWbemLocator> locator;
        if(FAILED(CoCreateInstance(CLSID_WbemLocator,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&locator))))return -1;
        BStr ns(L"ROOT\\CIMV2");
        if(FAILED(locator->ConnectServer(ns.str,nullptr,nullptr,nullptr,0,nullptr,nullptr,&wmi)))return -1;
        if(FAILED(CoSetProxyBlanket(wmi.Get(),RPC_C_AUTHN_WINNT,RPC_C_AUTHZ_NONE,nullptr,RPC_C_AUTHN_LEVEL_CALL,RPC_C_IMP_LEVEL_IMPERSONATE,nullptr,EOAC_NONE))){wmi.Reset();return -1;}
    }
    BStr lang(L"WQL"), q((L"SELECT ProcessId,CommandLine FROM Win32_Process WHERE Name='ChatGPT.exe' AND SessionId="+std::to_wstring(session())).c_str());
    ComPtr<IEnumWbemClassObject> rows;
    if(FAILED(wmi->ExecQuery(lang.str,q.str,WBEM_FLAG_FORWARD_ONLY|WBEM_FLAG_RETURN_IMMEDIATELY,nullptr,&rows))){wmi.Reset();return -1;}
    int count=0;
    for(;;){
        ComPtr<IWbemClassObject> row; ULONG n=0;
        HRESULT hr=rows->Next(2000,1,row.GetAddressOf(),&n);
        if(hr==WBEM_S_FALSE && !n)break;
        if(FAILED(hr)||!n)return -1;
        VARIANT id{},cmd{};
        row->Get(L"ProcessId",0,&id,nullptr,nullptr);
        row->Get(L"CommandLine",0,&cmd,nullptr,nullptr);
        DWORD pid=id.vt==VT_I4?id.ulVal:0;
        wstring line=cmd.vt==VT_BSTR && cmd.bstrVal?cmd.bstrVal:L"";
        VariantClear(&cmd);VariantClear(&id);
        // Store activation commonly leaves a space after the last argument.
        line.erase(line.find_last_not_of(L" \r\n\t")+1);
        line.erase(0,line.find_first_not_of(L" \r\n\t"));
        if(line.find(L" --type=")!=wstring::npos || line.find(L"\t--type=")!=wstring::npos)continue;
        if(!pid || line.empty() || count>=capacity)return -1;
        Handle p(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION|SYNCHRONIZE,FALSE,pid));
        if(!alive(p.h))return -1;
        auto name=package(p.h);
        if(name.empty())return -1;
        Root r{};r.born=birth(p.h);r.pid=pid;
        if(!r.born || r.born>now())return -1;
        wcscpy_s(r.build,name.c_str());
        r.kind=classify(image(p.h),line);
        if(r.kind==Enhanced)r.port=wcstoul(line.c_str()+line.rfind('=')+1,nullptr,10);
        out[count++]=r;
    }
    std::sort(out,out+count,[](const Root& a,const Root& b){return a.born<b.born;});
    return count;
}
extern "C" int read_roots(Root* out,int cap){return roots(out,cap);}
extern "C" bool store_ready(){
    UINT32 n=0,len=0;
    return GetPackagesByPackageFamily(family,&n,nullptr,&len,nullptr)==ERROR_INSUFFICIENT_BUFFER && n;
}
extern "C" bool current_package(const wchar_t* expected){
    UINT32 n=0,len=0;
    if(GetPackagesByPackageFamily(family,&n,nullptr,&len,nullptr)!=ERROR_INSUFFICIENT_BUFFER||!n||!len)return false;
    std::vector<wchar_t*> names(n);
    std::vector<wchar_t> chars(len);
    if(GetPackagesByPackageFamily(family,&n,names.data(),&len,chars.data())!=ERROR_SUCCESS)return false;
    for(UINT32 i=0;i<n;i++)if(!_wcsicmp(expected,names[i]))return true;
    return false;
}
extern "C" bool com_start(){return SUCCEEDED(CoInitializeEx(nullptr,COINIT_MULTITHREADED));}
static ComPtr<IApplicationActivationManager> manager;
extern "C" void com_stop(){
    // Release the cached proxies on the coordinating thread before COM teardown.
    manager.Reset();
    wmi.Reset();
    CoUninitialize();
}
extern "C" bool activation_ready(){
    return manager || SUCCEEDED(CoCreateInstance(CLSID_ApplicationActivationManager,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&manager)));
}
extern "C" DWORD activate_store(DWORD port, bool *rejected){
#ifdef BUBBLE_FIXTURE
    return 0;
#else
    *rejected=false;
    if(port<1024||port>65535||!activation_ready())return 0;
    auto args=L"--remote-debugging-address=127.0.0.1 --remote-debugging-port="+std::to_wstring(port);
    DWORD pid=0;
    auto hr=manager->ActivateApplication(appId,args.c_str(),AO_NONE,&pid);
    if(FAILED(hr)) {
        *rejected=hr==E_INVALIDARG || hr==E_NOTIMPL || hr==E_NOINTERFACE || hr==REGDB_E_CLASSNOTREG;
        return 0;
    }
    return pid;
#endif
}
extern "C" void ordinary_store(){
#ifndef BUBBLE_FIXTURE
    ShellExecuteW(nullptr,L"open",L"shell:AppsFolder\\OpenAI.Codex_2p2nqsd0c76g0!App",nullptr,nullptr,SW_SHOWNORMAL);
#endif
}
extern "C" int tray_state(){
    NOTIFYICONIDENTIFIER icon{sizeof(icon),nullptr,0,trayGuid};RECT r{};
    HRESULT result=Shell_NotifyIconGetRect(&icon,&r);
    if(SUCCEEDED(result)&&r.right>r.left&&r.bottom>r.top)return 1;
    return result==E_FAIL?0:-1;
}
extern "C" DWORD other_tray(DWORD pid) {
    HWND h=nullptr; DWORD other=0;bool found=false;
    for(int i=0;i<16;i++){
        h=FindWindowExW(nullptr,h,trayClass,nullptr);
        if(!h)return found?other:0;
        DWORD id=0;GetWindowThreadProcessId(h,&id);
        if(id==pid)found=true;
        else if(other)return 0;
        else other=id;
    }
    return 0;
}
extern "C" bool repair_tray(DWORD pid,u64 born) {
#ifdef BUBBLE_FIXTURE
    return false;
#else
    Handle p(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION|SYNCHRONIZE,FALSE,pid));
    Root r[2]{};
    if(roots(r,2)!=1||r[0].pid!=pid||r[0].born!=born||!identity(p.h,pid,born))return false;
    HWND h=nullptr,host=nullptr;
    while((h=FindWindowExW(nullptr,h,trayClass,nullptr))){
        DWORD id=0;GetWindowThreadProcessId(h,&id);
        if(id!=pid || IsWindowVisible(h))continue;
        if(host)return false;
        host=h;
    }
    UINT msg=RegisterWindowMessageW(L"TaskbarCreated");
    DWORD id=0;
    if(host)GetWindowThreadProcessId(host,&id);
    return host&&id==pid&&msg&&alive(p.h)&&tray_state()==0&&PostMessageW(host,msg,0,0);
#endif
}
extern "C" int window_count(DWORD pid) {
    struct State {DWORD pid;int count;} s{pid,0};
    if(!EnumWindows([](HWND h,LPARAM param)->BOOL{
        auto st=reinterpret_cast<State*>(param);DWORD id=0;GetWindowThreadProcessId(h,&id);
        if(id==st->pid&&IsWindowVisible(h)){
            wchar_t name[80]{};GetClassNameW(h,name,80);
            if(!wcscmp(name,L"Chrome_WidgetWin_1"))st->count+=IsWindowEnabled(h)?1:2;
            if(!wcscmp(name,L"#32770"))st->count+=2;
        }
        return TRUE;
    },(LPARAM)&s))return -1;
    return s.count;
}
extern "C" bool owns_port(DWORD pid,u64 born,WORD port) {
    Handle p(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION|SYNCHRONIZE,FALSE,pid));
    if(!alive(p.h)||birth(p.h)!=born || !sameSession(pid))return false;
#ifndef BUBBLE_FIXTURE
    if(package(p.h).empty())return false;
#else
    auto path=image(p.h);
    if(path.size()<11 || _wcsicmp(path.c_str()+path.size()-11,L"\\chrome.exe"))return false;
#endif
    DWORD bytes=0;bool found=false;
    for(auto type:{AF_INET,AF_INET6}){
        if(GetExtendedTcpTable(nullptr,&bytes,FALSE,type,TCP_TABLE_OWNER_PID_LISTENER,0)!=ERROR_INSUFFICIENT_BUFFER)return false;
        std::vector<BYTE> data(bytes);
        if(GetExtendedTcpTable(data.data(),&bytes,FALSE,type,TCP_TABLE_OWNER_PID_LISTENER,0))return false;
        if(type==AF_INET) {
            auto t=(MIB_TCPTABLE_OWNER_PID*)data.data();
            for(DWORD i=0;i<t->dwNumEntries;i++){
                const auto& row=t->table[i];
                if(ntohs((u_short)row.dwLocalPort)!=port)continue;
                if(row.dwOwningPid!=pid||row.dwLocalAddr!=htonl(INADDR_LOOPBACK)||found)return false;
                found=true;
            }
        } else {
            auto t=(MIB_TCP6TABLE_OWNER_PID*)data.data();
            for(DWORD i=0;i<t->dwNumEntries;i++){
                if(ntohs((u_short)t->table[i].dwLocalPort)==port)return false;
            }
        }
    }
    return found && alive(p.h);
}
extern "C" DWORD idle_ms(){
    LASTINPUTINFO i{sizeof(i),0};
    return GetLastInputInfo(&i)?GetTickCount()-i.dwTime:0;
}
struct Activity {
    DWORD pid,stamp=0;
    bool strict;
    POINT pt{};
    u64 last=0;
    std::atomic_bool veto{false},done{false};
    std::thread monitor;
    Activity(DWORD id,u64 born,bool require):pid(id),strict(require){
        LASTINPUTINFO input{sizeof(input),0};
        if(!GetLastInputInfo(&input)||!GetCursorPos(&pt))veto=true;
        stamp=input.dwTime;
        last=GetTickCount64();
        if((strict||window_count(pid)!=0) && u64(GetTickCount()-stamp)*10000 < now()-born)veto=true;
        monitor=std::thread([this](){
            while(!done && !veto){ sample();Sleep(20); }
        });
    }
    void sample(){
        POINT point{};LASTINPUTINFO input{sizeof(input),0};
        if(!GetLastInputInfo(&input)||!GetCursorPos(&point)){veto=true;return;}
        auto ms=GetTickCount64();DWORD active=0;
        GetWindowThreadProcessId(GetForegroundWindow(),&active);
        bool changed=stamp!=input.dwTime, moved=pt.x!=point.x||pt.y!=point.y;
        if((strict&&changed) || (active==pid && ((GetAsyncKeyState(VK_LBUTTON)|GetAsyncKeyState(VK_RBUTTON)|GetAsyncKeyState(VK_MBUTTON))<0 ||
            (changed && (!moved||ms-last>80))))) veto=true;
        pt=point;stamp=input.dwTime;last=ms;
    }
    void finish(){done=true;if(monitor.joinable())monitor.join();}
    ~Activity(){finish();}
};
struct RestartSession {
    DWORD id=0;bool started=false;
    ~RestartSession(){if(started)RmEndSession(id);}
};
// Role 0: new shortcut / update. Role 1: extra plain launch, role 2: our
// own verified activation in a race. Never use forced shutdown or a tree.
extern "C" int request_exit(const Root* target, const Root* survivor, int role,
                          bool logon,bool requireIdle,HANDLE stop){
#ifdef BUBBLE_FIXTURE
    return 0;
#else
    const auto& r=*target;
    DWORD pid=r.pid;
    if ((role==0 && r.kind!=Plain && r.kind!=Update) || (role==1&&r.kind!=Plain) ||
        (role==2&&r.kind!=Enhanced) || (role!=0 && (!survivor || pid==survivor->pid)))return 0;
    const DWORD limit=logon&&role==0&&r.kind==Plain?45000:6000;
    auto expired=[&](){return now()-r.born>u64(limit)*10000 || (stop&&WaitForSingleObject(stop,0)!=WAIT_TIMEOUT);};
    Handle p(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION|SYNCHRONIZE,FALSE,pid));
    if(expired()||!identity(p.h,pid,r.born))return 0;
    Activity guard(pid,r.born,requireIdle||role!=0||r.kind==Update);
    auto start=GetTickCount64();
    while(!guard.veto&&!expired()&&alive(p.h)){
        int windows=window_count(pid);
        if(windows==1)break;
        if(windows!=0||role!=0)return 0;
        Sleep(60);
    }
    if(role==0){
        while(!guard.veto&&!expired()&&alive(p.h)){
            int state=tray_state();
            if(state==1 || (r.kind==Plain&&state==0))break;
            if((!logon&&r.kind!=Update)||GetTickCount64()-start>8000)return 0;
            Sleep(120);
        }
    }
    if(expired()||guard.veto||!alive(p.h))return 0;
    auto matches=[&](){
        Root items[2]{};
        int n=roots(items,2);
        if(n!=(role==0?1:2))return false;
        const Root& item=items[n==2 && items[0].pid!=pid?1:0];
        if(item.pid!=pid||item.born!=r.born||item.kind!=r.kind||item.port!=r.port||wcscmp(item.build,r.build))return false;
        if(role==0)return true;
        const Root& keep=items[items[0].pid==pid?1:0];
        if(keep.pid!=survivor->pid||keep.born!=survivor->born||wcscmp(keep.build,r.build))return false;
        if(role==1)return keep.born<r.born&&window_count(keep.pid)==1&&other_tray(keep.pid)==pid;
        return r.port>=1024&&r.port<=65535&&owns_port(pid,r.born,WORD(r.port));
    };
    if(!matches())return 0;
    RestartSession rm; wchar_t key[CCH_RM_SESSION_KEY+1]{};
    if(RmStartSession(&rm.id,0,key)!=ERROR_SUCCESS)return 0;
    rm.started=true;
    RM_UNIQUE_PROCESS app{pid,{DWORD(r.born),DWORD(r.born>>32)}};
    if(RmRegisterResources(rm.id,0,nullptr,1,&app,0,nullptr))return 0;
    UINT needed=0,count=1;RM_PROCESS_INFO item{};DWORD reboot=0;
    if(RmGetList(rm.id,&needed,&count,&item,&reboot)||count!=1||reboot||
        item.Process.dwProcessId!=pid||ticks(item.Process.ProcessStartTime)!=r.born||
        item.TSSessionId!=session()||(item.ApplicationType!=RmMainWindow&&item.ApplicationType!=RmOtherWindow))return 0;
    if(!matches()||!identity(p.h,pid,r.born)||window_count(pid)!=1||!current_package(r.build))return 0;
    guard.finish();guard.sample();
    if(expired()||guard.veto||!alive(p.h))return 0;
    if((now()-r.born>60000000 || role!=0) && u64(idle_ms())*10000<now()-r.born)return 0;
    if(RmShutdown(rm.id,0,nullptr))return 0;
    return WaitForSingleObject(p.h,logon?20000:5000)==WAIT_OBJECT_0?1:0;
#endif
}
#include "bubble.hpp"
