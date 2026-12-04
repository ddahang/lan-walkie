// 局域网对讲机 PC WebView2 轻量版
// 单文件 Go 程序：内嵌 HTTP + WebSocket 基站 + UDP 信标，界面用系统自带 WebView2 渲染
// 说明：不使用 go-webview2 的高层封装（它不暴露 IsVisible，会导致页面白屏），
// 而是自建 Win32 窗口 + 直接驱动 edge.Chromium 控制器。
package main

import (
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math/rand"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"

	"github.com/gorilla/websocket"
	"github.com/jchv/go-webview2/pkg/edge"
)

//go:embed public/index.html
var indexTemplate string

const beaconPort = 56789

var logFile *os.File
var logMu sync.Mutex

func logf(format string, a ...interface{}) {
	logMu.Lock()
	defer logMu.Unlock()
	line := time.Now().Format("2006-01-02 15:04:05 ") + fmt.Sprintf(format, a...) + "\n"
	if logFile != nil {
		logFile.WriteString(line)
	}
}

func configDir() string {
	base, err := os.UserCacheDir() // %LOCALAPPDATA%
	if err != nil {
		base = "."
	}
	return filepath.Join(base, "LANWalkieWebView2")
}

func messageBox(msg string) {
	user32 := syscall.NewLazyDLL("user32.dll")
	proc := user32.NewProc("MessageBoxW")
	title, _ := syscall.UTF16PtrFromString("局域网对讲机")
	text, _ := syscall.UTF16PtrFromString(msg)
	proc.Call(0, uintptr(unsafe.Pointer(text)), uintptr(unsafe.Pointer(title)), 0x10)
}

func fatal(msg string) {
	messageBox(msg)
	os.Exit(1)
}

// ---------------- 频道口令（持久化，重启不变） ----------------
func loadChannel(dir string) (string, string) {
	path := filepath.Join(dir, "channel.json")
	pwd := ""
	if b, err := os.ReadFile(path); err == nil {
		var v struct{ Pwd string `json:"pwd"` }
		if json.Unmarshal(b, &v) == nil {
			pwd = v.Pwd
		}
	}
	if pwd == "" {
		pwd = fmt.Sprintf("%06d", rand.New(rand.NewSource(time.Now().UnixNano())).Intn(900000)+100000)
		os.WriteFile(path, []byte(`{"pwd":"`+pwd+`"}`), 0644)
	}
	sum := sha256.Sum256([]byte(pwd))
	return pwd, strings.ToUpper(hex.EncodeToString(sum[:])[:6])
}

// ---------------- WebSocket 中继（半双工仲裁） ----------------
type client struct {
	conn   *websocket.Conn
	id     int
	name   string
	writeM sync.Mutex
}

func (c *client) sendJSON(v interface{}) {
	b, err := json.Marshal(v)
	if err != nil {
		return
	}
	c.writeM.Lock()
	defer c.writeM.Unlock()
	c.conn.WriteMessage(websocket.TextMessage, b)
}

var upgrader = websocket.Upgrader{
	ReadBufferSize:  64 * 1024,
	WriteBufferSize: 64 * 1024,
	CheckOrigin:     func(r *http.Request) bool { return true },
}

func serveWS(h *hub, w http.ResponseWriter, r *http.Request) {
	conn, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	h.mu.Lock()
	c := &client{conn: conn, id: h.nextID}
	c.name = fmt.Sprintf("设备%d", h.nextID)
	h.nextID++
	h.clients[c] = struct{}{}
	online := len(h.clients)
	h.mu.Unlock()
	logf("[+] 新连接 %s, 在线 %d", r.RemoteAddr, online)

	defer func() {
		h.mu.Lock()
		delete(h.clients, c)
		wasTalker := h.talker == c
		if wasTalker {
			h.talker = nil
		}
		peers := h.peers()
		h.mu.Unlock()
		conn.Close()
		if wasTalker {
			h.broadcast(map[string]interface{}{"type": "talk-end", "id": c.id}, nil)
		}
		h.broadcast(map[string]interface{}{"type": "peers", "peers": peers}, nil)
		logf("[-] %s 断开", c.name)
	}()

	for {
		mt, data, err := conn.ReadMessage()
		if err != nil {
			return
		}
		if mt == websocket.BinaryMessage {
			h.mu.Lock()
			isTalker := h.talker == c
			targets := make([]*client, 0, len(h.clients))
			if isTalker {
				for o := range h.clients {
					if o != c {
						targets = append(targets, o)
					}
				}
			}
			h.mu.Unlock()
			for _, o := range targets {
				o.writeM.Lock()
				o.conn.WriteMessage(websocket.BinaryMessage, data)
				o.writeM.Unlock()
			}
			continue
		}
		var msg map[string]interface{}
		if json.Unmarshal(data, &msg) != nil {
			continue
		}
		switch msg["type"] {
		case "hello":
			pwd, _ := msg["pwd"].(string)
			if pwd != h.pwd {
				c.sendJSON(map[string]interface{}{"type": "auth-failed", "reason": "频道口令错误"})
				time.Sleep(200 * time.Millisecond)
				return
			}
			if n, ok := msg["name"].(string); ok && n != "" {
				if rr := []rune(n); len(rr) > 20 {
					n = string(rr[:20])
				}
				c.name = n
			}
			c.sendJSON(map[string]interface{}{"type": "welcome", "id": c.id, "self": c.name, "channel": h.channel})
			h.mu.Lock()
			peers := h.peers()
			h.mu.Unlock()
			h.broadcast(map[string]interface{}{"type": "peers", "peers": peers}, nil)
			logf("[auth] %s 加入频道 %s", c.name, h.channel)
		case "talk-start":
			h.mu.Lock()
			if h.talker == nil {
				h.talker = c
				h.mu.Unlock()
				c.sendJSON(map[string]interface{}{"type": "talk-granted"})
				h.broadcast(map[string]interface{}{"type": "talk-start", "id": c.id, "name": c.name}, c)
			} else {
				t := h.talker
				h.mu.Unlock()
				c.sendJSON(map[string]interface{}{"type": "talk-busy", "talker": t.name})
			}
		case "talk-end":
			h.mu.Lock()
			if h.talker == c {
				h.talker = nil
				h.mu.Unlock()
				h.broadcast(map[string]interface{}{"type": "talk-end", "id": c.id}, nil)
			} else {
				h.mu.Unlock()
			}
		}
	}
}

type hub struct {
	mu      sync.Mutex
	clients map[*client]struct{}
	talker  *client
	nextID  int
	pwd     string
	channel string
}

func newHub(pwd, channel string) *hub {
	return &hub{clients: map[*client]struct{}{}, pwd: pwd, channel: channel, nextID: 1}
}

func (h *hub) peers() []map[string]interface{} {
	list := make([]map[string]interface{}, 0, len(h.clients))
	for c := range h.clients {
		list = append(list, map[string]interface{}{"id": c.id, "name": c.name})
	}
	return list
}

func (h *hub) broadcast(v interface{}, exclude *client) {
	h.mu.Lock()
	targets := make([]*client, 0, len(h.clients))
	for c := range h.clients {
		if c != exclude {
			targets = append(targets, c)
		}
	}
	h.mu.Unlock()
	for _, c := range targets {
		c.sendJSON(v)
	}
}

// ---------------- HTTP ----------------
func pageHTML(h *hub, lanIP string, port int, pc bool) string {
	host := fmt.Sprintf("localhost:%d", port)
	if lanIP != "" {
		host = fmt.Sprintf("%s:%d", lanIP, port)
	}
	cfg, _ := json.Marshal(map[string]interface{}{"pwd": h.pwd, "channel": h.channel, "host": host, "pc": pc})
	return strings.Replace(indexTemplate, "/*__WALKIE_CFG__*/", "window.WALKIE_CFG = "+string(cfg)+";", 1)
}

func lanIP() string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return ""
	}
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			if ipnet, ok := a.(*net.IPNet); ok {
				if v4 := ipnet.IP.To4(); v4 != nil {
					return v4.String()
				}
			}
		}
	}
	return ""
}

// 已有实例检测：避免重复启动抢端口
func existingPort() int {
	for p := 8080; p <= 8089; p++ {
		resp, err := (&http.Client{Timeout: 400 * time.Millisecond}).Get(fmt.Sprintf("http://127.0.0.1:%d/", p))
		if err != nil {
			continue
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 8192))
		resp.Body.Close()
		if strings.Contains(string(body), "WALKIE_CFG") {
			return p
		}
	}
	return 0
}

var serverPort int

func startServer(h *hub) int {
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		logf("HTTP %s %s ua=%s", r.Method, r.URL.Path, r.UserAgent())
		// 网页端 WebSocket 连的是 ws://host（根路径），这里兼容升级请求
		if strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			serveWS(h, w, r)
			return
		}
		if r.URL.Path != "/" && r.URL.Path != "/index.html" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		// 页面随程序内嵌，必须每次重新拉取，避免 WebView2 用到旧缓存版本
		w.Header().Set("Cache-Control", "no-store, no-cache, must-revalidate")
		w.Header().Set("Pragma", "no-cache")
		w.Write([]byte(pageHTML(h, lanIP(), serverPort, r.URL.Query().Get("pc") == "1")))
	})
	for p := 8080; p <= 8089; p++ {
		ln, err := net.Listen("tcp", fmt.Sprintf("0.0.0.0:%d", p))
		if err != nil {
			continue
		}
		serverPort = p
		srv := &http.Server{Handler: mux}
		go func() {
			if err := srv.Serve(ln); err != nil && err != http.ErrServerClosed {
				logf("http 服务退出: %v", err)
			}
		}()
		return p
	}
	fatal("8080~8089 端口均被占用，无法启动基站")
	return 0
}

// ---------------- UDP 信标 ----------------
func beaconLoop(port int, channel string) {
	name, _ := os.Hostname()
	payload, _ := json.Marshal(map[string]interface{}{
		"app": "lan-walkie", "port": port, "ch": channel, "name": name + "-BaseStation",
	})
	addr := &net.UDPAddr{IP: net.IPv4bcast, Port: beaconPort}
	conn, err := net.DialUDP("udp4", nil, addr)
	if err != nil {
		logf("UDP 信标失败: %v", err)
		return
	}
	defer conn.Close()
	for {
		conn.Write(payload)
		time.Sleep(3 * time.Second)
	}
}

// ---------------- Win32 窗口 ----------------
var (
	user32   = syscall.NewLazyDLL("user32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")
	shell32  = syscall.NewLazyDLL("shell32.dll")

	procRegisterClassExW  = user32.NewProc("RegisterClassExW")
	procCreateWindowExW   = user32.NewProc("CreateWindowExW")
	procDefWindowProcW    = user32.NewProc("DefWindowProcW")
	procDestroyWindow     = user32.NewProc("DestroyWindow")
	procShowWindow        = user32.NewProc("ShowWindow")
	procUpdateWindow      = user32.NewProc("UpdateWindow")
	procGetMessageW       = user32.NewProc("GetMessageW")
	procTranslateMessage  = user32.NewProc("TranslateMessage")
	procDispatchMessageW  = user32.NewProc("DispatchMessageW")
	procPostQuitMessage   = user32.NewProc("PostQuitMessage")
	procGetSystemMetrics  = user32.NewProc("GetSystemMetrics")
	procAdjustWindowRect  = user32.NewProc("AdjustWindowRect")
	procLoadImageW        = user32.NewProc("LoadImageW")
	procLoadCursorW       = user32.NewProc("LoadCursorW")
	procSetDpiAwareCtx    = user32.NewProc("SetProcessDpiAwarenessContext")
	procGetDpiForSystem   = user32.NewProc("GetDpiForSystem")
	procSetWindowTextW    = user32.NewProc("SetWindowTextW")
	procGetModuleHandleW  = kernel32.NewProc("GetModuleHandleW")
	procGetClientRect     = user32.NewProc("GetClientRect")
	procGetDpiForWindow   = user32.NewProc("GetDpiForWindow")
	procSetWindowPos      = user32.NewProc("SetWindowPos")
	procGetWindowRect     = user32.NewProc("GetWindowRect")
	procSendMessageW      = user32.NewProc("SendMessageW")
	procPostMessageW      = user32.NewProc("PostMessageW")
	procGetCursorPos      = user32.NewProc("GetCursorPos")
	procIsIconic          = user32.NewProc("IsIconic")
	procSetForegroundWin  = user32.NewProc("SetForegroundWindow")
	procCreatePopupMenu   = user32.NewProc("CreatePopupMenu")
	procAppendMenuW       = user32.NewProc("AppendMenuW")
	procTrackPopupMenu    = user32.NewProc("TrackPopupMenu")
	procDestroyMenu       = user32.NewProc("DestroyMenu")
	procOpenClipboard     = user32.NewProc("OpenClipboard")
	procEmptyClipboard    = user32.NewProc("EmptyClipboard")
	procSetClipboardData  = user32.NewProc("SetClipboardData")
	procCloseClipboard    = user32.NewProc("CloseClipboard")
	procGlobalAlloc       = kernel32.NewProc("GlobalAlloc")
	procGlobalLock        = kernel32.NewProc("GlobalLock")
	procGlobalUnlock      = kernel32.NewProc("GlobalUnlock")
	procShellNotifyIcon   = shell32.NewProc("Shell_NotifyIconW")
)

type wndClassExW struct {
	CbSize        uint32
	Style         uint32
	LpfnWndProc   uintptr
	CbClsExtra    int32
	CbWndExtra    int32
	HInstance     uintptr
	HIcon         uintptr
	HCursor       uintptr
	HbrBackground uintptr
	LpszMenuName  *uint16
	LpszClassName *uint16
	HIconSm       uintptr
}

type winMsg struct {
	Hwnd    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      struct{ X, Y int32 }
}

type winRect struct{ Left, Top, Right, Bottom int32 }

type minMaxInfo struct {
	PtReserved     struct{ X, Y int32 }
	PtMaxSize      struct{ X, Y int32 }
	PtMaxPosition  struct{ X, Y int32 }
	PtMinTrackSize struct{ X, Y int32 } // 注意：Win32 中 minTrack 在 maxTrack 之前
	PtMaxTrackSize struct{ X, Y int32 }
}

const (
	wsOverlappedWindow = 0x00CF0000
	wmSize             = 0x0005
	wmClose            = 0x0010
	wmDestroy          = 0x0002
	wmGetMinMaxInfo    = 0x0024
	wmDpiChanged       = 0x02E0
	swShow             = 5
	imageIcon          = 1
	lrDefaultSize      = 0x0040
	lrShared           = 0x8000
	idcArrow           = 32512
	smCxScreen         = 0
	smCyScreen         = 1
	colorWindow        = 6 // COLOR_WINDOW + 1
	swpNoZOrder        = 0x0004
	swpNoActivate      = 0x0010
	wmSetIcon          = 0x0080
	wmTray             = 0x8001 // WM_APP + 1
	wmRButtonUp        = 0x0205
	wmLButtonDblClk    = 0x0203
	swHide             = 0
	swRestore          = 9
	sizeMinimized      = 1
	iconBig            = 1
	iconSmall          = 0
	smCxIcon           = 11
	smCyIcon           = 12
	smCxSmIcon         = 49
	smCySmIcon         = 50
	nimAdd             = 0
	nimDelete          = 2
	nifMessage         = 0x00000001
	nifIcon            = 0x00000002
	nifTip             = 0x00000004
	nifInfo            = 0x00000010
	niifInfo           = 0x00000001
	mfString           = 0x00000000
	mfSeparator        = 0x00000800
	tpmRightButton     = 0x0002
	tpmReturnCmd       = 0x0100
	cfUnicodeText      = 13
	gmemMoveable       = 0x0002
	menuShowWindow     = 1001
	menuCopyInfo       = 1002
	menuExit           = 1003
)

var (
	uiChromium *edge.Chromium
	uiHWND     uintptr
	dpiScale   = 1.0
	minW       = 470
	minH       = 700

	gInst        uintptr
	hIconBig     uintptr
	hIconSm      uintptr
	trayAdded    bool
	trayTipShown bool
	quitting     bool
	appPort      int
	appPwd       string
	appChannel   string
)

type notifyIconData struct {
	CbSize           uint32
	HWnd             uintptr
	UID              uint32
	UFlags           uint32
	UCallbackMessage uint32
	HIcon            uintptr
	SzTip            [128]uint16
	DwState          uint32
	DwStateMask      uint32
	SzInfo           [256]uint16
	UVersion         uint32
	SzInfoTitle      [64]uint16
	DwInfoFlags      uint32
	GuidItem         [16]byte
	HBalloonIcon     uintptr
}

func setUTF16Field(dst []uint16, s string) {
	u := utf16.Encode([]rune(s))
	if len(u) > len(dst)-1 {
		u = u[:len(dst)-1]
	}
	copy(dst, u)
}

func newNotifyIconData(hwnd uintptr) *notifyIconData {
	n := &notifyIconData{CbSize: uint32(unsafe.Sizeof(notifyIconData{}))}
	n.HWnd = hwnd
	n.UID = 1
	n.UFlags = nifMessage | nifIcon | nifTip
	n.UCallbackMessage = wmTray
	n.HIcon = hIconSm
	if n.HIcon == 0 {
		n.HIcon = hIconBig
	}
	setUTF16Field(n.SzTip[:], "局域网对讲机 · 基站运行中")
	return n
}

func addTray(hwnd uintptr) bool {
	n := newNotifyIconData(hwnd)
	r, _, _ := procShellNotifyIcon.Call(nimAdd, uintptr(unsafe.Pointer(n)))
	if r == 0 {
		// 上次异常退出可能留下僵尸图标，先删再重加
		procShellNotifyIcon.Call(nimDelete, uintptr(unsafe.Pointer(n)))
		r, _, _ = procShellNotifyIcon.Call(nimAdd, uintptr(unsafe.Pointer(n)))
	}
	trayAdded = r != 0
	logf("托盘图标已添加: %v", trayAdded)
	return trayAdded
}

func removeTray() {
	if !trayAdded {
		return
	}
	n := newNotifyIconData(uiHWND)
	procShellNotifyIcon.Call(nimDelete, uintptr(unsafe.Pointer(n)))
	trayAdded = false
}

func balloon(title, msg string) {
	if !trayAdded {
		return
	}
	n := newNotifyIconData(uiHWND)
	n.UFlags = nifInfo
	setUTF16Field(n.SzInfo[:], msg)
	setUTF16Field(n.SzInfoTitle[:], title)
	n.DwInfoFlags = niifInfo
	const nimModify = 1
	procShellNotifyIcon.Call(nimModify, uintptr(unsafe.Pointer(n)))
}

func showMainWindow() {
	if uiHWND == 0 {
		return
	}
	// 只有最小化时才 RESTORE；普通隐藏用 SHOW，避免系统用记忆的旧还原尺寸改窗口大小
	if r, _, _ := procIsIconic.Call(uiHWND); r != 0 {
		procShowWindow.Call(uiHWND, swRestore)
	} else {
		procShowWindow.Call(uiHWND, swShow)
	}
	procSetForegroundWin.Call(uiHWND)
	if uiChromium != nil {
		uiChromium.Resize()
	}
}

func setClipboardText(s string) bool {
	u := append(utf16.Encode([]rune(s)), 0)
	h, _, _ := procGlobalAlloc.Call(gmemMoveable, uintptr(len(u)*2))
	if h == 0 {
		return false
	}
	p, _, _ := procGlobalLock.Call(h)
	if p == 0 {
		return false
	}
	copy(unsafe.Slice((*uint16)(unsafe.Pointer(p)), len(u)), u)
	procGlobalUnlock.Call(h)
	if r, _, _ := procOpenClipboard.Call(0); r == 0 {
		return false
	}
	procEmptyClipboard.Call()
	procSetClipboardData.Call(cfUnicodeText, h)
	procCloseClipboard.Call()
	return true
}

func trayMenu(hwnd uintptr) {
	menu, _, _ := procCreatePopupMenu.Call()
	if menu == 0 {
		return
	}
	add := func(id uintptr, text string) {
		p, _ := syscall.UTF16PtrFromString(text)
		procAppendMenuW.Call(menu, mfString, id, uintptr(unsafe.Pointer(p)))
	}
	add(menuShowWindow, "显示窗口")
	add(menuCopyInfo, "复制接入信息")
	sep, _ := syscall.UTF16PtrFromString("")
	procAppendMenuW.Call(menu, mfSeparator, 0, uintptr(unsafe.Pointer(sep)))
	add(menuExit, "退出（停止基站）")

	var pt struct{ X, Y int32 }
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	// 菜单前必须把窗口设为前台，否则点空白处菜单不会消失
	procSetForegroundWin.Call(hwnd)
	r, _, _ := procTrackPopupMenu.Call(menu,
		tpmRightButton|tpmReturnCmd,
		uintptr(pt.X), uintptr(pt.Y), 0, hwnd, 0)
	procDestroyMenu.Call(menu)
	procPostMessageW.Call(hwnd, 0, 0, 0)

	switch int(r) {
	case menuShowWindow:
		showMainWindow()
	case menuCopyInfo:
		info := fmt.Sprintf("http://%s:%d  频道 %s  口令 %s", lanIP(), appPort, appChannel, appPwd)
		if setClipboardText(info) {
			balloon("已复制接入信息", info)
		}
	case menuExit:
		quitting = true
		procDestroyWindow.Call(hwnd)
	}
}

func loadIconFor(cxIdx, cyIdx uintptr) uintptr {
	cx, _, _ := procGetSystemMetrics.Call(cxIdx)
	cy, _, _ := procGetSystemMetrics.Call(cyIdx)
	if cx == 0 {
		cx = 32
	}
	if cy == 0 {
		cy = 32
	}
	// rsrc 生成的 RT_GROUP_ICON 是 ID 2（ID 1 被 manifest 占用），1 作兼容回退
	for _, id := range []uintptr{2, 1} {
		if h, _, _ := procLoadImageW.Call(gInst, id, imageIcon, cx, cy, lrShared); h != 0 {
			return h
		}
	}
	for _, id := range []uintptr{2, 1} {
		if h, _, _ := procLoadImageW.Call(gInst, id, imageIcon, 0, 0, lrDefaultSize); h != 0 {
			return h
		}
	}
	return 0
}

func wndProc(hwnd, msg, wp, lp uintptr) uintptr {
	switch msg {
	case wmSize:
		// 最小化时客户区是 0×0，跳过 Resize 避免把 WebView2 尺寸设成 0
		if wp != sizeMinimized && uiChromium != nil {
			uiChromium.Resize()
		}
	case wmGetMinMaxInfo:
		// 先让系统填好默认值（含 ptMaxTrackSize = 屏幕工作区），再覆盖最小尺寸
		r, _, _ := procDefWindowProcW.Call(hwnd, msg, wp, lp)
		mmi := (*minMaxInfo)(unsafe.Pointer(lp))
		mmi.PtMinTrackSize.X = int32(float64(minW) * dpiScale)
		mmi.PtMinTrackSize.Y = int32(float64(minH) * dpiScale)
		return r
	case wmDpiChanged:
		// 窗口被拖到不同缩放比例的显示器：更新 DPI 系数并按系统建议矩形重排
		if dpi := uint32(uint32(wp) >> 16); dpi > 0 {
			dpiScale = float64(dpi) / 96.0
			logf("DPI 变为 %d（缩放 %.0f%%）", dpi, dpiScale*100)
		}
		if lp != 0 {
			r := (*winRect)(unsafe.Pointer(lp))
			procSetWindowPos.Call(hwnd, 0,
				uintptr(r.Left), uintptr(r.Top),
				uintptr(r.Right-r.Left), uintptr(r.Bottom-r.Top),
				swpNoZOrder|swpNoActivate)
		}
		if uiChromium != nil {
			uiChromium.Resize()
		}
		return 0
	case wmTray:
		switch uint32(lp) & 0xFFFF {
		case wmLButtonDblClk:
			showMainWindow()
		case wmRButtonUp:
			trayMenu(hwnd)
		}
		return 0
	case wmClose:
		// 点 × 不退出：收到托盘继续当基站，只有托盘菜单"退出"才真正结束
		if quitting {
			procDestroyWindow.Call(hwnd)
			return 0
		}
		procShowWindow.Call(hwnd, swHide)
		if !trayTipShown {
			trayTipShown = true
			balloon("仍在后台运行", "基站继续工作，双击托盘图标可重新打开窗口")
		}
		return 0
	case wmDestroy:
		procPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := procDefWindowProcW.Call(hwnd, msg, wp, lp)
	return r
}

// scaleDpi 适配高 DPI 屏幕
func scaleDpi(v int) int { return int(float64(v) * dpiScale) }

func createWindow(title string, w, h int) uintptr {
	// 关闭 DPI 虚拟化，避免高分屏模糊
	if procSetDpiAwareCtx.Find() == nil {
		procSetDpiAwareCtx.Call(^uintptr(3)) // PER_MONITOR_AWARE_V2 = -4
	}
	if procGetDpiForSystem.Find() == nil {
		if dpi, _, _ := procGetDpiForSystem.Call(); dpi > 0 {
			dpiScale = float64(dpi) / 96.0
		}
	}

	hInst, _, _ := procGetModuleHandleW.Call(0)
	gInst = hInst
	className, _ := syscall.UTF16PtrFromString("LanWalkieWnd")
	windowName, _ := syscall.UTF16PtrFromString(title)

	// 按系统度量分别加载大/小图标：PNG 压缩的 ICO 条目 LoadImage 读不出来（会回退成默认图标）
	hIconBig = loadIconFor(smCxIcon, smCyIcon)
	hIconSm = loadIconFor(smCxSmIcon, smCySmIcon)
	if hIconBig == 0 {
		hIconBig = hIconSm
	}
	if hIconSm == 0 {
		hIconSm = hIconBig
	}
	logf("图标句柄 big=%#x small=%#x", hIconBig, hIconSm)
	cursor, _, _ := procLoadCursorW.Call(0, idcArrow)

	wc := wndClassExW{
		CbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		LpfnWndProc:   syscall.NewCallback(wndProc),
		HInstance:     hInst,
		HIcon:         hIconBig,
		HIconSm:       hIconSm,
		HCursor:       cursor,
		HbrBackground: colorWindow,
		LpszClassName: className,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	winW := scaleDpi(w)
	winH := scaleDpi(h)
	scrW, _, _ := procGetSystemMetrics.Call(smCxScreen)
	scrH, _, _ := procGetSystemMetrics.Call(smCyScreen)

	r := winRect{0, 0, int32(winW), int32(winH)}
	procAdjustWindowRect.Call(uintptr(unsafe.Pointer(&r)), wsOverlappedWindow, 0)
	outerW := int(r.Right - r.Left)
	outerH := int(r.Bottom - r.Top)
	posX := (int(scrW) - outerW) / 2
	posY := (int(scrH) - outerH) / 2
	if posX < 0 {
		posX = 100
	}
	if posY < 0 {
		posY = 100
	}

	hwnd, _, _ := procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(className)),
		uintptr(unsafe.Pointer(windowName)),
		wsOverlappedWindow,
		uintptr(posX), uintptr(posY), uintptr(outerW), uintptr(outerH),
		0, 0, hInst, 0,
	)

	// 显式设置窗口图标（标题栏 + 任务栏 + Alt+Tab 都用这里）
	if hwnd != 0 {
		procSendMessageW.Call(hwnd, wmSetIcon, iconBig, hIconBig)
		procSendMessageW.Call(hwnd, wmSetIcon, iconSmall, hIconSm)
	}

	// 按真实 DPI 校正：确保客户区（CSS 像素）恰好是 w×h，避免网页被横向截断
	if hwnd != 0 && procGetDpiForWindow.Find() == nil {
		var before winRect
		procGetWindowRect.Call(hwnd, uintptr(unsafe.Pointer(&before)))
		logf("创建后外框 %dx%d（请求 %dx%d）", before.Right-before.Left, before.Bottom-before.Top, outerW, outerH)
		if dpi, _, _ := procGetDpiForWindow.Call(hwnd); dpi > 0 {
			dpiScale = float64(dpi) / 96.0
			cr := winRect{0, 0, int32(float64(w) * dpiScale), int32(float64(h) * dpiScale)}
			procAdjustWindowRect.Call(uintptr(unsafe.Pointer(&cr)), wsOverlappedWindow, 0)
			ow := int(cr.Right - cr.Left)
			oh := int(cr.Bottom - cr.Top)
			nx := (int(scrW) - ow) / 2
			ny := (int(scrH) - oh) / 2
			if nx < 0 {
				nx = 60
			}
			if ny < 0 {
				ny = 60
			}
			ret, _, errno := procSetWindowPos.Call(hwnd, 0, uintptr(nx), uintptr(ny), uintptr(ow), uintptr(oh), swpNoZOrder|swpNoActivate)
			var got winRect
			procGetWindowRect.Call(hwnd, uintptr(unsafe.Pointer(&got)))
			logf("窗口校正 DPI=%.2f 客户区目标 %dx%d 请求外框 %dx%d 实测外框 %dx%d ret=%d err=%v",
				dpiScale, w, h, ow, oh, got.Right-got.Left, got.Bottom-got.Top, ret, errno)
			_ = outerW
			_ = outerH
		}
	}
	return hwnd
}

func runMessageLoop() {
	var m winMsg
	for {
		r, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			return
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
}

// findRuntimeFolder 定位 WebView2 运行时（支持固定版 FixedVersionRuntime 随包携带）
// 有些机器系统级运行时损坏（注册表有版本号但无法绘制），必须指定固定版运行时目录。
func findRuntimeFolder() string {
	hasExe := func(p string) bool {
		if p == "" {
			return false
		}
		st, err := os.Stat(filepath.Join(p, "msedgewebview2.exe"))
		return err == nil && !st.IsDir()
	}
	exeDir := ""
	if p, err := os.Executable(); err == nil {
		exeDir = filepath.Dir(p)
	}
	// 1) 显式环境变量
	for _, k := range []string{"WV2_RUNTIME", "WEBVIEW2_BROWSER_EXECUTABLE_FOLDER"} {
		if v := strings.Trim(os.Getenv(k), "\" "); hasExe(v) {
			v = filepath.Clean(v)
			logf("运行时（%s）: %s", k, v)
			return v
		}
	}
	// 2) 程序目录下的 WebView2Runtime
	if p := filepath.Join(exeDir, "WebView2Runtime"); hasExe(p) {
		logf("运行时（程序目录）: %s", p)
		return p
	}
	// 3) 程序目录下的 Microsoft.WebView2.FixedVersionRuntime.* （取版本号最大）
	if m, _ := filepath.Glob(filepath.Join(exeDir, "Microsoft.WebView2.FixedVersionRuntime.*")); len(m) > 0 {
		best := ""
		for _, d := range m {
			if hasExe(d) && d > best {
				best = d
			}
		}
		if best != "" {
			logf("运行时（程序目录固定版）: %s", best)
			return best
		}
	}
	// 4) 用户数据目录下的 WebView2Runtime
	if p := filepath.Join(configDir(), "WebView2Runtime"); hasExe(p) {
		logf("运行时（用户目录）: %s", p)
		return p
	}
	logf("运行时：使用系统安装版")
	return ""
}

func main() {
	runtime.LockOSThread()
	// WebView2 要求 UI 线程为 STA 公寓（Win32 宿主必须显式初始化 COM）
	ole32 := syscall.NewLazyDLL("ole32.dll")
	if proc := ole32.NewProc("CoInitializeEx"); proc.Find() == nil {
		if hr, _, _ := proc.Call(0, 2); int32(hr) >= 0 { // COINIT_APARTMENTTHREADED
			logf("COM 已初始化为 STA (hr=%#x)", hr)
		} else {
			logf("CoInitializeEx 返回 %#x", hr)
		}
	}
	dir := configDir()
	os.MkdirAll(dir, 0755)
	if f, err := os.OpenFile(filepath.Join(dir, "app.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0644); err == nil {
		logFile = f
		log.SetOutput(f)
	}
	pwd, ch := loadChannel(dir)
	logf("=== 启动 === 频道 %s", ch)
	appPwd, appChannel = pwd, ch

	port := existingPort()
	appPort = port
	if port > 0 {
		logf("检测到已运行实例，直接附着到端口 %d", port)
	} else {
		h := newHub(pwd, ch)
		port = startServer(h)
		appPort = port
		go beaconLoop(port, ch)
		logf("基站启动于 %d 端口，局域网地址 %s", port, lanIP())
	}

	// 麦克风：Chromium 参数自动放行授权请求（仍使用真实麦克风，不弹权限框）
	// --no-sandbox 必须加：部分机器（装了还原精灵/安全软件）Chromium 沙箱无法启动，
	// 表现为 WebView2 初始化成功、页面也请求了，但窗口永远白屏/黑屏不绘制。
	// 本程序只加载本机 127.0.0.1 的页面，关闭沙箱不影响安全。
	// 关闭 Chromium 的后台节流/遮挡降频：窗口最小化或隐藏到托盘后，
	// 页面仍要持续处理 WebSocket 音频帧与 VOX 检测，不能被当成后台标签页降频。
	browserArgs := "--no-sandbox --use-fake-ui-for-media-stream" +
		" --disable-background-timer-throttling" +
		" --disable-backgrounding-occluded-windows" +
		" --disable-renderer-backgrounding" +
		" --disable-features=CalculateNativeWinOcclusion"
	if os.Getenv("WV2_SOFT_RENDER") != "" {
		browserArgs += " --disable-gpu"
	}
	if dp := os.Getenv("WV2_DEBUG_PORT"); dp != "" {
		browserArgs += " --remote-debugging-port=" + dp
	}
	if extra := os.Getenv("WV2_ARGS"); extra != "" {
		browserArgs += " " + extra
	}
	os.Setenv("WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS", browserArgs)
	// 定位运行时（固定版优先），找不到就用系统安装版
	rtFolder := findRuntimeFolder()
	if rtFolder != "" {
		os.Setenv("WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", rtFolder)
	}

	uiHWND = createWindow("局域网对讲机（by:吾爱dingqh）", 470, 820)
	if uiHWND == 0 {
		fatal("窗口创建失败")
	}

	uiChromium = edge.NewChromium()
	uiChromium.DataPath = filepath.Join(dir, "WebView2")
	uiChromium.BrowserExecutableFolder = rtFolder

	// 先显示原生窗口，再初始化控制器（WebView2 对隐藏父窗口支持不佳）
	procShowWindow.Call(uiHWND, swShow)
	procUpdateWindow.Call(uiHWND)
	addTray(uiHWND)

	if !uiChromium.Embed(uiHWND) {
		fatal("WebView2 初始化失败。\n\n" +
			"本机系统级 WebView2 运行时可能已损坏或被裁剪。\n" +
			"解决办法：下载 WebView2 固定版运行时（Fixed Version Runtime, x64），\n" +
			"解压后把整个文件夹放到本程序同目录，重命名为 WebView2Runtime，再重新打开。\n\n" +
			"下载地址：https://developer.microsoft.com/zh-cn/microsoft-edge/webview2/\n" +
			"（选“固定版本” → x64 下载）")
	}

	// 关键：显式设置控制器可见，否则页面加载了也不会绘制（白屏）
	ctrl := uiChromium.GetController()
	logf("诊断 hwnd=%v controller=%v", uiHWND, ctrl != nil)
	if ctrl != nil {
		_ = uiChromium.Show() // PutIsVisible(true)
		if b, err := ctrl.GetBounds(); err == nil && b != nil {
			logf("诊断 Bounds=%d,%d,%d,%d", b.Left, b.Top, b.Right, b.Bottom)
		}
	}
	uiChromium.Resize()
	if ctrl != nil {
		if b, err := ctrl.GetBounds(); err == nil && b != nil {
			logf("诊断 Resize 后 Bounds=%d,%d,%d,%d", b.Left, b.Top, b.Right, b.Bottom)
		}
	}
	var cr winRect
	procGetClientRect.Call(uiHWND, uintptr(unsafe.Pointer(&cr)))
	logf("诊断 客户区 %dx%d", cr.Right-cr.Left, cr.Bottom-cr.Top)

	url := fmt.Sprintf("http://127.0.0.1:%d/?pc=1", port)
	if v := os.Getenv("WV2_TEST_URL"); v != "" {
		url = v
	}
	if os.Getenv("WV2_DIAG") != "" {
		uiChromium.Init(`setTimeout(function(){document.title='DIAG:'+document.body.innerText.replace(/\s+/g,'|').slice(0,40)},1500)`)
	}
	uiChromium.Navigate(url)
	logf("已导航到 %s", url)

	runMessageLoop()
	removeTray()
	logf("=== 退出（托盘已移除） ===")
}
