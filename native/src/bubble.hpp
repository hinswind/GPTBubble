#pragma once
#include <ctime>
#include <utility>
namespace bubble {
struct Row{wstring label;int left;long long reset;unsigned minutes=0;};
static double pace(const Row& row,long long now){
    if(!row.minutes || row.reset<=now || row.left<=0)return -1;
    double part=double(row.reset-now)/(60.0*row.minutes);
    return part<=1?part:-1;
}
struct Model{
    std::vector<Row> rows;
    wstring balance,credits;
    std::vector<long long> expires;
    int count=0;bool error=false;
    Row current() const {
        if(rows.empty())return {L"Codex",0,0};
        return *std::min_element(rows.begin(),rows.end(),[](const Row& a,const Row& b){return a.left<b.left;});
    }
} model;
static HWND bar=nullptr,panel=nullptr,tip=nullptr;
static DWORD owner=0;
static int action=0,dpi=96,scroll=0;
static bool offscreen=false;
static RECT lastRect{};
static int px(int n){return MulDiv(n,dpi,96);}
static wstring date(long long s){
    tm t{}; if(s<=0||_localtime64_s(&t,&s))return L"时间未知";
    wchar_t text[64]{};swprintf_s(text,L"%d月%d日 %02d:%02d",t.tm_mon+1,t.tm_mday,t.tm_hour,t.tm_min);
    return text;
}
static wstring reset(long long s){
    if(s<=0)return L"重置时间未知";
    auto m=(s-time(nullptr)+59)/60;
    wstring text;
    if(m<=0)text=L"即将重置";
    else if(m>=1440)text=std::to_wstring(m/1440)+L"天"+std::to_wstring(m%1440/60)+L"小时后重置";
    else if(m>=60)text=std::to_wstring(m/60)+L"小时"+std::to_wstring(m%60)+L"分后重置";
    else text=std::to_wstring(m)+L"分钟后重置";
    return text+L" · "+date(s);
}
static long long earliest(){
    auto t=time(nullptr);
    for(auto expiry:model.expires)if(expiry>t)return expiry;
    return 0;
}
static int contentHeight(){return 76+int(model.rows.size())*68+(model.count?40+22*int(model.expires.size()):0);}
static int panelHeight(){return std::clamp(contentHeight()+52,190,460);}
static void box(HDC dc,int x,int y,int w,int h,COLORREF c,int r=0){
    if(w<=0||h<=0)return;
    auto oldBrush=SelectObject(dc,GetStockObject(DC_BRUSH));
    auto oldPen=SelectObject(dc,GetStockObject(NULL_PEN));SetDCBrushColor(dc,c);
    RoundRect(dc,px(x),px(y),px(x+w)+1,px(y+h)+1,px(r),px(r));
    SelectObject(dc,oldPen);SelectObject(dc,oldBrush);
}
static void text(HDC dc,const wstring& s,int x,int y,int w,int h,int size,bool right=false,COLORREF color=RGB(48,52,55),bool center=false){
    auto font=CreateFontW(-px(size),0,0,0,FW_MEDIUM,0,0,0,DEFAULT_CHARSET,0,0,CLEARTYPE_QUALITY,0,L"Microsoft YaHei UI");
    auto prev=SelectObject(dc,font);SetBkMode(dc,TRANSPARENT);SetTextColor(dc,color);
    RECT rect{px(x),px(y),px(x+w),px(y+h)};
    DrawTextW(dc,s.c_str(),-1,&rect,DT_SINGLELINE|DT_VCENTER|DT_END_ELLIPSIS|DT_NOPREFIX|(right?DT_RIGHT:(center?DT_CENTER:DT_LEFT)));
    SelectObject(dc,prev);DeleteObject(font);
}
static void draw(HDC dc,bool details){
    const auto row=model.current();
    if(!details){
        box(dc,0,0,224,26,RGB(211,214,215),14);
        box(dc,1,1,222,24,RGB(241,243,244),13);
        if(model.error&&model.rows.empty())box(dc,2,2,220,22,RGB(249,189,188),11);
        else if(row.left>0)box(dc,2,2,std::max(4,220*row.left/100),22,row.left<20?RGB(250,184,177):row.left<50?RGB(255,219,168):RGB(166,225,191),11);
        const double part=pace(row,time(nullptr));
        if(part>0 && model.balance.empty()){
            const int x=std::clamp(2+int(220*part),4,219);
            const int y=(x<65||x>156)?6:21;
            const auto color=RGB(93,118,111);
            box(dc,x,4,1,y-4,color);
            if(y==6)box(dc,x,20,1,2,color);
        }
        text(dc,model.balance.empty()?row.label:L"剩余额度",11,0,86,26,13);
        wstring value=model.balance.empty()?std::to_wstring(row.left)+L"%":model.balance;
        if(model.rows.empty())value=model.error?L"!":L"…";
        text(dc,value,97,0,model.count?94:115,26,12,true);
        if(model.count){
            long long first=earliest(),secs=first-time(nullptr);
            auto color=!first?RGB(134,142,149):secs<=86400?RGB(218,94,80):secs<=259200?RGB(216,136,39):RGB(20,135,71);
            box(dc,196,4,22,18,color,17);
            text(dc,std::to_wstring(model.count),196,4,22,18,11,false,RGB(255,255,255),true);
        }
        return;
    }
    int h=panelHeight(),y=12-scroll;
    box(dc,0,0,344,h,RGB(248,249,250),14);
    SaveDC(dc);IntersectClipRect(dc,0,0,px(344),px(h-48));
    text(dc,L"使用量",16,y,210,26,17);y+=32;
    text(dc,L"可用额度",16,y,130,22,13);
    text(dc,model.credits.empty()?L"暂未提供":model.credits,164,y,162,22,14,true);y+=30;
    for(auto& line:model.rows){
        text(dc,line.label+L"限额",16,y,180,20,13);
        text(dc,L"剩余 "+std::to_wstring(line.left)+L"%",198,y,128,20,13,true);
        box(dc,16,y+23,310,6,RGB(226,230,233),6);
        box(dc,16,y+23,310*line.left/100,6,RGB(48,60,54),6);
        text(dc,reset(line.reset),16,y+31,310,24,12,false,RGB(105,111,119));y+=68;
    }
    if(model.count){
        text(dc,L"可用重置 "+std::to_wstring(model.count)+L" 次",16,y,304,24,13);y+=26;
        for(auto s:model.expires)if(s>time(nullptr)){text(dc,date(s)+L" 到期",16,y,310,22,12);y+=22;}
    }
    RestoreDC(dc,-1);
    box(dc,16,h-42,150,30,RGB(231,235,237),10);box(dc,178,h-42,150,30,RGB(231,235,237),10);
    text(dc,L"刷新用量",16,h-42,150,30,13,false,0,true);text(dc,L"关闭",178,h-42,150,30,13,false,0,true);
}
static void showDetails();
static void hidePanel(){if(panel) ShowWindow(panel,SW_HIDE);}
static LRESULT CALLBACK wndProc(HWND h, UINT m, WPARAM w, LPARAM l){
    bool details=h==panel;
    switch(m){
    case WM_ERASEBKGND:return 1;
    case WM_PAINT:{
        PAINTSTRUCT ps{};auto dc=BeginPaint(h,&ps);RECT r{};GetClientRect(h,&r);
        auto buf=CreateCompatibleDC(dc);auto bmp=CreateCompatibleBitmap(dc,r.right,r.bottom);
        auto old=SelectObject(buf,bmp);draw(buf,details);BitBlt(dc,0,0,r.right,r.bottom,buf,0,0,SRCCOPY);
        SelectObject(buf,old);DeleteObject(bmp);DeleteDC(buf);EndPaint(h,&ps);return 0;
    }
    case WM_LBUTTONDBLCLK:if(!details)showDetails();return 0;
    case WM_MOUSEWHEEL:if(details){
        scroll=std::clamp(scroll-GET_WHEEL_DELTA_WPARAM(w)/3,0,std::max(0,contentHeight()+52-panelHeight()));
        InvalidateRect(panel,nullptr,FALSE);
    }return 0;
    case WM_LBUTTONUP:if(details && HIWORD(l)>=px(panelHeight()-47)){
        if(LOWORD(l)<px(172))action=1;else hidePanel();
    }return 0;
    case WM_KEYDOWN:if(w==VK_ESCAPE)hidePanel();return 0;
    case WM_ACTIVATE:if(details&&LOWORD(w)==WA_INACTIVE)hidePanel();return 0;
    case WM_CLOSE:if(details)hidePanel();else action=2;return 0;
    case WM_CONTEXTMENU:if(!details){
        HMENU menu=CreatePopupMenu();
        AppendMenuW(menu,MF_STRING,1,L"刷新用量");
        AppendMenuW(menu,MF_STRING,3,L"查看用量详情");
        AppendMenuW(menu,MF_SEPARATOR,0,nullptr);
        AppendMenuW(menu,MF_STRING,2,L"退出本次增强");
        auto id=TrackPopupMenu(menu,TPM_RETURNCMD|TPM_RIGHTBUTTON,(short)LOWORD(l),(short)HIWORD(l),0,h,nullptr);
        DestroyMenu(menu);if(id==3)showDetails();else if(id)action=id;
    }return 0;
    case WM_MOUSEMOVE:if(!details && tip){
        MSG msg{h,m,w,l,DWORD(GetMessageTime()),{}};
        GetCursorPos(&msg.pt);
        SendMessageW(tip,TTM_RELAYEVENT,0,(LPARAM)&msg);
    }return 0;
    case WM_NOTIFY:if(((NMHDR*)l)->code==TTN_GETDISPINFOW){
        static wstring hint;POINT p{};GetCursorPos(&p);ScreenToClient(bar,&p);
        if(model.count&&p.x>=px(195))hint=L"可用重置次数 "+std::to_wstring(model.count)+L" · "+(earliest()?L"最早于 "+date(earliest())+L" 到期":L"到期时间未知");
        else if(model.rows.empty())hint=model.error?L"用量暂不可用，右键可刷新":L"正在读取用量…";
        else{
            const auto row=model.current();
            hint=reset(row.reset);
            const auto part=pace(row,time(nullptr));
            if(part>0&&model.balance.empty())hint+=L" · 均匀使用应余 "+std::to_wstring(int(part*100+0.5))+L"%";
        }
        ((NMTTDISPINFOW*)l)->lpszText=hint.data();return 0;
    }break;
    }
    return DefWindowProcW(h,m,w,l);
}
static void shape(HWND h,int width,int height,int rad){
    auto region=CreateRoundRectRgn(0,0,px(width)+1,px(height)+1,px(rad),px(rad));
    if(!SetWindowRgn(h,region,TRUE))DeleteObject(region);
}
static void showDetails(){
    if(offscreen||!panel)return;
    int w=px(344),h=px(panelHeight());
    RECT r{};GetWindowRect(bar,&r);
    MONITORINFO info{};info.cbSize=sizeof(info);
    if(!GetMonitorInfoW(MonitorFromWindow(bar,MONITOR_DEFAULTTONEAREST),&info))return;
    auto a=info.rcWork;
    scroll=0;shape(panel,344,panelHeight(),14);
    SetWindowPos(panel,HWND_TOP,std::clamp((r.left+r.right-w)/2,a.left,std::max(a.left,a.right-w)),
        std::clamp(r.bottom+px(6),a.top,std::max(a.top,a.bottom-h)),w,h,SWP_SHOWWINDOW);
    InvalidateRect(panel,nullptr,FALSE);
}
static HWND findWindow(){
    struct Search {HWND best; long long area;} s{};
    EnumWindows([](HWND h,LPARAM l)->BOOL{
        DWORD id=0;GetWindowThreadProcessId(h,&id);
        if(id!=owner||!IsWindowVisible(h)||IsIconic(h))return TRUE;
        wchar_t name[64]{};GetClassNameW(h,name,64);
        if(wcscmp(name,L"Chrome_WidgetWin_1"))return TRUE;
        int cloaked=0;DwmGetWindowAttribute(h,DWMWA_CLOAKED,&cloaked,sizeof(cloaked));
        RECT r{};if(cloaked||!GetWindowRect(h,&r))return TRUE;
        auto p=(Search*)l;long long area=1LL*(r.right-r.left)*(r.bottom-r.top);
        if(r.right-r.left>500&&r.bottom-r.top>300&&area>p->area){p->best=h;p->area=area;}
        return TRUE;
    },(LPARAM)&s);
    return s.best;
}
static void track(){
    if(!bar||offscreen)return;
    HWND h=findWindow();RECT r{};
    if(!h || (FAILED(DwmGetWindowAttribute(h,DWMWA_EXTENDED_FRAME_BOUNDS,&r,sizeof(r)))&&!GetWindowRect(h,&r))){
        hidePanel();if(IsWindowVisible(bar))ShowWindow(bar,SW_HIDE);return;
    }
    if(IsZoomed(h)){
        MONITORINFO info{};info.cbSize=sizeof(info);
        if(GetMonitorInfoW(MonitorFromWindow(h,MONITOR_DEFAULTTONEAREST),&info))r=info.rcWork;
    }
    int scale=GetDpiForWindow(h);if(!scale)return;
    if(dpi!=scale||!EqualRect(&lastRect,&r)||!IsWindowVisible(bar)){
        hidePanel();dpi=scale;lastRect=r;
        shape(bar,224,26,16);
        SetWindowPos(bar,nullptr,(r.left+r.right-px(224))/2,r.top+px(9),px(224),px(26),SWP_SHOWWINDOW|SWP_NOACTIVATE|SWP_NOZORDER);
        InvalidateRect(bar,nullptr,FALSE);
    }
    HWND above=GetWindow(h,GW_HWNDPREV);
    if(above!=bar && above!=panel)SetWindowPos(bar,above,0,0,0,0,SWP_NOACTIVATE|SWP_NOMOVE|SWP_NOSIZE);
}
}
extern "C" void bubble_data(const wchar_t* credits,const wchar_t* balance,int count,const long long* times,size_t n,bool error){
    using namespace bubble;
    model.rows.clear();model.credits=credits;model.balance=balance;model.count=count;
    if(n)model.expires.assign(times,times+n);else model.expires.clear();
    model.error=error;
}
extern "C" void bubble_row(const wchar_t* label,int left,long long resetAt,unsigned minutes){
    bubble::model.rows.push_back({label,left,resetAt,minutes});
}
extern "C" void bubble_refresh(){
    using namespace bubble;
    if(bar)InvalidateRect(bar,nullptr,FALSE);
    if(panel&&IsWindowVisible(panel))showDetails();
}
extern "C" bool bubble_create(DWORD pid){
    using namespace bubble;
    if(bar)return true;
#ifdef BUBBLE_FIXTURE
    offscreen=true;
#endif
    owner=pid;action=0;lastRect={};dpi=96;
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    auto instance=GetModuleHandleW(nullptr);
    WNDCLASSW cls{};cls.lpfnWndProc=wndProc;cls.hInstance=instance;cls.lpszClassName=L"GPTBubble.Native.Quota";
    cls.style=CS_DBLCLKS;cls.hCursor=LoadCursorW(nullptr,MAKEINTRESOURCEW(32512));
    RegisterClassW(&cls);
    bar=CreateWindowExW(WS_EX_TOOLWINDOW|WS_EX_NOACTIVATE,cls.lpszClassName,L"GPTBubble.UsageBar",WS_POPUP,0,0,224,26,nullptr,nullptr,instance,nullptr);
    if(!bar)return false;
    panel=CreateWindowExW(WS_EX_TOOLWINDOW,cls.lpszClassName,L"GPTBubble.UsageDetails",WS_POPUP,0,0,344,260,bar,nullptr,instance,nullptr);
    INITCOMMONCONTROLSEX init{sizeof(init),ICC_WIN95_CLASSES};InitCommonControlsEx(&init);
    tip=CreateWindowExW(WS_EX_TOOLWINDOW,TOOLTIPS_CLASSW,nullptr,WS_POPUP|TTS_ALWAYSTIP|TTS_NOPREFIX,CW_USEDEFAULT,CW_USEDEFAULT,CW_USEDEFAULT,CW_USEDEFAULT,bar,nullptr,instance,nullptr);
    TOOLINFOW ti{};ti.cbSize=sizeof(ti);ti.hwnd=bar;ti.rect={0,0,2000,800};ti.lpszText=LPSTR_TEXTCALLBACKW;
    SendMessageW(tip,TTM_ADDTOOLW,0,(LPARAM)&ti);SendMessageW(tip,TTM_SETDELAYTIME,TTDT_INITIAL,180);
    return true;
}
extern "C" void bubble_destroy(){
    using namespace bubble;
    if(tip)DestroyWindow(tip);
    if(bar)DestroyWindow(bar);
    bar=panel=tip=nullptr;action=0;
}
extern "C" int bubble_pump(bool show){
    using namespace bubble;
    if(show)track();
    MSG msg{};
    while(PeekMessageW(&msg,nullptr,0,0,PM_REMOVE)){TranslateMessage(&msg);DispatchMessageW(&msg);}
    return std::exchange(action,0);
}
#ifdef BUBBLE_FIXTURE
extern "C" bool fixture_paint(){
    using namespace bubble;
    if(!bar||!panel||IsWindowVisible(bar)||model.rows.empty())return false;
    auto screen=GetDC(nullptr);auto dc=CreateCompatibleDC(screen);
    auto bmp=CreateCompatibleBitmap(screen,344,460);auto old=SelectObject(dc,bmp);
    auto saved=model.rows;
    for(auto &r:model.rows)r.reset=time(nullptr)+r.minutes*30LL+5;
    draw(dc,false);
    COLORREF c=GetPixel(dc,px(80),px(10));
    COLORREF marker=GetPixel(dc,px(112),px(10));
    model.rows=std::move(saved);
    draw(dc,true);
    SelectObject(dc,old);DeleteObject(bmp);DeleteDC(dc);ReleaseDC(nullptr,screen);
    return GetGValue(c)>GetRValue(c)+12 && marker==RGB(93,118,111) && model.current().left==63;
}
#endif
