package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func withTempWorkspace(t *testing.T) string {
	t.Helper()
	origDir, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	tmpDir := t.TempDir()
	if err := os.Chdir(tmpDir); err != nil {
		t.Fatalf("chdir temp: %v", err)
	}
	t.Cleanup(func() {
		_ = os.Chdir(origDir)
	})
	return tmpDir
}

func TestLoadEnvFilePrecedence(t *testing.T) {
	tmp := withTempWorkspace(t)
	homeDir := filepath.Join(tmp, "fakehome")
	if err := os.MkdirAll(homeDir, 0755); err != nil {
		t.Fatalf("mkdir home: %v", err)
	}
	t.Setenv("HOME", homeDir)
	t.Setenv("ADMIN_API_SECRET", "")
	t.Setenv("PORT", "")

	if err := os.WriteFile(filepath.Join(tmp, ".env"), []byte("PORT=3000\nexport ADMIN_API_SECRET=\"local-secret\"\n"), 0600); err != nil {
		t.Fatalf("write local env: %v", err)
	}
	if err := os.WriteFile(filepath.Join(homeDir, ".env"), []byte("ADMIN_API_SECRET=\"home-override\"\n"), 0600); err != nil {
		t.Fatalf("write home env: %v", err)
	}

	sm := &StorageManager{envMap: map[string]string{}}
	sm.loadEnvFile()

	if got := sm.getEnv("PORT"); got != "3000" {
		t.Fatalf("expected PORT=3000, got %q", got)
	}
	if got := sm.getEnv("ADMIN_API_SECRET"); got != "home-override" {
		t.Fatalf("expected ~/.env override 'home-override', got %q", got)
	}
}

func TestHealthAuthAndCORS(t *testing.T) {
	withTempWorkspace(t)
	t.Setenv("ADMIN_API_SECRET", "test-admin-secret")

	sm := newStorageManager()
	bm := newBookingManager(sm)
	hub := newHub(sm, bm)
	tm := newTelegramManager()
	handler := setupRoutes(hub, tm)

	// 1. /api/health returns Go-Authoritative
	req := httptest.NewRequest(http.MethodGet, "/api/health", nil)
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on /api/health, got %d", rec.Code)
	}
	var health map[string]interface{}
	if err := json.Unmarshal(rec.Body.Bytes(), &health); err != nil {
		t.Fatalf("decode health: %v", err)
	}
	if health["engine"] != "Go-Authoritative" {
		t.Fatalf("expected Go-Authoritative engine, got %v", health["engine"])
	}

	// 2. Untrusted origin must NOT receive wildcard CORS on authenticated /api/admin/users
	untrustedReq := httptest.NewRequest(http.MethodGet, "/api/admin/users", nil)
	untrustedReq.Header.Set("Origin", "https://evil.example.com")
	untrustedRec := httptest.NewRecorder()
	handler.ServeHTTP(untrustedRec, untrustedReq)
	if untrustedRec.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Fatalf("unexpected CORS header on untrusted admin request: %q", untrustedRec.Header().Get("Access-Control-Allow-Origin"))
	}
	if untrustedRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for unauthenticated admin endpoint, got %d", untrustedRec.Code)
	}

	// 3. Trusted Capacitor origin receives origin + credentials
	capReq := httptest.NewRequest(http.MethodGet, "/api/health", nil)
	capReq.Header.Set("Origin", "capacitor://localhost")
	capRec := httptest.NewRecorder()
	handler.ServeHTTP(capRec, capReq)
	if got := capRec.Header().Get("Access-Control-Allow-Origin"); got != "capacitor://localhost" {
		t.Fatalf("expected capacitor://localhost CORS, got %q", got)
	}

	// 4. Whitelist -> Register -> Login -> Check Session roundtrip
	wlBody := strings.NewReader(`{"phones":["13800138000"]}`)
	wlReq := httptest.NewRequest(http.MethodPost, "/api/admin/whitelist/add", wlBody)
	wlReq.Header.Set("Content-Type", "application/json")
	wlReq.Header.Set("X-Admin-Secret", "test-admin-secret")
	wlRec := httptest.NewRecorder()
	handler.ServeHTTP(wlRec, wlReq)
	if wlRec.Code != http.StatusOK {
		t.Fatalf("whitelist add failed: %d %s", wlRec.Code, wlRec.Body.String())
	}

	regBody := strings.NewReader(`{"phone":"13800138000","password":"123456","nickname":"测试者"}`)
	regReq := httptest.NewRequest(http.MethodPost, "/api/auth/register", regBody)
	regReq.Header.Set("Content-Type", "application/json")
	regRec := httptest.NewRecorder()
	handler.ServeHTTP(regRec, regReq)
	var regResp map[string]interface{}
	if err := json.Unmarshal(regRec.Body.Bytes(), &regResp); err != nil {
		t.Fatalf("decode register: %v", err)
	}
	if ok, _ := regResp["success"].(bool); !ok {
		t.Fatalf("expected register success, got %v", regResp)
	}
	token, _ := regResp["sessionToken"].(string)
	if token == "" {
		t.Fatalf("expected non-empty sessionToken")
	}

	loginBody := strings.NewReader(`{"phone":"13800138000","password":"123456"}`)
	loginReq := httptest.NewRequest(http.MethodPost, "/api/auth/login", loginBody)
	loginReq.Header.Set("Content-Type", "application/json")
	loginRec := httptest.NewRecorder()
	handler.ServeHTTP(loginRec, loginReq)
	var loginResp map[string]interface{}
	if err := json.Unmarshal(loginRec.Body.Bytes(), &loginResp); err != nil {
		t.Fatalf("decode login: %v", err)
	}
	if ok, _ := loginResp["success"].(bool); !ok {
		t.Fatalf("expected login success, got %v", loginResp)
	}
}

func TestVoiceCORSAndSceneSwitchAutoHost(t *testing.T) {
	withTempWorkspace(t)
	sm := newStorageManager()
	bm := newBookingManager(sm)
	hub := newHub(sm, bm)
	tm := newTelegramManager()
	handler := setupRoutes(hub, tm)

	// 1. /api/voice/ endpoint allows public CORS for WebAudio gain playback
	voiceReq := httptest.NewRequest(http.MethodGet, "/api/voice/sample.webm", nil)
	voiceReq.Header.Set("Origin", "https://external.example.com")
	voiceRec := httptest.NewRecorder()
	handler.ServeHTTP(voiceRec, voiceReq)
	if got := voiceRec.Header().Get("Access-Control-Allow-Origin"); got != "*" {
		t.Fatalf("expected Access-Control-Allow-Origin '*' on /api/voice/, got %q", got)
	}

	// 2. Switching scenes while in an active room marks AutoManagedSeats and disconnects SocketID
	c := &WSConn{
		id:     "sock-switch-1",
		sendCh: make(chan wsFrame, 32),
	}
	hub.clientsMu.Lock()
	hub.clients[c.id] = c
	hub.clientsMu.Unlock()

	oldRoomID := "ROOM-ACTIVE-1"
	bs := createDefaultBoardState(oldRoomID, "yansan")
	bs.Phase = "playing"
	hub.roomMu.Lock()
	hub.sceneRooms[oldRoomID] = &SceneWaitingRoom{
		ID:         oldRoomID,
		GameType:   "yansan",
		SceneMode:  "yansan-5-10",
		Status:     "playing",
		MaxPlayers: 4,
		Players: []ScenePlayer{
			{ID: "u-switch-1", Name: "玩家甲", Seat: 0, Coins: 500, SocketID: c.id},
			{ID: "u-other-2", Name: "玩家乙", Seat: 1, Coins: 500, SocketID: "sock-other-2"},
		},
	}
	hub.rooms[oldRoomID] = &RoomState{
		ID:         oldRoomID,
		GameType:   "yansan",
		Status:     "playing",
		BoardState: bs,
		Players: []ScenePlayer{
			{ID: "u-switch-1", Name: "玩家甲", Seat: 0, Coins: 500, SocketID: c.id},
			{ID: "u-other-2", Name: "玩家乙", Seat: 1, Coins: 500, SocketID: "sock-other-2"},
		},
	}
	hub.roomMu.Unlock()

	hub.handleSceneJoin(c, map[string]interface{}{
		"gameType":  "mahjong",
		"sceneMode": "standard-6",
		"player": map[string]interface{}{
			"id":     "u-switch-1",
			"name":   "玩家甲",
			"coins":  float64(500),
			"rating": float64(1500),
		},
	})

	hub.roomMu.Lock()
	oldSceneRoom := hub.sceneRooms[oldRoomID]
	oldAuthRoom := hub.rooms[oldRoomID]
	hub.roomMu.Unlock()

	if oldSceneRoom == nil || !oldSceneRoom.Players[0].IsAutoManaged || !oldSceneRoom.Players[0].IsDisconnected || oldSceneRoom.Players[0].SocketID != "" {
		t.Fatalf("expected old sceneRoom player 0 disconnected & auto-managed with cleared socketId, got %+v", oldSceneRoom)
	}
	if oldAuthRoom == nil || oldAuthRoom.BoardState == nil || !oldAuthRoom.BoardState.AutoManagedSeats[0] {
		t.Fatalf("expected AutoManagedSeats[0] = true on auth room after scene switch")
	}
	if !oldAuthRoom.Players[0].IsAutoManaged || oldAuthRoom.Players[0].SocketID != "" {
		t.Fatalf("expected auth room player 0 synced as auto-managed with empty socketId, got %+v", oldAuthRoom.Players[0])
	}
}

func TestTelegramTxtExportAndSendDocument(t *testing.T) {
	_ = withTempWorkspace(t)
	if err := os.MkdirAll("data", 0755); err != nil {
		t.Fatalf("mkdir data: %v", err)
	}

	mockTG := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "/sendDocument") {
			if err := r.ParseMultipartForm(1 << 20); err != nil {
				w.WriteHeader(http.StatusBadRequest)
				_, _ = w.Write([]byte(`{"ok":false,"description":"bad multipart"}`))
				return
			}
			chat := r.FormValue("chat_id")
			if chat == "" {
				w.WriteHeader(http.StatusBadRequest)
				_, _ = w.Write([]byte(`{"ok":false,"description":"missing chat_id"}`))
				return
			}
			file, _, err := r.FormFile("document")
			if err != nil {
				w.WriteHeader(http.StatusBadRequest)
				_, _ = w.Write([]byte(`{"ok":false,"description":"missing document"}`))
				return
			}
			defer file.Close()
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"ok":true,"result":{"message_id":123}}`))
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer mockTG.Close()

	if err := os.WriteFile(".env", []byte(fmt.Sprintf("TELEGRAM_BOT_TOKEN=\"123456:ABC-DEF1234abcd\"\nTELEGRAM_API_BASE=\"%s\"\n", mockTG.URL)), 0600); err != nil {
		t.Fatalf("write env: %v", err)
	}

	sm := newStorageManager()
	tm := newTelegramManager()

	db := defaultDatabase()
	db.Profiles["u-1"] = &UserProfile{
		ID:    "u-1",
		Name:  "测试棋手",
		Phone: "13812345678",
		Coins: 8888,
		Level: 3,
	}

	exp := exportPlayersPointsTxt(db)
	if !strings.HasPrefix(exp.TxtContent, "\uFEFF") {
		t.Fatalf("expected UTF-8 BOM prefix in TXT export")
	}

	ok := tm.notifyPointsTxtWithExport(sm, "单元测试导出TXT", exp, "99988877", 5*time.Second)
	if !ok {
		t.Fatalf("expected notifyPointsTxtWithExport to succeed against mock telegram server")
	}
}

func TestStorageEnvReloadCleanCache(t *testing.T) {
	withTempWorkspace(t)
	if err := os.WriteFile(".env", []byte("TELEGRAM_API_BASE=\"https://first.example.com\"\n"), 0600); err != nil {
		t.Fatalf("write env 1: %v", err)
	}
	sm := newStorageManager()
	if got := getTelegramAPIBase(sm); got != "https://first.example.com" {
		t.Fatalf("expected first.example.com, got %q", got)
	}

	// Overwrite .env without TELEGRAM_API_BASE to verify envMap is fully replaced rather than stale-merged
	if err := os.WriteFile(".env", []byte("PORT=3000\n"), 0600); err != nil {
		t.Fatalf("write env 2: %v", err)
	}
	sm.loadEnvFile()
	if got := getTelegramAPIBase(sm); got != "https://api.telegram.org" {
		t.Fatalf("expected default https://api.telegram.org after removal from .env, got %q", got)
	}
}

func TestBookingShanghaiTimezone(t *testing.T) {
	// Verify 06:00 cycle cutoff calculation uses Asia/Shanghai regardless of host timezone
	utcMorning := time.Date(2026, 11, 27, 2, 0, 0, 0, time.UTC) // 10:00 AM Beijing time
	cycleKey, cutoffMs, dateStr := getLatest0600CycleCutoff(utcMorning)
	if dateStr != "2026-11-27" || !strings.HasSuffix(cycleKey, "_0600") {
		t.Fatalf("expected 2026-11-27_0600, got key=%q date=%q", cycleKey, dateStr)
	}
	_ = cutoffMs
}

