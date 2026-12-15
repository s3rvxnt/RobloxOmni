--!stage PreKernel
--!priority 1100
--!name OmniTrace

--[[
    ============================================================================
    OMNITRACE (Shift + F6) — Dynamic Obfuscated-Script Behavioral Tracer
    "You can't defend against behavior analysis."
    ============================================================================
    3-Gate Zero-Allocation Hot Path + O(1) Loop Coalescer + Sandbox Shields
    Captures every __index, __newindex, __namecall, Instance.new, Drawing.new,
    HTTP/Webhook request, and Executor API call from obfuscated scripts at 60 FPS,
    exporting AI-ready forensic reports to:
      • workspace/OmniTrace_Latest.json
      • workspace/OmniTrace_Report.md
]]

local genv = (getgenv and getgenv()) or _G

-- Resolve private closure-captured state vault (Bootloader bridge when present, anonymous registry
-- sentinel when running standalone on a stock executor) so zero `_OmniTrace*` keys touch getgenv().
local VAULT_MAGIC = 0x4F54565F31
local vault = nil
pcall(function()
    if type(loadstring) == "function" then
        local probeFn = loadstring("--[[@omnitrace_vault]]")
        local res = type(probeFn) == "function" and probeFn() or nil
        if type(res) == "table" then
            vault = res
        end
    end
end)
if type(vault) ~= "table" then
    local regFn = getreg or (debug and debug.getregistry)
    if type(regFn) == "function" then
        pcall(function()
            local reg = regFn()
            if type(reg) == "table" then
                for _, entry in pairs(reg) do
                    if type(entry) == "table" and rawget(entry, 0) == VAULT_MAGIC then
                        vault = entry
                        break
                    end
                end
                if not vault then
                    vault = { [0] = VAULT_MAGIC }
                    table.insert(reg, vault)
                end
            end
        end)
    end
    if not vault then
        vault = { [0] = VAULT_MAGIC }
    end
end

-- Unwrap DataModel through any surviving proxy map before comparing DataModels across teleports/hot-reloads
local curRawGame = game
if type(vault.proxyToReal) == "table" then
    while vault.proxyToReal[curRawGame] ~= nil do
        curRawGame = vault.proxyToReal[curRawGame]
    end
end

-- Reset stale DataModel state across teleports/rejoins within the same process
if vault.dataModel and vault.dataModel ~= curRawGame then
    vault.cleanUp = nil
    vault.autoBootDone = false
    vault.envHooksInstalled = false
    vault.metamethodsInstalled = false
    vault.origRawGame = nil
    vault.origRawWorkspace = nil
    vault.hadSavedSecurityGate = nil
    vault.savedSecurityGate = nil
    vault.proxyToReal = setmetatable({}, { __mode = "k" })
end
vault.dataModel = curRawGame
local bootRawGame = curRawGame

if vault.cleanUp then
    pcall(vault.cleanUp)
end

local Players = bootRawGame:GetService("Players")
local RunService = bootRawGame:GetService("RunService")
local UserInputService = bootRawGame:GetService("UserInputService")
local HttpService = bootRawGame:GetService("HttpService")
local CoreGui = bootRawGame:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
local function getLocalPlayer()
    if not LocalPlayer then
        LocalPlayer = Players.LocalPlayer
    end
    return LocalPlayer
end

-- ============================================================================
-- 1. Configuration & State
-- ============================================================================

local CONFIG_FILE_PATH = "OmniTrace_Config.json"

local Config = {
    BlockWebhooks = true,
    BlockKicks = true,
    AutoSaveOnKick = true,
    IsolateLineageOnExec = true,
    TrackIndexReads = true,
    TrackNamecalls = true,
    TrackNewindexWrites = true,
    DeduplicateTimeline = false,
    MaxTimelineEvents = math.huge,
    MaxChronologicalWritesPerKey = math.huge,
    AutoBootRecord = true,
    AutoBootTraceBootScripts = true,
    AutoBootStopOnKick = true,
    AutoBootMaxDurationSec = 15,
    AutoBootBlockKicks = false,
}

vault.lastKickInfo = nil
vault.kickAutoSaveInFlight = false

local function loadAutoBootConfig()
    pcall(function()
        local rawIsfile = vault.origIsfile or isfile
        local rawReadfile = vault.origReadfile or readfile
        if type(rawIsfile) ~= "function" or type(rawReadfile) ~= "function" or not rawIsfile(CONFIG_FILE_PATH) then
            return
        end
        local raw = rawReadfile(CONFIG_FILE_PATH)
        if type(raw) ~= "string" or raw == "" then
            return
        end
        local decoded = HttpService:JSONDecode(raw)
        if type(decoded) ~= "table" then
            return
        end
        if type(decoded.autoSaveOnKick) == "boolean" then Config.AutoSaveOnKick = decoded.autoSaveOnKick end
        if type(decoded.autoBootRecord) == "boolean" then Config.AutoBootRecord = decoded.autoBootRecord end
        if type(decoded.autoBootTraceBootScripts) == "boolean" then Config.AutoBootTraceBootScripts = decoded.autoBootTraceBootScripts end
        if type(decoded.autoBootStopOnKick) == "boolean" then Config.AutoBootStopOnKick = decoded.autoBootStopOnKick end
        if type(decoded.autoBootBlockKicks) == "boolean" then Config.AutoBootBlockKicks = decoded.autoBootBlockKicks end
        if type(decoded.autoBootMaxDurationSec) == "number" then Config.AutoBootMaxDurationSec = decoded.autoBootMaxDurationSec end
    end)
end

local function saveAutoBootConfig()
    pcall(function()
        local rawWritefile = vault.origWritefile or writefile
        if type(rawWritefile) ~= "function" then
            return
        end
        rawWritefile(CONFIG_FILE_PATH, HttpService:JSONEncode({
            autoSaveOnKick = Config.AutoSaveOnKick,
            autoBootRecord = Config.AutoBootRecord,
            autoBootTraceBootScripts = Config.AutoBootTraceBootScripts,
            autoBootStopOnKick = Config.AutoBootStopOnKick,
            autoBootMaxDurationSec = Config.AutoBootMaxDurationSec,
            autoBootBlockKicks = Config.AutoBootBlockKicks,
        }))
    end)
end

loadAutoBootConfig()

local isRecording = false
local isolateLineageMode = false
local recordStartClock = 0
local recordStopClock = 0
local recordLabel = "Live Session Capture"
local inHook = false
local bootAutoTraceActive = false
local bootSessionToken = 0
local savedPreBootBlockKicks = nil
local bootWatcherConns = {}

local timelineEvents = {}
local coalescedMap = {}
local coalescedList = {}
local writeCountByKey = {}
local servicesUsedSet = {}
local remoteCallCount = 0
local httpCallCount = 0
local blockedWebhookCount = 0
local blockedKickCount = 0
local totalRawHits = 0

local ignoredThreads = setmetatable({}, { __mode = "k" })
local knownAllowedThreads = setmetatable({}, { __mode = "k" })
local targetLineageThreads = setmetatable({}, { __mode = "k" })
local threadCallerLabel = setmetatable({}, { __mode = "k" })
local ignoredClosures = setmetatable({}, { __mode = "k" })
local allowedClosures = setmetatable({}, { __mode = "k" })
local omniInternalClosures = setmetatable({}, { __mode = "k" })
local omniInternalTables = setmetatable({}, { __mode = "k" })

local Connections = {}
local lastExportedReport = nil

-- Ignored kernel/internal script substrings so Omni's own HUDs never pollute traces
local IGNORED_SOURCE_PATTERNS = {
    "omnitrace",
    "kerneltaskmanager",
    "kernelpacketlogger",
    "omnienhancementsuite",
    "omniloadstringmanager",
    "remoteexecute",
    "bootloader",
    "customautoexec",
    "bartendergui",
    "utilities",
    "_external",
    "infinite yield",
    "infiniteyield",
    "autoexec\\",
    "autoexec/",
}

local WEBHOOK_PATTERNS = {
    "discord%.com/api/webhooks",
    "discordapp%.com/api/webhooks",
    "webhook%.site",
    "pipedream%.net",
    "hooks%.hyra%.io",
    "requestcatcher%.com",
}

local READ_ONLY_NAMECALLS = {
    FindFirstChild = true,
    FindFirstChildOfClass = true,
    FindFirstChildWhichIsA = true,
    WaitForChild = true,
    GetChildren = true,
    GetDescendants = true,
    GetAttribute = true,
    GetAttributes = true,
    GetPropertyChangedSignal = true,
    IsA = true,
    IsDescendantOf = true,
    IsAncestorOf = true,
    GetFullName = true,
    WorldToViewportPoint = true,
    WorldToScreenPoint = true,
    ViewportPointToRay = true,
    ScreenPointToRay = true,
    Raycast = true,
    Blockcast = true,
    Spherecast = true,
    Shapecast = true,
    FindPartOnRay = true,
    FindPartOnRayWithIgnoreList = true,
    FindPartOnRayWithWhitelist = true,
    GetPartsInPart = true,
    GetPartBoundsInBox = true,
    GetPartBoundsInRadius = true,
    ArePartsTouchingOthers = true,
    CollisionGroupsAreCollidable = true,
    GetState = true,
    GetPlayers = true,
    GetPlayerFromCharacter = true,
    GetMouseLocation = true,
    IsKeyDown = true,
    IsMouseButtonPressed = true,
    GetFocusedTextBox = true,
    GetGuiInset = true,
    GetService = true,
    GetPivot = true,
    getPivot = true,
    findFirstChild = true,
    getChildren = true,
    isA = true,
}

-- ============================================================================
-- 2. Safe Formatting & Lazy Path Resolution (Off-Hot-Path Friendly)
-- ============================================================================

local sandboxProxyToReal = vault.proxyToReal or setmetatable({}, { __mode = "k" })
vault.proxyToReal = sandboxProxyToReal
-- Always create a fresh Real->Proxy map on hot-reload so newly wrapped Instances bind to this
-- script generation's live `isRecording` & `timelineEvents` upvalues while `sandboxProxyToReal`
-- still unwraps any legacy proxies held by earlier scripts.
local sandboxRealToProxy = setmetatable({}, { __mode = "kv" })
vault.realToProxy = sandboxRealToProxy

local instClassCache = setmetatable({}, { __mode = "k" })
local instNameCache = setmetatable({}, { __mode = "k" })

local rawGame = bootRawGame
local rawWorkspace = vault.origRawWorkspace or bootRawGame:GetService("Workspace")
while sandboxProxyToReal[rawWorkspace] ~= nil do
    rawWorkspace = sandboxProxyToReal[rawWorkspace]
end
local rawTypeof = vault.origTypeofFn or typeof

instClassCache[rawGame] = "DataModel"
instNameCache[rawGame] = "game"
if rawWorkspace then
    instClassCache[rawWorkspace] = "Workspace"
    instNameCache[rawWorkspace] = "Workspace"
end

local function safeClassName(inst)
    if inst ~= nil then
        inst = sandboxProxyToReal[inst] or inst
    end
    if rawTypeof(inst) ~= "Instance" then
        return rawTypeof(inst)
    end
    local cached = instClassCache[inst]
    if cached then
        return cached
    end
    local ok, cls = pcall(function() return inst.ClassName end)
    cls = (ok and type(cls) == "string" and cls ~= "") and cls or "Instance"
    instClassCache[inst] = cls
    return cls
end

local function safeInstName(inst)
    if inst ~= nil then
        inst = sandboxProxyToReal[inst] or inst
    end
    if rawTypeof(inst) ~= "Instance" then
        return tostring(inst or "Unknown")
    end
    local cached = instNameCache[inst]
    if cached then
        return cached
    end
    local ok, nm = pcall(function() return inst.Name end)
    nm = (ok and type(nm) == "string" and nm ~= "") and nm or safeClassName(inst)
    instNameCache[inst] = nm
    return nm
end

local function redactSensitiveText(s)
    if type(s) ~= "string" or s == "" then
        return s
    end
    s = s:gsub("_|WARNING:[^\"'%s%}]+", "[REDACTED_ROBLOSECURITY]")
    s = s:gsub('("[%.]?ROBLOSECURITY"%s*[:=]%s*")[^"]*', '%1[REDACTED]')
    s = s:gsub("(Bearer%s+)[A-Za-z0-9%._%-]+", "%1[REDACTED]")
    s = s:gsub("(https?://[^/%s]+/api/webhooks/%d+/)[A-Za-z0-9_%-]+", "%1[REDACTED]")
    return s
end

local function safeValuePreview(v, maxLen, depth)
    if v ~= nil then
        v = sandboxProxyToReal[v] or v
    end
    local curDepth = (depth or 0) + 1
    local limit = maxLen or 96
    local t = rawTypeof(v)
    if t == "nil" then
        return "nil"
    elseif t == "boolean" or t == "number" then
        return tostring(v)
    elseif t == "string" then
        local cleanRaw = redactSensitiveText(v)
        local sub = #cleanRaw > limit and cleanRaw:sub(1, limit) or cleanRaw
        local clean = sub:gsub("[\r\n\t]", " "):gsub("[\0-\31\127-\255]", function(c)
            return string.format("\\x%02X", string.byte(c))
        end)
        if #cleanRaw > limit then
            return string.format("%q...", clean)
        end
        return string.format("%q", clean)
    elseif t == "Vector3" then
        return string.format("Vector3(%.1f, %.1f, %.1f)", v.X, v.Y, v.Z)
    elseif t == "Vector2" then
        return string.format("Vector2(%.4g, %.4g)", v.X, v.Y)
    elseif t == "CFrame" then
        local p = v.Position
        return string.format("CFrame(%.1f, %.1f, %.1f)", p.X, p.Y, p.Z)
    elseif t == "Color3" then
        return string.format("Color3(%d, %d, %d)", math.floor(v.R * 255 + 0.5), math.floor(v.G * 255 + 0.5), math.floor(v.B * 255 + 0.5))
    elseif t == "UDim2" then
        return string.format("UDim2(%.4g, %d, %.4g, %d)", v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset)
    elseif t == "UDim" then
        return string.format("UDim(%.4g, %d)", v.Scale, v.Offset)
    elseif t == "TweenInfo" then
        return string.format("TweenInfo(%.4g, %s, %s, %d, %s, %.4g)", v.Time, v.EasingStyle.Name, v.EasingDirection.Name, v.RepeatCount, tostring(v.Reverses), v.DelayTime)
    elseif t == "Rect" then
        return string.format("Rect(%.4g, %.4g, %.4g, %.4g)", v.Min.X, v.Min.Y, v.Max.X, v.Max.Y)
    elseif t == "NumberRange" then
        return string.format("NumberRange(%.4g, %.4g)", v.Min, v.Max)
    elseif t == "ColorSequence" or t == "NumberSequence" then
        return tostring(v)
    elseif t == "EnumItem" then
        return tostring(v)
    elseif t == "Instance" then
        return safeClassName(v) .. ":" .. safeInstName(v)
    elseif t == "function" then
        local ok, info = pcall(debug.info, v, "sn")
        if ok and info then
            return "fn(" .. tostring(info) .. ")"
        end
        return "function"
    elseif t == "table" then
        if curDepth > 3 then
            return "{...}"
        end
        if getmetatable(v) == nil then
            local arrLen = #v
            if arrLen > 18 then
                local parts = table.create(8)
                for i = 1, 8 do
                    parts[i] = safeValuePreview(rawget(v, i), 64, curDepth)
                end
                return "{" .. table.concat(parts, ", ") .. ", ... (" .. tostring(arrLen) .. " items)}"
            end
        end
        local parts = {}
        local count = 0
        for k, val in next, v do
            count = count + 1
            if count <= 18 then
                local kt = type(k)
                local kStr = (kt == "string" or kt == "number" or kt == "boolean") and tostring(k) or kt
                table.insert(parts, kStr .. "=" .. safeValuePreview(val, 96, curDepth))
            else
                break
            end
        end
        return "{" .. table.concat(parts, ", ") .. (count > 18 and ", ..." or "") .. "}"
    end
    return tostring(t)
end

local function safeArgsPreview(...)
    local n = select("#", ...)
    if n == 0 then return "" end
    local out = {}
    local maxArgs = math.min(n, 5)
    for i = 1, maxArgs do
        out[i] = safeValuePreview(select(i, ...), 220)
    end
    if n > maxArgs then
        table.insert(out, "...")
    end
    return table.concat(out, ", ")
end

local function safeInstancePath(inst)
    if inst ~= nil then
        inst = sandboxProxyToReal[inst] or inst
    end
    if rawTypeof(inst) ~= "Instance" then
        return tostring(inst or "Unknown")
    end
    local ok, res = pcall(function()
        if inst == rawGame then return "game" end
        if inst == rawWorkspace then return "Workspace" end
        local full = inst:GetFullName()
        if #full > 90 then
            return safeClassName(inst) .. ":" .. safeInstName(inst)
        end
        return full
    end)
    if ok and res then return res end
    return safeClassName(inst)
end

omniInternalClosures[safeValuePreview] = true
omniInternalClosures[safeArgsPreview] = true
omniInternalClosures[safeInstancePath] = true
omniInternalClosures[safeClassName] = true
omniInternalClosures[safeInstName] = true

-- ============================================================================
-- 3. Gate 2: Thread Attribution & Lineage Isolation
-- ============================================================================

local function isIgnoredCallerSource(src)
    if type(src) ~= "string" or src == "" then return false end
    local lower = src:lower()
    local lblLower = type(recordLabel) == "string" and recordLabel:lower() or ""
    if lblLower ~= "" then
        if lblLower:find("taskmanager", 1, true) and lower:find("kerneltaskmanager", 1, true) then
            return false
        end
        if lblLower:find("packetlogger", 1, true) and lower:find("kernelpacketlogger", 1, true) then
            return false
        end
        if lblLower:find("loadstringmanager", 1, true) and lower:find("omniloadstringmanager", 1, true) then
            return false
        end
    end
    if (bootAutoTraceActive and Config.AutoBootTraceBootScripts)
        or (genv and genv._OmniTraceTraceBootScripts == true)
    then
        for _, selfPat in ipairs({ "omnitrace", "bootloader", "remoteexecute", "customautoexec", "_external" }) do
            if lower:find(selfPat, 1, true) then
                return true
            end
        end
        return false
    end
    for i = 1, #IGNORED_SOURCE_PATTERNS do
        local pat = IGNORED_SOURCE_PATTERNS[i]
        if lower:find(pat, 1, true) and (lblLower == "" or not lblLower:find(pat, 1, true)) then
            return true
        end
    end
    return false
end

local function checkThreadAllowed()
    local co = coroutine.running()
    if not co then return false, "none" end

    if ignoredThreads[co] then
        return false, nil
    end

    if isolateLineageMode and targetLineageThreads[co] then
        return true, threadCallerLabel[co] or "TargetScript"
    end

    -- Inspect the immediate non-OmniTrace script caller (levels 2..9)
    -- and check our O(1) per-closure cache (immune to Roblox ScriptContext thread-pool reuse)
    local rawDbgInfo = vault.origDebugInfo or (debug and debug.info)
    vault.origDebugInfo = rawDbgInfo
    local callerSrc = nil
    local callerFn = nil
    local sawOmniTraceFrame = false
    for lvl = 2, 12 do
        local ok, s, l, f = pcall(rawDbgInfo, lvl, "slf")
        if ok and s and s ~= "[C]" and s ~= "=[C]" then
            if f and omniInternalClosures[f] then
                sawOmniTraceFrame = true
            else
                local rawS = tostring(s)
                local effectiveSrc = (rawS == "" or rawS:find("[^\32-\126]") ~= nil) and "ExecutorChunk" or rawS
                local lowerS = effectiveSrc:lower()
                if lowerS:find("omnitrace", 1, true) then
                    sawOmniTraceFrame = true
                else
                    if type(f) == "function" then
                        if ignoredClosures[f] then
                            return false, nil
                        end
                        local cachedLbl = allowedClosures[f]
                        if cachedLbl then
                            if isolateLineageMode and not targetLineageThreads[co] then
                                targetLineageThreads[co] = true
                                threadCallerLabel[co] = cachedLbl
                            end
                            return true, cachedLbl
                        end
                    end
                    if s ~= "" and isIgnoredCallerSource(effectiveSrc) then
                        if type(f) == "function" then
                            ignoredClosures[f] = true
                        end
                        if isolateLineageMode then
                            ignoredThreads[co] = true
                        end
                        return false, nil
                    end
                    callerSrc = effectiveSrc .. (l and l > 0 and (":" .. tostring(l)) or "")
                    if type(f) == "function" then
                        callerFn = f
                    end
                    break
                end
            end
        end
    end

    if sawOmniTraceFrame and not callerSrc then
        return false, nil
    end

    if isolateLineageMode and not targetLineageThreads[co] then
        return false, nil
    end

    local label = callerSrc or recordLabel or "ExecutorScript"
    if callerFn then
        allowedClosures[callerFn] = label
    end
    if isolateLineageMode then
        knownAllowedThreads[co] = true
        targetLineageThreads[co] = true
        threadCallerLabel[co] = label
    end
    return true, label
end

omniInternalClosures[isIgnoredCallerSource] = true
omniInternalClosures[checkThreadAllowed] = true

-- ============================================================================
-- 4. Gate 3: O(1) Coalescer & Chronological Ring Buffer
-- ============================================================================

local ARG_SENSITIVE_KEYS = {
    GetService = true,
    getService = true,
    FindFirstChild = true,
    FindFirstChildOfClass = true,
    FindFirstChildWhichIsA = true,
    WaitForChild = true,
    GetAttribute = true,
    IsA = true,
    Create = true,
    FireServer = true,
    InvokeServer = true,
    SetCore = true,
    readfile = true,
    writefile = true,
    isfile = true,
    sethiddenproperty = true,
    setfflag = true,
    setfastflag = true,
}

local LOOP_COALESCE_KEYS = {
    WorldToViewportPoint = true,
    WorldToScreenPoint = true,
    Raycast = true,
    Blockcast = true,
    Spherecast = true,
    Shapecast = true,
    GetMouseLocation = true,
    SetAttribute = true,
    Position = true,
    From = true,
    To = true,
}

local coalescedInstIds = setmetatable({}, { __mode = "k" })
local nextCoalescedInstId = 0

local function getCoalescedInstId(inst)
    local id = coalescedInstIds[inst]
    if not id then
        nextCoalescedInstId = nextCoalescedInstId + 1
        id = nextCoalescedInstId
        coalescedInstIds[inst] = id
    end
    return id
end

local function recordCoalesced(op, targetInstOrStr, className, key, argsStr, resultStr, caller, alreadyInTimeline)
    local now = os.clock() - recordStartClock
    local keyStr = tostring(key)
    local callerStr = caller or "ExecutorScript"
    local callerBase = callerStr:match("^([^:]+)") or callerStr
    local isInst = (rawTypeof(targetInstOrStr) == "Instance")
    local instKey = className
    if not LOOP_COALESCE_KEYS[keyStr] and isInst then
        local instId = getCoalescedInstId(targetInstOrStr)
        local n = safeInstName(targetInstOrStr)
        if n and n ~= "" then
            instKey = className .. ":" .. n .. "#" .. tostring(instId)
        else
            instKey = className .. "#" .. tostring(instId)
        end
    end
    local sig = op .. "|" .. callerBase .. "|" .. instKey .. "|" .. keyStr
    if ARG_SENSITIVE_KEYS[keyStr] and argsStr and argsStr ~= "" then
        sig = sig .. "|" .. tostring(argsStr)
    end
    local curTargetInst = isInst and targetInstOrStr or nil
    local curTargetStr = type(targetInstOrStr) == "string" and targetInstOrStr or className
    local entry = coalescedMap[sig]
    local isFirstTouch = false
    if not entry then
        isFirstTouch = true
        entry = {
            sig = sig,
            op = op,
            className = className,
            targetInst = curTargetInst,
            target = curTargetStr,
            key = keyStr,
            count = 1,
            firstClock = now,
            lastClock = now,
            sampleArgs = argsStr or "",
            sampleResult = resultStr or "",
            caller = callerStr,
        }
        coalescedMap[sig] = entry
        table.insert(coalescedList, entry)
    else
        entry.count = entry.count + 1
        entry.lastClock = now
        if resultStr and resultStr ~= "" then
            entry.sampleResult = resultStr
            if argsStr and argsStr ~= "" then
                entry.sampleArgs = argsStr
            end
        end
    end

    local maxReadTimeline = (op == "INDEX" or READ_ONLY_NAMECALLS[keyStr]) and 2 or 60
    if not alreadyInTimeline and (not Config.DeduplicateTimeline or entry.count <= maxReadTimeline) and #timelineEvents < Config.MaxTimelineEvents then
        table.insert(timelineEvents, {
            seq = #timelineEvents + 1,
            clock = now,
            op = op,
            className = className,
            targetInst = curTargetInst,
            target = curTargetStr,
            key = keyStr,
            argsPreview = argsStr or "",
            valuePreview = resultStr or "",
            caller = callerStr,
            firstTouch = isFirstTouch,
        })
    end
end
omniInternalClosures[redactSensitiveText] = true
omniInternalClosures[getCoalescedInstId] = true

local function recordTimelineEvent(ev)
    local isPriority = (ev.key == "Create" or ev.key == "Play" or ev.key == "Cancel" or ev.op == "HTTP_REQUEST" or ev.op == "REMOTE_CALL" or ev.op == "FEATURE_MARKER")
    if #timelineEvents >= Config.MaxTimelineEvents and not isPriority then
        return
    end
    ev.seq = #timelineEvents + 1
    ev.clock = os.clock() - recordStartClock
    table.insert(timelineEvents, ev)
end

-- ============================================================================
-- 5. Hook Engine (__index, __newindex, __namecall, Drawing, Instance, HTTP, Task)
-- ============================================================================

local newcclosureFn = newcclosure or function(f) return f end
local checkcallerFn = checkcaller or function() return true end

-- Preserve original primitives across hot-reloads in private vault
local origIndex = vault.origIndex
local origNewindex = vault.origNewindex
local origNamecall = vault.origNamecall

local sandboxMethodCache = setmetatable({}, { __mode = "k" })
local cclosureNames = vault.cclosureNames or setmetatable({}, { __mode = "k" })
vault.cclosureNames = cclosureNames
local rawFnUnwrapCache = setmetatable({}, { __mode = "kv" })

local function registerCClosure(name, fn)
    if type(fn) == "function" then
        omniInternalClosures[fn] = true
    end
    local wrapped = newcclosureFn(fn)
    if name then
        cclosureNames[wrapped] = tostring(name)
    end
    return wrapped
end
omniInternalClosures[registerCClosure] = true

local probingOldProxy = false
local lastProbedRealInst = nil

local function unwrapSandboxVal(v, depth)
    if v == nil then return nil end
    local real = sandboxProxyToReal[v]
    if real ~= nil then
        return real
    end
    if not probingOldProxy and rawTypeof(v) == "userdata" and vault.metamethodsInstalled then
        lastProbedRealInst = nil
        probingOldProxy = true
        pcall(function() local _ = v.ClassName end)
        probingOldProxy = false
        if lastProbedRealInst ~= nil then
            sandboxProxyToReal[v] = lastProbedRealInst
            sandboxRealToProxy[lastProbedRealInst] = v
            return lastProbedRealInst
        end
    end
    local curDepth = (type(depth) == "number" and depth or 0) + 1
    if type(v) == "table" and curDepth <= 4 and getmetatable(v) == nil then
        local copy = nil
        for k, item in next, v do
            local uk = (sandboxProxyToReal[k] ~= nil or rawTypeof(k) == "userdata") and unwrapSandboxVal(k, curDepth) or k
            local uItem = item
            if sandboxProxyToReal[item] ~= nil or rawTypeof(item) == "userdata" or (type(item) == "table" and curDepth < 4 and getmetatable(item) == nil) then
                uItem = unwrapSandboxVal(item, curDepth)
            end
            if uk ~= k or uItem ~= item then
                if not copy then
                    copy = {}
                    for pk, pv in next, v do
                        if pk == k then
                            break
                        end
                        copy[pk] = pv
                    end
                end
                copy[uk] = uItem
            elseif copy then
                copy[k] = item
            end
        end
        if copy then
            return copy
        end
    end
    return v
end

local function unwrapSandboxArgs(...)
    local n = select("#", ...)
    if n == 0 then return end
    local out = table.create(n)
    for i = 1, n do
        out[i] = unwrapSandboxVal((select(i, ...)))
    end
    return table.unpack(out, 1, n)
end

local function callOrigIndex(...)
    if select("#", ...) >= 1 and (sandboxProxyToReal[(...)] ~= nil or rawTypeof((...)) == "userdata") then
        return origIndex(unwrapSandboxArgs(...))
    end
    return origIndex(...)
end

local function callOrigNewindex(...)
    if select("#", ...) >= 3 and (sandboxProxyToReal[(...)] ~= nil or sandboxProxyToReal[select(3, ...)] ~= nil or rawTypeof((...)) == "userdata" or rawTypeof(select(3, ...)) == "userdata" or type(select(3, ...)) == "table") then
        return origNewindex(unwrapSandboxArgs(...))
    end
    return origNewindex(...)
end

local function callOrigNamecall(...)
    local ncMethod = getnamecallmethod and getnamecallmethod() or nil
    local n = select("#", ...)
    for i = 1, n do
        local a = select(i, ...)
        if sandboxProxyToReal[a] ~= nil or rawTypeof(a) == "userdata" or (i >= 2 and type(a) == "table") then
            local uArgs = table.pack(unwrapSandboxArgs(...))
            if ncMethod and ncMethod ~= "" and type(setnamecallmethod) == "function" then
                setnamecallmethod(ncMethod)
            end
            return origNamecall(table.unpack(uArgs, 1, uArgs.n))
        end
    end
    if ncMethod and ncMethod ~= "" and type(setnamecallmethod) == "function" then
        setnamecallmethod(ncMethod)
    end
    return origNamecall(...)
end

local function isWebhookUrl(url)
    if type(url) ~= "string" then return false end
    local lower = url:lower()
    for i = 1, #WEBHOOK_PATTERNS do
        if lower:find(WEBHOOK_PATTERNS[i]) then
            return true
        end
    end
    return false
end

-- Install metamethod hooks on-demand ONLY while recording, and forward exact varargs (...)
-- while transparently unwrapping any capability-membrane proxies passed to pre-cached raw services.
vault.onIndex = function(...)
    if probingOldProxy then
        local s = ...
        if rawTypeof(s) == "Instance" then
            lastProbedRealInst = s
        end
        return origIndex(...)
    end
    if not isRecording or inHook or not Config.TrackIndexReads or not checkcallerFn() or select("#", ...) < 2 then
        return callOrigIndex(...)
    end
    local self, key = ...
    local realSelf = sandboxProxyToReal[self] or self
    if rawTypeof(realSelf) ~= "Instance" or type(key) ~= "string" then
        return callOrigIndex(...)
    end

    inHook = true
    local allowed, caller = checkThreadAllowed()
    if not allowed then
        inHook = false
        return callOrigIndex(...)
    end

    totalRawHits = totalRawHits + 1
    local ok, res = pcall(origIndex, realSelf, key)
    if ok then
        -- Track anti-kick & auto-save via direct index (LocalPlayer.Kick / game.Shutdown)
        local lp = getLocalPlayer()
        if (key == "Kick" or key == "kick") and lp and realSelf == lp then
            if Config.BlockKicks then
                inHook = false
                return newcclosureFn(function(_, msg)
                    blockedKickCount = blockedKickCount + 1
                    local msgStr = safeValuePreview(msg, 120)
                    recordTimelineEvent({
                        op = "BLOCKED_KICK",
                        className = "Player",
                        target = "Players.LocalPlayer",
                        key = "Kick",
                        argsPreview = msgStr,
                        valuePreview = "Blocked by OmniTrace Anti-Kick Shield",
                        caller = caller,
                    })
                    if type(vault.triggerKickAutoSave) == "function" then
                        vault.triggerKickAutoSave("BlockedSelfKick", msgStr, caller, true)
                    end
                    return nil
                end)
            elseif Config.AutoSaveOnKick and typeof(res) == "function" then
                inHook = false
                return registerCClosure(key, function(...)
                    local msgPreview = safeValuePreview(select(2, ...), 160)
                    if type(vault.triggerKickAutoSave) == "function" then
                        vault.triggerKickAutoSave("ClientSelfKick", msgPreview, caller, false)
                    end
                    return res(unwrapSandboxArgs(...))
                end)
            end
        elseif (key == "Shutdown" or key == "shutdown") and realSelf == (vault.origRawGame or bootRawGame) and typeof(res) == "function" then
            if Config.BlockKicks or Config.AutoSaveOnKick then
                inHook = false
                return registerCClosure(key, function(...)
                    if Config.BlockKicks then
                        blockedKickCount = blockedKickCount + 1
                        recordTimelineEvent({
                            op = "BLOCKED_KICK",
                            className = "DataModel",
                            target = "game",
                            key = "Shutdown",
                            argsPreview = "",
                            valuePreview = "Blocked game:Shutdown() by OmniTrace Shield",
                            caller = caller,
                        })
                        if type(vault.triggerKickAutoSave) == "function" then
                            vault.triggerKickAutoSave("BlockedShutdown", "game:Shutdown()", caller, true)
                        end
                        return nil
                    end
                    if type(vault.triggerKickAutoSave) == "function" then
                        vault.triggerKickAutoSave("ClientShutdown", "game:Shutdown()", caller, false)
                    end
                    return res(unwrapSandboxArgs(...))
                end)
            end
        end

        local cls = safeClassName(realSelf)
        -- Do not log function method lookups on __index if __namecall will log them, only property/child reads
        if typeof(res) ~= "function" then
            recordCoalesced("INDEX", realSelf, cls, key, "", safeValuePreview(res, 64), caller)
        else
            local wrappedFn = rawFnUnwrapCache[res]
            if not wrappedFn then
                wrappedFn = registerCClosure(key, function(...)
                    return res(unwrapSandboxArgs(...))
                end)
                rawFnUnwrapCache[res] = wrappedFn
            end
            inHook = false
            return wrappedFn
        end
        inHook = false
        return res
    else
        inHook = false
        error(res, 2)
    end
end

vault.onNewindex = function(...)
    if not isRecording or inHook or not Config.TrackNewindexWrites or not checkcallerFn() or select("#", ...) < 3 then
        return callOrigNewindex(...)
    end
    local self, key, value = ...
    local realSelf = sandboxProxyToReal[self] or self
    local realValue = unwrapSandboxVal(value)
    if rawTypeof(realSelf) ~= "Instance" or type(key) ~= "string" then
        return callOrigNewindex(...)
    end

    inHook = true
    local allowed, caller = checkThreadAllowed()
    if not allowed then
        inHook = false
        return callOrigNewindex(...)
    end

    totalRawHits = totalRawHits + 1
    local cls = safeClassName(realSelf)
    local keyStr = tostring(key)
    if keyStr == "Name" and type(realValue) == "string" then
        instNameCache[realSelf] = realValue
    end
    local valStr = safeValuePreview(realValue, 80)
    local writeSig = cls .. "." .. keyStr
    local curWrites = (writeCountByKey[writeSig] or 0) + 1
    writeCountByKey[writeSig] = curWrites

    local loggedInTimeline = false
    if not Config.DeduplicateTimeline or curWrites <= Config.MaxChronologicalWritesPerKey then
        loggedInTimeline = true
        recordTimelineEvent({
            op = "NEWINDEX",
            className = cls,
            targetInst = realSelf,
            target = cls,
            key = keyStr,
            valuePreview = valStr,
            caller = caller,
        })
    end
    recordCoalesced("NEWINDEX", realSelf, cls, keyStr, valStr, valStr, caller, loggedInTimeline)

    inHook = false
    return callOrigNewindex(...)
end

vault.onNamecall = function(...)
    if not isRecording or inHook or not Config.TrackNamecalls or not checkcallerFn() or select("#", ...) < 1 then
        return callOrigNamecall(...)
    end
    local self = ...
    local realSelf = sandboxProxyToReal[self] or self
    if rawTypeof(realSelf) ~= "Instance" then
        return callOrigNamecall(...)
    end

    local method = getnamecallmethod and getnamecallmethod() or ""
    if method == "" then
        return callOrigNamecall(...)
    end

    inHook = true
    local allowed, caller = checkThreadAllowed()
    if not allowed then
        inHook = false
        return callOrigNamecall(...)
    end

    totalRawHits = totalRawHits + 1
    local cls = safeClassName(realSelf)

    -- 1. Anti-Kick & Shutdown Auto-Save Shield
    local lp = getLocalPlayer()
    if (method == "Kick" or method == "kick") and lp and realSelf == lp then
        local kickArgs = safeArgsPreview(unwrapSandboxArgs(select(2, ...)))
        if Config.BlockKicks then
            blockedKickCount = blockedKickCount + 1
            recordTimelineEvent({
                op = "BLOCKED_KICK",
                className = "Player",
                target = "Players.LocalPlayer",
                key = "Kick",
                argsPreview = kickArgs,
                valuePreview = "Blocked by OmniTrace Anti-Kick Shield",
                caller = caller,
            })
            if type(vault.triggerKickAutoSave) == "function" then
                vault.triggerKickAutoSave("BlockedSelfKick", kickArgs, caller, true)
            end
            inHook = false
            return nil
        end
        inHook = false
        if type(vault.triggerKickAutoSave) == "function" then
            vault.triggerKickAutoSave("ClientSelfKick", kickArgs, caller, false)
        end
        return callOrigNamecall(...)
    elseif (method == "Shutdown" or method == "shutdown") and realSelf == (vault.origRawGame or bootRawGame) then
        if Config.BlockKicks then
            blockedKickCount = blockedKickCount + 1
            recordTimelineEvent({
                op = "BLOCKED_KICK",
                className = "DataModel",
                target = "game",
                key = method,
                argsPreview = "",
                valuePreview = "Blocked game:Shutdown() by OmniTrace Shield",
                caller = caller,
            })
            if type(vault.triggerKickAutoSave) == "function" then
                vault.triggerKickAutoSave("BlockedShutdown", "game:Shutdown()", caller, true)
            end
            inHook = false
            return nil
        end
        inHook = false
        if type(vault.triggerKickAutoSave) == "function" then
            vault.triggerKickAutoSave("ClientShutdown", "game:Shutdown()", caller, false)
        end
        return callOrigNamecall(...)
    end

    -- 2. HttpGet / HttpPost interception
    if method == "HttpGet" or method == "HttpGetAsync" or method == "HttpPost" then
        local url = select(2, ...)
        httpCallCount = httpCallCount + 1
        if Config.BlockWebhooks and isWebhookUrl(url) then
            blockedWebhookCount = blockedWebhookCount + 1
            recordTimelineEvent({
                op = "BLOCKED_WEBHOOK",
                className = "DataModel",
                target = "game",
                key = method,
                method = method,
                url = tostring(url),
                argsPreview = safeArgsPreview(unwrapSandboxArgs(select(2, ...))),
                valuePreview = "Blocked Webhook URL",
                caller = caller,
            })
            inHook = false
            return ""
        end
        recordTimelineEvent({
            op = "HTTP_REQUEST",
            className = "DataModel",
            target = "game",
            key = method,
            method = "GET",
            url = tostring(url),
            argsPreview = safeArgsPreview(unwrapSandboxArgs(select(2, ...))),
            caller = caller,
        })
    end

    -- 3. GetService tracking
    if method == "GetService" or method == "getService" or method == "service" then
        local svcName = tostring(select(2, ...) or "")
        if svcName ~= "" then
            servicesUsedSet[svcName] = true
        end
    end

    -- 4. RemoteEvent / RemoteFunction / Bindable calls
    if method == "FireServer" or method == "InvokeServer" or method == "Fire" or method == "Invoke" then
        remoteCallCount = remoteCallCount + 1
        local argsStr = safeArgsPreview(unwrapSandboxArgs(select(2, ...)))
        recordTimelineEvent({
            op = "REMOTE_CALL",
            className = cls,
            targetInst = realSelf,
            target = cls,
            key = method,
            argsPreview = argsStr,
            caller = caller,
        })
        recordCoalesced("REMOTE_CALL", realSelf, cls, method, argsStr, "", caller, true)
        inHook = false
        return callOrigNamecall(...)
    end

    -- 5. High-frequency read-only queries vs state-changing methods
    local argsStr = safeArgsPreview(unwrapSandboxArgs(select(2, ...)))
    inHook = false
    if type(setnamecallmethod) == "function" then
        setnamecallmethod(method)
    end
    local packedRes = table.pack(pcall(callOrigNamecall, ...))
    local ok = packedRes[1]
    if not ok then
        error(packedRes[2], 2)
    end
    inHook = true
    local nRes = packedRes.n - 1
    local r1, r2 = packedRes[2], packedRes[3]

    local resPreview = safeValuePreview(r1, 240)
    if nRes >= 2 and r2 ~= nil then
        resPreview = resPreview .. ", " .. safeValuePreview(r2, 48)
    end

    if READ_ONLY_NAMECALLS[method] then
        recordCoalesced("NAMECALL", realSelf, cls, method, argsStr, resPreview, caller, false)
    else
        local writeSig = "NC|" .. cls .. "|" .. method
        local cnt = (writeCountByKey[writeSig] or 0) + 1
        writeCountByKey[writeSig] = cnt
        local loggedInTimeline = false
        if not Config.DeduplicateTimeline or cnt <= Config.MaxChronologicalWritesPerKey then
            loggedInTimeline = true
            recordTimelineEvent({
                op = "NAMECALL",
                className = cls,
                targetInst = realSelf,
                target = cls,
                key = method,
                argsPreview = argsStr,
                valuePreview = resPreview,
                caller = caller,
            })
        end
        recordCoalesced("NAMECALL", realSelf, cls, method, argsStr, resPreview, caller, loggedInTimeline)
    end

    inHook = false
    if nRes <= 0 then
        return
    end
    return table.unpack(packedRes, 2, packedRes.n)
end

-- Fast O(1) Adonis detector (never calls getgc(false), preventing main-thread freezes)
local cachedAdonisDetectorPresent = nil
local function isAdonisMetamethodDetectorPresent()
    if Config.ForceMetamethodHooks == true then
        return false
    end
    if cachedAdonisDetectorPresent ~= nil then
        return cachedAdonisDetectorPresent
    end
    local found = false
    pcall(function()
        if rawget(_G, "Adonis") ~= nil or rawget(_G, "__Adonis") ~= nil then
            found = true
            return
        end
        local rs = game:GetService("ReplicatedStorage")
        if rs and (rs:FindFirstChild("Adonis_Client", true) or rs:FindFirstChild("__Adonis", true)) then
            found = true
        end
    end)
    cachedAdonisDetectorPresent = found
    return found
end

-- Metamethod hooks capture pre-existing raw Instances during Global Capture ([REC ALL] / AutoBoot)
-- and transparently unwrap any capability-membrane proxies passed to pre-cached raw C++ services/Instances.
-- Automatically skipped in Adonis games unless ForceMetamethodHooks == true.
local function installMetamethodHooks()
    if Config.DisableMetamethodHooks == true then
        return
    end
    if not hookmetamethod or vault.metamethodsInstalled then
        return
    end
    if isAdonisMetamethodDetectorPresent() then
        return
    end
    pcall(function()
        local rawDm = vault.origRawGame or game
        origIndex = hookmetamethod(rawDm, "__index", newcclosureFn(function(...)
            return vault.onIndex(...)
        end))
        origNewindex = hookmetamethod(rawDm, "__newindex", newcclosureFn(function(...)
            return vault.onNewindex(...)
        end))
        origNamecall = hookmetamethod(rawDm, "__namecall", newcclosureFn(function(...)
            return vault.onNamecall(...)
        end))
        vault.origIndex = origIndex
        vault.origNewindex = origNewindex
        vault.origNamecall = origNamecall
        vault.metamethodsInstalled = true
    end)
end

local function uninstallMetamethodHooks(forceVirgin)
    if not hookmetamethod or not vault.metamethodsInstalled then
        return
    end
    -- Keep lightweight C++ proxy-unwrapping shim active if live proxies exist in running scripts' tables
    if not forceVirgin and next(sandboxProxyToReal) ~= nil then
        return
    end
    pcall(function()
        local rawDm = vault.origRawGame or game
        if vault.origIndex then
            hookmetamethod(rawDm, "__index", vault.origIndex)
        end
        if vault.origNewindex then
            hookmetamethod(rawDm, "__newindex", vault.origNewindex)
        end
        if vault.origNamecall then
            hookmetamethod(rawDm, "__namecall", vault.origNamecall)
        end
        vault.metamethodsInstalled = false
    end)
end

if vault.metamethodsInstalled and Config.DisableMetamethodHooks == true then
    uninstallMetamethodHooks(true)
end

-- ============================================================================
-- 6. Environment & Executor Function Wrappers (Instance, Drawing, HTTP, Task)
-- ============================================================================

local origInstanceNew = vault.origInstanceNew or Instance.new
vault.origInstanceNew = origInstanceNew

local origDrawingTable = vault.origDrawingTable or Drawing
vault.origDrawingTable = origDrawingTable

local origDrawingNew = vault.origDrawingNew or (origDrawingTable and origDrawingTable.new)
vault.origDrawingNew = origDrawingNew

local origRequest = vault.origRequest or request or http_request or (syn and syn.request) or (http and http.request)
vault.origRequest = origRequest

local origMouseMoveRel = vault.origMouseMoveRel or mousemoverel
vault.origMouseMoveRel = origMouseMoveRel

local origTaskTable = vault.origTaskTable or task
vault.origTaskTable = origTaskTable

local origTaskSpawn = vault.origTaskSpawn or origTaskTable.spawn
vault.origTaskSpawn = origTaskSpawn

local origTaskDefer = vault.origTaskDefer or origTaskTable.defer
vault.origTaskDefer = origTaskDefer

local origTaskDelay = vault.origTaskDelay or origTaskTable.delay
vault.origTaskDelay = origTaskDelay

local origRawGame = vault.origRawGame or bootRawGame
while sandboxProxyToReal[origRawGame] ~= nil do
    origRawGame = sandboxProxyToReal[origRawGame]
end
vault.origRawGame = origRawGame

local origRawWorkspace = vault.origRawWorkspace or bootRawGame:GetService("Workspace")
while sandboxProxyToReal[origRawWorkspace] ~= nil do
    origRawWorkspace = sandboxProxyToReal[origRawWorkspace]
end
vault.origRawWorkspace = origRawWorkspace

local origInstanceTable = vault.origInstanceTable or Instance
vault.origInstanceTable = origInstanceTable

local origTypeofFn = vault.origTypeofFn or typeof
vault.origTypeofFn = origTypeofFn

if not vault.origRequireFn or cclosureNames[vault.origRequireFn] == "require" then
    local cand = require
    if type(cand) == "function" and cclosureNames[cand] ~= "require" then
        vault.origRequireFn = cand
    end
end
local origRequireFn = vault.origRequireFn or require

local origCloneref = vault.origCloneref or cloneref or clonereference
vault.origCloneref = origCloneref

local origCompareInstances = vault.origCompareInstances or compareinstances
vault.origCompareInstances = origCompareInstances

local origGethui = vault.origGethui or gethui
vault.origGethui = origGethui

vault.origFireTouchInterest = vault.origFireTouchInterest or firetouchinterest
vault.origFireClickDetector = vault.origFireClickDetector or fireclickdetector
vault.origFireProximityPrompt = vault.origFireProximityPrompt or fireproximityprompt
vault.origFireSignal = vault.origFireSignal or firesignal
vault.origGetConnections = vault.origGetConnections or getconnections
vault.origSetHiddenProperty = vault.origSetHiddenProperty or sethiddenproperty
vault.origGetHiddenProperty = vault.origGetHiddenProperty or gethiddenproperty
vault.origIsNetworkOwner = vault.origIsNetworkOwner or isnetworkowner
vault.origIsfile = vault.origIsfile or isfile
vault.origReadfile = vault.origReadfile or readfile
vault.origWritefile = vault.origWritefile or writefile
vault.origListfiles = vault.origListfiles or listfiles
vault.origSetfflag = vault.origSetfflag or setfflag
vault.origSetfastflag = vault.origSetfastflag or setfastflag
vault.origGetfflag = vault.origGetfflag or getfflag
vault.origSetfpscap = vault.origSetfpscap or setfpscap
vault.origSetsimulationradius = vault.origSetsimulationradius or setsimulationradius
vault.origSetScriptable = vault.origSetScriptable or setscriptable
vault.origIsScriptable = vault.origIsScriptable or isscriptable
vault.origGetCallbackValue = vault.origGetCallbackValue or getcallbackvalue
vault.origReplicateSignal = vault.origReplicateSignal or replicatesignal
vault.origGetNilInstances = vault.origGetNilInstances or getnilinstances
vault.origGetInstances = vault.origGetInstances or getinstances
vault.origGetScripts = vault.origGetScripts or getscripts
vault.origGetRunningScripts = vault.origGetRunningScripts or getrunningscripts
vault.origGetLoadedModules = vault.origGetLoadedModules or getloadedmodules
vault.origGetsenv = vault.origGetsenv or getsenv
vault.origDecompile = vault.origDecompile or decompile
vault.origIscclosure = vault.origIscclosure or iscclosure
vault.origIslclosure = vault.origIslclosure or islclosure

local origThrottledConnect = vault.origThrottledConnect or genv.ThrottledConnect
if type(origThrottledConnect) == "function" then
    vault.origThrottledConnect = origThrottledConnect
end

local installSandboxGenvHooks = function() end
local uninstallSandboxGenvHooks = function(_virginMode) end
local installStandaloneOneShotLuraphTrap = function(_g) end
local armProtectedVmHooksImpl = function(_label, _restoreGlobal) end

local function classifyProtectedChunk(src, chunkname)
    if type(chunkname) == "string" and chunkname:find("^Luraph") ~= nil then
        return "luraph_vm"
    end
    if type(src) ~= "string" or #src == 0 then
        return nil
    end
    local head512 = src:sub(1, 512)
    if head512:find("This file was protected using Luraph Obfuscator v15", 1, true) ~= nil
        or (
            (head512:find("This file was protected using Luraph", 1, true) ~= nil or head512:find("^%s*return%s+setmetatable%s*%({") ~= nil)
            and #src > 65536
            and src:sub(1, 131072):find(",[%a_][%w_]*=getfenv%(%),") ~= nil
        )
    then
        return "luraph_v15"
    end
    if head512:find("This file was protected using Luraph", 1, true) ~= nil then
        return "luraph_outer"
    end
    local scanWindow = #src > 16384 and src:sub(1, 16384) or src
    if head512:find("Luarmor V4 bootstrapper", 1, true) ~= nil
        or scanWindow:find("superflow_bytecode", 1, true) ~= nil
        or head512:find("^%s*return%s+setmetatable%s*%({") ~= nil
        or head512:find("_RbxPlusS();local _RbxPlusR=setmetatable({", 1, true) ~= nil
        or head512:find("_AKS();local _AKR=setmetatable({", 1, true) ~= nil
    then
        return "superflow_vm"
    end
    if scanWindow:find("DecompressBuffer", 1, true) ~= nil then
        return "decompress_stage"
    end
    if scanWindow:find("_bsdata0", 1, true) ~= nil
        or scanWindow:find("luarmor.net", 1, true) ~= nil
        or scanWindow:find("absent.wtf/AKADMIN", 1, true) ~= nil
        or scanWindow:find("ib2.dev/absent", 1, true) ~= nil
        or scanWindow:find("AKPlusBuild:", 1, true) ~= nil
    then
        return "multistage_loader"
    end
    return nil
end
omniInternalClosures[classifyProtectedChunk] = true

vault.patchSuperflowYieldLoops = function(src)
    if type(src) ~= "string" or #src < 4096 then
        return src
    end
    local head = src:sub(1, 512)
    if head:find("_RbxUIY", 1, true) ~= nil and head:find("_akc", 1, true) ~= nil then
        -- Inject cooperative _RbxUIY(64) yield checks into randomized Superflow VM PC loops (`while true do X[14468608]=K;`)
        -- that older _RbxUI Stage 1 regexes (`F[7295896]=W`) miss, preventing main-thread freezes during 13MB+ cold boots.
        src = src:gsub(
            "while true do ([%a_][%w_]*)%[(%d+)%]=([%a_][%w_]*);",
            "while true do _akc+=1;if _akc>=64 then _akc=0;_RbxUIY(64)end;%1[%2]=%3;"
        )
    end
    return src
end
omniInternalClosures[vault.patchSuperflowYieldLoops] = true

local function armProtectedVmHooks(activeLabel, restoreGlobalAfterGate)
    return armProtectedVmHooksImpl(activeLabel, restoreGlobalAfterGate)
end
omniInternalClosures[armProtectedVmHooks] = true

-- Wrap Drawing.new to track ESP / overlay creation and property updates
local drawingIdCounter = 0
local function wrapDrawingObject(rawObj, shapeType, caller)
    if not rawObj then return rawObj end
    drawingIdCounter = drawingIdCounter + 1
    local label = "Drawing." .. tostring(shapeType)
    local proxy = newproxy(true)
    local mt = getmetatable(proxy)
    mt.__metatable = "The metatable is locked"
    mt.__index = function(_, k)
        if k == "Remove" or k == "Destroy" then
            return newcclosureFn(function()
                if isRecording and not inHook then
                    inHook = true
                    recordTimelineEvent({
                        op = "NAMECALL",
                        className = label,
                        target = label,
                        key = tostring(k),
                        argsPreview = "",
                        valuePreview = "nil",
                        caller = caller,
                    })
                    inHook = false
                end
                return rawObj:Remove()
            end)
        end
        return rawObj[k]
    end
    mt.__newindex = function(_, k, v)
        if isRecording and not inHook then
            inHook = true
            recordCoalesced("NEWINDEX", label, label, tostring(k), safeValuePreview(v, 48), safeValuePreview(v, 48), caller)
            inHook = false
        end
        rawObj[k] = v
    end
    return proxy
end

-- Lineage-propagating task.spawn / task.defer / task.delay wrappers
local function wrapLineageSpawner(origSpawnFn)
    return newcclosureFn(function(fnOrThread, ...)
        local parentCo = coroutine.running()
        if parentCo and targetLineageThreads[parentCo] then
            if type(fnOrThread) == "thread" then
                targetLineageThreads[fnOrThread] = true
                threadCallerLabel[fnOrThread] = threadCallerLabel[parentCo] or "TargetScript"
                return origSpawnFn(fnOrThread, ...)
            elseif type(fnOrThread) == "function" then
                local childCo = coroutine.create(fnOrThread)
                targetLineageThreads[childCo] = true
                threadCallerLabel[childCo] = threadCallerLabel[parentCo] or "TargetScript"
                return origSpawnFn(childCo, ...)
            end
        end
        return origSpawnFn(fnOrThread, ...)
    end)
end

local omniTracePublicApi
local restoreStandaloneLoadstringTrap

local function installEnvHooks()
    if vault.envHooksInstalled then
        -- Re-assert capability-membrane globals in case an external loader shim (e.g. putBack) restored raw globals between sessions
        installSandboxGenvHooks()
        return
    end
    if origDrawingTable and origDrawingNew then
        pcall(function()
            getgenv().Drawing = setmetatable({
                Fonts = origDrawingTable.Fonts,
                new = newcclosureFn(function(shapeType)
                    local rawObj = origDrawingNew(shapeType)
                    if not isRecording or inHook then
                        return rawObj
                    end
                    inHook = true
                    local allowed, caller = checkThreadAllowed()
                    if not allowed then
                        inHook = false
                        return rawObj
                    end
                    recordTimelineEvent({
                        op = "DRAWING_NEW",
                        className = "Drawing." .. tostring(shapeType),
                        target = "Drawing." .. tostring(shapeType),
                        key = "new",
                        argsPreview = tostring(shapeType),
                        valuePreview = "Drawing." .. tostring(shapeType),
                        caller = caller,
                    })
                    local wrapped = wrapDrawingObject(rawObj, shapeType, caller)
                    inHook = false
                    return wrapped
                end),
            }, { __index = origDrawingTable })
        end)
    end

    if origRequest then
        local wrappedRequest = newcclosureFn(function(reqTable)
            if not isRecording or inHook or type(reqTable) ~= "table" then
                return origRequest(reqTable)
            end
            inHook = true
            local allowed, caller = checkThreadAllowed()
            if not allowed then
                inHook = false
                return origRequest(reqTable)
            end

            local url = tostring(reqTable.Url or reqTable.url or "")
            local method = tostring(reqTable.Method or reqTable.method or "GET"):upper()
            local bodyStr = tostring(reqTable.Body or reqTable.body or "")
            httpCallCount = httpCallCount + 1

            if Config.BlockWebhooks and isWebhookUrl(url) then
                blockedWebhookCount = blockedWebhookCount + 1
                recordTimelineEvent({
                    op = "BLOCKED_WEBHOOK",
                    className = "HttpRequest",
                    target = "request",
                    key = method,
                    method = method,
                    url = url,
                    bodyPreview = bodyStr:sub(1, 2000),
                    argsPreview = method .. " " .. url,
                    valuePreview = "Blocked Webhook Payload (" .. tostring(#bodyStr) .. " bytes)",
                    caller = caller,
                })
                inHook = false
                return {
                    Success = true,
                    StatusCode = 204,
                    StatusMessage = "No Content",
                    Headers = {},
                    Body = "",
                }
            end

            recordTimelineEvent({
                op = "HTTP_REQUEST",
                className = "HttpRequest",
                target = "request",
                key = method,
                method = method,
                url = url,
                bodyPreview = bodyStr:sub(1, 2000),
                argsPreview = method .. " " .. url,
                caller = caller,
            })
            inHook = false
            return origRequest(reqTable)
        end)
        pcall(function()
            getgenv().request = wrappedRequest
            getgenv().http_request = wrappedRequest
        end)
    end

    if origMouseMoveRel then
        pcall(function()
            getgenv().mousemoverel = newcclosureFn(function(dx, dy)
                if isRecording and not inHook then
                    inHook = true
                    local allowed, caller = checkThreadAllowed()
                    if allowed then
                        local argStr = string.format("dx=%s, dy=%s", tostring(dx), tostring(dy))
                        recordCoalesced("EXEC_API", "Input", "Input", "mousemoverel", argStr, argStr, caller)
                    end
                    inHook = false
                end
                return origMouseMoveRel(dx, dy)
            end)
        end)
    end

    installSandboxGenvHooks()
    vault.envHooksInstalled = true
end

local function uninstallEnvHooks(forceTeardown, virginMode)
    if not vault.envHooksInstalled then
        if virginMode then
            uninstallSandboxGenvHooks(true)
        end
        return
    end
    -- In Adonis games where hookmetamethod is intentionally skipped, keep the pass-through
    -- capability membrane active while idle if proxies exist. When metamethod hooks are active,
    -- C++ metamethod pass-through unwraps any surviving proxies while getgenv() returns to raw.
    if not forceTeardown and not vault.metamethodsInstalled and next(sandboxProxyToReal) ~= nil then
        return
    end
    uninstallSandboxGenvHooks(virginMode)
    if origDrawingTable then
        pcall(function() getgenv().Drawing = origDrawingTable end)
    end
    if origRequest then
        pcall(function()
            getgenv().request = origRequest
            getgenv().http_request = origRequest
        end)
    end
    if origMouseMoveRel then
        pcall(function() getgenv().mousemoverel = origMouseMoveRel end)
    end
    local gEnv = getgenv and getgenv() or _G
    if not rawget(gEnv, "_OmniWaitTrampolineInstalled") then
        pcall(function() gEnv.task = nil end)
    end
    vault.envHooksInstalled = false
end

local function installAllHooks()
    installMetamethodHooks()
    installEnvHooks()
end

local function uninstallAllHooks(forceTeardown, virginMode)
    uninstallMetamethodHooks(virginMode == true)
    uninstallEnvHooks(forceTeardown, virginMode)
end

-- ============================================================================
-- 7. Off-Hot-Path Forensic Report Compiler & File Exporter
-- ============================================================================

local function detectCapabilities(resolvedTimeline, resolvedLoops)
    local caps = {}
    local seen = {}
    local function addCap(c)
        if not seen[c] then
            seen[c] = true
            table.insert(caps, c)
        end
    end

    local hasW2V = false
    local hasDrawing = false
    local hasHighlight = false
    local hasMouseMove = false
    local hasCamWrite = false
    local hasRaycast = false
    local hasSpatialCast = false
    local hasPhysicsMover = false
    local hasRenderStepBind = false
    local hasAnimLoad = false

    local all = {}
    for i = 1, #resolvedTimeline do all[#all + 1] = resolvedTimeline[i] end
    for i = 1, #resolvedLoops do all[#all + 1] = resolvedLoops[i] end

    for i = 1, #all do
        local ev = all[i]
        local op = ev.op or ""
        local key = ev.key or ""
        local target = ev.target or ""
        local cls = ev.className or ""

        if key == "WorldToViewportPoint" or key == "WorldToScreenPoint" then hasW2V = true end
        if op == "DRAWING_NEW" or target:find("^Drawing%.") then hasDrawing = true end
        if cls == "Highlight" or (op == "INSTANCE_NEW" and (target == "Highlight" or (ev.argsPreview or ""):find("Highlight", 1, true))) then
            hasHighlight = true
        end
        if key == "mousemoverel" or key == "mousemoveabs" then hasMouseMove = true end
        if op == "NEWINDEX" and target:find("Camera") and (key == "CFrame" or key == "FieldOfView") then hasCamWrite = true end
        if key == "Raycast" or key == "FindPartOnRay" or key == "FindPartOnRayWithIgnoreList" then hasRaycast = true end
        if key == "Blockcast" or key == "Spherecast" or key == "Shapecast" then hasSpatialCast = true end
        if cls == "LinearVelocity" or cls == "AlignOrientation" or cls == "VectorForce" or cls == "BodyVelocity" or cls == "BodyGyro" then
            hasPhysicsMover = true
        end
        if key == "BindToRenderStep" then hasRenderStepBind = true end
        if key == "LoadAnimation" then hasAnimLoad = true end

        if op == "BLOCKED_WEBHOOK" then
            addCap("Discord/Webhook Exfiltration (Intercepted & Blocked)")
        elseif op == "HTTP_REQUEST" then
            addCap("External HTTP / API Communication")
        end
        if op == "BLOCKED_KICK" then
            addCap("Self-Kick / Anti-Tamper Disconnect Attempt (Blocked)")
        elseif op == "KICK_DETECTED" then
            addCap("Session Terminated by Kick / Disconnect (Auto-Saved)")
        end
        if op == "REMOTE_CALL" then
            addCap("RemoteEvent / RemoteFunction Network Invocation")
        end
        if op == "NEWINDEX" and (key == "WalkSpeed" or key == "JumpPower" or key == "JumpHeight" or key == "HipHeight" or key == "Gravity" or key == "AutoRotate") then
            addCap("Character / Physics Modification (" .. key .. ")")
        end
    end

    if hasPhysicsMover then
        addCap("Custom Physics Constraint Movement Controller (LinearVelocity / AlignOrientation)")
    end
    if hasSpatialCast or (hasRaycast and hasPhysicsMover) then
        addCap("3D Spatial Collision Sweeps (Raycast / Blockcast)")
    end
    if hasAnimLoad then
        addCap("Custom Character Animation Track Playback")
    end
    if (hasW2V and hasDrawing) or hasHighlight then
        addCap("2D/3D ESP Visual Overlay")
    end
    if hasMouseMove or (hasCamWrite and not hasPhysicsMover) then
        addCap("Aimbot / Smooth Camera Assist")
    elseif hasCamWrite or hasRenderStepBind then
        addCap("Custom RenderStep Camera / FOV Controller")
    end
    if hasRaycast and (hasW2V or hasMouseMove) then
        addCap("Raycast Line-of-Sight Wallcheck")
    end

    return caps
end

local function compileAndExportTrace()
    local duration = math.max(0.001, (recordStopClock > recordStartClock and recordStopClock or os.clock()) - recordStartClock)

    -- 1. Resolve lazy instance paths off the hot path
    local resolvedTimeline = {}
    for i = 1, #timelineEvents do
        local ev = timelineEvents[i]
        local targetStr = ev.target or ev.className or "Instance"
        if ev.targetInst then
            targetStr = safeInstancePath(ev.targetInst)
            if ev.targetSuffix then
                targetStr = targetStr .. tostring(ev.targetSuffix)
            end
        end
        resolvedTimeline[i] = {
            seq = ev.seq,
            clock = math.floor((ev.clock or 0) * 1000) / 1000,
            op = ev.op,
            className = ev.className,
            target = targetStr,
            key = ev.key,
            method = ev.method,
            url = ev.url and redactSensitiveText(ev.url) or nil,
            bodyPreview = ev.bodyPreview and redactSensitiveText(ev.bodyPreview) or nil,
            argsPreview = ev.argsPreview and redactSensitiveText(ev.argsPreview) or nil,
            valuePreview = ev.valuePreview and redactSensitiveText(ev.valuePreview) or nil,
            caller = ev.caller,
            firstTouch = ev.firstTouch,
        }
    end

    local resolvedLoops = {}
    for i = 1, #coalescedList do
        local lp = coalescedList[i]
        local targetStr = lp.target or lp.className or "Instance"
        if lp.targetInst then
            targetStr = safeInstancePath(lp.targetInst)
        end
        local rawSpan = math.max(0, (lp.lastClock or 0) - (lp.firstClock or 0))
        local span = math.max(duration, rawSpan, 0.1)
        local hz = math.floor((lp.count / span) * 10) / 10
        local activeHz = math.floor((lp.count / math.max(rawSpan, 0.05)) * 10) / 10
        local kind = ((lp.count or 0) < 3) and "single"
            or ((rawSpan < 0.25 and (rawSpan / duration) < 0.25) and "burst" or "loop")
        resolvedLoops[i] = {
            kind = kind,
            op = lp.op,
            className = lp.className,
            target = targetStr,
            key = lp.key,
            count = lp.count,
            hz = hz,
            activeHz = activeHz,
            activeSpanSec = math.floor(rawSpan * 1000) / 1000,
            firstClock = math.floor((lp.firstClock or 0) * 1000) / 1000,
            lastClock = math.floor((lp.lastClock or 0) * 1000) / 1000,
            sampleArgs = redactSensitiveText(lp.sampleArgs or ""),
            sampleResult = redactSensitiveText(lp.sampleResult or ""),
            caller = lp.caller,
        }
    end

    table.sort(resolvedLoops, function(a, b)
        return (a.count or 0) > (b.count or 0)
    end)

    local servicesList = {}
    for s, _ in pairs(servicesUsedSet) do
        table.insert(servicesList, s)
    end
    table.sort(servicesList)

    local detectedCaps = detectCapabilities(resolvedTimeline, resolvedLoops)

    local kickInfo = vault.lastKickInfo
    local report = {
        metadata = {
            version = "1.0.0",
            label = recordLabel,
            placeId = bootRawGame.PlaceId,
            gameId = bootRawGame.GameId,
            jobId = bootRawGame.JobId,
            account = (getLocalPlayer() and getLocalPlayer().Name) or "Unknown",
            mode = isolateLineageMode and "RecordAndExecute (Lineage Isolated)" or "Global Executor Capture",
            durationSec = math.floor(duration * 1000) / 1000,
            exportedAt = os.date("!%Y-%m-%dT%H:%M:%SZ"),
            autoSavedOnKick = (kickInfo ~= nil),
            kickReason = kickInfo and kickInfo.reason or nil,
            kickMessage = kickInfo and kickInfo.message or nil,
            kickErrorCode = kickInfo and kickInfo.errorCode or nil,
            kickCaller = kickInfo and kickInfo.caller or nil,
            kickBlocked = kickInfo and kickInfo.blocked or nil,
        },
        detectedCapabilities = detectedCaps,
        summary = {
            totalRawHits = totalRawHits,
            timelineEventCount = #resolvedTimeline,
            coalescedLoopCount = #resolvedLoops,
            remoteCallCount = remoteCallCount,
            httpCallCount = httpCallCount,
            blockedWebhookCount = blockedWebhookCount,
            blockedKickCount = blockedKickCount,
            servicesUsed = servicesList,
        },
        timeline = resolvedTimeline,
        coalescedLoops = resolvedLoops,
    }

    lastExportedReport = report
    if type(vault.writeReportFiles) == "function" then
        vault.writeReportFiles(report)
    end
    return report
end

vault.writeReportFiles = function(report)
    local rawWritefile = vault.origWritefile or writefile
    if type(rawWritefile) ~= "function" or type(report) ~= "table" then
        return
    end
    local meta = report.metadata or {}
    local sum = report.summary or {}
    local detectedCaps = report.detectedCapabilities or {}
    local resolvedTimeline = report.timeline or {}
    local resolvedLoops = report.coalescedLoops or {}
    local duration = tonumber(meta.durationSec) or 0
    local isKickExport = (meta.autoSavedOnKick == true)

    pcall(function()
        local jsonStr = HttpService:JSONEncode(report)
        rawWritefile("OmniTrace_Latest.json", jsonStr)
        if isKickExport then
            rawWritefile("OmniTrace_LastKick.json", jsonStr)
        end
    end)

    pcall(function()
        local md = {
            "# OmniTrace Behavioral Report — `" .. tostring(meta.label or recordLabel) .. "`",
            "",
            string.format("- **PlaceId**: `%s` | **Duration**: `%.2fs` | **Mode**: `%s`", tostring(meta.placeId or bootRawGame.PlaceId), duration, tostring(meta.mode or "")),
            string.format("- **Total Engine Boundary Crossings**: `%d` (`%d` timeline events, `%d` coalesced loop signatures)", sum.totalRawHits or 0, #resolvedTimeline, #resolvedLoops),
            string.format("- **Remotes Fired**: `%d` | **HTTP Requests**: `%d` | **Blocked Webhooks**: `%d` | **Blocked Kicks**: `%d`", sum.remoteCallCount or 0, sum.httpCallCount or 0, sum.blockedWebhookCount or 0, sum.blockedKickCount or 0),
        }
        if isKickExport then
            table.insert(md, string.format(
                "- **Auto-Saved on Kick**: `%s` | **Code**: `%s` | **Caller**: `%s` | **Message**: `%s`",
                tostring(meta.kickReason or "Kick"),
                tostring(meta.kickErrorCode or "N/A"),
                tostring(meta.kickCaller or "Engine"),
                tostring(meta.kickMessage or "")
            ))
        end
        table.insert(md, "")
        table.insert(md, "## 1. Detected Capabilities")
        if #detectedCaps > 0 then
            for _, c in ipairs(detectedCaps) do
                table.insert(md, "- **" .. c .. "**")
            end
        else
            table.insert(md, "- *General script execution*")
        end

        table.insert(md, "")
        table.insert(md, "## 2. Steady High-Frequency Loops (RenderStepped / Heartbeat)")
        local steadyCount = 0
        local bursts = {}
        for i = 1, #resolvedLoops do
            local lp = resolvedLoops[i]
            if lp.kind == "loop" then
                steadyCount = steadyCount + 1
                table.insert(md, string.format(
                    "- **`%.1f Hz`** (`x%d` over `%.2fs`) `[%s]` `%s.%s(%s)` -> `%s`",
                    lp.hz or 0, lp.count or 0, lp.activeSpanSec or 0, tostring(lp.op), tostring(lp.target), tostring(lp.key), tostring(lp.sampleArgs or ""), tostring(lp.sampleResult or "")
                ))
            elseif lp.kind == "burst" then
                table.insert(bursts, lp)
            end
        end
        if steadyCount == 0 then
            table.insert(md, "- *No steady multi-frame loops recorded*")
        end

        if #bursts > 0 then
            table.insert(md, "")
            table.insert(md, "## 2B. Synchronous Initialization Bursts (<0.25s span)")
            for i = 1, math.min(60, #bursts) do
                local lp = bursts[i]
                table.insert(md, string.format(
                    "- **`x%d` in `%.3fs`** `[%s]` `%s.%s(%s)` -> `%s`",
                    lp.count or 0, lp.activeSpanSec or 0, tostring(lp.op), tostring(lp.target), tostring(lp.key), tostring(lp.sampleArgs or ""), tostring(lp.sampleResult or "")
                ))
            end
        end

        table.insert(md, "")
        table.insert(md, "## 3. Complete Chronological Timeline (Zero Deduplication)")
        for i = 1, #resolvedTimeline do
            local ev = resolvedTimeline[i]
            local bodySuffix = (ev.bodyPreview and ev.bodyPreview ~= "") and (" | Body: `" .. tostring(ev.bodyPreview) .. "`") or ""
            table.insert(md, string.format(
                "- `@%.3fs` `[%s]` `%s.%s` (%s) -> `%s`%s",
                ev.clock or 0, tostring(ev.op), tostring(ev.target), tostring(ev.key), tostring(ev.argsPreview or ""), tostring(ev.valuePreview or ""), bodySuffix
            ))
        end

        local mdOut = table.concat(md, "\n") .. "\n"
        rawWritefile("OmniTrace_Report.md", mdOut)
        if isKickExport then
            rawWritefile("OmniTrace_LastKick_Report.md", mdOut)
        end
    end)
end
omniInternalClosures[vault.writeReportFiles] = true

-- ============================================================================
-- 8. Public Control API (Start, Stop, RecordAndExecute, Clear)
-- ============================================================================

local refreshHudFn = function() end

local function resetTraceBuffers(label, lineageIsolated)
    vault.lastKickInfo = nil
    table.clear(timelineEvents)
    table.clear(coalescedMap)
    table.clear(coalescedList)
    table.clear(coalescedInstIds)
    nextCoalescedInstId = 0
    table.clear(writeCountByKey)
    table.clear(servicesUsedSet)
    table.clear(ignoredClosures)
    table.clear(allowedClosures)
    table.clear(ignoredThreads)
    table.clear(knownAllowedThreads)
    table.clear(targetLineageThreads)
    table.clear(threadCallerLabel)
    remoteCallCount = 0
    httpCallCount = 0
    blockedWebhookCount = 0
    blockedKickCount = 0
    totalRawHits = 0
    recordLabel = label or "Live Session Capture"
    isolateLineageMode = (lineageIsolated == true)
    if isolateLineageMode then
        Config.DeduplicateTimeline = false
        Config.MaxTimelineEvents = math.huge
        Config.MaxChronologicalWritesPerKey = math.huge
    else
        Config.DeduplicateTimeline = true
        Config.MaxTimelineEvents = 250000
        Config.MaxChronologicalWritesPerKey = 120
    end
    recordStartClock = os.clock()
    recordStopClock = 0
end

local function clearBootWatcherConns()
    for _, c in ipairs(bootWatcherConns) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(bootWatcherConns)
end

local function startRecording(options)
    local opts = options or {}
    bootSessionToken = bootSessionToken + 1
    if not opts.fromAutoBoot then
        bootAutoTraceActive = false
        clearBootWatcherConns()
    end
    resetTraceBuffers(opts.label or "Live Session Capture", opts.isolateLineage == true)
    local g = getgenv and getgenv() or _G
    if rawget(g, "_OmniSecurityGateEnabled") ~= nil and not vault.hadSavedSecurityGate then
        vault.savedSecurityGate = g._OmniSecurityGateEnabled
        vault.hadSavedSecurityGate = true
        g._OmniSecurityGateEnabled = false
    end
    isRecording = true
    armProtectedVmHooks(recordLabel, true)
    installAllHooks()
    installStandaloneOneShotLuraphTrap(g)
    refreshHudFn()
end

local function stopRecording()
    bootSessionToken = bootSessionToken + 1
    clearBootWatcherConns()
    if bootAutoTraceActive then
        bootAutoTraceActive = false
        if savedPreBootBlockKicks ~= nil then
            Config.BlockKicks = savedPreBootBlockKicks
            savedPreBootBlockKicks = nil
        end
    end
    pcall(function()
        vault.onLuraphIntegrityDone = nil
        vault.onLuraphChunkCompiled = nil
        vault.compileLuraphVM = nil
        vault.transformProtectedSource = nil
        if type(restoreStandaloneLoadstringTrap) == "function" then
            restoreStandaloneLoadstringTrap()
        end
        local g = getgenv and getgenv() or _G
        if vault.hadSavedSecurityGate then
            g._OmniSecurityGateEnabled = vault.savedSecurityGate
            vault.hadSavedSecurityGate = false
            vault.savedSecurityGate = nil
        end
        if omniTracePublicApi then
            g.OmniTrace = omniTracePublicApi
        end
    end)
    if not isRecording then
        uninstallAllHooks()
        return lastExportedReport
    end
    isRecording = false
    uninstallAllHooks()
    recordStopClock = os.clock()
    local rep = compileAndExportTrace()
    refreshHudFn()
    return rep
end

vault.readCurrentKickPromptInfo = function(seedMsg)
    local prevInHook = inHook
    inHook = true
    local msg = (type(seedMsg) == "string" and seedMsg ~= "") and seedMsg or ""
    local errCode = nil
    pcall(function()
        local gs = bootRawGame:GetService("GuiService")
        if gs then
            if msg == "" then
                local okM, gm = pcall(function() return gs:GetErrorMessage() end)
                if okM and type(gm) == "string" and gm ~= "" then
                    msg = gm
                end
            end
            local okC, gc = pcall(function() return gs:GetErrorCode() end)
            if okC and gc ~= nil and gc ~= Enum.ConnectionError.OK then
                errCode = tostring(gc)
            end
        end
    end)
    if msg == "" then
        pcall(function()
            local pg = CoreGui:FindFirstChild("RobloxPromptGui")
            local ov = pg and pg:FindFirstChild("promptOverlay")
            local ep = ov and ov:FindFirstChild("ErrorPrompt")
            local lbl = ep and ep:FindFirstChild("ErrorMessage", true)
            if lbl and lbl:IsA("TextLabel") and lbl.Text ~= "" then
                msg = lbl.Text
            end
        end)
    end
    inHook = prevInHook
    return redactSensitiveText(msg), errCode
end
omniInternalClosures[vault.readCurrentKickPromptInfo] = true

vault.triggerKickAutoSave = function(reason, rawMsg, callerSrc, wasBlocked)
    local shouldSave = (Config.AutoSaveOnKick == true) or (bootAutoTraceActive and Config.AutoBootStopOnKick == true)
    if not shouldSave or vault.kickAutoSaveInFlight then
        return
    end

    -- Late kick-message enrichment: if frame-0 disconnect already flushed to disk before Roblox
    -- populated ErrorMessage text or errorCode, patch the saved report and re-flush as soon as it arrives.
    if not isRecording then
        local existingKick = vault.lastKickInfo
        if existingKick and not existingKick.hadExplicitMessage and lastExportedReport then
            local cleanMsg, errCode = vault.readCurrentKickPromptInfo(rawMsg)
            if (cleanMsg ~= "" and cleanMsg ~= existingKick.message) or (errCode and not existingKick.errorCode) then
                if cleanMsg ~= "" then
                    existingKick.message = cleanMsg
                    existingKick.hadExplicitMessage = true
                end
                if errCode and not existingKick.errorCode then
                    existingKick.errorCode = errCode
                end
                if lastExportedReport.metadata then
                    if cleanMsg ~= "" then
                        lastExportedReport.metadata.kickMessage = cleanMsg
                    end
                    if errCode then
                        lastExportedReport.metadata.kickErrorCode = errCode
                    end
                end
                local tl = lastExportedReport.timeline
                if type(tl) == "table" and #tl > 0 and tl[#tl].op == "KICK_DETECTED" then
                    if cleanMsg ~= "" then
                        tl[#tl].valuePreview = cleanMsg
                    end
                    if errCode and (tl[#tl].argsPreview == nil or tl[#tl].argsPreview == "") then
                        tl[#tl].argsPreview = errCode
                    end
                end
                if type(vault.writeReportFiles) == "function" then
                    vault.writeReportFiles(lastExportedReport)
                end
            end
        end
        return
    end

    vault.kickAutoSaveInFlight = true
    pcall(function()
        local cleanMsg, errCode = vault.readCurrentKickPromptInfo(rawMsg)
        local hadExplicit = (cleanMsg ~= "")
        if cleanMsg == "" then
            cleanMsg = "Disconnected / Kicked"
        end
        vault.lastKickInfo = {
            reason = tostring(reason or "Kick"),
            message = cleanMsg,
            hadExplicitMessage = hadExplicit,
            errorCode = errCode,
            caller = tostring(callerSrc or "Engine / Server Disconnect"),
            blocked = (wasBlocked == true),
            clock = math.floor((os.clock() - recordStartClock) * 1000) / 1000,
        }

        if wasBlocked then
            -- Blocked self-kick: flush an immediate synchronous checkpoint without halting recording
            compileAndExportTrace()
            return
        end

        -- Real kick / disconnect: append KICK_DETECTED unconditionally and flush synchronously NOW
        table.insert(timelineEvents, {
            seq = #timelineEvents + 1,
            clock = os.clock() - recordStartClock,
            op = "KICK_DETECTED",
            className = "Disconnect",
            target = "Players.LocalPlayer",
            key = tostring(reason or "Kick"),
            argsPreview = errCode or "",
            valuePreview = cleanMsg,
            caller = vault.lastKickInfo.caller,
            firstTouch = true,
        })

        local rep = stopRecording()
        local cnt = (rep and rep.summary and rep.summary.timelineEventCount) or 0
        print(string.format("[OmniTrace]: Auto-saved trace on kick (%d timeline events, reason=%s, msg=%s)", cnt, tostring(reason), cleanMsg))
    end)
    vault.kickAutoSaveInFlight = false
end
omniInternalClosures[vault.triggerKickAutoSave] = true

-- ============================================================================
-- 8A. Hookless Capability-Membrane Sandbox for RecordAndExecute (Adonis-Safe)
-- ============================================================================
local wrapSandboxValue

local function wrapCallbackWithScopedLineage(cb, activeCaller, shouldWrapArgs)
    if type(cb) ~= "function" then
        return cb
    end
    local wrappedCb = function(...)
        local cbCo = coroutine.running()
        local prevIgnored, prevTarget, prevLabel
        if isolateLineageMode and cbCo then
            prevIgnored = ignoredThreads[cbCo]
            prevTarget = targetLineageThreads[cbCo]
            prevLabel = threadCallerLabel[cbCo]
            ignoredThreads[cbCo] = nil
            targetLineageThreads[cbCo] = true
            threadCallerLabel[cbCo] = activeCaller
        end
        local packedRet
        local n = select("#", ...)
        if not shouldWrapArgs or n == 0 then
            packedRet = table.pack(cb(...))
        else
            local wrappedArgs = table.create(n)
            for i = 1, n do
                wrappedArgs[i] = wrapSandboxValue(select(i, ...), activeCaller)
            end
            packedRet = table.pack(cb(table.unpack(wrappedArgs, 1, n)))
        end
        if isolateLineageMode and cbCo and coroutine.running() == cbCo then
            ignoredThreads[cbCo] = prevIgnored
            targetLineageThreads[cbCo] = prevTarget
            threadCallerLabel[cbCo] = prevLabel
        end
        if packedRet.n == 0 then
            return
        end
        for i = 1, packedRet.n do
            packedRet[i] = unwrapSandboxVal(packedRet[i])
        end
        return table.unpack(packedRet, 1, packedRet.n)
    end
    omniInternalClosures[wrappedCb] = true
    return wrappedCb
end
omniInternalClosures[wrapCallbackWithScopedLineage] = true

local function wrapSandboxSignal(realSig, ownerInst, sigName, callerLabel)
    realSig = sandboxProxyToReal[realSig] or realSig
    ownerInst = sandboxProxyToReal[ownerInst] or ownerInst
    local existing = sandboxRealToProxy[realSig]
    if existing then return existing end
    local proxy = newproxy(true)
    sandboxProxyToReal[proxy] = realSig
    sandboxRealToProxy[realSig] = proxy
    local sigMethods = {}
    omniInternalTables[sigMethods] = true
    local mt = getmetatable(proxy)
    mt.__metatable = "The metatable is locked"
    local sigIndex = function(_, k)
        if sigMethods[k] then
            return sigMethods[k]
        end
        if k == "Connect" or k == "connect" or k == "Once" or k == "once" then
            local m = registerCClosure(k, function(...)
                if select("#", ...) < 2 then
                    return realSig[k](unwrapSandboxArgs(...))
                end
                local selfArg, cb = ...
                if unwrapSandboxVal(selfArg) ~= realSig or type(cb) ~= "function" then
                    return realSig[k](unwrapSandboxArgs(...))
                end
                local allowed, curCaller = false, callerLabel
                if isRecording and not inHook then
                    inHook = true
                    allowed, curCaller = checkThreadAllowed()
                    inHook = false
                end
                local activeCaller = curCaller or callerLabel
                if isolateLineageMode and allowed then
                    local co = coroutine.running()
                    if co then
                        targetLineageThreads[co] = true
                        threadCallerLabel[co] = activeCaller
                    end
                end
                if isRecording and allowed and not inHook then
                    inHook = true
                    local cls = safeClassName(ownerInst)
                    recordTimelineEvent({
                        op = "NAMECALL",
                        className = cls,
                        targetInst = ownerInst,
                        targetSuffix = "." .. tostring(sigName),
                        target = cls .. "." .. tostring(sigName),
                        key = k,
                        argsPreview = safeValuePreview(cb, 48),
                        valuePreview = "RBXScriptConnection",
                        caller = activeCaller,
                    })
                    inHook = false
                end
                local wrappedCb = allowed and wrapCallbackWithScopedLineage(cb, activeCaller, true) or function(...)
                    local n = select("#", ...)
                    if n == 0 then
                        return cb()
                    end
                    local wrappedArgs = table.create(n)
                    for i = 1, n do
                        wrappedArgs[i] = wrapSandboxValue(select(i, ...), activeCaller)
                    end
                    return cb(table.unpack(wrappedArgs, 1, n))
                end
                omniInternalClosures[wrappedCb] = true
                local realConn = realSig[k](realSig, wrappedCb)
                if origTypeofFn(realConn) == "RBXScriptConnection" then
                    local connProxy = newproxy(true)
                    sandboxProxyToReal[connProxy] = realConn
                    sandboxRealToProxy[realConn] = connProxy
                    local cmt = getmetatable(connProxy)
                    cmt.__metatable = "The metatable is locked"
                    local disconnectFn = registerCClosure("Disconnect", function()
                        if isRecording and not inHook then
                            inHook = true
                            local cls = safeClassName(ownerInst)
                            recordTimelineEvent({
                                op = "NAMECALL",
                                className = "RBXScriptConnection",
                                targetInst = ownerInst,
                                targetSuffix = "." .. tostring(sigName) .. ".Connection",
                                target = cls .. "." .. tostring(sigName) .. ".Connection",
                                key = "Disconnect",
                                argsPreview = "",
                                valuePreview = "nil",
                                caller = activeCaller,
                            })
                            inHook = false
                        end
                        return realConn:Disconnect()
                    end)
                    local cmtIndex = function(_, ck)
                        if ck == "Disconnect" or ck == "disconnect" then
                            return disconnectFn
                        end
                        return realConn[ck]
                    end
                    local cmtTostring = function()
                        return tostring(sandboxProxyToReal[realConn] or realConn)
                    end
                    omniInternalClosures[cmtIndex] = true
                    omniInternalClosures[cmtTostring] = true
                    cmt.__index = cmtIndex
                    cmt.__tostring = cmtTostring
                    return connProxy
                end
                return realConn
            end)
            sigMethods[k] = m
            return m
        elseif k == "Wait" or k == "wait" then
            local m = registerCClosure(k, function(...)
                if select("#", ...) < 1 or unwrapSandboxVal((...)) ~= realSig then
                    return realSig[k](unwrapSandboxArgs(...))
                end
                local packed = table.pack(realSig:Wait())
                for i = 1, packed.n do
                    packed[i] = wrapSandboxValue(packed[i], callerLabel)
                end
                return table.unpack(packed, 1, packed.n)
            end)
            sigMethods[k] = m
            return m
        end
        return realSig[k]
    end
    local sigTostring = function()
        return tostring(sandboxProxyToReal[realSig] or realSig)
    end
    omniInternalClosures[sigIndex] = true
    omniInternalClosures[sigTostring] = true
    mt.__index = sigIndex
    mt.__tostring = sigTostring
    return proxy
end
omniInternalClosures[wrapSandboxSignal] = true

wrapSandboxValue = function(v, callerLabel)
    if v == nil then return nil end
    if sandboxProxyToReal[v] ~= nil then return v end
    local t = origTypeofFn(v)
    if t == "Instance" then
        local existing = sandboxRealToProxy[v]
        if existing then return existing end
        local proxy = newproxy(true)
        sandboxProxyToReal[proxy] = v
        sandboxRealToProxy[v] = proxy
        local instMethods = {}
        omniInternalTables[instMethods] = true
        sandboxMethodCache[v] = instMethods
        local mt = getmetatable(proxy)
        mt.__metatable = "The metatable is locked"
        local instIndex = function(_, k)
            local rawTarget = sandboxProxyToReal[v] or v
            local cachedMethod = instMethods[k]
            if cachedMethod then
                return cachedMethod
            end
            local prevInHook = inHook
            inHook = true
            local okVal, rawVal = pcall(function() return rawTarget[k] end)
            inHook = prevInHook
            if not okVal then
                if k == "GetPivot" then
                    rawVal = function(selfInst)
                        local pv = selfInst:FindFirstChildWhichIsA("PVInstance", true)
                        return pv and pv:GetPivot() or CFrame.new()
                    end
                else
                    error(rawVal, 2)
                end
            end
            local valType = origTypeofFn(rawVal)
            local allowed, curCaller = false, callerLabel
            if isRecording and not inHook then
                inHook = true
                allowed, curCaller = checkThreadAllowed()
                inHook = false
            end
            local activeCaller = curCaller or callerLabel
            if valType == "function" then
                local m = registerCClosure(tostring(k), function(...)
                    local targetInst = sandboxProxyToReal[v] or v
                    if select("#", ...) == 0 or unwrapSandboxVal((...)) ~= targetInst then
                        local packedCross = table.pack(rawVal(unwrapSandboxArgs(...)))
                        for i = 1, packedCross.n do
                            packedCross[i] = wrapSandboxValue(packedCross[i], activeCaller)
                        end
                        return table.unpack(packedCross, 1, packedCross.n)
                    end
                    local method = tostring(k)
                    local cls = safeClassName(targetInst)
                    local mAllowed, mCaller = false, activeCaller
                    if isRecording and not inHook then
                        inHook = true
                        mAllowed, mCaller = checkThreadAllowed()
                        if mAllowed then
                            totalRawHits = totalRawHits + 1
                            if method == "GetService" or method == "getService" then
                                local svcName = tostring(select(2, ...) or "")
                                if svcName ~= "" then servicesUsedSet[svcName] = true end
                            end
                            local lp = getLocalPlayer()
                            if (method == "Kick" or method == "kick") and lp and targetInst == lp then
                                local kickArgs = safeArgsPreview(unwrapSandboxArgs(select(2, ...)))
                                local kickCaller = mCaller or activeCaller
                                if Config.BlockKicks then
                                    blockedKickCount = blockedKickCount + 1
                                    recordTimelineEvent({
                                        op = "BLOCKED_KICK",
                                        className = "Player",
                                        target = "Players.LocalPlayer",
                                        key = "Kick",
                                        argsPreview = kickArgs,
                                        valuePreview = "Blocked by OmniTrace Anti-Kick Shield",
                                        caller = kickCaller,
                                    })
                                    if type(vault.triggerKickAutoSave) == "function" then
                                        vault.triggerKickAutoSave("BlockedSelfKick", kickArgs, kickCaller, true)
                                    end
                                    inHook = false
                                    return
                                end
                                inHook = false
                                if type(vault.triggerKickAutoSave) == "function" then
                                    vault.triggerKickAutoSave("ClientSelfKick", kickArgs, kickCaller, false)
                                end
                                return rawVal(targetInst, unwrapSandboxArgs(select(2, ...)))
                            elseif (method == "Shutdown" or method == "shutdown") and targetInst == origRawGame then
                                local sdCaller = mCaller or activeCaller
                                if Config.BlockKicks then
                                    blockedKickCount = blockedKickCount + 1
                                    recordTimelineEvent({
                                        op = "BLOCKED_KICK",
                                        className = "DataModel",
                                        target = "game",
                                        key = method,
                                        argsPreview = "",
                                        valuePreview = "Blocked game:Shutdown() by OmniTrace Shield",
                                        caller = sdCaller,
                                    })
                                    if type(vault.triggerKickAutoSave) == "function" then
                                        vault.triggerKickAutoSave("BlockedShutdown", "game:Shutdown()", sdCaller, true)
                                    end
                                    inHook = false
                                    return
                                end
                                inHook = false
                                if type(vault.triggerKickAutoSave) == "function" then
                                    vault.triggerKickAutoSave("ClientShutdown", "game:Shutdown()", sdCaller, false)
                                end
                                return rawVal(targetInst, unwrapSandboxArgs(select(2, ...)))
                            end
                            if method == "HttpGet" or method == "HttpGetAsync" or method == "HttpPost" then
                                local url = select(2, ...)
                                httpCallCount = httpCallCount + 1
                                if Config.BlockWebhooks and isWebhookUrl(url) then
                                    blockedWebhookCount = blockedWebhookCount + 1
                                    recordTimelineEvent({
                                        op = "BLOCKED_WEBHOOK",
                                        className = "DataModel",
                                        target = "game",
                                        key = method,
                                        method = method,
                                        url = tostring(url),
                                        argsPreview = safeArgsPreview(unwrapSandboxArgs(select(2, ...))),
                                        valuePreview = "Blocked Webhook URL",
                                        caller = mCaller or activeCaller,
                                    })
                                    inHook = false
                                    return ""
                                end
                                recordTimelineEvent({
                                    op = "HTTP_REQUEST",
                                    className = "DataModel",
                                    target = "game",
                                    key = method,
                                    method = (method == "HttpPost") and "POST" or "GET",
                                    url = tostring(url),
                                    argsPreview = safeArgsPreview(unwrapSandboxArgs(select(2, ...))),
                                    caller = mCaller or activeCaller,
                                })
                            end
                            if method == "FireServer" or method == "InvokeServer" or method == "Fire" or method == "Invoke" then
                                remoteCallCount = remoteCallCount + 1
                                local argsStr = safeArgsPreview(unwrapSandboxArgs(select(2, ...)))
                                recordTimelineEvent({
                                    op = "REMOTE_CALL",
                                    className = cls,
                                    targetInst = targetInst,
                                    target = cls,
                                    key = method,
                                    argsPreview = argsStr,
                                    caller = mCaller or activeCaller,
                                })
                                recordCoalesced("REMOTE_CALL", targetInst, cls, method, argsStr, "", mCaller or activeCaller, true)
                            end
                        end
                        inHook = false
                    end
                    local packedRes
                    if mAllowed and method == "BindToRenderStep" and cls == "RunService" and type((select(4, ...))) == "function" then
                        local bName, bPri, bCb = select(2, ...)
                        packedRes = table.pack(rawVal(targetInst, unwrapSandboxVal(bName), unwrapSandboxVal(bPri), wrapCallbackWithScopedLineage(bCb, mCaller or activeCaller, false)))
                    elseif mAllowed and (method == "BindAction" or method == "BindActionAtPriority") and cls == "ContextActionService" and type((select(3, ...))) == "function" then
                        local aName, aCb = select(2, ...)
                        local wrappedActionCb = wrapCallbackWithScopedLineage(aCb, mCaller or activeCaller, true)
                        packedRes = table.pack(rawVal(targetInst, unwrapSandboxVal(aName), wrappedActionCb, unwrapSandboxArgs(select(4, ...))))
                    else
                        packedRes = table.pack(rawVal(targetInst, unwrapSandboxArgs(select(2, ...))))
                    end
                    local nRes = packedRes.n
                    local r1, r2 = packedRes[1], packedRes[2]
                    if isRecording and mAllowed and not inHook then
                        inHook = true
                        local argsStr = safeArgsPreview(unwrapSandboxArgs(select(2, ...)))
                        local resPreview = safeValuePreview(r1, 240)
                        if nRes >= 2 and r2 ~= nil then
                            resPreview = resPreview .. ", " .. safeValuePreview(r2, 48)
                        end
                        if READ_ONLY_NAMECALLS[method] then
                            recordCoalesced("NAMECALL", targetInst, cls, method, argsStr, resPreview, mCaller or activeCaller, false)
                        else
                            local writeSig = "NC|" .. cls .. "|" .. method
                            local maxWrites = Config.MaxChronologicalWritesPerKey
                            if method == "SetAttribute" then
                                local attrName = tostring((select(2, ...)) or "")
                                local attrVal = (select(3, ...))
                                writeSig = writeSig .. "|" .. attrName .. "|" .. (attrVal == nil and "nil" or "set")
                                maxWrites = Config.DeduplicateTimeline and 5 or math.huge
                            elseif method == "Create" or method == "Play" or method == "Cancel" then
                                -- Never drop UI Tween animations in manual or isolated traces
                                maxWrites = math.huge
                            elseif method == "AddTag" or method == "RemoveTag" or method == "Invoke" then
                                maxWrites = Config.DeduplicateTimeline and 12 or math.huge
                            end
                            local cnt = (writeCountByKey[writeSig] or 0) + 1
                            writeCountByKey[writeSig] = cnt
                            local loggedInTimeline = false
                            if not Config.DeduplicateTimeline or cnt <= maxWrites then
                                loggedInTimeline = true
                                recordTimelineEvent({
                                    op = "NAMECALL",
                                    className = cls,
                                    targetInst = targetInst,
                                    target = cls,
                                    key = method,
                                    argsPreview = argsStr,
                                    valuePreview = resPreview,
                                    caller = mCaller or activeCaller,
                                })
                            end
                            recordCoalesced("NAMECALL", targetInst, cls, method, argsStr, resPreview, mCaller or activeCaller, loggedInTimeline)
                        end
                        inHook = false
                    end
                    if nRes == 0 then
                        return
                    elseif nRes == 1 then
                        return wrapSandboxValue(r1, mCaller or activeCaller)
                    end
                    for i = 1, nRes do
                        packedRes[i] = wrapSandboxValue(packedRes[i], mCaller or activeCaller)
                    end
                    return table.unpack(packedRes, 1, nRes)
                end)
                instMethods[k] = m
                return m
            elseif valType == "RBXScriptSignal" then
                local sigProxy = wrapSandboxSignal(rawVal, rawTarget, k, activeCaller)
                instMethods[k] = sigProxy
                return sigProxy
            else
                if isRecording and allowed and not inHook and Config.TrackIndexReads then
                    inHook = true
                    totalRawHits = totalRawHits + 1
                    local cls = safeClassName(rawTarget)
                    if rawTarget == origRawGame and origTypeofFn(rawVal) == "Instance" then
                        local childCls = safeClassName(rawVal)
                        if childCls and childCls ~= "" and childCls ~= "Instance" then
                            servicesUsedSet[childCls] = true
                        end
                    end
                    recordCoalesced("INDEX", rawTarget, cls, tostring(k), "", safeValuePreview(rawVal, 64), activeCaller)
                    inHook = false
                end
                return wrapSandboxValue(rawVal, activeCaller)
            end
        end
        local instNewindex = function(_, k, newVal)
            local rawTarget = sandboxProxyToReal[v] or v
            local realVal = unwrapSandboxVal(newVal)
            if k == "Name" and type(realVal) == "string" then
                instNameCache[rawTarget] = realVal
            end
            if isRecording and not inHook and Config.TrackNewindexWrites then
                inHook = true
                local allowed, curCaller = checkThreadAllowed()
                if allowed then
                    local activeCaller = curCaller or callerLabel
                    totalRawHits = totalRawHits + 1
                    local cls = safeClassName(rawTarget)
                    local keyStr = tostring(k)
                    local valStr = safeValuePreview(realVal, 80)
                    local writeSig = cls .. "." .. keyStr
                    local curWrites = (writeCountByKey[writeSig] or 0) + 1
                    writeCountByKey[writeSig] = curWrites
                    local loggedInTimeline = false
                    if not Config.DeduplicateTimeline or curWrites <= Config.MaxChronologicalWritesPerKey then
                        loggedInTimeline = true
                        recordTimelineEvent({
                            op = "NEWINDEX",
                            className = cls,
                            targetInst = rawTarget,
                            target = cls,
                            key = keyStr,
                            valuePreview = valStr,
                            caller = activeCaller,
                        })
                    end
                    recordCoalesced("NEWINDEX", rawTarget, cls, keyStr, valStr, valStr, activeCaller, loggedInTimeline)
                end
                inHook = false
            end
            if type(realVal) == "function" and tostring(k) == "OnInvoke" then
                local userCb = realVal
                realVal = function(...)
                    if isolateLineageMode then
                        local cbCo = coroutine.running()
                        if cbCo then
                            targetLineageThreads[cbCo] = true
                            threadCallerLabel[cbCo] = callerLabel
                        end
                    end
                    local n = select("#", ...)
                    local wrappedArgs = table.create(n)
                    for i = 1, n do
                        wrappedArgs[i] = wrapSandboxValue(select(i, ...), callerLabel)
                    end
                    local packedRet = table.pack(userCb(table.unpack(wrappedArgs, 1, n)))
                    for i = 1, packedRet.n do
                        packedRet[i] = unwrapSandboxVal(packedRet[i])
                    end
                    return table.unpack(packedRet, 1, packedRet.n)
                end
                omniInternalClosures[realVal] = true
            end
            local prevInHook = inHook
            inHook = true
            rawTarget[k] = realVal
            inHook = prevInHook
        end
        local instTostring = function()
            return tostring(sandboxProxyToReal[v] or v)
        end
        local instEq = function(a, b)
            return unwrapSandboxVal(a) == unwrapSandboxVal(b)
        end
        omniInternalClosures[instIndex] = true
        omniInternalClosures[instNewindex] = true
        omniInternalClosures[instTostring] = true
        omniInternalClosures[instEq] = true
        mt.__index = instIndex
        mt.__newindex = instNewindex
        mt.__tostring = instTostring
        mt.__eq = instEq
        return proxy
    elseif t == "RaycastResult" then
        local existing = sandboxRealToProxy[v]
        if existing then return existing end
        local proxy = newproxy(true)
        sandboxProxyToReal[proxy] = v
        sandboxRealToProxy[v] = proxy
        local mt = getmetatable(proxy)
        mt.__metatable = "The metatable is locked"
        local rrIndex = function(_, k)
            local rawTarget = sandboxProxyToReal[v] or v
            local rawField = rawTarget[k]
            if isRecording and not inHook and Config.TrackIndexReads then
                inHook = true
                local allowed, curCaller = checkThreadAllowed()
                if allowed then
                    totalRawHits = totalRawHits + 1
                    recordCoalesced("INDEX", nil, "RaycastResult", tostring(k), "", safeValuePreview(rawField, 64), curCaller or callerLabel)
                end
                inHook = false
            end
            return wrapSandboxValue(rawField, callerLabel)
        end
        local rrTostring = function()
            return tostring(sandboxProxyToReal[v] or v)
        end
        omniInternalClosures[rrIndex] = true
        omniInternalClosures[rrTostring] = true
        mt.__index = rrIndex
        mt.__tostring = rrTostring
        return proxy
    elseif t == "RaycastParams" or t == "OverlapParams" then
        local existing = sandboxRealToProxy[v]
        if existing then return existing end
        local proxy = newproxy(true)
        sandboxProxyToReal[proxy] = v
        sandboxRealToProxy[v] = proxy
        local mt = getmetatable(proxy)
        mt.__metatable = "The metatable is locked"
        local rpMethods = {}
        omniInternalTables[rpMethods] = true
        local rpIndex = function(_, k)
            if rpMethods[k] then
                return rpMethods[k]
            end
            local rawTarget = sandboxProxyToReal[v] or v
            local rawField = rawTarget[k]
            if type(rawField) == "function" then
                local m = registerCClosure(tostring(k), function(...)
                    local packed = table.pack(rawField(unwrapSandboxArgs(...)))
                    for i = 1, packed.n do
                        packed[i] = wrapSandboxValue(packed[i], callerLabel)
                    end
                    return table.unpack(packed, 1, packed.n)
                end)
                rpMethods[k] = m
                return m
            end
            return wrapSandboxValue(rawField, callerLabel)
        end
        local rpNewindex = function(_, k, newVal)
            local rawTarget = sandboxProxyToReal[v] or v
            local realVal = unwrapSandboxVal(newVal)
            if isRecording and not inHook and Config.TrackNewindexWrites then
                inHook = true
                local allowed, curCaller = checkThreadAllowed()
                if allowed then
                    local activeCaller = curCaller or callerLabel
                    totalRawHits = totalRawHits + 1
                    local keyStr = tostring(k)
                    local valStr = safeValuePreview(realVal, 80)
                    local writeSig = t .. "." .. keyStr
                    local curWrites = (writeCountByKey[writeSig] or 0) + 1
                    writeCountByKey[writeSig] = curWrites
                    local loggedInTimeline = false
                    if not Config.DeduplicateTimeline or curWrites <= Config.MaxChronologicalWritesPerKey then
                        loggedInTimeline = true
                        recordTimelineEvent({
                            op = "NEWINDEX",
                            className = t,
                            target = t,
                            key = keyStr,
                            valuePreview = valStr,
                            caller = activeCaller,
                        })
                    end
                    recordCoalesced("NEWINDEX", nil, t, keyStr, valStr, valStr, activeCaller, loggedInTimeline)
                end
                inHook = false
            end
            rawTarget[k] = realVal
        end
        local rpTostring = function()
            return tostring(sandboxProxyToReal[v] or v)
        end
        omniInternalClosures[rpIndex] = true
        omniInternalClosures[rpNewindex] = true
        omniInternalClosures[rpTostring] = true
        mt.__index = rpIndex
        mt.__newindex = rpNewindex
        mt.__tostring = rpTostring
        return proxy
    elseif t == "table" then
        if getmetatable(v) == nil then
            local isFrozen = (table.isfrozen ~= nil and table.isfrozen(v) == true)
            local n = #v
            if n > 0 and n <= 65536 then
                local shouldScan = true
                if n > 64 then
                    local e1 = rawget(v, 1)
                    local en = rawget(v, n)
                    local t1 = e1 ~= nil and origTypeofFn(e1) or nil
                    local tn = en ~= nil and origTypeofFn(en) or nil
                    shouldScan = (t1 == "Instance" or t1 == "RaycastResult" or t1 == "RaycastParams" or t1 == "OverlapParams"
                        or tn == "Instance" or tn == "RaycastResult" or tn == "RaycastParams" or tn == "OverlapParams")
                end
                if shouldScan then
                    if isFrozen then
                        -- Roblox returns frozen Instance arrays for RaycastParams/OverlapParams.ExcludeInstances & IncludeInstances;
                        -- clone, wrap elements into proxies, and re-freeze so both readonly checks and `==` proxy identity pass 100%.
                        local copy = nil
                        for i = 1, n do
                            local elem = rawget(v, i)
                            if elem ~= nil then
                                local et = origTypeofFn(elem)
                                if et == "Instance" or et == "RaycastResult" or et == "RaycastParams" or et == "OverlapParams" then
                                    if not copy then
                                        if table.clone then
                                            copy = table.clone(v)
                                        else
                                            copy = table.create(n)
                                            for j = 1, n do rawset(copy, j, rawget(v, j)) end
                                        end
                                    end
                                    rawset(copy, i, wrapSandboxValue(elem, callerLabel))
                                end
                            end
                        end
                        if copy then
                            if table.freeze then pcall(table.freeze, copy) end
                            return copy
                        end
                    else
                        for i = 1, n do
                            local elem = rawget(v, i)
                            if elem ~= nil then
                                local et = origTypeofFn(elem)
                                if et == "Instance" or et == "RaycastResult" or et == "RaycastParams" or et == "OverlapParams" then
                                    rawset(v, i, wrapSandboxValue(elem, callerLabel))
                                end
                            end
                        end
                    end
                end
            elseif n == 0 then
                local copy = nil
                local scanned = 0
                for k, elem in next, v do
                    scanned = scanned + 1
                    if scanned > 32 then break end
                    if elem ~= nil then
                        local et = origTypeofFn(elem)
                        if et == "Instance" or et == "RaycastResult" or et == "RaycastParams" or et == "OverlapParams" then
                            if isFrozen then
                                if not copy then
                                    if table.clone then
                                        copy = table.clone(v)
                                    else
                                        copy = {}
                                        for ck, cv in next, v do rawset(copy, ck, cv) end
                                    end
                                end
                                rawset(copy, k, wrapSandboxValue(elem, callerLabel))
                            else
                                rawset(v, k, wrapSandboxValue(elem, callerLabel))
                            end
                        end
                    end
                end
                if copy then
                    if table.freeze then pcall(table.freeze, copy) end
                    return copy
                end
            end
        end
        return v
    end
    return v
end
omniInternalClosures[wrapSandboxValue] = true

local origCoroutineTable = coroutine
local origDebugTable = debug
local origDebugInfo = debug and debug.info

local debugStackOffset = 2
if origDebugInfo then
    pcall(function()
        local probe, testCaller
        probe = newcclosureFn(function()
            for k = 1, 6 do
                local okK, fk = pcall(origDebugInfo, k, "f")
                if okK and fk == testCaller then
                    return k - 1
                end
            end
            return nil
        end)
        testCaller = function()
            return probe()
        end
        local okP, detected = pcall(testCaller)
        if okP and type(detected) == "number" and detected >= 0 then
            debugStackOffset = detected
        end
    end)
end

local function fixDebugInfoResult(fn, what, ...)
    local n = select("#", ...)
    if n == 0 then return ... end
    local customName = fn and cclosureNames[fn]
    if not customName or type(what) ~= "string" or not what:find("n", 1, true) then
        return ...
    end
    local res = { ... }
    local idx = 1
    for i = 1, #what do
        local c = what:sub(i, i)
        if c == "n" then
            res[idx] = customName
            idx = idx + 1
        elseif c == "a" then
            idx = idx + 2
        else
            idx = idx + 1
        end
    end
    return table.unpack(res, 1, n)
end

local wrappedDebugInfo
if origDebugInfo then
    wrappedDebugInfo = registerCClosure("info", function(...)
        if select("#", ...) == 0 then
            return origDebugInfo()
        end
        local a1, a2, a3 = ...
        if type(a1) == "function" then
            return fixDebugInfoResult(a1, a2, origDebugInfo(a1, a2))
        elseif type(a1) == "number" then
            if a1 < 0 then
                return origDebugInfo(...)
            elseif a1 == 0 then
                return fixDebugInfoResult(wrappedDebugInfo, a2, origDebugInfo(0, a2))
            end
            local adj = a1 + debugStackOffset
            local f = origDebugInfo(adj, "f")
            return fixDebugInfoResult(f, a2, origDebugInfo(adj, a2))
        elseif type(a1) == "thread" and type(a2) == "number" then
            if a1 == origCoroutineTable.running() then
                if a2 == 0 then
                    return fixDebugInfoResult(wrappedDebugInfo, a3, origDebugInfo(a1, 0, a3))
                elseif a2 > 0 then
                    local adj = a2 + debugStackOffset
                    local f = origDebugInfo(a1, adj, "f")
                    return fixDebugInfoResult(f, a3, origDebugInfo(a1, adj, a3))
                end
            end
            local f = origDebugInfo(a1, a2, "f")
            return fixDebugInfoResult(f, a3, origDebugInfo(a1, a2, a3))
        end
        return origDebugInfo(...)
    end)
end

local origDebugGetinfo = (debug and debug.getinfo) or getinfo
local wrappedDebugGetinfo
if type(origDebugGetinfo) == "function" then
    wrappedDebugGetinfo = registerCClosure("getinfo", function(...)
        if select("#", ...) == 0 then
            return origDebugGetinfo()
        end
        local target, what = ...
        local info
        if type(target) == "number" and target > 0 then
            info = origDebugGetinfo(target + debugStackOffset, what)
        elseif target == 0 then
            info = origDebugGetinfo(0, what)
        else
            info = origDebugGetinfo(...)
        end
        if type(info) == "table" then
            local fn = (target == 0 and wrappedDebugGetinfo) or (type(target) == "function" and target) or info.func
            local customName = fn and cclosureNames[fn]
            if customName then
                info.name = customName
                info.what = "C"
                info.source = "=[C]"
                info.short_src = "[C]"
                info.linedefined = -1
                info.lastlinedefined = -1
                info.currentline = -1
            end
        end
        return info
    end)
end

local sandboxDebug = nil
if type(origDebugTable) == "table" then
    sandboxDebug = {
        info = wrappedDebugInfo,
        getinfo = wrappedDebugGetinfo,
    }
    for dk, dv in pairs(origDebugTable) do
        if sandboxDebug[dk] == nil then
            sandboxDebug[dk] = dv
        end
    end
    if table.freeze then
        pcall(table.freeze, sandboxDebug)
    end
end

local function createTracedSandboxEnv(callerLabel, rawGlobalMode)
    local baseEnv = (getgenv and getgenv()) or _G
    local function maybeWrap(val, lbl)
        if rawGlobalMode then
            return val
        end
        return wrapSandboxValue(val, lbl)
    end

    local origFromExisting = origInstanceTable and origInstanceTable.fromExisting
    local sandboxInstance = {
        new = registerCClosure("new", function(...)
            local nArgs = select("#", ...)
            if nArgs == 0 then
                return origInstanceNew()
            end
            local className, parent = ...
            if type(className) ~= "string" or (nArgs >= 2 and parent ~= nil and origTypeofFn(unwrapSandboxVal(parent)) ~= "Instance") then
                return maybeWrap(origInstanceNew(unwrapSandboxArgs(...)), callerLabel)
            end
            local realParent = unwrapSandboxVal(parent)
            local allowed, curCaller = true, callerLabel
            if isRecording and not inHook then
                inHook = true
                allowed, curCaller = checkThreadAllowed()
                inHook = false
            end
            local activeCaller = curCaller or callerLabel
            if isRecording and not allowed then
                local rawIgnored
                if nArgs == 1 then
                    rawIgnored = origInstanceNew(className)
                else
                    rawIgnored = origInstanceNew(className, realParent)
                end
                if rawIgnored ~= nil then
                    local clsStr = tostring(className)
                    instClassCache[rawIgnored] = clsStr
                    instNameCache[rawIgnored] = clsStr
                end
                return maybeWrap(rawIgnored, activeCaller)
            end
            if isolateLineageMode then
                local co = origCoroutineTable.running()
                if co then
                    targetLineageThreads[co] = true
                    threadCallerLabel[co] = activeCaller
                end
            end
            local realInst
            if nArgs == 1 then
                realInst = origInstanceNew(className)
            else
                realInst = origInstanceNew(className, realParent)
            end
            if realInst ~= nil then
                local clsStr = tostring(className)
                instClassCache[realInst] = clsStr
                instNameCache[realInst] = clsStr
            end
            if isRecording and not inHook then
                inHook = true
                recordTimelineEvent({
                    op = "INSTANCE_NEW",
                    className = tostring(className),
                    targetInst = realInst,
                    target = tostring(className),
                    key = "new",
                    argsPreview = tostring(className) .. (realParent and (", " .. safeValuePreview(realParent, 40)) or ""),
                    valuePreview = safeValuePreview(realInst, 48),
                    caller = activeCaller,
                })
                inHook = false
            end
            return maybeWrap(realInst, activeCaller)
        end),
        fromExisting = origFromExisting and registerCClosure("fromExisting", function(...)
            local realInst = origFromExisting(unwrapSandboxArgs(...))
            local allowed, curCaller = true, callerLabel
            if isRecording and not inHook then
                inHook = true
                allowed, curCaller = checkThreadAllowed()
                inHook = false
            end
            local activeCaller = curCaller or callerLabel
            if isRecording and allowed and not inHook then
                inHook = true
                local cls = safeClassName(realInst)
                recordTimelineEvent({
                    op = "INSTANCE_NEW",
                    className = cls,
                    targetInst = realInst,
                    target = cls,
                    key = "fromExisting",
                    argsPreview = safeArgsPreview(unwrapSandboxArgs(...)),
                    valuePreview = safeValuePreview(realInst, 48),
                    caller = activeCaller,
                })
                inHook = false
            end
            return maybeWrap(realInst, activeCaller)
        end) or nil,
    }
    if type(origInstanceTable) == "table" then
        for ik, iv in pairs(origInstanceTable) do
            if sandboxInstance[ik] == nil then
                sandboxInstance[ik] = iv
            end
        end
    end
    if table.freeze then
        pcall(table.freeze, sandboxInstance)
    end

    local wrappedTypeof = registerCClosure("typeof", function(...)
        if select("#", ...) == 0 then
            return origTypeofFn()
        end
        local x = ...
        local real = sandboxProxyToReal[x]
        if real ~= nil then
            return origTypeofFn(real)
        end
        return origTypeofFn(...)
    end)

    local wrappedRequire = registerCClosure("require", function(...)
        if select("#", ...) == 0 then
            return origRequireFn()
        end
        local mod = ...
        local realMod = unwrapSandboxVal(mod)
        local allowed, curCaller = true, callerLabel
        if isRecording and not inHook then
            inHook = true
            allowed, curCaller = checkThreadAllowed()
            inHook = false
        end
        if isRecording and not allowed then
            return origRequireFn(realMod)
        end
        local activeCaller = curCaller or callerLabel
        if isolateLineageMode then
            local co = origCoroutineTable.running()
            if co then
                targetLineageThreads[co] = true
                threadCallerLabel[co] = activeCaller
            end
        end
        local modRes = origRequireFn(realMod)
        if isRecording and not inHook then
            inHook = true
            recordTimelineEvent({
                op = "EXEC_API",
                className = "ModuleScript",
                targetInst = origTypeofFn(realMod) == "Instance" and realMod or nil,
                target = safeInstancePath(realMod),
                key = "require",
                argsPreview = safeInstancePath(realMod),
                valuePreview = safeValuePreview(modRes, 96),
                caller = activeCaller,
            })
            inHook = false
        end
        return modRes
    end)

    local origLoadstring = loadstring
    local inLuraphIntegrityScan = false
    local hasCompiledLuraph = false
    local env
    local wrappedLoadstring = registerCClosure("loadstring", function(...)
        if select("#", ...) == 0 then
            return origLoadstring()
        end
        local src, chunkname = ...
        if isolateLineageMode then
            local co = origCoroutineTable.running()
            if co then
                targetLineageThreads[co] = true
                threadCallerLabel[co] = callerLabel
            end
        end
        if type(src) ~= "string" then
            if src == nil and type(vault.onLuraphIntegrityDone) == "function" then
                pcall(vault.onLuraphIntegrityDone)
            end
            return origLoadstring(...)
        end
        local chunkKind = classifyProtectedChunk(src, chunkname)
        if not vault._inCompileLuraphVM and (chunkKind == "luraph_vm" or chunkKind == "luraph_v15") and type(vault.compileLuraphVM) == "function" then
            if chunkKind == "luraph_vm" then
                inLuraphIntegrityScan = true
                hasCompiledLuraph = true
            end
            if type(vault.onLuraphChunkCompiled) == "function" then
                pcall(vault.onLuraphChunkCompiled, src, chunkname)
            end
            local rawLs = vault.origLoadstring or origLoadstring
            local okVm, vmFn, vmErr = pcall(vault.compileLuraphVM, rawLs, src, chunkname)
            if okVm and (type(vmFn) == "function" or vmErr ~= nil) then
                return vmFn, vmErr
            end
        elseif chunkKind == "luraph_outer" then
            if type(vault.onLuraphChunkCompiled) == "function" then
                pcall(vault.onLuraphChunkCompiled, src, chunkname)
            end
            return origLoadstring(...)
        end
        local patchedSrc = vault.patchSuperflowYieldLoops and vault.patchSuperflowYieldLoops(src) or src
        local compiled, err
        if patchedSrc ~= src then
            compiled, err = origLoadstring(patchedSrc, select(2, ...))
        else
            compiled, err = origLoadstring(...)
        end
        if not compiled then
            return nil, err
        end
        if setfenv and env and type(compiled) == "function" then
            pcall(setfenv, compiled, env)
        end
        return compiled, err
    end)

    local origRaycastParams = RaycastParams
    local sandboxRaycastParams = nil
    if origRaycastParams then
        sandboxRaycastParams = {
            new = registerCClosure("new", function(...)
                local allowed, curCaller = true, callerLabel
                if isRecording and not inHook then
                    inHook = true
                    allowed, curCaller = checkThreadAllowed()
                    inHook = false
                end
                local activeCaller = curCaller or callerLabel
                local realRp = origRaycastParams.new(unwrapSandboxArgs(...))
                if isRecording and not allowed then
                    return maybeWrap(realRp, activeCaller)
                end
                if isRecording and not inHook then
                    inHook = true
                    recordTimelineEvent({
                        op = "INSTANCE_NEW",
                        className = "RaycastParams",
                        target = "RaycastParams",
                        key = "new",
                        argsPreview = safeArgsPreview(unwrapSandboxArgs(...)),
                        valuePreview = "RaycastParams",
                        caller = activeCaller,
                    })
                    inHook = false
                end
                return maybeWrap(realRp, activeCaller)
            end),
        }
        if type(origRaycastParams) == "table" then
            for rk, rv in pairs(origRaycastParams) do
                if sandboxRaycastParams[rk] == nil then
                    sandboxRaycastParams[rk] = rv
                end
            end
        end
        if table.freeze then pcall(table.freeze, sandboxRaycastParams) end
    end

    local origOverlapParams = OverlapParams
    local sandboxOverlapParams = nil
    if origOverlapParams then
        sandboxOverlapParams = {
            new = registerCClosure("new", function(...)
                local allowed, curCaller = true, callerLabel
                if isRecording and not inHook then
                    inHook = true
                    allowed, curCaller = checkThreadAllowed()
                    inHook = false
                end
                local activeCaller = curCaller or callerLabel
                local realOp = origOverlapParams.new(unwrapSandboxArgs(...))
                if isRecording and not allowed then
                    return maybeWrap(realOp, activeCaller)
                end
                if isRecording and not inHook then
                    inHook = true
                    recordTimelineEvent({
                        op = "INSTANCE_NEW",
                        className = "OverlapParams",
                        target = "OverlapParams",
                        key = "new",
                        argsPreview = safeArgsPreview(unwrapSandboxArgs(...)),
                        valuePreview = "OverlapParams",
                        caller = activeCaller,
                    })
                    inHook = false
                end
                return maybeWrap(realOp, activeCaller)
            end),
        }
        if type(origOverlapParams) == "table" then
            for ok, ov in pairs(origOverlapParams) do
                if sandboxOverlapParams[ok] == nil then
                    sandboxOverlapParams[ok] = ov
                end
            end
        end
        if table.freeze then pcall(table.freeze, sandboxOverlapParams) end
    end

    local origTweenInfo = TweenInfo
    local sandboxTweenInfo = nil
    if origTweenInfo then
        sandboxTweenInfo = {
            new = registerCClosure("new", function(...)
                local allowed, curCaller = true, callerLabel
                if isRecording and not inHook then
                    inHook = true
                    allowed, curCaller = checkThreadAllowed()
                    inHook = false
                end
                local realTi = origTweenInfo.new(...)
                if isRecording and not allowed then
                    return realTi
                end
                local activeCaller = curCaller or callerLabel
                if isRecording and not inHook then
                    inHook = true
                    recordTimelineEvent({
                        op = "INSTANCE_NEW",
                        className = "TweenInfo",
                        target = "TweenInfo",
                        key = "new",
                        argsPreview = safeArgsPreview(...),
                        valuePreview = tostring(realTi),
                        caller = activeCaller,
                    })
                    inHook = false
                end
                return realTi
            end),
        }
        if type(origTweenInfo) == "table" then
            for tk, tv in pairs(origTweenInfo) do
                if sandboxTweenInfo[tk] == nil then
                    sandboxTweenInfo[tk] = tv
                end
            end
        end
        if table.freeze then pcall(table.freeze, sandboxTweenInfo) end
    end

    local sandboxGame = maybeWrap(origRawGame, callerLabel)
    local sandboxWorkspace = maybeWrap(origRawWorkspace, callerLabel)
    local sandboxTask = {
        spawn = wrapLineageSpawner(origTaskSpawn),
        defer = wrapLineageSpawner(origTaskDefer),
        delay = wrapLineageSpawner(origTaskDelay),
    }
    if type(origTaskTable) == "table" then
        for tk, tv in pairs(origTaskTable) do
            if sandboxTask[tk] == nil then
                sandboxTask[tk] = tv
            end
        end
    end
    if table.freeze then pcall(table.freeze, sandboxTask) end

    local sandboxDrawing = nil
    if origDrawingTable and origDrawingNew then
        sandboxDrawing = {
            Fonts = origDrawingTable.Fonts,
            new = registerCClosure("new", function(shapeType)
                local rawObj = origDrawingNew(shapeType)
                if not isRecording or inHook then
                    return rawObj
                end
                inHook = true
                local allowed, curCaller = checkThreadAllowed()
                if not allowed then
                    inHook = false
                    return rawObj
                end
                local activeCaller = curCaller or callerLabel
                recordTimelineEvent({
                    op = "DRAWING_NEW",
                    className = "Drawing." .. tostring(shapeType),
                    target = "Drawing." .. tostring(shapeType),
                    key = "new",
                    argsPreview = tostring(shapeType),
                    valuePreview = "Drawing." .. tostring(shapeType),
                    caller = activeCaller,
                })
                local wrapped = wrapDrawingObject(rawObj, shapeType, activeCaller)
                inHook = false
                return wrapped
            end),
        }
        for dk, dv in pairs(origDrawingTable) do
            if sandboxDrawing[dk] == nil then
                sandboxDrawing[dk] = dv
            end
        end
        if table.freeze then pcall(table.freeze, sandboxDrawing) end
    end

    local sandboxRequest = origRequest and registerCClosure("request", function(reqTable)
        if not isRecording or inHook or type(reqTable) ~= "table" then
            return origRequest(reqTable)
        end
        inHook = true
        local allowed, curCaller = checkThreadAllowed()
        if not allowed then
            inHook = false
            return origRequest(reqTable)
        end
        local activeCaller = curCaller or callerLabel
        local url = tostring(reqTable.Url or reqTable.url or "")
        local method = tostring(reqTable.Method or reqTable.method or "GET"):upper()
        local bodyStr = tostring(reqTable.Body or reqTable.body or "")
        httpCallCount = httpCallCount + 1
        if Config.BlockWebhooks and isWebhookUrl(url) then
            blockedWebhookCount = blockedWebhookCount + 1
            recordTimelineEvent({
                op = "BLOCKED_WEBHOOK",
                className = "HttpRequest",
                target = "request",
                key = method,
                method = method,
                url = url,
                bodyPreview = bodyStr:sub(1, 2000),
                argsPreview = method .. " " .. url,
                valuePreview = "Blocked Webhook Payload (" .. tostring(#bodyStr) .. " bytes)",
                caller = activeCaller,
            })
            inHook = false
            return {
                Success = true,
                StatusCode = 204,
                StatusMessage = "No Content",
                Headers = {},
                Body = "",
            }
        end
        recordTimelineEvent({
            op = "HTTP_REQUEST",
            className = "HttpRequest",
            target = "request",
            key = method,
            method = method,
            url = url,
            bodyPreview = bodyStr:sub(1, 2000),
            argsPreview = method .. " " .. url,
            caller = activeCaller,
        })
        inHook = false
        return origRequest(reqTable)
    end) or nil

    local sandboxMouseMoveRel = origMouseMoveRel and registerCClosure("mousemoverel", function(dx, dy)
        if isRecording and not inHook then
            inHook = true
            local allowed, curCaller = checkThreadAllowed()
            if allowed then
                local argStr = string.format("dx=%s, dy=%s", tostring(dx), tostring(dy))
                recordCoalesced("EXEC_API", "Input", "Input", "mousemoverel", argStr, argStr, curCaller or callerLabel)
            end
            inHook = false
        end
        return origMouseMoveRel(dx, dy)
    end) or nil

    local function isInternalOmniFileArg(fnName, firstArg)
        if type(firstArg) ~= "string" then return false end
        if fnName ~= "isfile" and fnName ~= "readfile" and fnName ~= "writefile" and fnName ~= "listfiles" then
            return false
        end
        local low = firstArg:lower()
        return low == "activeclients.json"
            or low == "omnitrace_latest.json"
            or low == "omnitrace_report.md"
            or low == "omnitrace_lastkick.json"
            or low == "omnitrace_lastkick_report.md"
            or low == "omnitrace_config.json"
            or low == "omni_trustedurls.json"
            or low:find("_external.lua", 1, true) ~= nil
            or low:find("_state.json", 1, true) ~= nil
            or low:find("_events.jsonl", 1, true) ~= nil
            or low == "autoexec"
            or low:find("^autoexec[/\\]") ~= nil
    end

    local function wrapExecApi(fnName, origFn, logTimeline)
        if not origFn then return nil end
        return registerCClosure(fnName, function(...)
            local packed = table.pack(origFn(unwrapSandboxArgs(...)))
            local allowed, curCaller = false, callerLabel
            if isRecording and not inHook and not isInternalOmniFileArg(fnName, (...)) then
                inHook = true
                allowed, curCaller = checkThreadAllowed()
                if allowed then
                    local aStr = safeArgsPreview(unwrapSandboxArgs(...))
                    local rStr = safeValuePreview(packed[1], 120)
                    recordCoalesced("EXEC_API", nil, "Executor", fnName, aStr, rStr, curCaller or callerLabel, not logTimeline)
                end
                inHook = false
            end
            if not rawGlobalMode then
                for i = 1, packed.n do
                    packed[i] = wrapSandboxValue(packed[i], curCaller or callerLabel)
                end
            end
            return table.unpack(packed, 1, packed.n)
        end)
    end

    local execOverrides = {}
    omniInternalTables[execOverrides] = true
    if origCloneref then
        local wc = registerCClosure("cloneref", function(...)
            if select("#", ...) == 0 then return origCloneref() end
            local rawCloned = origCloneref(unwrapSandboxArgs(...))
            local curCaller = callerLabel
            if isRecording and not inHook then
                inHook = true
                local _, c = checkThreadAllowed()
                curCaller = c or callerLabel
                inHook = false
            end
            return maybeWrap(rawCloned, curCaller)
        end)
        execOverrides.cloneref = wc
        execOverrides.clonereference = wc
    end
    if origCompareInstances then
        execOverrides.compareinstances = registerCClosure("compareinstances", function(...)
            return origCompareInstances(unwrapSandboxArgs(...))
        end)
    end
    if origGethui then
        execOverrides.gethui = registerCClosure("gethui", function(...)
            local rawHui = origGethui(unwrapSandboxArgs(...))
            local curCaller = callerLabel
            if isRecording and not inHook then
                inHook = true
                local _, c = checkThreadAllowed()
                curCaller = c or callerLabel
                inHook = false
            end
            return maybeWrap(rawHui, curCaller)
        end)
    end
    local rawWsTable = vault.origWebSocket or (type(rawget(baseEnv, "WebSocket")) == "table" and rawget(baseEnv, "WebSocket")) or nil
    if type(rawWsTable) == "table" and type(rawWsTable.connect) == "function" then
        vault.origWebSocket = rawWsTable
        local rawWsConnect = rawWsTable.connect
        local wsOverride = {
            connect = registerCClosure("connect", function(wsUrl, ...)
                if isRecording and not inHook then
                    inHook = true
                    local allowed, curCaller = checkThreadAllowed()
                    if allowed then
                        httpCallCount = httpCallCount + 1
                        local uStr = tostring(wsUrl or "")
                        recordTimelineEvent({
                            op = "HTTP_REQUEST",
                            className = "WebSocket",
                            target = "WebSocket",
                            key = "connect",
                            method = "WS_CONNECT",
                            url = uStr,
                            argsPreview = "WS_CONNECT " .. uStr,
                            caller = curCaller or callerLabel,
                        })
                    end
                    inHook = false
                end
                return rawWsConnect(wsUrl, ...)
            end),
        }
        for wk, wv in pairs(rawWsTable) do
            if wsOverride[wk] == nil then
                wsOverride[wk] = wv
            end
        end
        if table.freeze then pcall(table.freeze, wsOverride) end
        execOverrides.WebSocket = wsOverride
    end
    if vault.origFireTouchInterest then execOverrides.firetouchinterest = wrapExecApi("firetouchinterest", vault.origFireTouchInterest, true) end
    if vault.origFireClickDetector then execOverrides.fireclickdetector = wrapExecApi("fireclickdetector", vault.origFireClickDetector, true) end
    if vault.origFireProximityPrompt then execOverrides.fireproximityprompt = wrapExecApi("fireproximityprompt", vault.origFireProximityPrompt, true) end
    if vault.origFireSignal then execOverrides.firesignal = wrapExecApi("firesignal", vault.origFireSignal, true) end
    if vault.origReplicateSignal then execOverrides.replicatesignal = wrapExecApi("replicatesignal", vault.origReplicateSignal, true) end
    if vault.origGetConnections then execOverrides.getconnections = wrapExecApi("getconnections", vault.origGetConnections, false) end
    if vault.origSetHiddenProperty then execOverrides.sethiddenproperty = wrapExecApi("sethiddenproperty", vault.origSetHiddenProperty, true) end
    if vault.origGetHiddenProperty then execOverrides.gethiddenproperty = wrapExecApi("gethiddenproperty", vault.origGetHiddenProperty, false) end
    if vault.origSetScriptable then execOverrides.setscriptable = wrapExecApi("setscriptable", vault.origSetScriptable, true) end
    if vault.origIsScriptable then execOverrides.isscriptable = wrapExecApi("isscriptable", vault.origIsScriptable, false) end
    if vault.origGetCallbackValue then execOverrides.getcallbackvalue = wrapExecApi("getcallbackvalue", vault.origGetCallbackValue, false) end
    if vault.origGetNilInstances then execOverrides.getnilinstances = wrapExecApi("getnilinstances", vault.origGetNilInstances, false) end
    if vault.origGetInstances then execOverrides.getinstances = wrapExecApi("getinstances", vault.origGetInstances, false) end
    if vault.origGetScripts then execOverrides.getscripts = wrapExecApi("getscripts", vault.origGetScripts, false) end
    if vault.origGetRunningScripts then execOverrides.getrunningscripts = wrapExecApi("getrunningscripts", vault.origGetRunningScripts, false) end
    if vault.origGetLoadedModules then execOverrides.getloadedmodules = wrapExecApi("getloadedmodules", vault.origGetLoadedModules, false) end
    if vault.origGetsenv then execOverrides.getsenv = wrapExecApi("getsenv", vault.origGetsenv, false) end
    if vault.origDecompile then execOverrides.decompile = wrapExecApi("decompile", vault.origDecompile, true) end
    if vault.origIsNetworkOwner then execOverrides.isnetworkowner = wrapExecApi("isnetworkowner", vault.origIsNetworkOwner, false) end
    if vault.origIsfile then execOverrides.isfile = wrapExecApi("isfile", vault.origIsfile, true) end
    if vault.origReadfile then execOverrides.readfile = wrapExecApi("readfile", vault.origReadfile, true) end
    if vault.origWritefile then execOverrides.writefile = wrapExecApi("writefile", vault.origWritefile, true) end
    if vault.origListfiles then execOverrides.listfiles = wrapExecApi("listfiles", vault.origListfiles, true) end
    if vault.origSetfflag then execOverrides.setfflag = wrapExecApi("setfflag", vault.origSetfflag, true) end
    if vault.origSetfastflag then execOverrides.setfastflag = wrapExecApi("setfastflag", vault.origSetfastflag, true) end
    if vault.origGetfflag then execOverrides.getfflag = wrapExecApi("getfflag", vault.origGetfflag, true) end
    if vault.origSetfpscap then execOverrides.setfpscap = wrapExecApi("setfpscap", vault.origSetfpscap, true) end
    if vault.origSetsimulationradius then execOverrides.setsimulationradius = wrapExecApi("setsimulationradius", vault.origSetsimulationradius, true) end
    if vault.origIscclosure then
        local rawIsc = vault.origIscclosure
        execOverrides.iscclosure = registerCClosure("iscclosure", function(...)
            if select("#", ...) == 0 then return rawIsc() end
            local f = ...
            if type(f) == "function" and cclosureNames[f] ~= nil then
                return true
            end
            return rawIsc(...)
        end)
    end
    if vault.origIslclosure then
        local rawIsl = vault.origIslclosure
        execOverrides.islclosure = registerCClosure("islclosure", function(...)
            if select("#", ...) == 0 then return rawIsl() end
            local f = ...
            if type(f) == "function" and cclosureNames[f] ~= nil then
                return false
            end
            return rawIsl(...)
        end)
    end
    if not origThrottledConnect and type(baseEnv.ThrottledConnect) == "function" then
        origThrottledConnect = baseEnv.ThrottledConnect
        vault.origThrottledConnect = origThrottledConnect
    end
    if type(origThrottledConnect) == "function" then
        execOverrides.ThrottledConnect = registerCClosure("ThrottledConnect", function(...)
            local allowed, curCaller = false, callerLabel
            if isRecording and not inHook then
                inHook = true
                allowed, curCaller = checkThreadAllowed()
                inHook = false
            end
            local activeCaller = curCaller or callerLabel
            local nArgs = select("#", ...)
            if not allowed or nArgs == 0 then
                return origThrottledConnect(unwrapSandboxArgs(...))
            end
            local args = table.pack(...)
            for i = 1, args.n do
                if type(args[i]) == "function" then
                    args[i] = wrapCallbackWithScopedLineage(args[i], activeCaller, false)
                else
                    args[i] = unwrapSandboxVal(args[i])
                end
            end
            if isRecording and not inHook then
                inHook = true
                recordTimelineEvent({
                    op = "EXEC_API",
                    className = "VirtualScheduler",
                    target = "VirtualScheduler",
                    key = "ThrottledConnect",
                    argsPreview = safeArgsPreview(unwrapSandboxArgs(...)),
                    valuePreview = "SchedulerConnection",
                    caller = activeCaller,
                })
                inHook = false
            end
            return origThrottledConnect(table.unpack(args, 1, args.n))
        end)
    end

    local stealthGenvView
    local wrappedGetgenv = registerCClosure("getgenv", function()
        return stealthGenvView
    end)

    local TRACED_SHADOW_KEYS = {
        game = true,
        Game = true,
        workspace = true,
        Workspace = true,
        Instance = true,
        RaycastParams = true,
        OverlapParams = true,
        TweenInfo = true,
        typeof = true,
        require = true,
        debug = true,
        Drawing = true,
        request = true,
        http_request = true,
        mousemoverel = true,
        getgenv = true,
        task = true,
        loadstring = true,
        OmniTrace = true,
    }

    local envStore = {}
    pcall(function()
        for bk, bv in next, baseEnv do
            if type(bk) == "string"
                and type(bv) ~= "function"
                and not TRACED_SHADOW_KEYS[bk]
                and execOverrides[bk] == nil
                and bk ~= "_G"
                and bk ~= "shared"
                and rawTypeof(bv) ~= "Instance"
                and not bk:find("^_Omni")
                and not bk:find("^_Kernel")
                and not bk:find("^_VirtualScheduler")
                and not bk:find("^_Adaptive")
            then
                rawset(envStore, bk, bv)
            end
        end
    end)

    local okBaseMt, baseMt = pcall(getmetatable, baseEnv)
    local lockedEnvMt = (okBaseMt and baseMt ~= nil) and baseMt or "The metatable is locked"

    env = setmetatable(envStore, {
        __metatable = lockedEnvMt,
        __index = function(_, k)
            if isolateLineageMode and isRecording then
                local co = origCoroutineTable.running()
                if co and not targetLineageThreads[co] and not ignoredThreads[co] then
                    targetLineageThreads[co] = true
                    threadCallerLabel[co] = callerLabel
                end
            end
            if inLuraphIntegrityScan then
                if k == "loadstring" then
                    inLuraphIntegrityScan = false
                end
                return baseEnv[k]
            end
            if k == "game" or k == "Game" then
                return sandboxGame
            elseif k == "workspace" or k == "Workspace" then
                return sandboxWorkspace
            elseif k == "Instance" then
                return sandboxInstance
            elseif k == "RaycastParams" and sandboxRaycastParams then
                return sandboxRaycastParams
            elseif k == "OverlapParams" and sandboxOverlapParams then
                return sandboxOverlapParams
            elseif k == "TweenInfo" and sandboxTweenInfo then
                return sandboxTweenInfo
            elseif k == "typeof" then
                return wrappedTypeof
            elseif k == "require" then
                return wrappedRequire
            elseif k == "debug" and sandboxDebug then
                return sandboxDebug
            elseif k == "Drawing" and sandboxDrawing then
                return sandboxDrawing
            elseif (k == "request" or k == "http_request") and sandboxRequest then
                return sandboxRequest
            elseif k == "mousemoverel" and sandboxMouseMoveRel then
                return sandboxMouseMoveRel
            elseif k == "getgenv" then
                return wrappedGetgenv
            elseif k == "task" and not hasCompiledLuraph then
                return sandboxTask
            elseif k == "loadstring" then
                return hasCompiledLuraph and baseEnv.loadstring or wrappedLoadstring
            end
            local ov = execOverrides[k]
            if ov ~= nil then
                return ov
            end
            return baseEnv[k]
        end,
        __newindex = function(t, k, v)
            if k ~= "game" and k ~= "Game" and k ~= "workspace" and k ~= "Workspace" then
                rawset(t, k, v)
            end
            baseEnv[k] = v
        end,
    })
    stealthGenvView = env
    omniInternalTables[env] = true
    omniInternalTables[stealthGenvView] = true
    return env, sandboxInstance, wrappedTypeof, wrappedRequire, sandboxRaycastParams, sandboxTweenInfo, sandboxOverlapParams, execOverrides
end
omniInternalClosures[createTracedSandboxEnv] = true

installSandboxGenvHooks = function()
    local callerLabel = recordLabel or "TargetScript"
    local useRawGlobal = (vault.metamethodsInstalled == true)
        or (hookmetamethod ~= nil and Config.DisableMetamethodHooks ~= true and not isAdonisMetamethodDetectorPresent())
    local _, sandboxInstance, wrappedTypeof, wrappedRequire, sandboxRaycastParams, sandboxTweenInfo, sandboxOverlapParams, execOverrides = createTracedSandboxEnv(callerLabel, useRawGlobal)
    local sg = useRawGlobal and nil or wrapSandboxValue(origRawGame, callerLabel)
    local sw = useRawGlobal and nil or wrapSandboxValue(origRawWorkspace, callerLabel)
    local keepProxyTypeof = (not useRawGlobal) or (next(sandboxProxyToReal) ~= nil)
    pcall(function()
        local g = getgenv and getgenv() or _G
        local fe = getfenv and getfenv(0) or nil
        local function setG(k, val)
            g[k] = val
            if fe and fe ~= g then
                rawset(fe, k, nil)
            end
        end
        setG("game", sg)
        setG("Game", sg)
        setG("workspace", sw)
        setG("Workspace", sw)
        setG("Instance", sandboxInstance)
        setG("RaycastParams", sandboxRaycastParams)
        setG("OverlapParams", sandboxOverlapParams)
        setG("TweenInfo", sandboxTweenInfo)
        setG("typeof", keepProxyTypeof and wrappedTypeof or nil)
        setG("require", wrappedRequire)
        for ek, ev in pairs(execOverrides) do
            setG(ek, ev)
        end
        if not useRawGlobal and sg ~= nil and rawget(g, "_OmniCurrentDataModel") == origRawGame then
            g._OmniCurrentDataModel = sg
        elseif useRawGlobal and rawget(g, "_OmniCurrentDataModel") ~= nil and sandboxProxyToReal[rawget(g, "_OmniCurrentDataModel")] == origRawGame then
            g._OmniCurrentDataModel = origRawGame
        end
    end)
end
omniInternalClosures[installSandboxGenvHooks] = true

local proxyAwareTypeof = registerCClosure("typeof", function(...)
    if select("#", ...) == 0 then
        return origTypeofFn()
    end
    local x = ...
    local real = sandboxProxyToReal[x]
    if real ~= nil then
        return origTypeofFn(real)
    end
    return origTypeofFn(...)
end)

local proxyAwareCompareInstances = origCompareInstances and registerCClosure("compareinstances", function(...)
    return origCompareInstances(unwrapSandboxArgs(...))
end) or nil

uninstallSandboxGenvHooks = function(virginMode)
    pcall(function()
        local g = getgenv and getgenv() or _G
        local fe = getfenv and getfenv(0) or nil
        local function restoreG(k, val)
            g[k] = val
            if fe and fe ~= g then
                rawset(fe, k, nil)
            end
        end
        local keepProxyHelpers = (not virginMode) and (next(sandboxProxyToReal) ~= nil)
        restoreG("game", nil)
        restoreG("Game", nil)
        restoreG("workspace", nil)
        restoreG("Workspace", nil)
        restoreG("Instance", nil)
        restoreG("RaycastParams", nil)
        restoreG("OverlapParams", nil)
        restoreG("TweenInfo", nil)
        restoreG("typeof", keepProxyHelpers and proxyAwareTypeof or nil)
        if origRequireFn then
            restoreG("require", origRequireFn)
        end
        if rawget(g, "_OmniCurrentDataModel") ~= nil and sandboxProxyToReal[rawget(g, "_OmniCurrentDataModel")] == origRawGame then
            g._OmniCurrentDataModel = origRawGame
        end
        if origCloneref then
            restoreG("cloneref", origCloneref)
            restoreG("clonereference", origCloneref)
        end
        if origCompareInstances then
            restoreG("compareinstances", keepProxyHelpers and proxyAwareCompareInstances or origCompareInstances)
        end
        if origGethui then restoreG("gethui", origGethui) end
        if vault.origWebSocket then restoreG("WebSocket", vault.origWebSocket) end
        if vault.origFireTouchInterest then restoreG("firetouchinterest", vault.origFireTouchInterest) end
        if vault.origFireClickDetector then restoreG("fireclickdetector", vault.origFireClickDetector) end
        if vault.origFireProximityPrompt then restoreG("fireproximityprompt", vault.origFireProximityPrompt) end
        if vault.origFireSignal then restoreG("firesignal", vault.origFireSignal) end
        if vault.origReplicateSignal then restoreG("replicatesignal", vault.origReplicateSignal) end
        if vault.origGetConnections then restoreG("getconnections", vault.origGetConnections) end
        if vault.origSetHiddenProperty then restoreG("sethiddenproperty", vault.origSetHiddenProperty) end
        if vault.origGetHiddenProperty then restoreG("gethiddenproperty", vault.origGetHiddenProperty) end
        if vault.origSetScriptable then restoreG("setscriptable", vault.origSetScriptable) end
        if vault.origIsScriptable then restoreG("isscriptable", vault.origIsScriptable) end
        if vault.origGetCallbackValue then restoreG("getcallbackvalue", vault.origGetCallbackValue) end
        if vault.origGetNilInstances then restoreG("getnilinstances", vault.origGetNilInstances) end
        if vault.origGetInstances then restoreG("getinstances", vault.origGetInstances) end
        if vault.origGetScripts then restoreG("getscripts", vault.origGetScripts) end
        if vault.origGetRunningScripts then restoreG("getrunningscripts", vault.origGetRunningScripts) end
        if vault.origGetLoadedModules then restoreG("getloadedmodules", vault.origGetLoadedModules) end
        if vault.origGetsenv then restoreG("getsenv", vault.origGetsenv) end
        if vault.origDecompile then restoreG("decompile", vault.origDecompile) end
        if vault.origIsNetworkOwner then restoreG("isnetworkowner", vault.origIsNetworkOwner) end
        if vault.origIsfile then restoreG("isfile", vault.origIsfile) end
        if vault.origReadfile then restoreG("readfile", vault.origReadfile) end
        if vault.origWritefile then restoreG("writefile", vault.origWritefile) end
        if vault.origListfiles then restoreG("listfiles", vault.origListfiles) end
        if vault.origSetfflag then restoreG("setfflag", vault.origSetfflag) end
        if vault.origSetfastflag then restoreG("setfastflag", vault.origSetfastflag) end
        if vault.origGetfflag then restoreG("getfflag", vault.origGetfflag) end
        if vault.origSetfpscap then restoreG("setfpscap", vault.origSetfpscap) end
        if vault.origSetsimulationradius then restoreG("setsimulationradius", vault.origSetsimulationradius) end
        if vault.origIscclosure then restoreG("iscclosure", vault.origIscclosure) end
        if vault.origIslclosure then restoreG("islclosure", vault.origIslclosure) end
        if origThrottledConnect then restoreG("ThrottledConnect", origThrottledConnect) end
    end)
end

-- Ensure clean raw globals before constructing OmniTrace's own HUD
uninstallAllHooks(true, true)

local function instrumentLuraphVmSource(vmSrc)
    -- Anchor 0: Luraph v15.x single-stage dual-factory embedded VM (`,rn=getfenv(),` + unwrapped Prototype 0 factory + coroutine Prototype 1+ factory)
    local envField = #vmSrc > 65536 and vmSrc:sub(1, 131072):match(",([%a_][%w_]*)=getfenv%(%),") or nil
    if envField then
        local mProto0, mProto1 = 0, 0
        local out15 = vmSrc:gsub(
            "([%a_][%w_]*%." .. envField .. ")([^;]-;)(return%s+function%()",
            function(ref, mid, retFn)
                if mProto0 > 0 or #mid > 260 then
                    return nil
                end
                mProto0 = mProto0 + 1
                return "_0(3," .. ref .. ")" .. mid .. retFn
            end
        )
        if mProto0 > 0 then
            out15 = out15:gsub(
                "([%a_][%w_]*%." .. envField .. ")([^;]-;local%s+function%s+[%a_][%w_]*%([^%)]*%)local%s+[^;]-;local%s+function%s+[%a_][%w_]*%(%.%.%.%))",
                function(ref, bodyHead)
                    if mProto1 > 0 or #bodyHead > 520 then
                        return nil
                    end
                    mProto1 = mProto1 + 1
                    return "_0(4," .. ref .. ")" .. bodyHead .. "_0(5);"
                end
            )
        end
        if mProto0 > 0 and mProto1 > 0 then
            return out15, true
        end
    end

    local matched = 0
    -- Anchor 1: Universal protoFactory definition with opaque branch (`(x)[52]=function(b,m,O)local ...;if ... then U=function(...)`)
    local out = vmSrc:gsub(
        "(%(?[%a_][%w_]*%)?%[[%w%.]+%]%s*=%s*function%([%a_][%w_]*,([%a_][%w_]*)[^%)]*%))(local%s+[^;]+;if%s+[^;]-then%s+([%a_][%w_]*)=function%(%.%.%.%))",
        function(sigPrefix, p2, bodyPrefix, fnVar)
            if matched > 0 or #bodyPrefix > 320 then
                return nil
            end
            matched = matched + 1
            return sigPrefix .. "local _isU1=_0(1," .. p2 .. ");" .. bodyPrefix .. "if _isU1 then _isU1=false;_0(2," .. fnVar .. ")end;"
        end
    )
    if matched > 0 then
        return out, true
    end

    -- Anchor 2: Direct protoFactory definition without opaque branch (`(x)[52]=function(b,m,O)local ...;U=function(...)`)
    out = vmSrc:gsub(
        "(%(?[%a_][%w_]*%)?%[[%w%.]+%]%s*=%s*function%([%a_][%w_]*,([%a_][%w_]*)[^%)]*%))(local%s+[^;]+;%s*([%a_][%w_]*)=function%(%.%.%.%))",
        function(sigPrefix, p2, bodyPrefix, fnVar)
            if matched > 0 or #bodyPrefix > 320 then
                return nil
            end
            matched = matched + 1
            return sigPrefix .. "local _isU1=_0(1," .. p2 .. ");" .. bodyPrefix .. "if _isU1 then _isU1=false;_0(2," .. fnVar .. ")end;"
        end
    )
    if matched > 0 then
        return out, true
    end

    -- Anchor 3: Fallback :v() root-upvalue tail return (`return x[52](m,x[26]);end`)
    out = vmSrc:gsub(
        "return%s+%(?([%a_][%w_]*)%)?%[([%w%.]+)%]%(%(?([%a_][%w_]*)%)?,%(?([%a_][%w_]*)%)?%[([%w%.]+)%]%);end",
        function(arr1, slotF, proto0, arr2, slotR)
            if arr1 ~= arr2 or matched > 0 then
                return nil
            end
            matched = matched + 1
            return string.format(
                'do local _f,_r,_d=%s[%s],%s[%s],false;%s[%s]=function(_a,_b,...)local _u=_f(_a,_b,...);if not _d and _b==_r then _d=true;_0(2,_u)end return _u end;for _,_v in next,%s do if type(_v)=="table"and _v~=_r then for _k,_e in next,_v do if _e==_f then _v[_k]=%s[%s]end end end end;return _f(%s,_r);end;end',
                arr1, slotF, arr1, slotR,
                arr1, slotF,
                arr1,
                arr1, slotF,
                proto0
            )
        end
    )
    return out, matched > 0
end
omniInternalClosures[instrumentLuraphVmSource] = true

installStandaloneOneShotLuraphTrap = function(g)
    if vault._fromBootloader == true and vault._supportsTransformSource == true then
        return
    end
    local baseLoadstring = vault.origLoadstring or loadstring
    if type(baseLoadstring) ~= "function" then
        return
    end
    vault.origLoadstring = baseLoadstring
    local curRaw = rawget(g, "loadstring")
    if curRaw ~= nil and cclosureNames[curRaw] == "loadstring" then
        return
    end
    local hadRaw = curRaw ~= nil
    local savedRaw = curRaw
    local restored = false
    local function restoreRawLoadstring()
        if restored then return end
        restored = true
        pcall(rawset, g, "loadstring", hadRaw and savedRaw or nil)
    end
    restoreStandaloneLoadstringTrap = restoreRawLoadstring

    local oneShotTrap
    oneShotTrap = registerCClosure("loadstring", function(...)
        if select("#", ...) == 0 then
            return baseLoadstring()
        end
        local src, chunkname = ...
        if type(src) ~= "string" then
            if src == nil and type(vault.onLuraphIntegrityDone) == "function" then
                restoreRawLoadstring()
                pcall(vault.onLuraphIntegrityDone)
            end
            return baseLoadstring(...)
        end
        local kind = classifyProtectedChunk(src, chunkname)
        if not vault._inCompileLuraphVM and (kind == "luraph_vm" or kind == "luraph_v15") and type(vault.compileLuraphVM) == "function" then
            -- Self-erase back to 100% native C++ loadstring BEFORE Stage 2 Prototype 0 runs
            restoreRawLoadstring()
            if vault._fromBootloader == true and kind == "luraph_vm" then
                return baseLoadstring(...)
            end
            if type(vault.onLuraphChunkCompiled) == "function" then
                pcall(vault.onLuraphChunkCompiled, src, chunkname)
            end
            local okVm, vmFn, vmErr = pcall(vault.compileLuraphVM, baseLoadstring, src, chunkname)
            if okVm and (type(vmFn) == "function" or vmErr ~= nil) then
                return vmFn, vmErr
            end
        elseif kind == "luraph_outer" and type(vault.onLuraphChunkCompiled) == "function" then
            if vault._fromBootloader ~= true then
                pcall(vault.onLuraphChunkCompiled, src, chunkname)
            end
        end
        local patchedSrc = vault.patchSuperflowYieldLoops and vault.patchSuperflowYieldLoops(src) or src
        if patchedSrc ~= src then
            return baseLoadstring(patchedSrc, select(2, ...))
        end
        return baseLoadstring(...)
    end)
    pcall(rawset, g, "loadstring", oneShotTrap)
end
omniInternalClosures[installStandaloneOneShotLuraphTrap] = true

vault.hasActiveScriptProxies = function()
    for _, real in next, sandboxProxyToReal do
        if real ~= origRawGame and real ~= origRawWorkspace then
            return true
        end
    end
    return false
end
omniInternalClosures[vault.hasActiveScriptProxies] = true

armProtectedVmHooksImpl = function(activeLabel, restoreGlobalAfterGate)
    local g = getgenv and getgenv() or _G
    local luraphTracedEnv = nil

    local function makeHandoffController()
        local stage = 0
        local rootUpvals = nil
        local suspendedGlobalEnvForV15 = false
        local suspendedGlobalMmForV15 = false
        local handoffController = function(mode, arg)
            if mode == 1 then
                if stage == 0 then
                    stage = 1
                    rootUpvals = arg
                    return false
                elseif stage == 1 and arg ~= nil and arg == rootUpvals then
                    stage = 2
                    return true
                end
                return false
            elseif mode == 2 then
                local proto1Fn = arg
                if isRecording and setfenv and type(proto1Fn) == "function" then
                    if not luraphTracedEnv then
                        luraphTracedEnv = createTracedSandboxEnv(activeLabel)
                    end
                    local co = origCoroutineTable.running()
                    if co then
                        targetLineageThreads[co] = true
                        threadCallerLabel[co] = activeLabel
                    end
                    pcall(setfenv, proto1Fn, luraphTracedEnv)
                end
                if restoreGlobalAfterGate then
                    origTaskDefer(function()
                        if isRecording and not vault.envHooksInstalled then
                            installAllHooks()
                        end
                    end)
                end
            elseif mode == 3 then
                -- Luraph v15.x Prototype 0 deserialized: suspend getgenv() & metamethod hooks so Prototype 0 runs against 100% virgin globals
                if isRecording then
                    if vault.metamethodsInstalled then
                        suspendedGlobalMmForV15 = true
                        uninstallMetamethodHooks(true)
                    end
                    if vault.envHooksInstalled then
                        suspendedGlobalEnvForV15 = true
                        uninstallSandboxGenvHooks(true)
                        vault.envHooksInstalled = false
                    end
                    if suspendedGlobalEnvForV15 or suspendedGlobalMmForV15 then
                        origTaskDefer(function()
                            if suspendedGlobalMmForV15 then
                                suspendedGlobalMmForV15 = false
                                if isRecording or next(sandboxProxyToReal) ~= nil then
                                    installMetamethodHooks()
                                end
                            end
                            if suspendedGlobalEnvForV15 then
                                suspendedGlobalEnvForV15 = false
                                if isRecording and not vault.envHooksInstalled then
                                    installAllHooks()
                                end
                            end
                        end)
                    end
                end
                return arg
            elseif mode == 4 then
                -- Luraph v15.x Prototype 1+ deserialized: bind traced capability-membrane environment directly to Prototype 1+ upvalue
                if not isRecording then
                    return arg
                end
                if not luraphTracedEnv then
                    luraphTracedEnv = createTracedSandboxEnv(activeLabel)
                end
                return luraphTracedEnv
            elseif mode == 5 then
                -- Luraph v15.x Prototype 1+ first instruction (Prototype 0 integrity sweep complete): register lineage & restore global hooks
                if isRecording then
                    local co = origCoroutineTable.running()
                    if co then
                        targetLineageThreads[co] = true
                        threadCallerLabel[co] = activeLabel
                    end
                end
                if suspendedGlobalMmForV15 then
                    suspendedGlobalMmForV15 = false
                    if isRecording or next(sandboxProxyToReal) ~= nil then
                        installMetamethodHooks()
                    end
                end
                if suspendedGlobalEnvForV15 or restoreGlobalAfterGate then
                    suspendedGlobalEnvForV15 = false
                    if isRecording and not vault.envHooksInstalled then
                        installAllHooks()
                    end
                end
                return false
            end
            return false
        end
        omniInternalClosures[handoffController] = true
        return handoffController
    end
    omniInternalClosures[makeHandoffController] = true

    vault._bindLuraphV15 = function(factoryFn)
        if type(factoryFn) ~= "function" then
            return function() end
        end
        local okBind, vmEntry = pcall(factoryFn, makeHandoffController())
        if okBind and type(vmEntry) == "function" then
            return vmEntry
        end
        return function() end
    end
    omniInternalClosures[vault._bindLuraphV15] = true

    vault.transformProtectedSource = function(src)
        local tx = vault.patchSuperflowYieldLoops and vault.patchSuperflowYieldLoops(src) or src
        if isRecording and not vault._inCompileLuraphVM and type(tx) == "string" and classifyProtectedChunk(tx, nil) == "luraph_v15" then
            local instrumented, didMatch = instrumentLuraphVmSource(tx)
            if didMatch then
                return "return (loadstring('--[[@omnitrace_vault]]')()._bindLuraphV15)(function(_0)return function(...)" .. instrumented .. "\nend end)(...)"
            end
        end
        return tx
    end
    omniInternalClosures[vault.transformProtectedSource] = true

    vault.compileLuraphVM = function(rawLoadstringFn, vmSrc, chunkname)
        if not isRecording or type(vmSrc) ~= "string" then
            return rawLoadstringFn(vmSrc, chunkname)
        end
        local effectiveChunkname = classifyProtectedChunk(vmSrc, chunkname) == "luraph_v15" and nil or chunkname
        vault._inCompileLuraphVM = true
        local instrumented, didMatch = instrumentLuraphVmSource(vmSrc)
        if not didMatch then
            vault._inCompileLuraphVM = false
            origTaskDefer(function()
                if isRecording and not vault.envHooksInstalled then
                    installAllHooks()
                end
            end)
            return rawLoadstringFn(vmSrc, chunkname)
        end

        local handoffController = makeHandoffController()

        -- Lexical upvalue factory (`_0`) keeps internal line numbers unchanged, stack depth unchanged, and zero keys in getgenv()
        local factorySrc = "return function(_0)return function(...)" .. instrumented .. "\nend end"
        local factoryFn = rawLoadstringFn(factorySrc, effectiveChunkname)
        vault._inCompileLuraphVM = false
        if not factoryFn then
            return rawLoadstringFn(vmSrc, chunkname)
        end
        local okBind, vmEntry = pcall(factoryFn, handoffController)
        if not okBind or type(vmEntry) ~= "function" then
            return rawLoadstringFn(vmSrc, chunkname)
        end
        return vmEntry
    end

    vault.onLuraphChunkCompiled = function(chunkSrc, chunkName)
        if not isRecording then
            return
        end
        local kind = classifyProtectedChunk(chunkSrc, chunkName)
        if kind == "luraph_outer" or kind == "luraph_vm" then
            if not vault.hasActiveScriptProxies() then
                uninstallAllHooks(true, true)
                if kind == "luraph_outer" then
                    installStandaloneOneShotLuraphTrap(g)
                end
                if restoreGlobalAfterGate then
                    origTaskDefer(function()
                        if isRecording and not vault.envHooksInstalled then
                            installAllHooks()
                        end
                    end)
                end
            elseif vault.metamethodsInstalled then
                uninstallMetamethodHooks(true)
                origTaskDefer(function()
                    if isRecording or next(sandboxProxyToReal) ~= nil then
                        installMetamethodHooks()
                    end
                end)
            end
        elseif vault.metamethodsInstalled then
            uninstallMetamethodHooks(true)
            origTaskDefer(function()
                if isRecording or next(sandboxProxyToReal) ~= nil then
                    installMetamethodHooks()
                end
            end)
        end
    end

    vault.onLuraphIntegrityDone = function()
        if isRecording and (restoreGlobalAfterGate or not luraphTracedEnv) then
            installAllHooks()
        end
    end
end
omniInternalClosures[armProtectedVmHooksImpl] = true

local function recordAndExecute(sourceOrUrl, customLabel)
    if type(sourceOrUrl) ~= "string" or sourceOrUrl:sub(1, 256):match("^%s*$") and #sourceOrUrl < 256 then
        return false, "Empty script or URL"
    end

    local head = sourceOrUrl:sub(1, 256):match("^%s*(.-)%s*$") or ""
    local label = customLabel or (head:sub(1, 48):gsub("[\r\n]", " "))
    resetTraceBuffers(label, Config.IsolateLineageOnExec)

    -- Resolve raw URL if user pasted an http(s):// link directly
    local codeToRun = sourceOrUrl
    if #sourceOrUrl < 2048 then
        local trimmed = sourceOrUrl:match("^%s*(.-)%s*$")
        if trimmed and trimmed:match("^https?://") then
            codeToRun = string.format("loadstring(game:HttpGet(%q))()", trimmed)
        end
    end

    local g = getgenv and getgenv() or _G
    local llow = label:lower()
    if (llow:find("taskmanager", 1, true) or codeToRun:find("_KernelTaskManagerUnifiedCleanUp", 1, true)) and type(g._KernelTaskManagerUnifiedCleanUp) == "function" then
        pcall(g._KernelTaskManagerUnifiedCleanUp)
    end
    if (llow:find("doors", 1, true) or codeToRun:find("_OmniDoorsProtocolUnload", 1, true)) and type(g._OmniDoorsProtocolUnload) == "function" then
        local savedSnap = g._OmniResumeClosetSnapshot
        pcall(g._OmniDoorsProtocolUnload)
        if savedSnap and not g._OmniResumeClosetSnapshot then
            g._OmniResumeClosetSnapshot = savedSnap
        end
    end
    if (llow:find("closet", 1, true) or codeToRun:find("_BetterClosetsUnload", 1, true)) and type(g._BetterClosetsUnload) == "function" then
        pcall(g._BetterClosetsUnload)
    end
    if (llow:find("titanfall", 1, true) or codeToRun:find("_TitanfallMovementCleanup", 1, true)) and type(g._TitanfallMovementCleanup) == "function" then
        pcall(g._TitanfallMovementCleanup)
    end

    isRecording = true
    if rawget(g, "_OmniSecurityGateEnabled") ~= nil and not vault.hadSavedSecurityGate then
        vault.savedSecurityGate = g._OmniSecurityGateEnabled
        vault.hadSavedSecurityGate = true
        g._OmniSecurityGateEnabled = false
    end

    -- Cloak `getgenv().OmniTrace` during active isolated execution so `pairs(getgenv())` exposes zero tracer keys
    pcall(rawset, g, "OmniTrace", nil)

    armProtectedVmHooks(label, false)

    local chunkKind = classifyProtectedChunk(codeToRun, nil)
    local isLuraphV15Direct = (chunkKind == "luraph_v15")
    local isActualLuraph = (chunkKind == "luraph_outer" or chunkKind == "luraph_vm" or isLuraphV15Direct)
    local isProtectedVm = (isActualLuraph or chunkKind == "superflow_vm")
    local hadLiveProxies = vault.hasActiveScriptProxies()
    if (chunkKind == "luraph_outer" or chunkKind == "luraph_vm") and not hadLiveProxies then
        uninstallAllHooks(true, true)
        installStandaloneOneShotLuraphTrap(g)
    else
        installAllHooks()
    end
    if isProtectedVm and (not isActualLuraph or hadLiveProxies) and vault.metamethodsInstalled then
        uninstallMetamethodHooks(true)
        origTaskDefer(function()
            if isRecording or next(sandboxProxyToReal) ~= nil then
                installMetamethodHooks()
            end
        end)
    elseif label:lower():find("taskmanager", 1, true) then
        g._KernelTaskManagerDataModel = g.game
    end

    local rootCo = coroutine.create(function()
        local rawCompiler = (not isActualLuraph and type(g._KernelOrigLoadstring) == "function") and g._KernelOrigLoadstring or loadstring
        local fn, compileErr
        if isLuraphV15Direct and type(vault.compileLuraphVM) == "function" then
            fn, compileErr = vault.compileLuraphVM(g._KernelOrigLoadstring or vault.origLoadstring or rawCompiler, codeToRun, "=" .. label)
        else
            fn, compileErr = rawCompiler(codeToRun, "=" .. label)
        end
        if not fn then
            recordTimelineEvent({
                op = "COMPILE_ERROR",
                className = "Loadstring",
                target = label,
                key = "loadstring",
                valuePreview = tostring(compileErr),
                caller = label,
            })
            return
        end
        if not isActualLuraph and setfenv and type(fn) == "function" then
            local tracedEnv = createTracedSandboxEnv(label)
            pcall(setfenv, fn, tracedEnv)
        end
        local ok, runtimeErr = xpcall(fn, function(e)
            return debug.traceback(tostring(e), 2)
        end)
        if not ok then
            recordTimelineEvent({
                op = "SCRIPT_ERROR",
                className = "Coroutine",
                target = label,
                key = "xpcall",
                valuePreview = tostring(runtimeErr),
                caller = label,
            })
        end
    end)

    targetLineageThreads[rootCo] = true
    threadCallerLabel[rootCo] = label
    refreshHudFn()

    origTaskSpawn(rootCo)
    return true, rootCo
end

omniTracePublicApi = {
    Start = startRecording,
    Stop = stopRecording,
    RecordAndExecute = recordAndExecute,
    GetLastReport = function() return lastExportedReport end,
    IsRecording = function() return isRecording end,
    GetTimelineCount = function() return #timelineEvents end,
    GetTimelineSlice = function(startIdx, endIdx)
        local out = {}
        local s = math.max(1, startIdx or 1)
        local e = math.min(#timelineEvents, endIdx or #timelineEvents)
        for i = s, e do
            local ev = timelineEvents[i]
            if ev then
                out[#out + 1] = {
                    op = ev.op,
                    className = ev.className,
                    target = ev.targetInst and safeInstancePath(ev.targetInst) or tostring(ev.target or ev.className or "Instance"),
                    key = ev.key,
                    argsPreview = ev.argsPreview,
                    valuePreview = ev.valuePreview,
                }
            end
        end
        return out
    end,
    Mark = function(featureName, detailStr)
        recordTimelineEvent({
            op = "FEATURE_MARKER",
            className = "UI_Feature",
            target = tostring(featureName or "Feature"),
            key = "Toggle",
            argsPreview = tostring(featureName or ""),
            valuePreview = tostring(detailStr or ""),
            caller = "OmniTrace.Exerciser",
        })
    end,
    SaveConfig = saveAutoBootConfig,
    SetAutoBoot = function(enabled, opts)
        Config.AutoBootRecord = (enabled == true)
        if type(opts) == "table" then
            if type(opts.traceBootScripts) == "boolean" then Config.AutoBootTraceBootScripts = opts.traceBootScripts end
            if type(opts.stopOnKick) == "boolean" then Config.AutoBootStopOnKick = opts.stopOnKick end
            if type(opts.blockKicks) == "boolean" then Config.AutoBootBlockKicks = opts.blockKicks end
            if type(opts.maxDurationSec) == "number" then Config.AutoBootMaxDurationSec = opts.maxDurationSec end
        end
        saveAutoBootConfig()
        refreshHudFn()
    end,
    SetAutoSaveOnKick = function(enabled)
        Config.AutoSaveOnKick = (enabled == true)
        saveAutoBootConfig()
        refreshHudFn()
    end,
    Config = Config,
}
vault.publicApi = omniTracePublicApi
genv.OmniTrace = omniTracePublicApi
if getgenv then
    getgenv().OmniTrace = omniTracePublicApi
end

-- ============================================================================
-- 9. Shift + F6 In-Game HUD (Unified Omni Dark Theme)
-- Scoped inside an isolated IIFE so UI widget locals allocate in their own
-- Luau prototype register frame instead of consuming main-chunk registers.
-- ============================================================================
;(function()

-- Sweep any orphaned HUD from an interrupted reload before creating the active HUD
pcall(function()
    local lp = getLocalPlayer()
    local roots = { (origGethui and origGethui()) or nil, CoreGui, lp and lp:FindFirstChild("PlayerGui") }
    for _, r in ipairs(roots) do
        if r then
            for _, child in ipairs(r:GetChildren()) do
                if child.Name == "OmniTrace_HUD" then
                    pcall(function() child:Destroy() end)
                end
            end
        end
    end
end)

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "OmniTrace_HUD"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
pcall(function()
    ScreenGui.Parent = (origGethui and origGethui()) or CoreGui
end)
if not ScreenGui.Parent then
    origTaskSpawn(function()
        local lp = getLocalPlayer()
        while not lp and ScreenGui and ScreenGui.Parent == nil do
            task.wait(0.1)
            lp = getLocalPlayer()
        end
        if lp and ScreenGui and not ScreenGui.Parent then
            pcall(function()
                ScreenGui.Parent = lp:WaitForChild("PlayerGui", 5)
            end)
        end
    end)
end

local MainWin = Instance.new("Frame")
MainWin.Name = "MainWindow"
MainWin.Size = UDim2.new(0, 780, 0, 490)
MainWin.Position = UDim2.new(0.5, -390, 0.5, -245)
MainWin.BackgroundColor3 = Color3.fromRGB(14, 16, 22)
MainWin.BorderSizePixel = 0
MainWin.Active = true
MainWin.Draggable = true
MainWin.Visible = false
MainWin.Parent = ScreenGui

local WinCorner = Instance.new("UICorner")
WinCorner.CornerRadius = UDim.new(0, 8)
WinCorner.Parent = MainWin

local WinStroke = Instance.new("UIStroke")
WinStroke.Color = Color3.fromRGB(45, 52, 68)
WinStroke.Thickness = 1.2
WinStroke.Parent = MainWin

-- Header Bar
local Header = Instance.new("Frame")
Header.Size = UDim2.new(1, 0, 0, 38)
Header.BackgroundColor3 = Color3.fromRGB(19, 22, 30)
Header.BorderSizePixel = 0
Header.Parent = MainWin

local HeaderCorner = Instance.new("UICorner")
HeaderCorner.CornerRadius = UDim.new(0, 8)
HeaderCorner.Parent = Header

local TitleLbl = Instance.new("TextLabel")
TitleLbl.Size = UDim2.new(1, -180, 1, 0)
TitleLbl.Position = UDim2.new(0, 14, 0, 0)
TitleLbl.BackgroundTransparency = 1
TitleLbl.Font = Enum.Font.GothamBold
TitleLbl.TextSize = 13
TitleLbl.TextXAlignment = Enum.TextXAlignment.Left
TitleLbl.TextColor3 = Color3.fromRGB(235, 240, 250)
TitleLbl.Text = "🔍 OMNITRACE — OBFUSCATED SCRIPT BEHAVIORAL RECORDER"
TitleLbl.Parent = Header

local ShortcutBadge = Instance.new("TextLabel")
ShortcutBadge.Size = UDim2.new(0, 76, 0, 22)
ShortcutBadge.Position = UDim2.new(1, -118, 0.5, -11)
ShortcutBadge.BackgroundColor3 = Color3.fromRGB(30, 36, 50)
ShortcutBadge.Font = Enum.Font.GothamSemibold
ShortcutBadge.TextSize = 11
ShortcutBadge.TextColor3 = Color3.fromRGB(130, 190, 255)
ShortcutBadge.Text = "Shift + F6"
ShortcutBadge.Parent = Header
Instance.new("UICorner", ShortcutBadge).CornerRadius = UDim.new(0, 5)

local CloseBtn = Instance.new("TextButton")
CloseBtn.Size = UDim2.new(0, 28, 0, 24)
CloseBtn.Position = UDim2.new(1, -34, 0.5, -12)
CloseBtn.BackgroundColor3 = Color3.fromRGB(38, 24, 30)
CloseBtn.Font = Enum.Font.GothamBold
CloseBtn.TextSize = 12
CloseBtn.TextColor3 = Color3.fromRGB(255, 110, 110)
CloseBtn.Text = "X"
CloseBtn.Parent = Header
Instance.new("UICorner", CloseBtn).CornerRadius = UDim.new(0, 5)

local isHudOpen = false
local function disableShiftLockIfActive()
    origTaskSpawn(function()
        pcall(function()
            local ugs = UserSettings():GetService("UserGameSettings")
            if ugs and ugs.RotationType == Enum.RotationType.CameraRelative then
                ugs.RotationType = Enum.RotationType.MovementRelative
            end
        end)
        pcall(function()
            UserInputService.MouseBehavior = Enum.MouseBehavior.Default
            UserInputService.MouseIconEnabled = true
        end)
    end)
end
genv.DisableOmniShiftLock = disableShiftLockIfActive

local function setOmniTraceCursorUnlock(active)
    pcall(function() RunService:UnbindFromRenderStep("OmniTraceCursorUnlock") end)
    if active then
        disableShiftLockIfActive()
        origTaskDefer(disableShiftLockIfActive)
        pcall(function()
            RunService:BindToRenderStep("OmniTraceCursorUnlock", Enum.RenderPriority.Last.Value, function()
                if not isHudOpen then
                    pcall(function() RunService:UnbindFromRenderStep("OmniTraceCursorUnlock") end)
                    return
                end
                pcall(function()
                    if UserInputService.MouseBehavior ~= Enum.MouseBehavior.Default then
                        UserInputService.MouseBehavior = Enum.MouseBehavior.Default
                    end
                    if not UserInputService.MouseIconEnabled then
                        UserInputService.MouseIconEnabled = true
                    end
                end)
            end)
        end)
    end
end

CloseBtn.MouseButton1Click:Connect(function()
    isHudOpen = false
    MainWin.Visible = false
    setOmniTraceCursorUnlock(false)
end)

-- Metric Cards Strip
local MetricsBar = Instance.new("Frame")
MetricsBar.Size = UDim2.new(1, -24, 0, 48)
MetricsBar.Position = UDim2.new(0, 12, 0, 46)
MetricsBar.BackgroundTransparency = 1
MetricsBar.Parent = MainWin

local function createMetricCard(idx, title)
    local card = Instance.new("Frame")
    card.Size = UDim2.new(0.25, -6, 1, 0)
    card.Position = UDim2.new((idx - 1) * 0.25, (idx - 1) * 2, 0, 0)
    card.BackgroundColor3 = Color3.fromRGB(20, 24, 34)
    card.BorderSizePixel = 0
    card.Parent = MetricsBar
    Instance.new("UICorner", card).CornerRadius = UDim.new(0, 6)

    local tLbl = Instance.new("TextLabel")
    tLbl.Size = UDim2.new(1, -16, 0, 16)
    tLbl.Position = UDim2.new(0, 8, 0, 5)
    tLbl.BackgroundTransparency = 1
    tLbl.Font = Enum.Font.GothamBold
    tLbl.TextSize = 10
    tLbl.TextXAlignment = Enum.TextXAlignment.Left
    tLbl.TextColor3 = Color3.fromRGB(135, 148, 170)
    tLbl.Text = title
    tLbl.Parent = card

    local vLbl = Instance.new("TextLabel")
    vLbl.Size = UDim2.new(1, -16, 0, 22)
    vLbl.Position = UDim2.new(0, 8, 0, 21)
    vLbl.BackgroundTransparency = 1
    vLbl.Font = Enum.Font.GothamBold
    vLbl.TextSize = 13
    vLbl.TextXAlignment = Enum.TextXAlignment.Left
    vLbl.TextColor3 = Color3.fromRGB(240, 245, 255)
    vLbl.Text = "IDLE"
    vLbl.Parent = card

    return vLbl
end

local StatusValLbl = createMetricCard(1, "RECORDER STATUS")
local TimelineValLbl = createMetricCard(2, "TIMELINE ACTIONS")
local LoopsValLbl = createMetricCard(3, "COALESCED LOOPS")
local NetworkValLbl = createMetricCard(4, "REMOTES / HTTP / SHIELDS")

-- Controls Bar
local CtrlBar = Instance.new("Frame")
CtrlBar.Size = UDim2.new(1, -24, 0, 32)
CtrlBar.Position = UDim2.new(0, 12, 0, 102)
CtrlBar.BackgroundTransparency = 1
CtrlBar.Parent = MainWin

local function makeBtn(text, posX, width, bgColor, txtColor)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, width, 1, 0)
    b.Position = UDim2.new(0, posX, 0, 0)
    b.BackgroundColor3 = bgColor
    b.BorderSizePixel = 0
    b.Font = Enum.Font.GothamBold
    b.TextSize = 11
    b.TextColor3 = txtColor or Color3.fromRGB(240, 245, 255)
    b.Text = text
    b.Parent = CtrlBar
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 5)
    return b
end

local RecToggleBtn = makeBtn("● REC ALL", 0, 102, Color3.fromRGB(190, 42, 52))
local AutoBootBtn = makeBtn(Config.AutoBootRecord and "Auto-Boot: ON" or "Auto-Boot: OFF", 106, 108, Config.AutoBootRecord and Color3.fromRGB(26, 58, 44) or Color3.fromRGB(58, 28, 32), Config.AutoBootRecord and Color3.fromRGB(110, 255, 150) or Color3.fromRGB(240, 245, 255))
local ExecClipBtn = makeBtn("▶ Rec & Run Clip", 218, 136, Color3.fromRGB(32, 96, 175))
local WebhookShieldBtn = makeBtn("Webhooks: ON", 358, 112, Color3.fromRGB(26, 58, 44), Color3.fromRGB(110, 255, 150))
local KickShieldBtn = makeBtn("Anti-Kick: ON", 474, 106, Color3.fromRGB(26, 58, 44), Color3.fromRGB(110, 255, 150))
local KickSaveBtn = makeBtn(Config.AutoSaveOnKick and "KickSave: ON" or "KickSave: OFF", 584, 104, Config.AutoSaveOnKick and Color3.fromRGB(26, 58, 44) or Color3.fromRGB(58, 28, 32), Config.AutoSaveOnKick and Color3.fromRGB(110, 255, 150) or Color3.fromRGB(240, 245, 255))
local CopyPathBtn = makeBtn("Copy", 692, 64, Color3.fromRGB(38, 44, 62))

-- Filter Chips Bar
local FilterBar = Instance.new("Frame")
FilterBar.Size = UDim2.new(1, -24, 0, 26)
FilterBar.Position = UDim2.new(0, 12, 0, 140)
FilterBar.BackgroundTransparency = 1
FilterBar.Parent = MainWin

local currentFilter = "ALL"
local FILTER_MODES = {
    { id = "ALL",     label = "All Timeline" },
    { id = "LOOPS",   label = "Loops (Hz)" },
    { id = "WRITES",  label = "Writes (__newindex)" },
    { id = "REMOTES", label = "Remotes" },
    { id = "HTTP",    label = "HTTP & Shields" },
    { id = "DRAW",    label = "Drawing / ESP" },
}
local filterBtns = {}

-- Main Content Split: Left Event List (58%) + Right Detail Inspector (42%)
local ListContainer = Instance.new("ScrollingFrame")
ListContainer.Size = UDim2.new(0.58, -16, 1, -184)
ListContainer.Position = UDim2.new(0, 12, 0, 172)
ListContainer.BackgroundColor3 = Color3.fromRGB(18, 21, 30)
ListContainer.BorderSizePixel = 0
ListContainer.ScrollBarThickness = 5
ListContainer.CanvasSize = UDim2.new(0, 0, 0, 0)
ListContainer.Parent = MainWin
Instance.new("UICorner", ListContainer).CornerRadius = UDim.new(0, 6)

local ListLayout = Instance.new("UIListLayout")
ListLayout.Padding = UDim.new(0, 2)
ListLayout.SortOrder = Enum.SortOrder.LayoutOrder
ListLayout.Parent = ListContainer

local DetailFrame = Instance.new("Frame")
DetailFrame.Size = UDim2.new(0.42, -16, 1, -184)
DetailFrame.Position = UDim2.new(0.58, 4, 0, 172)
DetailFrame.BackgroundColor3 = Color3.fromRGB(18, 21, 30)
DetailFrame.BorderSizePixel = 0
DetailFrame.Parent = MainWin
Instance.new("UICorner", DetailFrame).CornerRadius = UDim.new(0, 6)

local DetailText = Instance.new("TextBox")
DetailText.Size = UDim2.new(1, -16, 1, -16)
DetailText.Position = UDim2.new(0, 8, 0, 8)
DetailText.BackgroundTransparency = 1
DetailText.ClearTextOnFocus = false
DetailText.TextEditable = false
DetailText.MultiLine = true
DetailText.TextWrapped = true
DetailText.Font = Enum.Font.Code
DetailText.TextSize = 12
DetailText.TextXAlignment = Enum.TextXAlignment.Left
DetailText.TextYAlignment = Enum.TextYAlignment.Top
DetailText.TextColor3 = Color3.fromRGB(215, 225, 240)
DetailText.Text = "Press [● REC ALL] or [▶ Record & Run Clipboard] to trace an obfuscated script.\n\nWhen you press [■ STOP & SAVE], OmniTrace writes:\n• workspace/OmniTrace_Latest.json\n• workspace/OmniTrace_Report.md\n\nThen just ask Gemini: \"what did this obfuscated script just do?\""
DetailText.Parent = DetailFrame

local rowPool = {}
local rowPoolItems = {}
omniInternalTables[rowPool] = true
omniInternalTables[rowPoolItems] = true
omniInternalTables[filterBtns] = true
omniInternalTables[Config] = true
omniInternalTables[timelineEvents] = true
omniInternalTables[coalescedMap] = true
omniInternalTables[coalescedList] = true
omniInternalTables[writeCountByKey] = true
omniInternalTables[servicesUsedSet] = true
omniInternalTables[ignoredThreads] = true
omniInternalTables[knownAllowedThreads] = true
omniInternalTables[targetLineageThreads] = true
omniInternalTables[threadCallerLabel] = true
omniInternalTables[ignoredClosures] = true
omniInternalTables[allowedClosures] = true
omniInternalTables[omniInternalClosures] = true
omniInternalTables[omniInternalTables] = true
omniInternalTables[Connections] = true
omniInternalTables[sandboxProxyToReal] = true
omniInternalTables[sandboxRealToProxy] = true
omniInternalTables[sandboxMethodCache] = true
omniInternalTables[cclosureNames] = true
omniInternalTables[rawFnUnwrapCache] = true

local function getOrCreateRow(idx)
    local row = rowPool[idx]
    if not row then
        row = origInstanceNew("TextButton")
        row.Size = UDim2.new(1, -6, 0, 22)
        row.BackgroundColor3 = Color3.fromRGB(24, 28, 40)
        row.BorderSizePixel = 0
        row.Font = Enum.Font.Code
        row.TextSize = 11
        row.TextXAlignment = Enum.TextXAlignment.Left
        row.TextTruncate = Enum.TextTruncate.AtEnd
        row.TextColor3 = Color3.fromRGB(225, 232, 245)
        row.Parent = unwrapSandboxVal(ListContainer)
        origInstanceNew("UICorner", row).CornerRadius = UDim.new(0, 4)
        row.MouseButton1Click:Connect(function()
            local it = rowPoolItems[idx]
            if not it then return end
            local prevInHook = inHook
            inHook = true
            local resolvedTarget = it.targetInst and safeInstancePath(it.targetInst) or tostring(it.target)
            if it.targetInst and it.targetSuffix then
                resolvedTarget = resolvedTarget .. tostring(it.targetSuffix)
            end
            DetailText.Text = string.format(
                "Operation: %s\nTarget:    %s\nKey/Method:%s\nArgs:      %s\nValue/Res: %s\nCaller:    %s\nCount:     %s",
                tostring(it.op),
                resolvedTarget,
                tostring(it.key),
                tostring(it.argsPreview or it.sampleArgs or ""),
                tostring(it.valuePreview or it.sampleResult or ""),
                tostring(it.caller or ""),
                tostring(it.count or 1)
            )
            inHook = prevInHook
        end)
        rowPool[idx] = row
    end
    row.LayoutOrder = idx
    row.Visible = true
    return row
end
omniInternalClosures[getOrCreateRow] = true
omniInternalClosures[disableShiftLockIfActive] = true
omniInternalClosures[setOmniTraceCursorUnlock] = true

refreshHudFn = function()
    local prevInHook = inHook
    inHook = true
    pcall(function()
        if isRecording then
            local elapsed = os.clock() - recordStartClock
            StatusValLbl.Text = string.format("● REC (%.1fs)", elapsed)
            StatusValLbl.TextColor3 = Color3.fromRGB(255, 95, 95)
            RecToggleBtn.Text = "■ STOP & SAVE"
            RecToggleBtn.BackgroundColor3 = Color3.fromRGB(220, 120, 30)
        else
            local dur = recordStopClock > recordStartClock and (recordStopClock - recordStartClock) or 0
            StatusValLbl.Text = dur > 0 and string.format("SAVED (%.1fs)", dur) or "READY"
            StatusValLbl.TextColor3 = Color3.fromRGB(110, 255, 150)
            RecToggleBtn.Text = "● REC ALL"
            RecToggleBtn.BackgroundColor3 = Color3.fromRGB(190, 42, 52)
        end
        AutoBootBtn.Text = Config.AutoBootRecord and "Auto-Boot: ON" or "Auto-Boot: OFF"
        AutoBootBtn.BackgroundColor3 = Config.AutoBootRecord and Color3.fromRGB(26, 58, 44) or Color3.fromRGB(58, 28, 32)
        AutoBootBtn.TextColor3 = Config.AutoBootRecord and Color3.fromRGB(110, 255, 150) or Color3.fromRGB(240, 245, 255)
        WebhookShieldBtn.Text = Config.BlockWebhooks and "Webhooks: ON" or "Webhooks: OFF"
        WebhookShieldBtn.BackgroundColor3 = Config.BlockWebhooks and Color3.fromRGB(26, 58, 44) or Color3.fromRGB(58, 28, 32)
        KickShieldBtn.Text = Config.BlockKicks and "Anti-Kick: ON" or "Anti-Kick: OFF"
        KickShieldBtn.BackgroundColor3 = Config.BlockKicks and Color3.fromRGB(26, 58, 44) or Color3.fromRGB(58, 28, 32)
        if not isRecording and vault.lastKickInfo and not vault.lastKickInfo.blocked then
            StatusValLbl.Text = "KICK SAVED"
            StatusValLbl.TextColor3 = Color3.fromRGB(255, 175, 70)
        end
        KickSaveBtn.Text = Config.AutoSaveOnKick and "KickSave: ON" or "KickSave: OFF"
        KickSaveBtn.BackgroundColor3 = Config.AutoSaveOnKick and Color3.fromRGB(26, 58, 44) or Color3.fromRGB(58, 28, 32)
        KickSaveBtn.TextColor3 = Config.AutoSaveOnKick and Color3.fromRGB(110, 255, 150) or Color3.fromRGB(240, 245, 255)

        TimelineValLbl.Text = string.format("%d events", #timelineEvents)
        LoopsValLbl.Text = string.format("%d loops (%d hits)", #coalescedList, totalRawHits)
        NetworkValLbl.Text = string.format("%d Rem | %d HTTP | %d Blk", remoteCallCount, httpCallCount, blockedWebhookCount + blockedKickCount)

        if not isHudOpen then
            return
        end

        local items = {}
        if currentFilter == "LOOPS" then
            for i = 1, math.min(120, #coalescedList) do
                items[#items + 1] = coalescedList[i]
            end
        else
            for i = #timelineEvents, 1, -1 do
                local ev = timelineEvents[i]
                local match = (currentFilter == "ALL")
                    or (currentFilter == "WRITES" and ev.op == "NEWINDEX")
                    or (currentFilter == "REMOTES" and ev.op == "REMOTE_CALL")
                    or (currentFilter == "HTTP" and (ev.op == "HTTP_REQUEST" or ev.op == "BLOCKED_WEBHOOK" or ev.op == "BLOCKED_KICK"))
                    or (currentFilter == "DRAW" and ev.op == "DRAWING_NEW")
                if match then
                    items[#items + 1] = ev
                    if #items >= 120 then break end
                end
            end
        end

        for i = 1, #items do
            local it = items[i]
            rowPoolItems[i] = it
            local row = getOrCreateRow(i)
            if currentFilter == "LOOPS" then
                row.Text = string.format(" [x%d] [%s] %s.%s -> %s", it.count or 1, tostring(it.op), tostring(it.target), tostring(it.key), tostring(it.sampleResult or ""))
            else
                local dispTarget = it.targetInst and safeInstancePath(it.targetInst) or tostring(it.target or it.className or "Instance")
                if it.targetInst and it.targetSuffix then
                    dispTarget = dispTarget .. tostring(it.targetSuffix)
                end
                row.Text = string.format(" @%.2fs [%s] %s.%s (%s)", it.clock or 0, tostring(it.op), dispTarget, tostring(it.key), tostring(it.valuePreview or it.argsPreview or ""))
            end
        end

        for i = #items + 1, #rowPool do
            rowPool[i].Visible = false
            rowPoolItems[i] = nil
        end
        ListContainer.CanvasSize = UDim2.new(0, 0, 0, #items * 24)
    end)
    inHook = prevInHook
end
omniInternalClosures[refreshHudFn] = true

for idx, mode in ipairs(FILTER_MODES) do
    local fb = Instance.new("TextButton")
    fb.Size = UDim2.new(0, 120, 1, 0)
    fb.Position = UDim2.new(0, (idx - 1) * 124, 0, 0)
    fb.BackgroundColor3 = (mode.id == currentFilter) and Color3.fromRGB(42, 88, 165) or Color3.fromRGB(24, 28, 40)
    fb.BorderSizePixel = 0
    fb.Font = Enum.Font.GothamSemibold
    fb.TextSize = 11
    fb.TextColor3 = Color3.fromRGB(230, 238, 250)
    fb.Text = mode.label
    fb.Parent = FilterBar
    Instance.new("UICorner", fb).CornerRadius = UDim.new(0, 5)
    filterBtns[mode.id] = fb

    fb.MouseButton1Click:Connect(function()
        currentFilter = mode.id
        for id, btn in pairs(filterBtns) do
            btn.BackgroundColor3 = (id == currentFilter) and Color3.fromRGB(42, 88, 165) or Color3.fromRGB(24, 28, 40)
        end
        refreshHudFn()
    end)
end

RecToggleBtn.MouseButton1Click:Connect(function()
    if isRecording then
        local rep = stopRecording()
        if rep then
            DetailText.Text = string.format(
                "Trace exported to:\n• workspace/OmniTrace_Latest.json\n• workspace/OmniTrace_Report.md\n\nCapabilities Detected:\n• %s\n\nTimeline Events: %d\nCoalesced Loops: %d\nBlocked Webhooks: %d",
                table.concat(rep.detectedCapabilities or {}, "\n• "),
                rep.summary.timelineEventCount,
                rep.summary.coalescedLoopCount,
                rep.summary.blockedWebhookCount
            )
        end
    else
        startRecording({ label = "Manual Live Capture", isolateLineage = false })
    end
end)

ExecClipBtn.MouseButton1Click:Connect(function()
    local clip = getclipboard and getclipboard() or ""
    if clip == "" then
        DetailText.Text = "Clipboard is empty! Copy a script or loadstring URL to your clipboard first, then click [▶ Record & Run Clipboard]."
        return
    end
    local ok, err = recordAndExecute(clip, "Clipboard Script")
    if ok then
        DetailText.Text = "Recording & executing clipboard script with Lineage Isolation ON...\nPress [■ STOP & SAVE] once the script has initialized and run for a few seconds."
    else
        DetailText.Text = "Failed to execute clipboard script:\n" .. tostring(err)
    end
end)

AutoBootBtn.MouseButton1Click:Connect(function()
    Config.AutoBootRecord = not Config.AutoBootRecord
    saveAutoBootConfig()
    refreshHudFn()
end)

WebhookShieldBtn.MouseButton1Click:Connect(function()
    Config.BlockWebhooks = not Config.BlockWebhooks
    refreshHudFn()
end)

KickShieldBtn.MouseButton1Click:Connect(function()
    savedPreBootBlockKicks = nil
    Config.BlockKicks = not Config.BlockKicks
    refreshHudFn()
end)

KickSaveBtn.MouseButton1Click:Connect(function()
    Config.AutoSaveOnKick = not Config.AutoSaveOnKick
    saveAutoBootConfig()
    refreshHudFn()
end)

CopyPathBtn.MouseButton1Click:Connect(function()
    local rep = lastExportedReport or compileAndExportTrace()
    if setclipboard and rep then
        setclipboard(HttpService:JSONEncode({
            metadata = rep.metadata,
            detectedCapabilities = rep.detectedCapabilities,
            summary = rep.summary,
        }))
        DetailText.Text = "Copied executive trace JSON summary to clipboard!\nFull trace is saved at workspace/OmniTrace_Latest.json."
    end
end)

-- Hotkey: Shift + F6 to toggle HUD (also auto-disables Shift Lock for Shift + F7 / Shift + F8 / Shift + F12 Omni menus)
table.insert(Connections, UserInputService.InputBegan:Connect(function(input, gp)
    if gp and UserInputService:GetFocusedTextBox() then return end
    local shiftHeld = UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)
    if not shiftHeld then return end
    if input.KeyCode == Enum.KeyCode.F6 then
        isHudOpen = not isHudOpen
        pcall(function() MainWin.Visible = isHudOpen end)
        setOmniTraceCursorUnlock(isHudOpen)
        if isHudOpen then
            pcall(refreshHudFn)
        end
    elseif input.KeyCode == Enum.KeyCode.F7 or input.KeyCode == Enum.KeyCode.F8 or input.KeyCode == Enum.KeyCode.F12 then
        origTaskDefer(function()
            local okKtm, ktmOpen = pcall(function() return genv._KernelTaskManagerGui and genv._KernelTaskManagerGui.Enabled end)
            local okKpl, kplOpen = pcall(function() return genv._KernelPacketLoggerGui and genv._KernelPacketLoggerGui.Enabled end)
            if (okKtm and ktmOpen) or (okKpl and kplOpen) then
                disableShiftLockIfActive()
            end
        end)
    end
end))

-- 2Hz UI refresh while HUD is open and recording
local lastHudTick = 0
table.insert(Connections, RunService.Heartbeat:Connect(function()
    if isHudOpen and isRecording then
        local now = os.clock()
        if (now - lastHudTick) >= 0.5 then
            lastHudTick = now
            pcall(refreshHudFn)
        end
    end
end))

pcall(refreshHudFn)

vault.cleanUp = function()
    bootSessionToken = bootSessionToken + 1
    clearBootWatcherConns()
    bootAutoTraceActive = false
    isRecording = false
    isHudOpen = false
    setOmniTraceCursorUnlock(false)
    if type(restoreStandaloneLoadstringTrap) == "function" then
        restoreStandaloneLoadstringTrap()
    end
    pcall(function()
        local g = getgenv and getgenv() or _G
        if vault.hadSavedSecurityGate then
            g._OmniSecurityGateEnabled = vault.savedSecurityGate
            vault.hadSavedSecurityGate = false
            vault.savedSecurityGate = nil
        end
    end)
    uninstallAllHooks(true, true)
    for _, c in ipairs(Connections) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(Connections)
    pcall(function() ScreenGui:Destroy() end)
    vault.cleanUp = nil
end

end)()

-- Refresh pass-through proxy unwrapping if target proxies survived a hot-reload
if next(sandboxProxyToReal) ~= nil then
    installMetamethodHooks()
    if vault.metamethodsInstalled then
        uninstallSandboxGenvHooks(false)
    else
        installEnvHooks()
    end
end

-- Persistent Session-Wide Kick & Disconnect Auto-Save Watchdog (covers Auto-Boot, REC ALL, and Rec & Run Clip)
;(function()
    local function hookErrorPromptLabel(promptFrame)
        pcall(function()
            local prevInHook = inHook
            inHook = true
            local errLbl = promptFrame:FindFirstChild("ErrorMessage", true)
            inHook = prevInHook
            if errLbl and errLbl:IsA("TextLabel") then
                if errLbl.Text ~= "" and type(vault.triggerKickAutoSave) == "function" then
                    vault.triggerKickAutoSave("RobloxPromptGui.ErrorPrompt", errLbl.Text, "ErrorPrompt", false)
                end
                table.insert(Connections, errLbl:GetPropertyChangedSignal("Text"):Connect(function()
                    local prev = inHook
                    inHook = true
                    local txt = errLbl.Text
                    inHook = prev
                    if type(txt) == "string" and txt ~= "" and type(vault.triggerKickAutoSave) == "function" then
                        vault.triggerKickAutoSave("RobloxPromptGui.ErrorPrompt", txt, "ErrorPrompt", false)
                    end
                end))
            end
        end)
    end

    local function hookPromptOverlay(overlay)
        if not overlay then return end
        table.insert(Connections, overlay.ChildAdded:Connect(function(child)
            local prev = inHook
            inHook = true
            local isErr = (child and child.Name == "ErrorPrompt")
            inHook = prev
            if isErr then
                if type(vault.triggerKickAutoSave) == "function" then
                    vault.triggerKickAutoSave("RobloxPromptGui.ErrorPrompt", "", "ErrorPrompt", false)
                end
                hookErrorPromptLabel(child)
                origTaskDefer(function()
                    hookErrorPromptLabel(child)
                end)
            end
        end))
    end

    local function hookRobloxPromptGui(pg)
        if not pg then return end
        local prev = inHook
        inHook = true
        local existingOverlay = pg:FindFirstChild("promptOverlay")
        inHook = prev
        if existingOverlay then
            hookPromptOverlay(existingOverlay)
        else
            table.insert(Connections, pg.ChildAdded:Connect(function(child)
                local p2 = inHook
                inHook = true
                local match = (child and child.Name == "promptOverlay")
                inHook = p2
                if match then
                    hookPromptOverlay(child)
                end
            end))
        end
    end

    -- 1. CoreGui.RobloxPromptGui.promptOverlay (fires synchronously the instant Roblox creates a kick modal)
    pcall(function()
        local prev = inHook
        inHook = true
        local pg = CoreGui:FindFirstChild("RobloxPromptGui")
        inHook = prev
        if pg then
            hookRobloxPromptGui(pg)
        else
            table.insert(Connections, CoreGui.ChildAdded:Connect(function(child)
                local p2 = inHook
                inHook = true
                local match = (child and child.Name == "RobloxPromptGui")
                inHook = p2
                if match then
                    hookRobloxPromptGui(child)
                end
            end))
        end
    end)

    -- 2. GuiService.ErrorMessageChanged (Error 267 / 268 / 277 & Server Kick messages)
    local guiSvc = nil
    pcall(function()
        guiSvc = bootRawGame:GetService("GuiService")
        if guiSvc then
            table.insert(Connections, guiSvc.ErrorMessageChanged:Connect(function(msg)
                if type(msg) == "string" and msg ~= "" and type(vault.triggerKickAutoSave) == "function" then
                    vault.triggerKickAutoSave("GuiService.ErrorMessageChanged", msg, "GuiService", false)
                end
            end))
        end
    end)

    -- 3. NetworkClient.ChildRemoved (catches hard server-side RakNet ClientReplicator disconnects immediately)
    pcall(function()
        local netClient = bootRawGame:GetService("NetworkClient")
        if netClient then
            table.insert(Connections, netClient.ChildRemoved:Connect(function(child)
                if child and safeClassName(child) == "ClientReplicator" and type(vault.triggerKickAutoSave) == "function" then
                    vault.triggerKickAutoSave("NetworkClient.Disconnect", "", "ClientReplicatorRemoved", false)
                end
            end))
        end
    end)

    -- 4. Players.PlayerRemoving & DataModel.Close
    pcall(function()
        table.insert(Connections, Players.PlayerRemoving:Connect(function(plr)
            local lp = getLocalPlayer()
            if lp and plr == lp and type(vault.triggerKickAutoSave) == "function" then
                vault.triggerKickAutoSave("Players.PlayerRemoving", "", "LocalPlayerRemoving", false)
            end
        end))
    end)
    pcall(function()
        table.insert(Connections, bootRawGame.Close:Connect(function()
            if type(vault.triggerKickAutoSave) == "function" then
                vault.triggerKickAutoSave("DataModel.Close", "", "ClientShutdown", false)
            end
        end))
    end)

    -- 5. Zero-delay 4Hz GuiService error state fallback poll while recording
    local lastKickPoll = 0
    local okConnEnum = nil
    pcall(function() okConnEnum = Enum.ConnectionError.OK end)
    table.insert(Connections, RunService.Heartbeat:Connect(function()
        if not isRecording or not (Config.AutoSaveOnKick or (bootAutoTraceActive and Config.AutoBootStopOnKick)) then
            return
        end
        local now = os.clock()
        if (now - lastKickPoll) < 0.25 then
            return
        end
        lastKickPoll = now
        if not guiSvc then
            pcall(function() guiSvc = bootRawGame:GetService("GuiService") end)
        end
        if not guiSvc then return end
        local prev = inHook
        inHook = true
        local okMsg, msg = pcall(function() return guiSvc:GetErrorMessage() end)
        local okCode, code = pcall(function() return guiSvc:GetErrorCode() end)
        inHook = prev
        local hasErr = (okMsg and type(msg) == "string" and msg ~= "")
            or (okCode and code ~= nil and (okConnEnum == nil or code ~= okConnEnum))
        if hasErr and type(vault.triggerKickAutoSave) == "function" then
            vault.triggerKickAutoSave("GuiService.ErrorPoll", (okMsg and msg) or "", "HeartbeatWatchdog", false)
        end
    end))
end)()

-- Auto-start recording synchronously at Ring -1 (PreKernel) before Kernel, PreInit, GameLoaded, CharacterReady, or Deferred
local function startAutoBootRecording()
    if isRecording then
        return false
    end
    savedPreBootBlockKicks = Config.BlockKicks
    Config.BlockKicks = (Config.AutoBootBlockKicks == true)
    bootAutoTraceActive = true
    startRecording({
        label = "PreKernel_BootTrace",
        isolateLineage = false,
        fromAutoBoot = true,
    })
    local myToken = bootSessionToken
    local waitFn = (origTaskTable and origTaskTable.wait) or task.wait

    origTaskSpawn(function()
        local startT = os.clock()
        local maxDur = tonumber(Config.AutoBootMaxDurationSec) or 0
        while isRecording and bootAutoTraceActive and bootSessionToken == myToken do
            if maxDur > 0 and (os.clock() - startT) >= maxDur then
                if isRecording and bootAutoTraceActive and bootSessionToken == myToken then
                    local rep = stopRecording()
                    local cnt = (rep and rep.summary and rep.summary.timelineEventCount) or 0
                    print(string.format("[OmniTrace | PreKernel]: Auto-Boot export complete (%d timeline events, reason=Window%.0fs)", cnt, maxDur))
                end
                return
            end
            waitFn(0.25)
        end
    end)
    return true
end

if Config.AutoBootRecord == true and not vault.autoBootDone then
    vault.autoBootDone = true
    local okAuto, errAuto = pcall(startAutoBootRecording)
    if okAuto then
        print("[OmniTrace | PreKernel]: Auto-Boot recording armed BEFORE Kernel & PreInit!")
    else
        warn("[OmniTrace | PreKernel]: Auto-Boot start error: " .. tostring(errAuto))
    end
end

print("[OmniTrace]: Loaded at PreKernel (Pri 1100)! Press Shift + F6 to open Behavioral Recorder HUD.")
