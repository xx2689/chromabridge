//go:build windows

package main

import (
	"bytes"
	"compress/flate"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"runtime"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

const (
	wsPopup          = 0x80000000
	wsExTopmost      = 0x00000008
	wsExTransparent  = 0x00000020
	wsExToolWindow   = 0x00000080
	wsExLayered      = 0x00080000
	wsExNoActivate   = 0x08000000
	swHide           = 0
	swpNoSize        = 0x0001
	swpNoZOrder      = 0x0004
	swpNoActivate    = 0x0010
	swpShowWindow    = 0x0040
	ulwAlpha         = 0x00000002
	acSrcOver        = 0x00
	acSrcAlpha       = 0x01
	biRGB            = 0
	dibRGBColors     = 0
	wmDestroy        = 0x0002
	wmClose          = 0x0010
	wmCursorUpdate   = 0x8001 // WM_APP + 1
	hwndTopmost      = ^uintptr(0)
	maxCursorPixels  = 64 * 64 * 4
	cursorHelloDelay = 1500 * time.Millisecond
)

var (
	user32   = syscall.NewLazyDLL("user32.dll")
	gdi32    = syscall.NewLazyDLL("gdi32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")

	procSetProcessDpiAwarenessContext = user32.NewProc("SetProcessDpiAwarenessContext")
	procRegisterClassExW              = user32.NewProc("RegisterClassExW")
	procCreateWindowExW               = user32.NewProc("CreateWindowExW")
	procDefWindowProcW                = user32.NewProc("DefWindowProcW")
	procDestroyWindow                 = user32.NewProc("DestroyWindow")
	procPostQuitMessage               = user32.NewProc("PostQuitMessage")
	procGetMessageW                   = user32.NewProc("GetMessageW")
	procTranslateMessage              = user32.NewProc("TranslateMessage")
	procDispatchMessageW              = user32.NewProc("DispatchMessageW")
	procPostMessageW                  = user32.NewProc("PostMessageW")
	procShowWindow                    = user32.NewProc("ShowWindow")
	procSetWindowPos                  = user32.NewProc("SetWindowPos")
	procUpdateLayeredWindow           = user32.NewProc("UpdateLayeredWindow")
	procFindWindowW                   = user32.NewProc("FindWindowW")
	procIsWindowVisible               = user32.NewProc("IsWindowVisible")
	procIsIconic                      = user32.NewProc("IsIconic")
	procGetClientRect                 = user32.NewProc("GetClientRect")
	procClientToScreen                = user32.NewProc("ClientToScreen")
	procGetDC                         = user32.NewProc("GetDC")
	procReleaseDC                     = user32.NewProc("ReleaseDC")

	procCreateCompatibleDC = gdi32.NewProc("CreateCompatibleDC")
	procDeleteDC           = gdi32.NewProc("DeleteDC")
	procCreateDIBSection   = gdi32.NewProc("CreateDIBSection")
	procSelectObject       = gdi32.NewProc("SelectObject")
	procDeleteObject       = gdi32.NewProc("DeleteObject")

	procGetModuleHandleW = kernel32.NewProc("GetModuleHandleW")
)

type wndClassExW struct {
	cbSize        uint32
	style         uint32
	lpfnWndProc   uintptr
	cbClsExtra    int32
	cbWndExtra    int32
	hInstance     uintptr
	hIcon         uintptr
	hCursor       uintptr
	hbrBackground uintptr
	lpszMenuName  *uint16
	lpszClassName *uint16
	hIconSm       uintptr
}

type point struct {
	x int32
	y int32
}

type sizeStruct struct {
	cx int32
	cy int32
}

type rectStruct struct {
	left   int32
	top    int32
	right  int32
	bottom int32
}

type msgStruct struct {
	hwnd    uintptr
	message uint32
	wParam  uintptr
	lParam  uintptr
	time    uint32
	pt      point
}

type blendFunction struct {
	blendOp             byte
	blendFlags          byte
	sourceConstantAlpha byte
	alphaFormat         byte
}

type bitmapInfoHeader struct {
	biSize          uint32
	biWidth         int32
	biHeight        int32
	biPlanes        uint16
	biBitCount      uint16
	biCompression   uint32
	biSizeImage     uint32
	biXPelsPerMeter int32
	biYPelsPerMeter int32
	biClrUsed       uint32
	biClrImportant  uint32
}

type bitmapInfo struct {
	bmiHeader bitmapInfoHeader
	bmiColors [1]uint32
}

type cursorState struct {
	mu          sync.Mutex
	visible     bool
	xNorm       uint16
	yNorm       uint16
	lastSeq     uint32
	hasSeq      bool
	shapeID     uint32
	shapeW      int32
	shapeH      int32
	hotX        int32
	hotY        int32
	bgra        []byte
	shapeDirty  bool
	pendingPost bool
}

type cursorOverlay struct {
	mu           sync.Mutex
	hwnd         uintptr
	conn         *net.UDPConn
	stopCh       chan struct{}
	doneCh       chan struct{}
	state        cursorState
	isShown      bool
	appliedW     int32
	appliedH     int32
	appliedHotX  int32
	appliedHotY  int32
	lastRaise    time.Time
	mpvTitlePtr  *uint16
}

var (
	cursorOverlayRegMu sync.Mutex
	cursorOverlays     = map[uintptr]*cursorOverlay{}
	cursorClassOnce    sync.Once
	cursorClassNamePtr *uint16
	cursorWndProcCB    = syscall.NewCallback(cursorWndProc)
)

func enablePerMonitorDPI() {
	// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (DPI_AWARENESS_CONTEXT)-4
	if procSetProcessDpiAwarenessContext.Find() == nil {
		_, _, _ = procSetProcessDpiAwarenessContext.Call(^uintptr(3))
	}
}

func cursorWndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case wmCursorUpdate:
		cursorOverlayRegMu.Lock()
		ov := cursorOverlays[hwnd]
		cursorOverlayRegMu.Unlock()
		if ov != nil {
			ov.applyUpdate()
		}
		return 0
	case wmClose:
		_, _, _ = procDestroyWindow.Call(hwnd)
		return 0
	case wmDestroy:
		_, _, _ = procPostQuitMessage.Call(0)
		return 0
	}
	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
	return ret
}

func startCursorOverlay(host string, videoPort int) *cursorOverlay {
	udpAddr, err := net.ResolveUDPAddr("udp4", fmt.Sprintf("%s:%d", host, videoPort+1))
	if err != nil {
		return nil
	}
	conn, err := net.DialUDP("udp4", nil, udpAddr)
	if err != nil {
		return nil
	}
	_ = conn.SetReadBuffer(64 * 1024)

	titlePtr, _ := syscall.UTF16PtrFromString("ChromaBridge")
	ov := &cursorOverlay{
		conn:        conn,
		stopCh:      make(chan struct{}),
		doneCh:      make(chan struct{}),
		mpvTitlePtr: titlePtr,
	}

	readyCh := make(chan uintptr, 1)
	go ov.uiLoop(readyCh)

	hwnd := <-readyCh
	if hwnd == 0 {
		_ = conn.Close()
		return nil
	}

	go ov.helloLoop()
	go ov.recvLoop()
	return ov
}

func (ov *cursorOverlay) Stop() {
	if ov == nil {
		return
	}
	select {
	case <-ov.stopCh:
		return
	default:
		close(ov.stopCh)
	}
	if ov.conn != nil {
		_ = ov.conn.Close()
	}
	ov.mu.Lock()
	h := ov.hwnd
	ov.mu.Unlock()
	if h != 0 {
		_, _, _ = procPostMessageW.Call(h, wmClose, 0, 0)
	}
	select {
	case <-ov.doneCh:
	case <-time.After(1 * time.Second):
	}
}

func (ov *cursorOverlay) uiLoop(readyCh chan<- uintptr) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer close(ov.doneCh)

	hInst, _, _ := procGetModuleHandleW.Call(0)
	cursorClassOnce.Do(func() {
		cursorClassNamePtr, _ = syscall.UTF16PtrFromString("ChromaBridgeCursorOverlay")
		wc := wndClassExW{
			cbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
			lpfnWndProc:   cursorWndProcCB,
			hInstance:     hInst,
			lpszClassName: cursorClassNamePtr,
		}
		_, _, _ = procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
	})

	exStyle := uintptr(wsExLayered | wsExTransparent | wsExTopmost | wsExNoActivate | wsExToolWindow)
	hwnd, _, _ := procCreateWindowExW.Call(
		exStyle,
		uintptr(unsafe.Pointer(cursorClassNamePtr)),
		0,
		wsPopup,
		0, 0, 1, 1,
		0, 0, hInst, 0,
	)
	if hwnd == 0 {
		readyCh <- 0
		return
	}

	ov.mu.Lock()
	ov.hwnd = hwnd
	ov.mu.Unlock()

	cursorOverlayRegMu.Lock()
	cursorOverlays[hwnd] = ov
	cursorOverlayRegMu.Unlock()

	readyCh <- hwnd

	var m msgStruct
	for {
		ret, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(ret) <= 0 {
			break
		}
		_, _, _ = procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		_, _, _ = procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}

	cursorOverlayRegMu.Lock()
	delete(cursorOverlays, hwnd)
	cursorOverlayRegMu.Unlock()
}

func (ov *cursorOverlay) helloLoop() {
	hello := []byte{'C', 'B', 'H', 'I', 1, 0}
	_, _ = ov.conn.Write(hello)
	ticker := time.NewTicker(cursorHelloDelay)
	defer ticker.Stop()
	for {
		select {
		case <-ov.stopCh:
			return
		case <-ticker.C:
			_, _ = ov.conn.Write(hello)
		}
	}
}

func (ov *cursorOverlay) recvLoop() {
	buf := make([]byte, 32*1024)
	for {
		n, err := ov.conn.Read(buf)
		if err != nil {
			select {
			case <-ov.stopCh:
				return
			default:
				time.Sleep(10 * time.Millisecond)
				continue
			}
		}
		if n < 16 || buf[0] != 'C' || buf[1] != 'B' {
			continue
		}
		switch buf[2] {
		case 'P':
			vis := buf[3] != 0
			seq := binary.BigEndian.Uint32(buf[4:8])
			xNorm := binary.BigEndian.Uint16(buf[8:10])
			yNorm := binary.BigEndian.Uint16(buf[10:12])

			ov.state.mu.Lock()
			if ov.state.hasSeq && int32(seq-ov.state.lastSeq) <= 0 {
				ov.state.mu.Unlock()
				continue
			}
			ov.state.hasSeq = true
			ov.state.lastSeq = seq
			ov.state.visible = vis
			ov.state.xNorm = xNorm
			ov.state.yNorm = yNorm
			shouldPost := !ov.state.pendingPost
			ov.state.pendingPost = true
			ov.state.mu.Unlock()
			if shouldPost {
				ov.postUpdate()
			}

		case 'S':
			flags := buf[3]
			shapeID := binary.BigEndian.Uint32(buf[4:8])
			w := int(binary.BigEndian.Uint16(buf[8:10]))
			h := int(binary.BigEndian.Uint16(buf[10:12]))
			hotX := int32(int16(binary.BigEndian.Uint16(buf[12:14])))
			hotY := int32(int16(binary.BigEndian.Uint16(buf[14:16])))
			if w <= 0 || h <= 0 || w > 64 || h > 64 {
				continue
			}
			expected := w * h * 4
			if expected > maxCursorPixels {
				continue
			}
			var pixels []byte
			if flags == 1 {
				r := flate.NewReader(bytes.NewReader(buf[16:n]))
				raw, derr := io.ReadAll(io.LimitReader(r, int64(expected+1)))
				_ = r.Close()
				if derr != nil || len(raw) != expected {
					continue
				}
				pixels = raw
			} else if flags == 0 && n-16 == expected {
				pixels = make([]byte, expected)
				copy(pixels, buf[16:n])
			} else {
				continue
			}

			ov.state.mu.Lock()
			ov.state.shapeID = shapeID
			ov.state.shapeW = int32(w)
			ov.state.shapeH = int32(h)
			ov.state.hotX = hotX
			ov.state.hotY = hotY
			ov.state.bgra = pixels
			ov.state.shapeDirty = true
			shouldPost := !ov.state.pendingPost
			ov.state.pendingPost = true
			ov.state.mu.Unlock()
			if shouldPost {
				ov.postUpdate()
			}
		}
	}
}

func (ov *cursorOverlay) postUpdate() {
	ov.mu.Lock()
	h := ov.hwnd
	ov.mu.Unlock()
	if h != 0 {
		_, _, _ = procPostMessageW.Call(h, wmCursorUpdate, 0, 0)
	}
}

func (ov *cursorOverlay) findMPVClientRect() (left, top, width, height int32, ok bool) {
	mpvHwnd, _, _ := procFindWindowW.Call(0, uintptr(unsafe.Pointer(ov.mpvTitlePtr)))
	if mpvHwnd == 0 {
		return 0, 0, 0, 0, false
	}
	vis, _, _ := procIsWindowVisible.Call(mpvHwnd)
	if vis == 0 {
		return 0, 0, 0, 0, false
	}
	iconic, _, _ := procIsIconic.Call(mpvHwnd)
	if iconic != 0 {
		return 0, 0, 0, 0, false
	}
	var cr rectStruct
	ret, _, _ := procGetClientRect.Call(mpvHwnd, uintptr(unsafe.Pointer(&cr)))
	if ret == 0 || cr.right <= 0 || cr.bottom <= 0 {
		return 0, 0, 0, 0, false
	}
	tl := point{x: 0, y: 0}
	_, _, _ = procClientToScreen.Call(mpvHwnd, uintptr(unsafe.Pointer(&tl)))
	return tl.x, tl.y, cr.right - cr.left, cr.bottom - cr.top, true
}

func (ov *cursorOverlay) applyUpdate() {
	ov.state.mu.Lock()
	ov.state.pendingPost = false
	vis := ov.state.visible
	xNorm := ov.state.xNorm
	yNorm := ov.state.yNorm
	shapeDirty := ov.state.shapeDirty
	var w, h, hotX, hotY int32
	var pixels []byte
	if shapeDirty {
		w = ov.state.shapeW
		h = ov.state.shapeH
		hotX = ov.state.hotX
		hotY = ov.state.hotY
		pixels = ov.state.bgra
		ov.state.shapeDirty = false
	}
	ov.state.mu.Unlock()

	ov.mu.Lock()
	hwnd := ov.hwnd
	ov.mu.Unlock()
	if hwnd == 0 {
		return
	}

	if shapeDirty && len(pixels) == int(w*h*4) && w > 0 && h > 0 {
		ov.updateBitmap(hwnd, w, h, pixels)
		ov.appliedW = w
		ov.appliedH = h
		ov.appliedHotX = hotX
		ov.appliedHotY = hotY
	}

	if !vis || ov.appliedW <= 0 || ov.appliedH <= 0 {
		if ov.isShown {
			_, _, _ = procShowWindow.Call(hwnd, swHide)
			ov.isShown = false
		}
		return
	}

	left, top, cw, ch, ok := ov.findMPVClientRect()
	if !ok {
		if ov.isShown {
			_, _, _ = procShowWindow.Call(hwnd, swHide)
			ov.isShown = false
		}
		return
	}

	px := left + int32((uint64(xNorm)*uint64(cw))/65535) - ov.appliedHotX
	py := top + int32((uint64(yNorm)*uint64(ch))/65535) - ov.appliedHotY

	flags := uintptr(swpNoSize | swpNoActivate)
	now := time.Now()
	if !ov.isShown || shapeDirty || now.Sub(ov.lastRaise) > 1*time.Second {
		flags |= swpShowWindow
		_, _, _ = procSetWindowPos.Call(hwnd, hwndTopmost, uintptr(px), uintptr(py), 0, 0, flags)
		ov.isShown = true
		ov.lastRaise = now
	} else {
		flags |= swpNoZOrder
		_, _, _ = procSetWindowPos.Call(hwnd, 0, uintptr(px), uintptr(py), 0, 0, flags)
	}
}

func (ov *cursorOverlay) updateBitmap(hwnd uintptr, w, h int32, bgra []byte) {
	screenDC, _, _ := procGetDC.Call(0)
	if screenDC == 0 {
		return
	}
	defer procReleaseDC.Call(0, screenDC)

	memDC, _, _ := procCreateCompatibleDC.Call(screenDC)
	if memDC == 0 {
		return
	}
	defer procDeleteDC.Call(memDC)

	bi := bitmapInfo{
		bmiHeader: bitmapInfoHeader{
			biSize:        uint32(unsafe.Sizeof(bitmapInfoHeader{})),
			biWidth:       w,
			biHeight:      -h, // top-down DIB matching macOS CGContext memory layout
			biPlanes:      1,
			biBitCount:    32,
			biCompression: biRGB,
		},
	}
	var bits unsafe.Pointer
	hBmp, _, _ := procCreateDIBSection.Call(
		screenDC,
		uintptr(unsafe.Pointer(&bi)),
		dibRGBColors,
		uintptr(unsafe.Pointer(&bits)),
		0, 0,
	)
	if hBmp == 0 || bits == nil {
		return
	}
	defer procDeleteObject.Call(hBmp)

	dst := unsafe.Slice((*byte)(bits), len(bgra))
	copy(dst, bgra)

	oldObj, _, _ := procSelectObject.Call(memDC, hBmp)
	defer procSelectObject.Call(memDC, oldObj)

	sz := sizeStruct{cx: w, cy: h}
	srcPt := point{x: 0, y: 0}
	blend := blendFunction{
		blendOp:             acSrcOver,
		blendFlags:          0,
		sourceConstantAlpha: 255,
		alphaFormat:         acSrcAlpha,
	}
	_, _, _ = procUpdateLayeredWindow.Call(
		hwnd,
		screenDC,
		0,
		uintptr(unsafe.Pointer(&sz)),
		memDC,
		uintptr(unsafe.Pointer(&srcPt)),
		0,
		uintptr(unsafe.Pointer(&blend)),
		ulwAlpha,
	)
}
