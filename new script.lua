if not game:IsLoaded() then
	game.Loaded:Wait()
end

-- ==========================================
-- SERVICES
-- ==========================================
local Players = game:GetService("Players")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")
local GuiService = game:GetService("GuiService")
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")

local player = Players.LocalPlayer or Players.PlayerAdded:Wait()

-- ==========================================
-- KONFIGURASI AUTO-EXECUTE SETELAH RELOG
-- ==========================================
local RELOG_CONFIG = {
	USE_AUTOEXEC = true, -- Set true jika script ditaruh di folder autoexec executor
	SCRIPT_URL = ""      -- Jika tidak pakai autoexec, isi raw URL script ini
}

-- ==========================================
-- KONFIGURASI MAP HARD (M1 - M10 SAJA)
-- ==========================================
local MAIN_PLACE_ID = 13457104744 -- Lobby utama (hanya untuk deteksi & redirect ke M1 Hard)

local HARD_MAPS = {
	{ index = 1,  code = "M1",  id = 13959928952,     name = "H-Tech Campus" },
	{ index = 2,  code = "M2",  id = 14115779117,     name = "HTWO Waterpark" },
	{ index = 3,  code = "M3",  id = 14115817571,     name = "Robotics Lab" },
	{ index = 4,  code = "M4",  id = 14115816423,     name = "Spacecraft Horizon" },
	{ index = 5,  code = "M5",  id = 14115815172,     name = "Botanic Garden" },
	{ index = 6,  code = "M6",  id = 14115813438,     name = "Antarctica" },
	{ index = 7,  code = "M7",  id = 111405739754276, name = "Smart City" },
	{ index = 8,  code = "M8",  id = 116623365436924, name = "Mobility Wonderland" },
	{ index = 9,  code = "M9",  id = 90224785298860,  name = "INSTEROID: Glitch Toytopia" },
	{ index = 10, code = "M10", id = 100849426953920, name = "Hyundai Innovation Center" },
}

local HARD_MAP_BY_ID = {}
for _, mapInfo in ipairs(HARD_MAPS) do
	HARD_MAP_BY_ID[mapInfo.id] = mapInfo
end

local FIRST_HARD_PLACE_ID = HARD_MAPS[1].id
local MAX_PUZZLE_TARGET = 5

-- Tuning Smart Round-Robin Claim (basis video referensi) & Anti-IsTeleporting
local SERVER_SYNC_WAIT = 0.22             -- Waktu sinkronisasi posisi client -> server sebelum trigger prompt
local TRIGGER_RESPONSE_WAIT = 0.18        -- Tunggu respon server per tahap trigger (exit instan begitu ke-claim)
local TRIGGERED_CONFIRM_WAIT = 0.55       -- Tunggu server menghapus/menonaktifkan prompt setelah event Triggered masuk
local SWEEP_VISIT_INTERVAL = 0.22         -- Jeda ringan antar kunjungan puzzle saat round-robin (total ~0.8-1.0s/puzzle)
local DELAYED_CLAIM_WINDOW = 6.0          -- Deteksi claim yang telat masuk dari server karena ping/animasi spin
local TELEPORT_WATCHDOG_SEC = 25.0        -- Batas tunggu teleport sebelum dianggap hang
local IS_TELEPORTING_BACKOFF = 8.5        -- Jeda wajib saat engine balas IsTeleporting
local TELEPORT_RETRY_BACKOFF = 3.0        -- Jeda saat server penuh / gagal biasa

local queueTeleport = queue_on_teleport
	or (syn and syn.queue_on_teleport)
	or (fluxus and fluxus.queue_on_teleport)

-- ==========================================
-- STORAGE & PERSISTENSI CONFIG
-- ==========================================
local DATA_FOLDER = "BoxHub"
local CONFIG_FILE = DATA_FOLDER .. "/box_hard_config.json"
local VISITED_SERVERS_FILE = DATA_FOLDER .. "/visited_servers.json"
local CLAIMED_MAPS_FILE = DATA_FOLDER .. "/claimed_hard_maps.json"

local Storage = {}

function Storage.ensureFolder()
	if isfolder and makefolder then
		pcall(function()
			if not isfolder(DATA_FOLDER) then
				makefolder(DATA_FOLDER)
			end
		end)
	end
end

function Storage.load(path)
	if not (isfile and readfile) then
		return {}
	end
	local ok, data = pcall(function()
		if isfile(path) then
			return HttpService:JSONDecode(readfile(path))
		end
		return {}
	end)
	return (ok and type(data) == "table") and data or {}
end

function Storage.save(path, tbl)
	if not writefile then
		return
	end
	Storage.ensureFolder()
	pcall(function()
		writefile(path, HttpService:JSONEncode(tbl))
	end)
end

-- ==========================================
-- CONFIG & STATE TERPUSAT
-- ==========================================
local Config = {
	autoFindEnabled = false,
	autoPromptOnlyEnabled = false,
	autoClosePopupEnabled = true,

	delayBetweenPuzzles = 1,
	targetPuzzleCount = 5,

	autoHopOnAllClaimed = true,
	hopAfterAllClaimedDelay = 2,
	incompleteWaitTimeout = 15,
	emptyServerTimeout = 4,
	mainServerWaitDelay = 4,

	autoTimerRelog = false,
	timerRelogSeconds = 300,
	autoRejoinOnKick = true,
}

local function loadConfig()
	local saved = Storage.load(CONFIG_FILE)
	for k, defaultVal in pairs(Config) do
		if saved[k] ~= nil and type(saved[k]) == type(defaultVal) then
			Config[k] = saved[k]
		end
	end
	Config.targetPuzzleCount = math.clamp(math.floor(Config.targetPuzzleCount), 1, MAX_PUZZLE_TARGET)
end

local function saveConfig()
	Config.targetPuzzleCount = math.clamp(math.floor(Config.targetPuzzleCount), 1, MAX_PUZZLE_TARGET)
	Storage.save(CONFIG_FILE, Config)
end

loadConfig()

local State = {
	destroyed = false,
	isClaimingNow = false,
	isVerifyingMap = false,
	isTeleporting = false,
	teleportToken = 0,
	teleportStartedAt = 0,
	teleportCooldownUntil = 0,

	claimedInThisServer = 0,
	noTargetSince = nil,
	mainWaitSince = nil,
	lastTimerReset = os.clock(),

	lastTriedPlaceId = nil,
	lastTriedServerId = nil,
	lastTeleportFailTime = 0,
	placeFailCounts = {},
	failedServerIds = {},

	statusText = "IDLE",
	connections = {},
}

local claimedPrompts = setmetatable({}, { __mode = "k" })
local promptVisitCounts = setmetatable({}, { __mode = "k" })
local promptLastVisited = setmetatable({}, { __mode = "k" })
local recentlyAttemptedAt = setmetatable({}, { __mode = "k" })
local watchedPromptConns = setmetatable({}, { __mode = "k" })
local originalHoldDurations = setmetatable({}, { __mode = "k" })

-- Forward declarations untuk UI callbacks
local UI = {
	setStatus = function() end,
	refreshTelemetry = function() end,
	refreshMapList = function() end,
	notify = function() end,
	syncToggle = function() end,
}

-- ==========================================
-- HELPER DASAR, GUI ON-POINT & KARAKTER
-- ==========================================
local function bindConnection(conn)
	table.insert(State.connections, conn)
	return conn
end

local function getMapInfo(placeId)
	return HARD_MAP_BY_ID[tonumber(placeId)]
end

local function getMapDisplayName(placeId)
	local numId = tonumber(placeId)
	if numId == MAIN_PLACE_ID then
		return "[LOBBY] Hyundai Future Adventure"
	end
	local info = HARD_MAP_BY_ID[numId]
	if info then
		return string.format("[%s] %s", info.code, info.name)
	end
	return "PlaceId " .. tostring(placeId)
end

local function isMainPlace(placeId)
	return tonumber(placeId) == MAIN_PLACE_ID
end

local function isHardMap(placeId)
	return HARD_MAP_BY_ID[tonumber(placeId)] ~= nil
end

local function setStatus(text)
	State.statusText = tostring(text)
	UI.setStatus(State.statusText)
end

local function getCharacterParts()
	local char = player.Character or player.CharacterAdded:Wait()
	local root = char:FindFirstChild("HumanoidRootPart") or char:WaitForChild("HumanoidRootPart", 5)
	local humanoid = char:FindFirstChildOfClass("Humanoid")
	return char, root, humanoid
end

local function releaseCharacter()
	local char = player.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if root then
		pcall(function()
			root.Anchored = false
		end)
	end
end

local function interruptibleWait(seconds, continueCheck)
	local deadline = os.clock() + math.max(0, tonumber(seconds) or 0)
	while os.clock() < deadline do
		if State.destroyed or State.isTeleporting then
			return false
		end
		if continueCheck and not continueCheck() then
			return false
		end
		task.wait(0.15)
	end
	return true
end

local function isExcludedScreenGui(screenGui)
	if not screenGui then
		return true
	end
	local lowerName = string.lower(screenGui.Name)
	local blocked = {
		"boxhubmonochromeui", "rayfield", "chat", "topbar", "bubblechat",
		"freecam", "playerlist", "backpack", "health", "touchgui", "voicechat"
	}
	for _, word in ipairs(blocked) do
		if string.find(lowerName, word, 1, true) then
			return true
		end
	end
	return false
end

local function isGuiActuallyVisible(guiObj, allowProximityGui)
	if not guiObj or not guiObj.Parent then
		return false
	end
	if guiObj:IsA("GuiObject") then
		if not guiObj.Visible then
			return false
		end
		if guiObj.AbsoluteSize.X <= 1 or guiObj.AbsoluteSize.Y <= 1 then
			return false
		end
	end

	local current = guiObj
	while current and current ~= player do
		if current:IsA("ScreenGui") then
			if not current.Enabled then
				return false
			end
			if allowProximityGui and string.lower(current.Name) == "proximityprompts" then
				return true
			end
			if isExcludedScreenGui(current) then
				return false
			end
			return true
		elseif current:IsA("GuiObject") then
			if not current.Visible then
				return false
			end
		end
		current = current.Parent
	end
	return false
end

-- Titik tengah tombol dalam koordinat layar (GuiInset hanya ditambah jika ScreenGui-nya TIDAK IgnoreGuiInset)
local function getButtonScreenPoint(btn)
	local x = btn.AbsolutePosition.X + (btn.AbsoluteSize.X * 0.5)
	local y = btn.AbsolutePosition.Y + (btn.AbsoluteSize.Y * 0.5)

	local sg = btn:FindFirstAncestorWhichIsA("ScreenGui")
	if not (sg and sg.IgnoreGuiInset) then
		local inset = GuiService:GetGuiInset()
		x = x + inset.X
		y = y + inset.Y
	end

	local cam = workspace.CurrentCamera
	local onScreen = true
	if cam then
		local vp = cam.ViewportSize
		onScreen = x >= 0 and y >= 0 and x <= vp.X and y <= vp.Y
	end
	return math.floor(x), math.floor(y), onScreen
end

-- Klik tombol UI on-point:
--  1) signal langsung (instan, tidak tergantung koordinat)
--  2) tunggu max ~3 frame: kalau tombol hilang berarti kena -> selesai (tidak double klik)
--  3) kalau masih ada, klik fisik tepat di tengah tombol (koordinat sudah dikoreksi GuiInset)
local function clickGuiButtonOnPoint(btn, allowProximityGui)
	if not btn or not btn.Parent then
		return false
	end
	if not (btn:IsA("TextButton") or btn:IsA("ImageButton")) then
		return false
	end
	if not isGuiActuallyVisible(btn, allowProximityGui) then
		return false
	end

	local firedDirect = false
	if getconnections then
		pcall(function()
			for _, conn in ipairs(getconnections(btn.Activated)) do
				conn:Fire()
				firedDirect = true
			end
			for _, conn in ipairs(getconnections(btn.MouseButton1Click)) do
				conn:Fire()
				firedDirect = true
			end
		end)
	end
	if not firedDirect and firesignal then
		local okA = pcall(firesignal, btn.Activated)
		local okB = pcall(firesignal, btn.MouseButton1Click)
		firedDirect = okA or okB
	end

	if firedDirect then
		for _ = 1, 3 do
			task.wait()
			if not isGuiActuallyVisible(btn, allowProximityGui) then
				return true
			end
		end
	end

	pcall(function()
		local x, y, onScreen = getButtonScreenPoint(btn)
		if onScreen then
			VirtualInputManager:SendMouseMoveEvent(x, y, game)
			VirtualInputManager:SendMouseButtonEvent(x, y, 0, true, game, 1)
			VirtualInputManager:SendMouseButtonEvent(x, y, 0, false, game, 1)
		end
	end)

	return true
end

-- ==========================================
-- SIKLUS 10 MAP HARD (M1 -> M10 -> M1)
-- ==========================================
local MapCycle = {}

function MapCycle.recordVisitedServer(jobId)
	if not jobId or jobId == "" then
		return
	end
	local visited = Storage.load(VISITED_SERVERS_FILE)
	local now = os.time()
	for id, ts in pairs(visited) do
		if type(ts) ~= "number" or (now - ts) > 1800 then
			visited[id] = nil
		end
	end
	visited[jobId] = now
	Storage.save(VISITED_SERVERS_FILE, visited)
end

function MapCycle.getClaimedTable()
	return Storage.load(CLAIMED_MAPS_FILE)
end

function MapCycle.getProgress()
	local claimed = MapCycle.getClaimedTable()
	local doneCount = 0
	for _, mapInfo in ipairs(HARD_MAPS) do
		if claimed[tostring(mapInfo.id)] ~= nil then
			doneCount = doneCount + 1
		end
	end
	return doneCount, #HARD_MAPS, claimed
end

function MapCycle.markDone(placeId)
	if not isHardMap(placeId) then
		return
	end
	local claimed = MapCycle.getClaimedTable()
	claimed[tostring(placeId)] = os.time()
	Storage.save(CLAIMED_MAPS_FILE, claimed)
	UI.refreshTelemetry()
	UI.refreshMapList()
end

function MapCycle.clearCycle()
	Storage.save(CLAIMED_MAPS_FILE, {})
	State.placeFailCounts = {}
	State.failedServerIds = {}
	UI.refreshTelemetry()
	UI.refreshMapList()
end

function MapCycle.clearAllHistory()
	Storage.save(VISITED_SERVERS_FILE, {})
	MapCycle.clearCycle()
end

function MapCycle.pickNextTargetPlaceId(currentPlaceId)
	local curId = tonumber(currentPlaceId) or game.PlaceId
	local curInfo = getMapInfo(curId)
	local claimed = MapCycle.getClaimedTable()

	if curInfo and curInfo.index == #HARD_MAPS then
		MapCycle.clearCycle()
		return FIRST_HARD_PLACE_ID, true
	end

	local startIdx = curInfo and (curInfo.index + 1) or 1
	for i = startIdx, #HARD_MAPS do
		local m = HARD_MAPS[i]
		local isDone = claimed[tostring(m.id)] ~= nil
		local isBlocked = (State.placeFailCounts[m.id] or 0) >= 3
		if not isDone and not isBlocked and m.id ~= curId then
			return m.id, false
		end
	end

	if startIdx > 1 then
		for i = 1, startIdx - 1 do
			local m = HARD_MAPS[i]
			local isDone = claimed[tostring(m.id)] ~= nil
			local isBlocked = (State.placeFailCounts[m.id] or 0) >= 3
			if not isDone and not isBlocked and m.id ~= curId then
				return m.id, false
			end
		end
	end

	MapCycle.clearCycle()
	return FIRST_HARD_PLACE_ID, true
end

function MapCycle.copyStatusToClipboard()
	local doneCount, totalCount, claimed = MapCycle.getProgress()
	local lines = {
		string.format("=== BOX HUB HARD CYCLE (%d/%d) ===", doneCount, totalCount),
		"Current: " .. getMapDisplayName(game.PlaceId) .. " (" .. tostring(game.PlaceId) .. ")",
		""
	}
	for _, m in ipairs(HARD_MAPS) do
		local st = claimed[tostring(m.id)] and "[DONE]" or "[WAIT]"
		local cur = (m.id == game.PlaceId) and "  <-- ACTIVE" or ""
		table.insert(lines, string.format("%02d. %s [%s] %s (%s)%s", m.index, st, m.code, m.name, tostring(m.id), cur))
	end
	local output = table.concat(lines, "\n")
	print(output)
	if setclipboard then
		pcall(setclipboard, output)
		UI.notify("STATUS COPIED", "Daftar 10 Map Hard disalin ke clipboard.")
	else
		UI.notify("PRINTED TO CONSOLE", "Buka F9 untuk melihat status 10 Map Hard.")
	end
end

MapCycle.recordVisitedServer(game.JobId)

-- ==========================================
-- POPUP AUTO-CLOSE & DETEKSI TOMBOL CLAIM UI
-- ==========================================
local Popup = {}

function Popup.getButtonNormalizedText(btn)
	local parts = { string.lower(btn.Name) }
	if btn:IsA("TextButton") and btn.Text then
		table.insert(parts, string.lower(btn.Text))
	end
	for _, child in ipairs(btn:GetChildren()) do
		if child:IsA("TextLabel") and child.Text then
			table.insert(parts, string.lower(child.Text))
		end
	end
	return table.concat(parts, " ")
end

function Popup.isInsidePopupContext(btn)
	local keywords = {
		"puzzle", "collect", "claim", "reward", "unlock", "new",
		"piece", "popup", "pop_up", "modal", "notif", "congrat", "found", "got"
	}
	local parent = btn.Parent
	local depth = 0
	while parent and depth < 5 do
		local pName = string.lower(parent.Name)
		for _, kw in ipairs(keywords) do
			if string.find(pName, kw, 1, true) then
				return true
			end
		end
		for _, child in ipairs(parent:GetDescendants()) do
			if child:IsA("TextLabel") and child.Visible and child.Text then
				local txt = string.lower(child.Text)
				for _, kw in ipairs(keywords) do
					if string.find(txt, kw, 1, true) then
						return true
					end
				end
			end
		end
		if parent:IsA("ScreenGui") then
			break
		end
		parent = parent.Parent
		depth = depth + 1
	end
	return false
end

-- Cari tombol UI Claim/Collect aktif di layar (jika puzzle memunculkan dialog Claim)
-- maxAge (detik): pakai hasil scan terakhir (divalidasi ulang) supaya spam pencet tidak berat
function Popup.findActiveClaimGuiButtons(maxAge)
	local now = os.clock()
	if maxAge and Popup.scanCache and (now - Popup.scanCacheAt) < maxAge then
		local alive = {}
		for _, entry in ipairs(Popup.scanCache) do
			if entry.button.Parent and isGuiActuallyVisible(entry.button, entry.isPromptGui) then
				table.insert(alive, entry)
			end
		end
		return alive
	end

	local found = {}
	local playerGui = player:FindFirstChild("PlayerGui")
	if not playerGui then
		return found
	end

	-- 1. Tombol ProximityPrompt bawaan Roblox yang aktif di layar
	local proxGui = playerGui:FindFirstChild("ProximityPrompts")
	if proxGui then
		for _, desc in ipairs(proxGui:GetDescendants()) do
			if (desc:IsA("TextButton") or desc:IsA("ImageButton")) and isGuiActuallyVisible(desc, true) then
				table.insert(found, { button = desc, isPromptGui = true })
			end
		end
	end

	-- 2. Tombol dialog Claim / Collect puzzle di layar
	for _, desc in ipairs(playerGui:GetDescendants()) do
		if (desc:IsA("TextButton") or desc:IsA("ImageButton")) and desc.Active and isGuiActuallyVisible(desc, false) then
			local info = Popup.getButtonNormalizedText(desc)
			local isClaimAction = (string.find(info, "claim", 1, true) ~= nil or string.find(info, "collect", 1, true) ~= nil)
			local isAlreadyClaimed = string.find(info, "claimed", 1, true) ~= nil or string.find(info, "collected", 1, true) ~= nil
			if isClaimAction and not isAlreadyClaimed and Popup.isInsidePopupContext(desc) then
				table.insert(found, { button = desc, isPromptGui = false })
			end
		end
	end

	Popup.scanCache = found
	Popup.scanCacheAt = now
	return found
end

function Popup.isCloseButton(btn)
	if not (btn:IsA("TextButton") or btn:IsA("ImageButton")) then
		return false
	end
	if not btn.Active or not isGuiActuallyVisible(btn, false) then
		return false
	end
	if btn.AbsoluteSize.X < 8 or btn.AbsoluteSize.Y < 8 then
		return false
	end

	local nameLower = string.lower(btn.Name)
	local textLower = ""
	if btn:IsA("TextButton") and btn.Text then
		textLower = string.lower((btn.Text:gsub("^%s*(.-)%s*$", "%1")))
	end

	-- Jangan anggap tombol "Claim" / "Collect" / "Spin" sebagai tombol close
	local combined = Popup.getButtonNormalizedText(btn)
	if string.find(combined, "claim", 1, true)
		or string.find(combined, "collect", 1, true)
		or string.find(combined, "spin", 1, true)
		or string.find(combined, "buy", 1, true)
	then
		return false
	end

	local exactCloseTexts = {
		["x"] = true, ["×"] = true, ["✕"] = true, ["✖"] = true,
		["close"] = true, ["tutup"] = true, ["ok"] = true, ["okay"] = true,
		["cancel"] = true, ["confirm"] = true
	}

	local matchesClose = exactCloseTexts[textLower] == true
		or nameLower == "x"
		or string.find(nameLower, "close", 1, true) ~= nil
		or string.find(nameLower, "exit", 1, true) ~= nil
		or string.find(nameLower, "dismiss", 1, true) ~= nil
		or string.find(nameLower, "cancel", 1, true) ~= nil
		or string.find(nameLower, "xbtn", 1, true) ~= nil
		or string.find(nameLower, "xbutton", 1, true) ~= nil
		or string.find(nameLower, "btn_x", 1, true) ~= nil

	if not matchesClose then
		for _, child in ipairs(btn:GetChildren()) do
			if child:IsA("TextLabel") and child.Text then
				local childTxt = string.lower((child.Text:gsub("^%s*(.-)%s*$", "%1")))
				if exactCloseTexts[childTxt] then
					matchesClose = true
					break
				end
			elseif child:IsA("ImageLabel") then
				local imgName = string.lower(child.Name)
				if imgName == "x" or string.find(imgName, "close", 1, true) or string.find(imgName, "cross", 1, true) then
					matchesClose = true
					break
				end
			end
		end
	end

	-- Deteksi tombol bulat merah X pada popup "Puzzle!" (ImageButton tanpa teks)
	if not matchesClose and btn:IsA("ImageButton") then
		local c = btn.BackgroundColor3
		local isReddish = (c.R > 0.65 and c.G < 0.35 and c.B < 0.35)
		local isCompactSquare = math.abs(btn.AbsoluteSize.X - btn.AbsoluteSize.Y) <= 18
			and btn.AbsoluteSize.X >= 24 and btn.AbsoluteSize.X <= 120
		if isReddish and isCompactSquare then
			matchesClose = true
		end
	end

	return matchesClose and Popup.isInsidePopupContext(btn)
end

function Popup.closeAllOnce()
	if not Config.autoClosePopupEnabled then
		return false
	end
	local playerGui = player:FindFirstChild("PlayerGui")
	if not playerGui then
		return false
	end
	local closedAny = false
	for _, desc in ipairs(playerGui:GetDescendants()) do
		if Popup.isCloseButton(desc) then
			clickGuiButtonOnPoint(desc, false)
			closedAny = true
			task.wait(0.05)
		end
	end
	return closedAny
end

-- ==========================================
-- TELEPORT & SERVER HOPPER (ANTI IsTeleporting)
-- ==========================================
local Hopper = {}

function Hopper.queueAutoExec()
	if RELOG_CONFIG.USE_AUTOEXEC then
		return
	end
	if not queueTeleport or RELOG_CONFIG.SCRIPT_URL == "" then
		return
	end
	pcall(function()
		queueTeleport(string.format('loadstring(game:HttpGet("%s"))()', RELOG_CONFIG.SCRIPT_URL))
	end)
end

function Hopper.fetchBestServerId(placeId)
	local visited = Storage.load(VISITED_SERVERS_FILE)
	local url = string.format(
		"https://games.roblox.com/v1/games/%s/servers/Public?sortOrder=Asc&limit=50",
		tostring(placeId)
	)
	local ok, body = pcall(function()
		return game:HttpGet(url)
	end)
	if not ok or type(body) ~= "string" then
		return nil
	end
	local okJson, decoded = pcall(function()
		return HttpService:JSONDecode(body)
	end)
	if not okJson or type(decoded) ~= "table" or type(decoded.data) ~= "table" then
		return nil
	end

	local fallbackId = nil
	for _, srv in ipairs(decoded.data) do
		local id = srv.id
		local playing = tonumber(srv.playing) or 0
		local maxPlayers = tonumber(srv.maxPlayers) or 0
		if id and id ~= game.JobId and not State.failedServerIds[id] and playing < maxPlayers and playing > 0 then
			if not visited[id] then
				return id
			elseif not fallbackId then
				fallbackId = id
			end
		end
	end
	return fallbackId
end

function Hopper.canStartTeleport()
	if State.destroyed then
		return false, "destroyed"
	end

	local now = os.clock()
	if State.isTeleporting then
		if (now - State.teleportStartedAt) < TELEPORT_WATCHDOG_SEC then
			return false, "in_progress"
		end
		-- Watchdog timeout: teleport lama hang, blacklist server lama & reset kunci
		if State.lastTriedServerId then
			State.failedServerIds[State.lastTriedServerId] = true
			State.lastTriedServerId = nil
		end
		State.isTeleporting = false
	end

	if now < State.teleportCooldownUntil then
		return false, "cooldown"
	end

	-- Jarak minimum antar request teleport (cegah dua thread nembak berurutan)
	if (now - (State.lastTeleportRequestAt or 0)) < 1.5 then
		return false, "too_soon"
	end

	return true, nil
end

function Hopper.teleportToPlace(targetPlaceId, reasonText)
	local ready = Hopper.canStartTeleport()
	if not ready then
		return false
	end

	local destId = tonumber(targetPlaceId) or FIRST_HARD_PLACE_ID
	local destName = getMapDisplayName(destId)

	-- Kunci status teleport sebelum HTTP request agar tidak ada thread lain yang masuk
	State.isTeleporting = true
	State.teleportStartedAt = os.clock()
	State.lastTeleportRequestAt = os.clock()
	State.teleportToken = State.teleportToken + 1
	local myToken = State.teleportToken
	State.lastTriedPlaceId = destId
	releaseCharacter()

	setStatus(string.format("HOPPING -> %s", destName))
	if reasonText then
		UI.notify("TELEPORTING", reasonText .. " (" .. destName .. ")")
	end

	Hopper.queueAutoExec()

	-- Jika sebelumnya server spesifik gagal, pakai Teleport langsung ke PlaceId agar matchmaking Roblox yang memilihkan server baru
	local useDirectPlace = (State.placeFailCounts[destId] or 0) >= 1
	local serverId = nil
	if not useDirectPlace then
		serverId = Hopper.fetchBestServerId(destId)
	end
	State.lastTriedServerId = serverId

	local ok, err = pcall(function()
		if serverId then
			TeleportService:TeleportToPlaceInstance(destId, serverId, player)
		else
			TeleportService:Teleport(destId, player)
		end
	end)

	if not ok then
		State.isTeleporting = false
		State.lastTeleportFailTime = os.clock()
		if serverId then
			State.failedServerIds[serverId] = true
		end
		State.placeFailCounts[destId] = (State.placeFailCounts[destId] or 0) + 1
		State.teleportCooldownUntil = os.clock() + TELEPORT_RETRY_BACKOFF
		setStatus("TELEPORT ERROR: " .. tostring(err))
		return false
	end

	-- Watchdog jika engine hang diam-diam tanpa menembak TeleportInitFailed
	task.delay(TELEPORT_WATCHDOG_SEC, function()
		if State.isTeleporting and State.teleportToken == myToken and not State.destroyed then
			State.isTeleporting = false
			if State.lastTriedServerId then
				State.failedServerIds[State.lastTriedServerId] = true
				State.lastTriedServerId = nil
			end
			State.placeFailCounts[destId] = (State.placeFailCounts[destId] or 0) + 1
			State.teleportCooldownUntil = os.clock() + TELEPORT_RETRY_BACKOFF
			setStatus("TELEPORT TIMEOUT, RETRYING")
		end
	end)

	return true
end

function Hopper.hopNextInCycle(markCurrentDone, reasonText)
	local ready = Hopper.canStartTeleport()
	if not ready then
		return false
	end
	if markCurrentDone and isHardMap(game.PlaceId) then
		MapCycle.markDone(game.PlaceId)
	end
	local nextPlaceId, isNewCycle = MapCycle.pickNextTargetPlaceId(game.PlaceId)
	local msg = reasonText or (isNewCycle and "Siklus M10 selesai, kembali ke M1 Hard" or "Lanjut map Hard berikutnya")
	return Hopper.teleportToPlace(nextPlaceId, msg)
end

bindConnection(TeleportService.TeleportInitFailed:Connect(function(plr, teleportResult, errorMessage)
	if plr ~= player then
		return
	end

	-- Bersihkan dialog error agar UI tetap responsif
	pcall(GuiService.ClearError, GuiService)
	State.lastTeleportFailTime = os.clock()

	if teleportResult == Enum.TeleportResult.IsTeleporting then
		-- Teleport sebelumnya MASIH diproses engine -> JANGAN lepas kunci isTeleporting
		-- dan JANGAN blacklist map. Cukup tunggu (watchdog yang akan melepas kalau benar2 hang).
		State.teleportCooldownUntil = math.max(State.teleportCooldownUntil, os.clock() + IS_TELEPORTING_BACKOFF)
		if not State.isTeleporting then
			-- Teleport berasal dari luar script ini: pasang watchdog sendiri biar tidak deadlock
			State.isTeleporting = true
			State.teleportStartedAt = os.clock()
			State.teleportToken = State.teleportToken + 1
			local tk = State.teleportToken
			task.delay(TELEPORT_WATCHDOG_SEC, function()
				if State.isTeleporting and State.teleportToken == tk and not State.destroyed then
					State.isTeleporting = false
					State.teleportCooldownUntil = os.clock() + TELEPORT_RETRY_BACKOFF
					setStatus("TP BUSY TIMEOUT, RETRYING")
				end
			end)
		end
		setStatus(string.format("TP BUSY -> WAIT %.0fs", IS_TELEPORTING_BACKOFF))
		return
	end

	State.isTeleporting = false

	-- Error destinasi/server penuh: blacklist serverId tersebut agar hop berikutnya pilih server lain
	if State.lastTriedServerId then
		State.failedServerIds[State.lastTriedServerId] = true
		State.lastTriedServerId = nil
	end
	if State.lastTriedPlaceId then
		State.placeFailCounts[State.lastTriedPlaceId] = (State.placeFailCounts[State.lastTriedPlaceId] or 0) + 1
	end

	State.teleportCooldownUntil = os.clock() + TELEPORT_RETRY_BACKOFF
	setStatus("TP FAILED (" .. tostring(teleportResult.Name) .. ") -> RETRYING")
	UI.notify("TELEPORT FAILED", tostring(errorMessage or teleportResult.Name))
end))

-- Auto rejoin HANYA untuk error disconnect/kick (kode 256..511).
-- Error placelaunch (512+) & teleport (768+) diurus TeleportInitFailed; sebelumnya ikut
-- memicu teleport ulang + reset cooldown = penyebab spam "IsTeleporting".
local lastAutoRejoinAt = 0
bindConnection(GuiService.ErrorMessageChanged:Connect(function()
	if not Config.autoRejoinOnKick or State.destroyed then
		return
	end
	local okCode, errCode = pcall(GuiService.GetErrorCode, GuiService)
	if not okCode or not errCode then
		return
	end
	local v = errCode.Value
	if v < Enum.ConnectionError.DisconnectErrors.Value or v >= Enum.ConnectionError.PlacelaunchErrors.Value then
		return
	end
	if (os.clock() - lastAutoRejoinAt) < 15 then
		return
	end
	lastAutoRejoinAt = os.clock()

	task.wait(2.0)
	State.isTeleporting = false
	State.teleportCooldownUntil = 0
	local target = isHardMap(game.PlaceId) and game.PlaceId or FIRST_HARD_PLACE_ID
	Hopper.teleportToPlace(target, "Auto Rejoin setelah disconnect")
end))

-- ==========================================
-- MESIN AUTO-FARM, SMART ROUND-ROBIN CLAIM & VERIFIKASI
-- ==========================================
local Farmer = {}

-- Index ProximityPrompt (hindari workspace:GetDescendants() tiap frame + dukung rescan StreamingEnabled)
local PromptIndex = { set = {}, ready = false }

function PromptIndex.rescan()
	local fresh = {}
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("ProximityPrompt") then
			fresh[d] = true
		end
	end
	PromptIndex.set = fresh
	PromptIndex.ready = true
	return PromptIndex.set
end

function PromptIndex.getAll()
	if PromptIndex.ready then
		return PromptIndex.set
	end
	return PromptIndex.rescan()
end

task.spawn(function()
	PromptIndex.rescan()
end)

bindConnection(workspace.DescendantAdded:Connect(function(d)
	if d:IsA("ProximityPrompt") then
		PromptIndex.set[d] = true
	end
end))

bindConnection(workspace.DescendantRemoving:Connect(function(d)
	if PromptIndex.set[d] then
		PromptIndex.set[d] = nil
		local attemptedAt = recentlyAttemptedAt[d]
		if attemptedAt and (os.clock() - attemptedAt) <= DELAYED_CLAIM_WINDOW then
			task.defer(function()
				if Farmer.recordClaimedPrompt then
					Farmer.recordClaimedPrompt(d)
				end
			end)
		end
	end
end))

local BLOCKED_PROMPT_WORDS = {
	"portal", "teleport", "lobby", "return", "exit", "npc",
	"shop", "store", "board", "gate", "door", "car", "vehicle", "seat", "drive"
}

-- Offset utama tepat di atas puzzle (seperti video referensi) agar server selalu menerima jarak
-- dan karakter tidak tersangkut tembok/ventilasi; offset geser tipis hanya dipakai sebagai fallback
local CLAIM_OFFSETS = {
	Vector3.new(0, 2.6, 0),
	Vector3.new(0, 1.8, 0),
	Vector3.new(0, 3.4, 0),
	Vector3.new(0, 2.2, 1.4),
	Vector3.new(1.4, 2.2, 0),
	Vector3.new(-1.4, 2.2, 0),
	Vector3.new(0, 2.2, -1.4),
}

function Farmer.isPromptClaimed(prompt)
	if not prompt then
		return true
	end
	if not prompt.Parent or not prompt:IsDescendantOf(workspace) then
		return true
	end
	if not prompt.Enabled then
		return true
	end
	return false
end

function Farmer.recordClaimedPrompt(prompt)
	if State.destroyed or State.isTeleporting or not prompt or claimedPrompts[prompt] then
		return false
	end
	claimedPrompts[prompt] = true
	promptVisitCounts[prompt] = nil
	promptLastVisited[prompt] = nil
	recentlyAttemptedAt[prompt] = nil

	local watchConn = watchedPromptConns[prompt]
	if watchConn then
		watchedPromptConns[prompt] = nil
		pcall(function()
			watchConn:Disconnect()
		end)
	end

	State.claimedInThisServer = State.claimedInThisServer + 1
	State.noTargetSince = nil
	UI.refreshTelemetry()

	task.spawn(function()
		task.wait(0.35)
		pcall(Popup.closeAllOnce)
		task.wait(0.75)
		pcall(Popup.closeAllOnce)
	end)
	return true
end

function Farmer.watchPromptForDelayedClaim(prompt)
	if not prompt or watchedPromptConns[prompt] then
		return
	end
	local ok, conn = pcall(function()
		return prompt:GetPropertyChangedSignal("Enabled"):Connect(function()
			if not prompt.Enabled then
				local attemptedAt = recentlyAttemptedAt[prompt]
				if attemptedAt and (os.clock() - attemptedAt) <= DELAYED_CLAIM_WINDOW then
					Farmer.recordClaimedPrompt(prompt)
				end
			end
		end)
	end)
	if ok and conn then
		watchedPromptConns[prompt] = conn
		bindConnection(conn)
	end
end

function Farmer.waitForClaimConfirmation(prompt, timeout)
	local deadline = os.clock() + (timeout or 0.3)
	while os.clock() < deadline do
		if State.destroyed or State.isTeleporting then
			return false
		end
		if Farmer.isPromptClaimed(prompt) then
			return true
		end
		RunService.Heartbeat:Wait()
	end
	return Farmer.isPromptClaimed(prompt)
end

function Farmer.getPromptWorldPosition(prompt)
	if not prompt or not prompt.Parent then
		return nil
	end
	local parent = prompt.Parent
	if parent:IsA("Attachment") then
		return parent.WorldPosition
	elseif parent:IsA("BasePart") then
		return parent.Position
	elseif parent:IsA("Model") then
		local ok, pivot = pcall(function()
			return parent:GetPivot()
		end)
		if ok and pivot then
			return pivot.Position
		end
	end
	local ancPart = prompt:FindFirstAncestorWhichIsA("BasePart")
	if ancPart then
		return ancPart.Position
	end
	local ancModel = prompt:FindFirstAncestorWhichIsA("Model")
	if ancModel then
		local ok, pivot = pcall(function()
			return ancModel:GetPivot()
		end)
		if ok and pivot then
			return pivot.Position
		end
	end
	return nil
end

function Farmer.isPuzzlePrompt(prompt, ignoreClaimCache)
	if Farmer.isPromptClaimed(prompt) then
		return false
	end
	if not prompt:IsA("ProximityPrompt") then
		return false
	end
	if not ignoreClaimCache and claimedPrompts[prompt] then
		return false
	end

	local combinedPromptText = string.lower(tostring(prompt.Name) .. " " .. tostring(prompt.ObjectText) .. " " .. tostring(prompt.ActionText))
	local explicitPuzzlePrompt = string.find(combinedPromptText, "puzzle", 1, true) ~= nil
		or string.find(combinedPromptText, "piece", 1, true) ~= nil

	-- Jika teks prompt itu sendiri eksplisit "Puzzle" (misal "Puzzle Spin!"),
	-- jangan tolak hanya karena nama folder induknya mengandung kata seperti "car"/"store"/"gate"
	if not explicitPuzzlePrompt then
		for _, bad in ipairs(BLOCKED_PROMPT_WORDS) do
			if string.find(combinedPromptText, bad, 1, true) then
				return false
			end
		end
	end

	local hasPuzzleSignal = explicitPuzzlePrompt
	local cur = prompt.Parent
	local depth = 0
	while cur and cur ~= workspace and depth < 8 do
		local nLower = string.lower(cur.Name)
		if not explicitPuzzlePrompt then
			for _, bad in ipairs(BLOCKED_PROMPT_WORDS) do
				if string.find(nLower, bad, 1, true) then
					return false
				end
			end
		end
		if string.find(nLower, "puzzle", 1, true) or string.find(nLower, "piece", 1, true) then
			hasPuzzleSignal = true
		end
		cur = cur.Parent
		depth = depth + 1
	end

	return hasPuzzleSignal
end

function Farmer.findAvailablePrompts(ignoreClaimCache, forceRescan)
	if forceRescan then
		PromptIndex.rescan()
	end

	local results = {}
	local seen = {}
	local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
	local rootPos = root and root.Position or Vector3.zero

	for desc in pairs(PromptIndex.getAll()) do
		if not seen[desc] and Farmer.isPuzzlePrompt(desc, ignoreClaimCache) then
			local pos = Farmer.getPromptWorldPosition(desc)
			if pos then
				seen[desc] = true
				table.insert(results, {
					prompt = desc,
					position = pos,
					distance = (pos - rootPos).Magnitude,
					lastVisited = promptLastVisited[desc] or 0,
					visitCount = promptVisitCounts[desc] or 0,
				})
			end
		end
	end

	table.sort(results, function(a, b)
		return a.distance < b.distance
	end)

	return results
end

-- Round-robin cerdas (meniru video referensi): pilih puzzle yang paling lama belum dikunjungi
-- agar tidak pernah macet pada satu puzzle saat server masih dalam cooldown animasi spin
function Farmer.pickNextPrompt(prompts)
	if not prompts or #prompts == 0 then
		return nil
	end
	local best = prompts[1]
	for i = 2, #prompts do
		local cand = prompts[i]
		if cand.lastVisited < best.lastVisited then
			best = cand
		elseif cand.lastVisited == best.lastVisited and cand.distance < best.distance then
			best = cand
		end
	end
	return best
end

function Farmer.faceCameraToPosition(targetPos)
	local cam = workspace.CurrentCamera
	if not cam or not targetPos then
		return
	end
	pcall(function()
		local camPos = cam.CFrame.Position
		if (targetPos - camPos).Magnitude > 0.5 then
			cam.CFrame = CFrame.lookAt(camPos, targetPos)
		end
	end)
end

-- Tahan posisi tepat di atas puzzle TANPA root.Anchored = true agar replikasi posisi ke server
-- tetap aktif 100% dan karakter tidak jatuh jika puzzle melayang di udara
function Farmer.holdPositionFor(root, humanoid, standPos, duration, stopCheck)
	local deadline = os.clock() + math.max(0, duration or 0)
	repeat
		if State.destroyed or State.isTeleporting then
			return false
		end
		if stopCheck and stopCheck() then
			return true
		end
		if root and root.Parent and standPos then
			pcall(function()
				if humanoid and humanoid.Sit then
					humanoid.Sit = false
				end
				root.Anchored = false
				root.AssemblyLinearVelocity = Vector3.zero
				root.AssemblyAngularVelocity = Vector3.zero
				root.CFrame = CFrame.new(standPos)
			end)
		end
		RunService.Heartbeat:Wait()
	until os.clock() >= deadline

	return stopCheck and stopCheck() or false
end

-- Teleport tepat di atas puzzle (tidak pakai Anchored) + sinkronisasi server
function Farmer.positionNearPrompt(root, humanoid, prompt, offsetVec, syncWait)
	local pos = Farmer.getPromptWorldPosition(prompt)
	if not pos or not root or not root.Parent then
		return nil
	end

	local offset = offsetVec or CLAIM_OFFSETS[1]
	local standPos = pos + offset

	pcall(function()
		if humanoid then
			if humanoid.Sit then
				humanoid.Sit = false
			end
			humanoid.PlatformStand = false
		end
		root.Anchored = false
		root.AssemblyLinearVelocity = Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
		root.CFrame = CFrame.new(standPos)
	end)

	Farmer.faceCameraToPosition(pos)

	local waitSec = (syncWait ~= nil) and syncWait or SERVER_SYNC_WAIT
	if waitSec > 0 then
		Farmer.holdPositionFor(root, humanoid, standPos, waitSec, function()
			return Farmer.isPromptClaimed(prompt)
		end)
	end

	return standPos
end

function Farmer.preparePromptForClaim(prompt)
	if originalHoldDurations[prompt] == nil then
		originalHoldDurations[prompt] = tonumber(prompt.HoldDuration) or 0
	end
	pcall(function()
		prompt.HoldDuration = 0
		prompt.RequiresLineOfSight = false
		prompt.MaxActivationDistance = math.max(prompt.MaxActivationDistance or 10, 25)
	end)
end

function Farmer.getPromptKeyCode(prompt)
	local ok, key = pcall(function()
		return prompt.KeyboardKeyCode
	end)
	if ok and key and key ~= Enum.KeyCode.Unknown then
		return key
	end
	return Enum.KeyCode.E
end

function Farmer.clickVisiblePromptGuiOnce()
	local playerGui = player:FindFirstChild("PlayerGui")
	local proxGui = playerGui and playerGui:FindFirstChild("ProximityPrompts")
	if not proxGui then
		return false
	end
	for _, desc in ipairs(proxGui:GetDescendants()) do
		if (desc:IsA("TextButton") or desc:IsA("ImageButton")) and isGuiActuallyVisible(desc, true) then
			return clickGuiButtonOnPoint(desc, true)
		end
	end
	return false
end

-- Trigger bersih & bertahap (tanpa spam input bertabrakan 60x/detik yang bikin macet di Solara)
function Farmer.triggerPromptOnce(prompt, root, humanoid, standPos, keepPosition, visitCount, origHold, triggeredState)
	if Farmer.isPromptClaimed(prompt) then
		return true
	end

	local function shouldStop()
		return Farmer.isPromptClaimed(prompt) or triggeredState.fired
	end

	local function waitStep(sec)
		if keepPosition and standPos then
			Farmer.holdPositionFor(root, humanoid, standPos, sec, shouldStop)
		else
			local deadline = os.clock() + sec
			while os.clock() < deadline do
				if State.destroyed or State.isTeleporting or shouldStop() then
					break
				end
				RunService.Heartbeat:Wait()
			end
		end
		return Farmer.isPromptClaimed(prompt)
	end

	Farmer.preparePromptForClaim(prompt)
	local key = Farmer.getPromptKeyCode(prompt)

	-- Tahap 1: fireproximityprompt bersih (1 argumen, aman di Solara)
	if fireproximityprompt then
		pcall(fireproximityprompt, prompt)
		if waitStep(TRIGGER_RESPONSE_WAIT) then
			return true
		end
	end

	-- Tahap 2: Native InputHoldBegin -> jeda beberapa frame -> InputHoldEnd (tidak batal 0ms)
	if not triggeredState.fired and not Farmer.isPromptClaimed(prompt) then
		pcall(function()
			prompt:InputHoldBegin()
		end)
		if waitStep(0.08) then
			pcall(function() prompt:InputHoldEnd() end)
			return true
		end
		pcall(function()
			prompt:InputHoldEnd()
		end)
		if waitStep(TRIGGER_RESPONSE_WAIT) then
			return true
		end
	end

	-- Tahap 3: Fallback jika Tahap 1 & 2 belum memicu Triggered
	if not triggeredState.fired and not Farmer.isPromptClaimed(prompt) then
		if origHold > 0.05 and (visitCount % 2 == 1) then
			-- Server mungkin mewajibkan durasi tahan asli pada prompt ini
			local safeHold = math.clamp(origHold, 0.15, 2.5)
			pcall(function()
				prompt.HoldDuration = safeHold
				prompt.RequiresLineOfSight = false
				prompt:InputHoldBegin()
				VirtualInputManager:SendKeyEvent(true, key, false, game)
			end)
			waitStep(safeHold + 0.08)
			pcall(function()
				prompt:InputHoldEnd()
				VirtualInputManager:SendKeyEvent(false, key, false, game)
				prompt.HoldDuration = 0
			end)
			if waitStep(0.18) then
				return true
			end
		else
			-- Klik tombol ProximityPrompt UI yang terlihat, atau tekan tombol keyboard E dengan jeda normal
			local clickedGui = Farmer.clickVisiblePromptGuiOnce()
			if not clickedGui then
				pcall(function()
					VirtualInputManager:SendKeyEvent(true, key, false, game)
				end)
				waitStep(0.08)
				pcall(function()
					VirtualInputManager:SendKeyEvent(false, key, false, game)
				end)
			end
			if waitStep(0.16) then
				return true
			end
		end
	end

	-- Tahap 4: Jika Triggered sudah masuk, tunggu konfirmasi server (tahan posisi & klik dialog Claim jika ada)
	if triggeredState.fired and not Farmer.isPromptClaimed(prompt) then
		for _, entry in ipairs(Popup.findActiveClaimGuiButtons(0.15)) do
			if not entry.isPromptGui then
				clickGuiButtonOnPoint(entry.button, false)
			end
		end
		if keepPosition and standPos then
			Farmer.holdPositionFor(root, humanoid, standPos, TRIGGERED_CONFIRM_WAIT, function()
				return Farmer.isPromptClaimed(prompt)
			end)
		else
			Farmer.waitForClaimConfirmation(prompt, TRIGGERED_CONFIRM_WAIT)
		end
	end

	return Farmer.isPromptClaimed(prompt)
end

-- Claim 1 kunjungan bersih (untuk round-robin Auto Farm) atau multi-coba (untuk tombol Manual)
function Farmer.claimTarget(target, teleportToTarget, options)
	if State.isClaimingNow or State.isTeleporting or State.destroyed then
		return false, "busy"
	end
	local prompt = target and target.prompt
	if Farmer.isPromptClaimed(prompt) then
		return false, "already_claimed"
	end

	local maxAttempts = (options and options.maxAttempts) or 1
	local baseVisitCount = (promptVisitCounts[prompt] or 0)

	State.isClaimingNow = true
	local verifiedClaimed = false
	local triggeredState = { fired = false }
	local triggeredConn = nil

	-- Tutup popup "Puzzle!" yang menghalangi sebelum mulai claim
	pcall(Popup.closeAllOnce)

	local ok, err = pcall(function()
		local _, root, humanoid = getCharacterParts()
		if not root or (humanoid and humanoid.Health <= 0) then
			return
		end

		Farmer.preparePromptForClaim(prompt)
		local origHold = originalHoldDurations[prompt] or 0

		recentlyAttemptedAt[prompt] = os.clock()
		Farmer.watchPromptForDelayedClaim(prompt)

		local connOk, conn = pcall(function()
			return prompt.Triggered:Connect(function(triggerPlayer)
				if triggerPlayer == nil or triggerPlayer == player then
					triggeredState.fired = true
				end
			end)
		end)
		if connOk and conn then
			triggeredConn = conn
		end

		for attempt = 1, maxAttempts do
			if State.destroyed or State.isTeleporting then
				break
			end
			if Farmer.isPromptClaimed(prompt) then
				verifiedClaimed = true
				break
			end

			local effectiveVisit = baseVisitCount + (attempt - 1)
			local offsetIndex = 1
			if effectiveVisit >= 2 then
				offsetIndex = ((effectiveVisit - 1) % #CLAIM_OFFSETS) + 1
			end

			local standPos = nil
			if teleportToTarget then
				standPos = Farmer.positionNearPrompt(root, humanoid, prompt, CLAIM_OFFSETS[offsetIndex], SERVER_SYNC_WAIT)
				if Farmer.isPromptClaimed(prompt) then
					verifiedClaimed = true
					break
				end
			else
				local pos = Farmer.getPromptWorldPosition(prompt)
				if pos then
					Farmer.faceCameraToPosition(pos)
				end
			end

			triggeredState.fired = false
			recentlyAttemptedAt[prompt] = os.clock()

			if Farmer.triggerPromptOnce(prompt, root, humanoid, standPos, teleportToTarget, effectiveVisit, origHold, triggeredState) then
				verifiedClaimed = true
				break
			end

			if Farmer.waitForClaimConfirmation(prompt, 0.12) then
				verifiedClaimed = true
				break
			end
		end
	end)

	if triggeredConn then
		pcall(function()
			triggeredConn:Disconnect()
		end)
	end

	releaseCharacter()
	State.isClaimingNow = false

	if not ok then
		warn("[BoxHub] Claim error:", err)
	end

	if prompt then
		promptLastVisited[prompt] = os.clock()
	end

	if ok and verifiedClaimed then
		Farmer.recordClaimedPrompt(prompt)
		return true, "claimed"
	end

	if prompt then
		promptVisitCounts[prompt] = baseVisitCount + 1
	end
	return false, "retry"
end

-- Verifikasi seluruh map sebelum hop (rescan penuh + sweep round-robin tanpa blacklist)
function Farmer.verifyMapComplete(allowClaimRemaining, continueCheck)
	if State.isVerifyingMap then
		return false, -1
	end
	State.isVerifyingMap = true

	local allClear = false
	local lastRemainingCount = 0

	local ok, err = pcall(function()
		for pass = 1, 12 do
			if State.destroyed or State.isTeleporting then
				return
			end
			if continueCheck and not continueCheck() then
				return
			end

			pcall(Popup.closeAllOnce)
			setStatus(string.format("VERIFYING MAP (PASS %d)...", pass))

			if not interruptibleWait(0.35, continueCheck) then
				return
			end

			local remaining = Farmer.findAvailablePrompts(true, true)
			lastRemainingCount = #remaining

			if lastRemainingCount == 0 then
				if not interruptibleWait(0.45, continueCheck) then
					return
				end
				remaining = Farmer.findAvailablePrompts(true, true)
				lastRemainingCount = #remaining
				if lastRemainingCount == 0 then
					allClear = true
					return
				end
			end

			if not allowClaimRemaining then
				allClear = false
				return
			end

			if pass == 1 then
				UI.notify("VERIFIKASI MAP", string.format("Ditemukan %d puzzle tersisa. Menyelesaikan dengan sweep...", lastRemainingCount))
			end

			-- Round-robin 1 putaran penuh atas semua puzzle yang tersisa
			for idx = 1, #remaining do
				if State.destroyed or State.isTeleporting then
					return
				end
				if continueCheck and not continueCheck() then
					return
				end

				local liveList = Farmer.findAvailablePrompts(true, false)
				if #liveList == 0 then
					break
				end

				local target = Farmer.pickNextPrompt(liveList)
				if target and not Farmer.isPromptClaimed(target.prompt) then
					setStatus(string.format("VERIFY SWEEP %d/%d (SISA %d)", idx, #remaining, #liveList))
					local claimed = Farmer.claimTarget(target, true, { maxAttempts = 1 })

					if claimed then
						local stillLeft = Farmer.findAvailablePrompts(true, false)
						if #stillLeft > 0 and Config.delayBetweenPuzzles > 0 then
							setStatus(string.format("VERIFY COOLDOWN %ds (SISA %d)", Config.delayBetweenPuzzles, #stillLeft))
							if not interruptibleWait(Config.delayBetweenPuzzles, continueCheck) then
								return
							end
						end
					else
						if not interruptibleWait(SWEEP_VISIT_INTERVAL, continueCheck) then
							return
						end
					end
				end
			end
		end

		lastRemainingCount = #Farmer.findAvailablePrompts(true, true)
		allClear = (lastRemainingCount == 0)
	end)

	State.isVerifyingMap = false

	if not ok then
		setStatus("VERIFY ERROR: " .. tostring(err))
		return false, lastRemainingCount
	end

	return allClear, lastRemainingCount
end

-- Tombol Manual Claim 1 Puzzle (bersih + fallback offset)
function Farmer.claimOneManual(buttonRef)
	if State.isClaimingNow or State.isVerifyingMap or State.isTeleporting then
		UI.notify("PROSES BERJALAN", "Tunggu proses claim/verifikasi saat ini selesai.")
		return
	end
	if not isHardMap(game.PlaceId) then
		UI.notify("NOT IN HARD MAP", "Pindah dulu ke salah satu map Hard (M1 - M10).")
		return
	end

	local prompts = Farmer.findAvailablePrompts(true, true)
	if #prompts == 0 then
		setStatus("MAP CLEAR (0 PUZZLE TERSISA)")
		UI.notify("SEMUA SUDAH DI-CLAIM", "Tidak ada puzzle tersisa di map ini.")
		return
	end

	local originalText = buttonRef and buttonRef.Text or "CLAIM 1 PUZZLE SEKARANG"
	if buttonRef then
		buttonRef.Text = "CLAIMING..."
	end

	setStatus(string.format("MANUAL CLAIM (SISA %d)...", #prompts))
	local ok = Farmer.claimTarget(prompts[1], true, { maxAttempts = 3 })

	if buttonRef and buttonRef.Parent then
		buttonRef.Text = originalText
	end

	local sisaSetelah = #Farmer.findAvailablePrompts(true, false)
	UI.refreshTelemetry()
	if ok then
		setStatus(string.format("MANUAL CLAIM OK | SISA %d", sisaSetelah))
		if sisaSetelah == 0 then
			UI.notify("CLAIM SUKSES (LENGKAP)", "Semua puzzle di map ini sudah ter-claim!")
		else
			UI.notify("CLAIM SUKSES", string.format("Berhasil claim! Sisa %d puzzle di map ini.", sisaSetelah))
		end
	else
		setStatus(string.format("MANUAL CLAIM COOLDOWN | SISA %d", sisaSetelah))
		UI.notify("BELUM TER-CLAIM", "Server kemungkinan masih animasi spin/cooldown. Coba lagi sebentar.")
	end
end

-- Tombol Manual Verifikasi & Claim Sisa Map
function Farmer.verifyAndClaimRemainingManual(buttonRef)
	if State.isClaimingNow or State.isVerifyingMap or State.isTeleporting then
		UI.notify("PROSES BERJALAN", "Tunggu proses saat ini selesai terlebih dahulu.")
		return
	end
	if not isHardMap(game.PlaceId) then
		UI.notify("NOT IN HARD MAP", "Pindah dulu ke salah satu map Hard (M1 - M10).")
		return
	end

	table.clear(promptVisitCounts)
	table.clear(promptLastVisited)

	local originalText = buttonRef and buttonRef.Text or "VERIFIKASI & CLAIM SISA MAP"
	if buttonRef then
		buttonRef.Text = "MEMVERIFIKASI MAP..."
	end

	local allClear, remainingCount = Farmer.verifyMapComplete(true, function()
		return not State.destroyed and not State.isTeleporting
	end)

	if buttonRef and buttonRef.Parent then
		buttonRef.Text = originalText
	end

	UI.refreshTelemetry()
	if allClear then
		setStatus("VERIFIED: SEMUA PUZZLE TER-CLAIM")
		UI.notify("MAP BERSIH", "Verifikasi selesai: semua puzzle di map ini sudah di-claim.")
		if Config.autoHopOnAllClaimed then
			if interruptibleWait(Config.hopAfterAllClaimedDelay) then
				Hopper.hopNextInCycle(true, "Verifikasi manual selesai -> hop map berikutnya")
			end
		end
	else
		setStatus(string.format("VERIFIED: SISA %d PUZZLE", remainingCount))
		UI.notify("VERIFIKASI SELESAI", string.format("Masih tersisa %d puzzle yang belum ter-claim.", remainingCount))
	end
end

-- ==========================================
-- LOOP UTAMA FARMING, VERIFIKASI & AUTO-HOP
-- ==========================================
task.spawn(function()
	while not State.destroyed do
		task.wait(0.15)

		if State.isTeleporting or State.isClaimingNow or State.isVerifyingMap then
			continue
		end

		-- Hormati cooldown teleport (terutama saat backoff IsTeleporting)
		if os.clock() < State.teleportCooldownUntil then
			local remTp = math.max(1, math.ceil(State.teleportCooldownUntil - os.clock()))
			setStatus(string.format("TP COOLDOWN (%ds)...", remTp))
			continue
		end

		if Config.autoTimerRelog and (os.clock() - State.lastTimerReset) >= Config.timerRelogSeconds then
			State.lastTimerReset = os.clock()
			Hopper.hopNextInCycle(false, "Timer Relog tercapai")
			continue
		end

		local activeMode = Config.autoFindEnabled or Config.autoPromptOnlyEnabled
		if not activeMode then
			State.noTargetSince = nil
			State.mainWaitSince = nil
			setStatus("STANDBY")
			continue
		end

		if not isHardMap(game.PlaceId) then
			if not State.mainWaitSince then
				State.mainWaitSince = os.clock()
			end
			local waited = os.clock() - State.mainWaitSince
			local remaining = math.max(0, math.ceil(Config.mainServerWaitDelay - waited))
			if isMainPlace(game.PlaceId) then
				setStatus(string.format("LOBBY DETECTED -> HOP IN %ds", remaining))
			else
				setStatus(string.format("NON-HARD MAP -> HOP IN %ds", remaining))
			end
			if waited >= Config.mainServerWaitDelay then
				State.mainWaitSince = nil
				Hopper.hopNextInCycle(false, "Masuk ke rute Hard Map")
			end
			continue
		end

		State.mainWaitSince = nil

		-- MODE 1: AUTO FARM PUZZLE (SMART ROUND-ROBIN SWEEP + VERIFIKASI MAP)
		if Config.autoFindEnabled then
			local prompts = Farmer.findAvailablePrompts(false, false)
			if #prompts == 0 then
				prompts = Farmer.findAvailablePrompts(false, true)
			end
			local reachedTarget = State.claimedInThisServer >= Config.targetPuzzleCount

			if reachedTarget or #prompts == 0 then
				if not reachedTarget and State.claimedInThisServer == 0 then
					if not State.noTargetSince then
						State.noTargetSince = os.clock()
					end
					local elapsed = os.clock() - State.noTargetSince
					if elapsed < Config.emptyServerTimeout then
						local rem = math.max(0, math.ceil(Config.emptyServerTimeout - elapsed))
						setStatus(string.format("SCANNING MAP... (%ds)", rem))
						continue
					end
					State.noTargetSince = nil
				end

				local allClaimed, remainingCount = Farmer.verifyMapComplete(true, function()
					return Config.autoFindEnabled
				end)

				if not Config.autoFindEnabled or State.destroyed or State.isTeleporting then
					continue
				end

				if allClaimed then
					if Config.autoHopOnAllClaimed then
						setStatus(string.format("ALL CLAIMED VERIFIED -> HOP IN %ds", Config.hopAfterAllClaimedDelay))
						local okWait = interruptibleWait(Config.hopAfterAllClaimedDelay, function()
							return Config.autoFindEnabled
						end)
						if okWait then
							local curInfo = getMapInfo(game.PlaceId)
							local reason = (curInfo and curInfo.index == #HARD_MAPS)
								and "M10 Hard selesai (verified) -> balik ke M1 Hard"
								or (getMapDisplayName(game.PlaceId) .. " semua puzzle ter-claim")
							Hopper.hopNextInCycle(true, reason)
						end
					else
						setStatus(string.format("ALL CLAIMED VERIFIED (%d)", State.claimedInThisServer))
						task.wait(1.5)
					end
				else
					setStatus(string.format("CONTINUE SWEEP (%d PUZZLE TERSISA)...", remainingCount))
					interruptibleWait(0.5, function()
						return Config.autoFindEnabled
					end)
				end
				continue
			end

			State.noTargetSince = nil
			local target = Farmer.pickNextPrompt(prompts)
			if not target then
				continue
			end

			setStatus(string.format("SWEEP CLAIM %d/%d (SISA %d)", math.min(State.claimedInThisServer + 1, Config.targetPuzzleCount), Config.targetPuzzleCount, #prompts))
			local claimed = Farmer.claimTarget(target, true, { maxAttempts = 1 })

			if claimed then
				local nextPrompts = Farmer.findAvailablePrompts(false, false)
				if #nextPrompts > 0 and State.claimedInThisServer < Config.targetPuzzleCount and Config.delayBetweenPuzzles > 0 then
					setStatus(string.format("COOLDOWN %ds (%d/%d | SISA %d)", Config.delayBetweenPuzzles, State.claimedInThisServer, Config.targetPuzzleCount, #nextPrompts))
					interruptibleWait(Config.delayBetweenPuzzles, function()
						return Config.autoFindEnabled
					end)
				end
			else
				setStatus(string.format("SWEEP NEXT -> SISA %d (SYNC SPIN)", #prompts))
				interruptibleWait(SWEEP_VISIT_INTERVAL, function()
					return Config.autoFindEnabled
				end)
			end

		-- MODE 2: PROMPT-ONLY (NO TP)
		elseif Config.autoPromptOnlyEnabled then
			local prompts = Farmer.findAvailablePrompts(true, false)

			if #prompts == 0 then
				prompts = Farmer.findAvailablePrompts(true, true)
			end

			if #prompts == 0 then
				if Config.autoHopOnAllClaimed then
					local allClaimed = Farmer.verifyMapComplete(false, function()
						return Config.autoPromptOnlyEnabled
					end)
					if allClaimed and Config.autoPromptOnlyEnabled then
						setStatus(string.format("ALL CLAIMED VERIFIED -> HOP IN %ds", Config.hopAfterAllClaimedDelay))
						if interruptibleWait(Config.hopAfterAllClaimedDelay, function() return Config.autoPromptOnlyEnabled end) then
							Hopper.hopNextInCycle(true, "Semua puzzle ter-claim (Prompt-Only)")
						end
					end
				else
					setStatus(string.format("MAP CLEAR (%d/%d)", State.claimedInThisServer, Config.targetPuzzleCount))
				end
				continue
			end

			local firedAny = false
			for _, target in ipairs(prompts) do
				local maxDist = (target.prompt.MaxActivationDistance or 10) + 6
				if target.distance <= maxDist then
					setStatus("PROMPT TRIGGERED")
					Farmer.claimTarget(target, false, { maxAttempts = 1 })
					firedAny = true
					break
				end
			end
			if not firedAny then
				setStatus(string.format("PROMPT-ONLY (%d/%d | SISA %d)", State.claimedInThisServer, Config.targetPuzzleCount, #prompts))
			end
		end
	end
end)

-- Loop background penutup popup (jeda saat sedang claiming agar tidak ganggu input)
task.spawn(function()
	while not State.destroyed do
		task.wait(0.8)
		if Config.autoClosePopupEnabled and not State.isTeleporting and not State.isClaimingNow then
			pcall(Popup.closeAllOnce)
		end
	end
end)

-- ==========================================
-- MONOCHROME ANTI-SLOP UI / UX ULTRA MAX
-- ==========================================
local PALETTE = {
	Base         = Color3.fromRGB(9, 9, 11),
	Surface      = Color3.fromRGB(16, 16, 19),
	SurfaceAlt   = Color3.fromRGB(24, 24, 28),
	Hover        = Color3.fromRGB(34, 34, 40),
	Border       = Color3.fromRGB(44, 44, 52),
	BorderStrong = Color3.fromRGB(78, 78, 88),
	InkPrimary   = Color3.fromRGB(248, 248, 250),
	InkMuted     = Color3.fromRGB(148, 148, 158),
	InkDim       = Color3.fromRGB(92, 92, 102),
	AccentFill   = Color3.fromRGB(250, 250, 250),
	AccentInk    = Color3.fromRGB(9, 9, 11),
}

local TWEEN_FAST = TweenInfo.new(0.16, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
local TWEEN_SMOOTH = TweenInfo.new(0.24, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)

local function addCorner(obj, radius)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius or 6)
	c.Parent = obj
	return c
end

local function addStroke(obj, color, thickness)
	local s = Instance.new("UIStroke")
	s.Color = color or PALETTE.Border
	s.Thickness = thickness or 1
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = obj
	return s
end

local function addPadding(obj, top, right, bottom, left)
	local p = Instance.new("UIPadding")
	p.PaddingTop = UDim.new(0, top or 0)
	p.PaddingRight = UDim.new(0, right or top or 0)
	p.PaddingBottom = UDim.new(0, bottom or top or 0)
	p.PaddingLeft = UDim.new(0, left or right or top or 0)
	p.Parent = obj
	return p
end

local function mountScreenGui(name)
	local containers = {}
	if gethui then
		pcall(function() table.insert(containers, gethui()) end)
	end
	table.insert(containers, CoreGui)
	local pg = player:FindFirstChild("PlayerGui")
	if pg then table.insert(containers, pg) end

	for _, c in ipairs(containers) do
		local old = c:FindFirstChild(name)
		if old then
			pcall(function() old:Destroy() end)
		end
	end

	local sg = Instance.new("ScreenGui")
	sg.Name = name
	sg.ResetOnSpawn = false
	sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	sg.IgnoreGuiInset = true

	local ok = pcall(function()
		if gethui then
			sg.Parent = gethui()
		elseif syn and syn.protect_gui then
			syn.protect_gui(sg)
			sg.Parent = CoreGui
		else
			sg.Parent = CoreGui
		end
	end)
	if not ok or not sg.Parent then
		sg.Parent = player:WaitForChild("PlayerGui")
	end
	return sg
end

local function buildMonochromeUI()
	local screenGui = mountScreenGui("BoxHubMonochromeUI")
	local toggleRefs = {}

	local toastHolder = Instance.new("Frame")
	toastHolder.Name = "ToastHolder"
	toastHolder.Size = UDim2.new(0, 290, 0, 220)
	toastHolder.Position = UDim2.new(1, -306, 1, -236)
	toastHolder.BackgroundTransparency = 1
	toastHolder.Parent = screenGui

	local toastLayout = Instance.new("UIListLayout")
	toastLayout.SortOrder = Enum.SortOrder.LayoutOrder
	toastLayout.VerticalAlignment = Enum.VerticalAlignment.Bottom
	toastLayout.Padding = UDim.new(0, 8)
	toastLayout.Parent = toastHolder

	function UI.notify(title, message)
		if State.destroyed then return end
		local card = Instance.new("Frame")
		card.Size = UDim2.new(1, 0, 0, 54)
		card.BackgroundColor3 = PALETTE.Base
		card.BackgroundTransparency = 1
		card.ClipsDescendants = true
		card.Parent = toastHolder
		addCorner(card, 6)
		local stroke = addStroke(card, PALETTE.BorderStrong, 1)
		stroke.Transparency = 1

		local bar = Instance.new("Frame")
		bar.Size = UDim2.new(0, 2, 1, -16)
		bar.Position = UDim2.new(0, 8, 0, 8)
		bar.BackgroundColor3 = PALETTE.AccentFill
		bar.BorderSizePixel = 0
		bar.Parent = card

		local tTitle = Instance.new("TextLabel")
		tTitle.Size = UDim2.new(1, -24, 0, 16)
		tTitle.Position = UDim2.new(0, 18, 0, 9)
		tTitle.BackgroundTransparency = 1
		tTitle.Font = Enum.Font.GothamBold
		tTitle.TextSize = 11
		tTitle.TextColor3 = PALETTE.InkPrimary
		tTitle.TextXAlignment = Enum.TextXAlignment.Left
		tTitle.Text = string.upper(tostring(title or "NOTICE"))
		tTitle.Parent = card

		local tMsg = Instance.new("TextLabel")
		tMsg.Size = UDim2.new(1, -24, 0, 20)
		tMsg.Position = UDim2.new(0, 18, 0, 25)
		tMsg.BackgroundTransparency = 1
		tMsg.Font = Enum.Font.Gotham
		tMsg.TextSize = 11
		tMsg.TextColor3 = PALETTE.InkMuted
		tMsg.TextXAlignment = Enum.TextXAlignment.Left
		tMsg.TextTruncate = Enum.TextTruncate.AtEnd
		tMsg.Text = tostring(message or "")
		tMsg.Parent = card

		TweenService:Create(card, TWEEN_SMOOTH, { BackgroundTransparency = 0.04 }):Play()
		TweenService:Create(stroke, TWEEN_SMOOTH, { Transparency = 0 }):Play()

		task.delay(3.8, function()
			if not card.Parent then return end
			local out = TweenService:Create(card, TWEEN_SMOOTH, { BackgroundTransparency = 1 })
			TweenService:Create(stroke, TWEEN_SMOOTH, { Transparency = 1 }):Play()
			out:Play()
			out.Completed:Wait()
			if card.Parent then
				card:Destroy()
			end
		end)
	end

	local mainFrame = Instance.new("Frame")
	mainFrame.Name = "MainFrame"
	mainFrame.Size = UDim2.new(0, 440, 0, 500)
	mainFrame.Position = UDim2.new(0.5, -220, 0.5, -250)
	mainFrame.BackgroundColor3 = PALETTE.Base
	mainFrame.BorderSizePixel = 0
	mainFrame.ClipsDescendants = true
	mainFrame.Parent = screenGui
	addCorner(mainFrame, 8)
	addStroke(mainFrame, PALETTE.Border, 1)

	local miniPill = Instance.new("TextButton")
	miniPill.Name = "MiniPill"
	miniPill.Size = UDim2.new(0, 132, 0, 34)
	miniPill.Position = UDim2.new(0, 20, 0, 76)
	miniPill.BackgroundColor3 = PALETTE.Base
	miniPill.Text = "BOX  //  HARD"
	miniPill.Font = Enum.Font.GothamBold
	miniPill.TextSize = 11
	miniPill.TextColor3 = PALETTE.InkPrimary
	miniPill.AutoButtonColor = false
	miniPill.Visible = false
	miniPill.Parent = screenGui
	addCorner(miniPill, 17)
	addStroke(miniPill, PALETTE.BorderStrong, 1)

	local header = Instance.new("Frame")
	header.Name = "Header"
	header.Size = UDim2.new(1, 0, 0, 44)
	header.BackgroundColor3 = PALETTE.Base
	header.BorderSizePixel = 0
	header.Parent = mainFrame

	local headerLine = Instance.new("Frame")
	headerLine.Size = UDim2.new(1, 0, 0, 1)
	headerLine.Position = UDim2.new(0, 0, 1, -1)
	headerLine.BackgroundColor3 = PALETTE.Border
	headerLine.BorderSizePixel = 0
	headerLine.Parent = header

	local statusDot = Instance.new("Frame")
	statusDot.Size = UDim2.new(0, 7, 0, 7)
	statusDot.Position = UDim2.new(0, 16, 0.5, -3)
	statusDot.BackgroundColor3 = PALETTE.InkDim
	statusDot.BorderSizePixel = 0
	statusDot.Parent = header
	addCorner(statusDot, 4)

	local brandTitle = Instance.new("TextLabel")
	brandTitle.Size = UDim2.new(0, 160, 1, 0)
	brandTitle.Position = UDim2.new(0, 32, 0, 0)
	brandTitle.BackgroundTransparency = 1
	brandTitle.Font = Enum.Font.GothamBold
	brandTitle.TextSize = 13
	brandTitle.TextColor3 = PALETTE.InkPrimary
	brandTitle.TextXAlignment = Enum.TextXAlignment.Left
	brandTitle.Text = "BOX  //  HARD 10"
	brandTitle.Parent = header

	local modeTag = Instance.new("TextLabel")
	modeTag.Size = UDim2.new(0, 96, 0, 18)
	modeTag.Position = UDim2.new(0, 152, 0.5, -9)
	modeTag.BackgroundColor3 = PALETTE.SurfaceAlt
	modeTag.Font = Enum.Font.RobotoMono
	modeTag.TextSize = 10
	modeTag.TextColor3 = PALETTE.InkMuted
	modeTag.Text = "SMART SWEEP"
	modeTag.Parent = header
	addCorner(modeTag, 4)
	addStroke(modeTag, PALETTE.Border, 1)

	local function createHeaderIconBtn(text, xOffset, onClick)
		local btn = Instance.new("TextButton")
		btn.Size = UDim2.new(0, 26, 0, 26)
		btn.Position = UDim2.new(1, xOffset, 0.5, -13)
		btn.BackgroundColor3 = PALETTE.Surface
		btn.Font = Enum.Font.GothamBold
		btn.TextSize = 12
		btn.TextColor3 = PALETTE.InkMuted
		btn.Text = text
		btn.AutoButtonColor = false
		btn.Parent = header
		addCorner(btn, 5)
		addStroke(btn, PALETTE.Border, 1)

		btn.MouseEnter:Connect(function()
			TweenService:Create(btn, TWEEN_FAST, { BackgroundColor3 = PALETTE.Hover, TextColor3 = PALETTE.InkPrimary }):Play()
		end)
		btn.MouseLeave:Connect(function()
			TweenService:Create(btn, TWEEN_FAST, { BackgroundColor3 = PALETTE.Surface, TextColor3 = PALETTE.InkMuted }):Play()
		end)
		btn.MouseButton1Click:Connect(onClick)
		return btn
	end

	local function toggleMinimized(minimize)
		mainFrame.Visible = not minimize
		miniPill.Visible = minimize
	end

	createHeaderIconBtn("-", -68, function()
		toggleMinimized(true)
	end)

	createHeaderIconBtn("X", -36, function()
		State.destroyed = true
		Config.autoFindEnabled = false
		Config.autoPromptOnlyEnabled = false
		releaseCharacter()
		for _, conn in ipairs(State.connections) do
			pcall(function() conn:Disconnect() end)
		end
		pcall(function() screenGui:Destroy() end)
	end)

	miniPill.MouseButton1Click:Connect(function()
		toggleMinimized(false)
	end)

	bindConnection(UserInputService.InputBegan:Connect(function(input, gp)
		if gp then return end
		if input.KeyCode == Enum.KeyCode.RightShift then
			toggleMinimized(mainFrame.Visible)
		end
	end))

	local function makeDraggable(handle, target)
		local dragging = false
		local dragStart, startPos
		handle.InputBegan:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
				dragging = true
				dragStart = input.Position
				startPos = target.Position
			end
		end)
		bindConnection(UserInputService.InputChanged:Connect(function(input)
			if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
				local delta = input.Position - dragStart
				target.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
			end
		end))
		bindConnection(UserInputService.InputEnded:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
				dragging = false
			end
		end))
	end
	makeDraggable(header, mainFrame)
	makeDraggable(miniPill, miniPill)

	-- TELEMETRY STRIP
	local telemetry = Instance.new("Frame")
	telemetry.Name = "Telemetry"
	telemetry.Size = UDim2.new(1, -24, 0, 56)
	telemetry.Position = UDim2.new(0, 12, 0, 54)
	telemetry.BackgroundColor3 = PALETTE.Surface
	telemetry.BorderSizePixel = 0
	telemetry.Parent = mainFrame
	addCorner(telemetry, 6)
	addStroke(telemetry, PALETTE.Border, 1)

	local mapLabel = Instance.new("TextLabel")
	mapLabel.Size = UDim2.new(1, -148, 0, 18)
	mapLabel.Position = UDim2.new(0, 12, 0, 8)
	mapLabel.BackgroundTransparency = 1
	mapLabel.Font = Enum.Font.GothamBold
	mapLabel.TextSize = 11
	mapLabel.TextColor3 = PALETTE.InkPrimary
	mapLabel.TextXAlignment = Enum.TextXAlignment.Left
	mapLabel.TextTruncate = Enum.TextTruncate.AtEnd
	mapLabel.Text = getMapDisplayName(game.PlaceId)
	mapLabel.Parent = telemetry

	local cycleLabel = Instance.new("TextLabel")
	cycleLabel.Size = UDim2.new(0, 124, 0, 18)
	cycleLabel.Position = UDim2.new(1, -134, 0, 8)
	cycleLabel.BackgroundTransparency = 1
	cycleLabel.Font = Enum.Font.RobotoMono
	cycleLabel.TextSize = 10
	cycleLabel.TextColor3 = PALETTE.InkMuted
	cycleLabel.TextXAlignment = Enum.TextXAlignment.Right
	cycleLabel.Text = "CYCLE 0/10 | 0/5"
	cycleLabel.Parent = telemetry

	local statusLabel = Instance.new("TextLabel")
	statusLabel.Size = UDim2.new(1, -24, 0, 18)
	statusLabel.Position = UDim2.new(0, 12, 0, 30)
	statusLabel.BackgroundTransparency = 1
	statusLabel.Font = Enum.Font.RobotoMono
	statusLabel.TextSize = 11
	statusLabel.TextColor3 = PALETTE.InkMuted
	statusLabel.TextXAlignment = Enum.TextXAlignment.Left
	statusLabel.TextTruncate = Enum.TextTruncate.AtEnd
	statusLabel.Text = "STATUS: STANDBY"
	statusLabel.Parent = telemetry

	-- TAB BAR
	local tabBar = Instance.new("Frame")
	tabBar.Name = "TabBar"
	tabBar.Size = UDim2.new(1, -24, 0, 32)
	tabBar.Position = UDim2.new(0, 12, 0, 118)
	tabBar.BackgroundColor3 = PALETTE.Surface
	tabBar.BorderSizePixel = 0
	tabBar.Parent = mainFrame
	addCorner(tabBar, 6)
	addStroke(tabBar, PALETTE.Border, 1)
	addPadding(tabBar, 3, 3, 3, 3)

	local tabLayout = Instance.new("UIListLayout")
	tabLayout.FillDirection = Enum.FillDirection.Horizontal
	tabLayout.SortOrder = Enum.SortOrder.LayoutOrder
	tabLayout.Padding = UDim.new(0, 4)
	tabLayout.Parent = tabBar

	local pagesHolder = Instance.new("Frame")
	pagesHolder.Name = "Pages"
	pagesHolder.Size = UDim2.new(1, -24, 1, -170)
	pagesHolder.Position = UDim2.new(0, 12, 0, 158)
	pagesHolder.BackgroundTransparency = 1
	pagesHolder.Parent = mainFrame

	local tabs = {}

	local function createTab(name, labelText)
		local btn = Instance.new("TextButton")
		btn.Size = UDim2.new(1 / 3, -3, 1, 0)
		btn.BackgroundColor3 = PALETTE.Surface
		btn.Font = Enum.Font.GothamBold
		btn.TextSize = 11
		btn.TextColor3 = PALETTE.InkMuted
		btn.Text = labelText
		btn.AutoButtonColor = false
		btn.Parent = tabBar
		addCorner(btn, 4)

		local scroll = Instance.new("ScrollingFrame")
		scroll.Name = name .. "Page"
		scroll.Size = UDim2.new(1, 0, 1, 0)
		scroll.BackgroundTransparency = 1
		scroll.BorderSizePixel = 0
		scroll.ScrollBarThickness = 3
		scroll.ScrollBarImageColor3 = PALETTE.BorderStrong
		scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
		scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
		scroll.Visible = false
		scroll.Parent = pagesHolder
		addPadding(scroll, 2, 4, 8, 2)

		local layout = Instance.new("UIListLayout")
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Padding = UDim.new(0, 8)
		layout.Parent = scroll

		tabs[name] = { button = btn, page = scroll }

		btn.MouseButton1Click:Connect(function()
			for tName, tObj in pairs(tabs) do
				local isSelected = (tName == name)
				tObj.page.Visible = isSelected
				TweenService:Create(tObj.button, TWEEN_FAST, {
					BackgroundColor3 = isSelected and PALETTE.AccentFill or PALETTE.Surface,
					TextColor3 = isSelected and PALETTE.AccentInk or PALETTE.InkMuted
				}):Play()
			end
		end)

		return scroll
	end

	-- UI BUILDER HELPERS
	local function addToggle(parent, key, title, desc, onChanged)
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, 0, 0, 48)
		row.BackgroundColor3 = PALETTE.Surface
		row.BorderSizePixel = 0
		row.Parent = parent
		addCorner(row, 6)
		addStroke(row, PALETTE.Border, 1)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -68, 0, 18)
		lbl.Position = UDim2.new(0, 12, 0, 7)
		lbl.BackgroundTransparency = 1
		lbl.Font = Enum.Font.GothamBold
		lbl.TextSize = 11
		lbl.TextColor3 = PALETTE.InkPrimary
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.Text = title
		lbl.Parent = row

		local sub = Instance.new("TextLabel")
		sub.Size = UDim2.new(1, -68, 0, 15)
		sub.Position = UDim2.new(0, 12, 0, 25)
		sub.BackgroundTransparency = 1
		sub.Font = Enum.Font.Gotham
		sub.TextSize = 10
		sub.TextColor3 = PALETTE.InkDim
		sub.TextXAlignment = Enum.TextXAlignment.Left
		sub.Text = desc
		sub.Parent = row

		local pill = Instance.new("TextButton")
		pill.Size = UDim2.new(0, 42, 0, 22)
		pill.Position = UDim2.new(1, -54, 0.5, -11)
		pill.Text = ""
		pill.AutoButtonColor = false
		pill.BackgroundColor3 = PALETTE.SurfaceAlt
		pill.Parent = row
		addCorner(pill, 11)
		local pStroke = addStroke(pill, PALETTE.BorderStrong, 1)

		local knob = Instance.new("Frame")
		knob.Size = UDim2.new(0, 16, 0, 16)
		knob.Position = UDim2.new(0, 3, 0.5, -8)
		knob.BackgroundColor3 = PALETTE.InkMuted
		knob.BorderSizePixel = 0
		knob.Parent = pill
		addCorner(knob, 8)

		local function renderState(val)
			TweenService:Create(pill, TWEEN_FAST, {
				BackgroundColor3 = val and PALETTE.AccentFill or PALETTE.SurfaceAlt
			}):Play()
			TweenService:Create(pStroke, TWEEN_FAST, {
				Color = val and PALETTE.AccentFill or PALETTE.BorderStrong
			}):Play()
			TweenService:Create(knob, TWEEN_FAST, {
				Position = val and UDim2.new(1, -19, 0.5, -8) or UDim2.new(0, 3, 0.5, -8),
				BackgroundColor3 = val and PALETTE.AccentInk or PALETTE.InkMuted
			}):Play()
		end

		toggleRefs[key] = renderState
		renderState(Config[key])

		pill.MouseButton1Click:Connect(function()
			local newVal = not Config[key]
			Config[key] = newVal
			renderState(newVal)
			saveConfig()
			if onChanged then
				onChanged(newVal)
			end
		end)

		return row
	end

	local function addActionButton(parent, title, accent, onClick)
		local btn = Instance.new("TextButton")
		btn.Size = UDim2.new(1, 0, 0, 36)
		btn.BackgroundColor3 = accent and PALETTE.AccentFill or PALETTE.SurfaceAlt
		btn.Font = Enum.Font.GothamBold
		btn.TextSize = 11
		btn.TextColor3 = accent and PALETTE.AccentInk or PALETTE.InkPrimary
		btn.Text = title
		btn.AutoButtonColor = false
		btn.Parent = parent
		addCorner(btn, 6)
		addStroke(btn, accent and PALETTE.AccentFill or PALETTE.BorderStrong, 1)

		btn.MouseEnter:Connect(function()
			if not accent then
				TweenService:Create(btn, TWEEN_FAST, { BackgroundColor3 = PALETTE.Hover }):Play()
			end
		end)
		btn.MouseLeave:Connect(function()
			if not accent then
				TweenService:Create(btn, TWEEN_FAST, { BackgroundColor3 = PALETTE.SurfaceAlt }):Play()
			end
		end)
		btn.MouseButton1Click:Connect(function()
			task.spawn(onClick, btn)
		end)
		return btn
	end

	local function addStepper(parent, key, title, minVal, maxVal, step, suffix)
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, 0, 0, 44)
		row.BackgroundColor3 = PALETTE.Surface
		row.BorderSizePixel = 0
		row.Parent = parent
		addCorner(row, 6)
		addStroke(row, PALETTE.Border, 1)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -140, 1, 0)
		lbl.Position = UDim2.new(0, 12, 0, 0)
		lbl.BackgroundTransparency = 1
		lbl.Font = Enum.Font.GothamBold
		lbl.TextSize = 11
		lbl.TextColor3 = PALETTE.InkPrimary
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.Text = title
		lbl.Parent = row

		local valLbl = Instance.new("TextLabel")
		valLbl.Size = UDim2.new(0, 56, 1, 0)
		valLbl.Position = UDim2.new(1, -94, 0, 0)
		valLbl.BackgroundTransparency = 1
		valLbl.Font = Enum.Font.RobotoMono
		valLbl.TextSize = 11
		valLbl.TextColor3 = PALETTE.InkPrimary
		valLbl.Text = tostring(Config[key]) .. (suffix or "")
		valLbl.Parent = row

		local function makeStepBtn(txt, xPos, delta)
			local b = Instance.new("TextButton")
			b.Size = UDim2.new(0, 26, 0, 26)
			b.Position = UDim2.new(1, xPos, 0.5, -13)
			b.BackgroundColor3 = PALETTE.SurfaceAlt
			b.Font = Enum.Font.GothamBold
			b.TextSize = 13
			b.TextColor3 = PALETTE.InkPrimary
			b.Text = txt
			b.AutoButtonColor = false
			b.Parent = row
			addCorner(b, 5)
			addStroke(b, PALETTE.BorderStrong, 1)

			b.MouseEnter:Connect(function()
				TweenService:Create(b, TWEEN_FAST, { BackgroundColor3 = PALETTE.AccentFill, TextColor3 = PALETTE.AccentInk }):Play()
			end)
			b.MouseLeave:Connect(function()
				TweenService:Create(b, TWEEN_FAST, { BackgroundColor3 = PALETTE.SurfaceAlt, TextColor3 = PALETTE.InkPrimary }):Play()
			end)
			b.MouseButton1Click:Connect(function()
				Config[key] = math.clamp((tonumber(Config[key]) or minVal) + delta, minVal, maxVal)
				valLbl.Text = tostring(Config[key]) .. (suffix or "")
				saveConfig()
				UI.refreshTelemetry()
			end)
			return b
		end

		makeStepBtn("-", -124, -step)
		makeStepBtn("+", -36, step)
		return row
	end

	-- BUILD TABS
	local farmPage = createTab("FARM", "FARM")
	local mapsPage = createTab("MAPS", "MAPS (10)")
	local settingsPage = createTab("SETTINGS", "SETTINGS")

	-- FARM PAGE
	addToggle(farmPage, "autoFindEnabled", "AUTO FARM PUZZLE (SWEEP)", "TP tepat di atas puzzle + round-robin sweep + verifikasi map", function(val)
		if val and Config.autoPromptOnlyEnabled then
			Config.autoPromptOnlyEnabled = false
			UI.syncToggle("autoPromptOnlyEnabled", false)
			saveConfig()
		end
	end)

	addToggle(farmPage, "autoPromptOnlyEnabled", "AUTO PROMPT-ONLY (NO TP)", "Auto rapid claim on-point saat dekat puzzle", function(val)
		if val and Config.autoFindEnabled then
			Config.autoFindEnabled = false
			UI.syncToggle("autoFindEnabled", false)
			saveConfig()
		end
	end)

	addToggle(farmPage, "autoClosePopupEnabled", "AUTO CLOSE POPUP", "Otomatis tutup popup reward setelah claim")
	addToggle(farmPage, "autoHopOnAllClaimed", "AUTO HOP ON CLEAR", "Pindah ke map Hard berikutnya setelah semua ter-claim")

	addActionButton(farmPage, "CLAIM 1 PUZZLE SEKARANG", true, function(btn)
		Farmer.claimOneManual(btn)
	end)

	addActionButton(farmPage, "VERIFIKASI & CLAIM SISA MAP", false, function(btn)
		Farmer.verifyAndClaimRemainingManual(btn)
	end)

	addActionButton(farmPage, "HOP MAP HARD BERIKUTNYA", false, function()
		Hopper.hopNextInCycle(false, "Manual hop ke map berikutnya")
	end)

	-- MAPS PAGE
	local mapListHolder = Instance.new("Frame")
	mapListHolder.Size = UDim2.new(1, 0, 0, 0)
	mapListHolder.AutomaticSize = Enum.AutomaticSize.Y
	mapListHolder.BackgroundTransparency = 1
	mapListHolder.Parent = mapsPage

	local mapListLayout = Instance.new("UIListLayout")
	mapListLayout.SortOrder = Enum.SortOrder.LayoutOrder
	mapListLayout.Padding = UDim.new(0, 6)
	mapListLayout.Parent = mapListHolder

	addActionButton(mapsPage, "COPY STATUS 10 MAP HARD", false, function()
		MapCycle.copyStatusToClipboard()
	end)

	addActionButton(mapsPage, "RESET PROGRESS SIKLUS (M1-M10)", false, function()
		MapCycle.clearCycle()
		UI.notify("CYCLE RESET", "Progress M1 - M10 di-reset.")
	end)

	-- SETTINGS PAGE
	addStepper(settingsPage, "delayBetweenPuzzles", "Delay Antar Puzzle", 0, 30, 1, "s")
	addStepper(settingsPage, "targetPuzzleCount", "Target Puzzle / Map", 1, MAX_PUZZLE_TARGET, 1, "")
	addStepper(settingsPage, "hopAfterAllClaimedDelay", "Delay Hop Setelah Clear", 0, 15, 1, "s")
	addStepper(settingsPage, "emptyServerTimeout", "Timeout Scan Map Kosong", 1, 30, 1, "s")
	addStepper(settingsPage, "mainServerWaitDelay", "Delay Redirect Lobby", 1, 15, 1, "s")
	addToggle(settingsPage, "autoRejoinOnKick", "AUTO REJOIN ON DISCONNECT", "Otomatis reconnect saat disconnect/kick")
	addToggle(settingsPage, "autoTimerRelog", "AUTO TIMER RELOG", "Paksa hop map jika melebihi batas waktu")
	addStepper(settingsPage, "timerRelogSeconds", "Interval Timer Relog", 60, 1800, 30, "s")

	addActionButton(settingsPage, "HAPUS SEMUA RIWAYAT SERVER", false, function()
		MapCycle.clearAllHistory()
		UI.notify("HISTORY CLEARED", "Visited servers & cycle history dibersihkan.")
	end)

	-- WIRE UI CALLBACKS
	function UI.syncToggle(key, val)
		if toggleRefs[key] then
			toggleRefs[key](val)
		end
	end

	function UI.setStatus(text)
		if State.destroyed then return end
		statusLabel.Text = "STATUS: " .. tostring(text)
		local isWorking = Config.autoFindEnabled or Config.autoPromptOnlyEnabled or State.isClaimingNow or State.isVerifyingMap or State.isTeleporting
		statusDot.BackgroundColor3 = isWorking and PALETTE.AccentFill or PALETTE.InkDim
	end

	function UI.refreshTelemetry()
		if State.destroyed then return end
		local doneCount, totalCount = MapCycle.getProgress()
		mapLabel.Text = getMapDisplayName(game.PlaceId)
		cycleLabel.Text = string.format("CYCLE %d/%d | %d/%d", doneCount, totalCount, State.claimedInThisServer, Config.targetPuzzleCount)
	end

	function UI.refreshMapList()
		if State.destroyed then return end
		for _, child in ipairs(mapListHolder:GetChildren()) do
			if child:IsA("TextButton") then
				child:Destroy()
			end
		end
		local _, _, claimed = MapCycle.getProgress()
		for _, m in ipairs(HARD_MAPS) do
			local isCurrent = (m.id == game.PlaceId)
			local isDone = claimed[tostring(m.id)] ~= nil

			local item = Instance.new("TextButton")
			item.Size = UDim2.new(1, 0, 0, 34)
			item.BackgroundColor3 = isCurrent and PALETTE.SurfaceAlt or PALETTE.Surface
			item.AutoButtonColor = false
			item.Text = ""
			item.Parent = mapListHolder
			addCorner(item, 6)
			addStroke(item, isCurrent and PALETTE.AccentFill or PALETTE.Border, 1)

			local nameLbl = Instance.new("TextLabel")
			nameLbl.Size = UDim2.new(1, -90, 1, 0)
			nameLbl.Position = UDim2.new(0, 10, 0, 0)
			nameLbl.BackgroundTransparency = 1
			nameLbl.Font = isCurrent and Enum.Font.GothamBold or Enum.Font.Gotham
			nameLbl.TextSize = 11
			nameLbl.TextColor3 = isCurrent and PALETTE.InkPrimary or PALETTE.InkMuted
			nameLbl.TextXAlignment = Enum.TextXAlignment.Left
			nameLbl.Text = string.format("[%s] %s", m.code, m.name)
			nameLbl.Parent = item

			local badge = Instance.new("TextLabel")
			badge.Size = UDim2.new(0, 68, 0, 18)
			badge.Position = UDim2.new(1, -78, 0.5, -9)
			badge.BackgroundColor3 = isDone and PALETTE.AccentFill or PALETTE.Base
			badge.Font = Enum.Font.RobotoMono
			badge.TextSize = 10
			badge.TextColor3 = isDone and PALETTE.AccentInk or (isCurrent and PALETTE.InkPrimary or PALETTE.InkDim)
			badge.Text = isCurrent and "ACTIVE" or (isDone and "DONE" or "WAIT")
			badge.Parent = item
			addCorner(badge, 4)

			item.MouseButton1Click:Connect(function()
				task.spawn(function()
					Hopper.teleportToPlace(m.id, "Manual TP ke " .. m.code)
				end)
			end)
		end
	end

	-- Aktifkan tab default FARM
	tabs["FARM"].page.Visible = true
	tabs["FARM"].button.BackgroundColor3 = PALETTE.AccentFill
	tabs["FARM"].button.TextColor3 = PALETTE.AccentInk

	UI.refreshTelemetry()
	UI.refreshMapList()
	setStatus("STANDBY")
end

buildMonochromeUI()