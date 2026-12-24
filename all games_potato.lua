-- TSB Potato Graphics v19 — long-session FPS drop fix

local Players      = game:GetService("Players")
local Lighting     = game:GetService("Lighting")
local Workspace    = game:GetService("Workspace")
local TweenService = game:GetService("TweenService")

local player = Players.LocalPlayer

local CONFIG = {
    trail_max_width       = 1.0,
    beam_max_width        = 0.7,
    trail_transparency    = {0.30, 0.50, 0.85},
    trail_soften          = 0.50,
    strip_semitransparent = true,
    strip_terrain_deco    = true,
    sweep_batch           = 500,
    pending_batch         = 40,
    retrack_interval      = 3.0,
    cleanup_interval      = 10.0,
    fps_cap               = 240,
    render_quality        = 1,
    network_send_rate     = 20,
    gc_pause              = 200,
}

local EFFECT_CLASSES = {
    ParticleEmitter = true, Fire = true, Smoke = true, Sparkles = true,
    Trail = true, Beam = true, Highlight = true, SelectionBox = true,
    SelectionSphere = true, BoxHandleAdornment = true,
    PointLight = true, SpotLight = true, SurfaceLight = true,
    PostEffect = true, Atmosphere = true, Clouds = true, Sky = true,
    Decal = true, Texture = true, SurfaceAppearance = true,
    SpecialMesh = true,
}

local FPS_FLAGS = {
    {"DFIntTaskSchedulerTargetFps", CONFIG.fps_cap},
    {"DFFlagDisablePostFx", true},
    {"FFlagDisablePostFx", true},
    {"DFIntRenderShadowIntensity", 0},
    {"FFlagRenderShadowIntensity", 0},
    {"DFFlagTextureQualityOverrideEnabled", true},
    {"DFIntTextureQualityOverride", 0},
    {"DFFlagSkipHighResolution", true},
    {"FIntRenderGrassDetailStrands", 0},
    {"FIntFRMMinGrassDistance", 0},
    {"FIntFRMMaxGrassDistance", 0},
    {"DFIntDebugFRMQualityLevelOverride", CONFIG.render_quality},
    {"DFIntParticleCount", 0},
    {"FFlagRenderEnableLOD", true},
}

local SKY_FLAGS = {
    {"FFlagDisableClouds", true},
    {"DFIntCloudsQuality", 0},
    {"FIntCloudsQualityOverride", 0},
    {"FFlagRenderClouds", false},
    {"DFFlagDisableAtmosphere", true},
    {"FFlagAtmosphereEnabled", false},
    {"FFlagDisableSkybox", true},
    {"DFFlagDisableSky", true},
    {"FFlagRenderSkybox", false},
    {"FIntSkyboxResolution", 0},
    {"DFIntSkyboxResolution", 0},
}

local NET_FLAGS = {
    {"DFIntNetworkSendRate", CONFIG.network_send_rate},
    {"DFFlagEnableNetworkStats", false},
    {"DFFlagDebugNetworkReceive", false},
}

local enabled        = true
local originals      = setmetatable({}, {__mode = "k"})
local tracked        = setmetatable({}, {__mode = "k"})
local processed      = setmetatable({}, {__mode = "k"})
local colorApplied   = setmetatable({}, {__mode = "k"})
local transpApplied  = setmetatable({}, {__mode = "k"})
local suppressedList = {}
local flagBackup     = {}

local oldFpsCap     = nil
local oldNetworkLag = nil
local oldOutgoing   = nil
local oldQuality    = nil

local pending    = {}
local pendingSet = setmetatable({}, {__mode = "k"})

pcall(function()
    collectgarbage("setpause", CONFIG.gc_pause)
    collectgarbage("setstepmul", 200)
end)

local function store(inst, key, val)
    local o = originals[inst]
    if not o then o = {}; originals[inst] = o end
    if o[key] == nil then o[key] = val end
end

local function setProp(inst, key, val)
    local ok, cur = pcall(function() return inst[key] end)
    if not ok or cur == val then return end
    store(inst, key, cur)
    pcall(function() inst[key] = val end)
end

local function suppressInstance(inst)
    local o = originals[inst]
    if not o then o = {}; originals[inst] = o end
    if not o._suppressed then
        o._parent = inst.Parent
        o._suppressed = true
        suppressedList[#suppressedList + 1] = inst
        inst.Parent = nil
    end
end

local function softenSequence(seq, amount)
    if not seq then return nil end
    local kps = {}
    local n = 0
    for _, kp in ipairs(seq.Keypoints) do
        n = n + 1
        if n > 20 then break end
        local c = kp.Value:Lerp(Color3.new(1, 1, 1), amount)
        kps[#kps + 1] = ColorSequenceKeypoint.new(kp.Time, c)
    end
    if #kps == 0 then return nil end
    return ColorSequence.new(kps)
end

local function colorSeqEqual(a, b)
    if a == b then return true end
    if not a or not b then return false end
    local ka, kb = a.Keypoints, b.Keypoints
    if #ka ~= #kb then return false end
    for i = 1, #ka do
        if ka[i].Time ~= kb[i].Time then return false end
        local ca, cb = ka[i].Value, kb[i].Value
        if ca.R ~= cb.R or ca.G ~= cb.G or ca.B ~= cb.B then return false end
    end
    return true
end

local function numSeqEqual(a, b)
    if a == b then return true end
    if not a or not b then return false end
    local ka, kb = a.Keypoints, b.Keypoints
    if #ka ~= #kb then return false end
    for i = 1, #ka do
        if ka[i].Time ~= kb[i].Time or ka[i].Value ~= kb[i].Value then return false end
    end
    return true
end

local function applySoftColor(obj)
    local ok, cur = pcall(function() return obj.Color end)
    if not ok or not cur then return end

    local last = colorApplied[obj]
    if last and colorSeqEqual(cur, last) then return end

    store(obj, "Color", cur)

    local soft = softenSequence(cur, CONFIG.trail_soften)
    if soft then
        pcall(function() obj.Color = soft end)
        colorApplied[obj] = soft
    end
end

local function applyTrailTransparency(obj)
    local t = CONFIG.trail_transparency
    local seq = NumberSequence.new({
        NumberSequenceKeypoint.new(0, t[1]),
        NumberSequenceKeypoint.new(0.5, t[2]),
        NumberSequenceKeypoint.new(1, t[3]),
    })
    local last = transpApplied[obj]
    if last and numSeqEqual(obj.Transparency, last) then return end
    setProp(obj, "Transparency", seq)
    transpApplied[obj] = seq
end

local function applyFlag(name, value)
    if type(setfflag) ~= "function" then return end
    if flagBackup[name] == nil then
        local snap = nil
        if type(getfflag) == "function" then
            local ok, cur = pcall(getfflag, name)
            if ok then snap = cur end
        end
        flagBackup[name] = {snap = snap, applied = value}
    end
    pcall(setfflag, name, value)
end

local function restoreFlags()
    if type(setfflag) == "function" then
        for name, info in pairs(flagBackup) do
            if info.snap ~= nil then
                pcall(setfflag, name, info.snap)
            elseif type(info.applied) == "boolean" then
                pcall(setfflag, name, false)
            end
        end
    end
    table.clear(flagBackup)
end

local function isCombatAncestor(inst)
    local p = inst
    for _ = 1, 10 do
        p = p.Parent
        if not p or p == Workspace then break end
        if p:IsA("Tool") then return true end
        if p:IsA("Accessory") then return true end
        if p:IsA("Model") and p:FindFirstChildOfClass("Humanoid") then return true end
    end
    return false
end

local function applyPart(obj)
    if not enabled or processed[obj] then return end
    processed[obj] = true
    pcall(function()
        local combat = isCombatAncestor(obj)
        if obj.Material == Enum.Material.Neon or obj.Material == Enum.Material.ForceField
           or obj.Material == Enum.Material.Glass or not combat then
            setProp(obj, "Material", Enum.Material.SmoothPlastic)
            setProp(obj, "Reflectance", 0)
        end
        setProp(obj, "CastShadow", false)
        setProp(obj, "MaterialVariant", "")
        if obj:IsA("MeshPart") then
            setProp(obj, "TextureID", "")
        end
        if CONFIG.strip_semitransparent and not combat then
            local tr = obj.Transparency
            if tr > 0 and tr < 1 then setProp(obj, "Transparency", 1) end
        end
    end)
end

local function applyEffect(obj)
    if not enabled then return end
    pcall(function()
        if obj:IsA("SpecialMesh") then
            setProp(obj, "TextureId", "")
            return
        end
        if obj:IsA("Decal") or obj:IsA("Texture") then
            setProp(obj, "Transparency", 1)
            return
        end
        if obj:IsA("SurfaceAppearance") then
            suppressInstance(obj)
            return
        end
        if obj:IsA("Sky") then
            setProp(obj, "StarCount", 0)
            setProp(obj, "SunAngularSize", 0)
            setProp(obj, "MoonAngularSize", 0)
            suppressInstance(obj)
            return
        end
        if obj:IsA("Clouds") then
            setProp(obj, "Enabled", false)
            suppressInstance(obj)
            return
        end
        if obj:IsA("Atmosphere") then
            setProp(obj, "Density", 0)
            setProp(obj, "Haze", 0)
            setProp(obj, "Glare", 0)
            suppressInstance(obj)
            return
        end
        if obj:IsA("PostEffect") then
            setProp(obj, "Enabled", false)
            return
        end
        if obj:IsA("Highlight") then
            setProp(obj, "Enabled", false)
            return
        end
        if obj:IsA("SelectionBox") or obj:IsA("SelectionSphere")
           or obj:IsA("BoxHandleAdornment") then
            setProp(obj, "Visible", false)
            return
        end
        if obj:IsA("PointLight") or obj:IsA("SpotLight")
           or obj:IsA("SurfaceLight") then
            setProp(obj, "Enabled", false)
            return
        end
        if obj:IsA("ParticleEmitter") or obj:IsA("Fire")
           or obj:IsA("Smoke") or obj:IsA("Sparkles") then
            setProp(obj, "Enabled", false)
            return
        end
        if obj:IsA("Trail") then
            if isCombatAncestor(obj) then
                applySoftColor(obj)
                setProp(obj, "Texture", "")
                setProp(obj, "LightEmission", 0)
                applyTrailTransparency(obj)
                local ws = obj.WidthScale
                if ws and (ws.X > CONFIG.trail_max_width or ws.Y > CONFIG.trail_max_width) then
                    setProp(obj, "WidthScale", Vector2.new(
                        math.min(ws.X, CONFIG.trail_max_width),
                        math.min(ws.Y, CONFIG.trail_max_width)))
                end
                setProp(obj, "Enabled", true)
            else
                setProp(obj, "Enabled", false)
            end
            return
        end
        if obj:IsA("Beam") then
            if isCombatAncestor(obj) then
                applySoftColor(obj)
                setProp(obj, "Texture", "")
                setProp(obj, "LightEmission", 0)
                applyTrailTransparency(obj)
                local w0 = obj.Width0 or 0
                local w1 = obj.Width1 or 0
                if w0 > CONFIG.beam_max_width then setProp(obj, "Width0", CONFIG.beam_max_width) end
                if w1 > CONFIG.beam_max_width then setProp(obj, "Width1", CONFIG.beam_max_width) end
                setProp(obj, "Enabled", true)
            else
                setProp(obj, "Enabled", false)
            end
            return
        end
    end)
end

local function revertAll()
    for i = 1, #suppressedList do
        local inst = suppressedList[i]
        local o = originals[inst]
        if o and o._parent ~= nil then
            pcall(function() inst.Parent = o._parent end)
        end
    end
    table.clear(suppressedList)

    for inst, o in pairs(originals) do
        for k, v in pairs(o) do
            if k ~= "_suppressed" and k ~= "_parent" then
                pcall(function() inst[k] = v end)
            end
        end
    end
    table.clear(originals)
    table.clear(tracked)
    table.clear(processed)
    table.clear(colorApplied)
    table.clear(transpApplied)
end

local function applyLighting()
    pcall(function()
        local leftover = Lighting:FindFirstChild("_PotatoCC")
        if leftover then leftover:Destroy() end

        setProp(Lighting, "GlobalShadows", false)
        setProp(Lighting, "ShadowSoftness", 0)
        setProp(Lighting, "EnvironmentDiffuseScale", 0)
        setProp(Lighting, "EnvironmentSpecularScale", 0)
    end)
end

local function applyTerrain()
    local t = Workspace:FindFirstChildOfClass("Terrain")
    if not t then return end
    pcall(function()
        if CONFIG.strip_terrain_deco then setProp(t, "Decoration", false) end
        setProp(t, "WaterWaveSize", 0)
        setProp(t, "WaterWaveSpeed", 0)
        setProp(t, "WaterReflectance", 0)
        setProp(t, "WaterTransparency", 0)
    end)
end

local function applyBoost()
    if type(setfpscap) == "function" then
        if type(getfpscap) == "function" then
            oldFpsCap = oldFpsCap or getfpscap()
        end
        pcall(setfpscap, CONFIG.fps_cap)
    end
    for _, f in ipairs(FPS_FLAGS) do applyFlag(f[1], f[2]) end
    for _, f in ipairs(SKY_FLAGS) do applyFlag(f[1], f[2]) end
    for _, f in ipairs(NET_FLAGS) do applyFlag(f[1], f[2]) end

    if type(settings) == "function" then
        pcall(function()
            local s = settings()
            if s and s.Network then
                if s.Network.IncomingReplicationLag ~= nil then
                    oldNetworkLag = oldNetworkLag or s.Network.IncomingReplicationLag
                    s.Network.IncomingReplicationLag = 0
                end
                if s.Network.OutgoingReplicationLag ~= nil then
                    oldOutgoing = oldOutgoing or s.Network.OutgoingReplicationLag
                    s.Network.OutgoingReplicationLag = 0
                end
            end
            if s and s.RenderSettings and s.RenderSettings.QualityLevel ~= nil then
                oldQuality = oldQuality or s.RenderSettings.QualityLevel
                s.RenderSettings.QualityLevel = CONFIG.render_quality
            end
        end)
    end
end

local function revertBoost()
    restoreFlags()
    if oldFpsCap and type(setfpscap) == "function" then
        pcall(setfpscap, oldFpsCap)
    end
    if type(settings) == "function" then
        pcall(function()
            local s = settings()
            if s and s.Network then
                if oldNetworkLag ~= nil then
                    s.Network.IncomingReplicationLag = oldNetworkLag
                end
                if oldOutgoing ~= nil then
                    s.Network.OutgoingReplicationLag = oldOutgoing
                end
            end
            if s and s.RenderSettings and oldQuality ~= nil then
                s.RenderSettings.QualityLevel = oldQuality
            end
        end)
    end
end

local function enqueue(obj)
    if pendingSet[obj] or not obj.Parent then return end
    pendingSet[obj] = true
    pending[#pending + 1] = obj
end

local function onDescendantAdded(obj)
    if not enabled then return end
    if EFFECT_CLASSES[obj.ClassName] then
        enqueue(obj)
    elseif obj:IsA("BasePart") then
        if isCombatAncestor(obj) and not processed[obj] then
            enqueue(obj)
        end
    end
end

Workspace.DescendantAdded:Connect(onDescendantAdded)
Lighting.DescendantAdded:Connect(function(obj)
    if enabled and EFFECT_CLASSES[obj.ClassName] then
        enqueue(obj)
    end
end)

task.spawn(function()
    while true do
        local n = #pending
        if n == 0 then
            task.wait(0.1)
        else
            local limit = math.min(n, CONFIG.pending_batch)
            for i = 1, limit do
                local obj = pending[i]
                pending[i] = nil
                pendingSet[obj] = nil
                if enabled and obj and obj.Parent then
                    if obj:IsA("BasePart") then
                        applyPart(obj)
                    elseif EFFECT_CLASSES[obj.ClassName] then
                        applyEffect(obj)
                        tracked[obj] = true
                    end
                end
            end
            if limit < n then
                table.move(pending, limit + 1, n, 1)
                for i = n - limit + 1, n do pending[i] = nil end
            else
                table.clear(pending)
            end
            task.wait()
        end
    end
end)

task.spawn(function()
    while true do
        task.wait(CONFIG.retrack_interval)
        if enabled then
            for obj in pairs(tracked) do
                if obj.Parent then
                    applyEffect(obj)
                end
            end
        end
    end
end)

local function pruneSuppressed()
    for i = #suppressedList, 1, -1 do
        local inst = suppressedList[i]
        local o = originals[inst]
        local drop = false

        if not o then
            drop = true
        else
            local parent = o._parent
            if parent == nil then
                drop = true
            else
                local okp, isDesc = pcall(function()
                    return parent:IsDescendantOf(game)
                end)
                if not okp or not isDesc then
                    drop = true
                end
            end
            if not drop then
                local ok = pcall(function() inst.Parent = nil end)
                if not ok then drop = true end
            end
        end

        if drop then
            table.remove(suppressedList, i)
            originals[inst] = nil
            tracked[inst] = nil
            colorApplied[inst] = nil
            transpApplied[inst] = nil
        end
    end
end

task.spawn(function()
    while true do
        task.wait(CONFIG.cleanup_interval)
        if enabled then
            pruneSuppressed()

            local dead = {}
            for obj in pairs(tracked) do
                if obj.Parent == nil then
                    dead[#dead + 1] = obj
                end
            end
            for _, obj in ipairs(dead) do
                tracked[obj] = nil
                colorApplied[obj] = nil
                transpApplied[obj] = nil
            end

            pcall(function() collectgarbage("step") end)
        end
    end
end)

local function sweepAll()
    local list = Workspace:GetDescendants()
    for i = 1, #list, CONFIG.sweep_batch do
        if not enabled then return end
        local last = math.min(i + CONFIG.sweep_batch - 1, #list)
        for j = i, last do
            local obj = list[j]
            if obj and obj.Parent then
                if obj:IsA("BasePart") then
                    applyPart(obj)
                elseif EFFECT_CLASSES[obj.ClassName] then
                    applyEffect(obj)
                    tracked[obj] = true
                end
            end
        end
        task.wait()
    end
    for _, obj in ipairs(Lighting:GetDescendants()) do
        if EFFECT_CLASSES[obj.ClassName] then
            applyEffect(obj)
            tracked[obj] = true
        end
    end
    applyLighting()
    applyTerrain()
end

local function enableAll()
    enabled = true
    applyBoost()
    task.spawn(sweepAll)
end

local function disableAll()
    enabled = false
    table.clear(pending)
    table.clear(pendingSet)
    revertAll()
    revertBoost()
end

-- ─── GUI ────────────────────────────────────────────────
local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name           = "PotatoUI"
ScreenGui.ResetOnSpawn   = false
ScreenGui.IgnoreGuiInset = true
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.DisplayOrder   = 999
ScreenGui.Parent         = player:WaitForChild("PlayerGui")

local intro = Instance.new("Frame")
intro.Size                   = UDim2.new(1, 0, 1, 0)
intro.BackgroundColor3       = Color3.fromRGB(8, 8, 12)
intro.BackgroundTransparency = 0
intro.BorderSizePixel        = 0
intro.ZIndex                 = 10
intro.Parent                 = ScreenGui

local introTitle = Instance.new("TextLabel")
introTitle.Size                   = UDim2.new(0, 500, 0, 60)
introTitle.Position               = UDim2.new(0.5, -250, 0.5, -60)
introTitle.BackgroundTransparency = 1
introTitle.Text                   = "TSB Potato Graphics v19"
introTitle.TextColor3             = Color3.fromRGB(0, 255, 180)
introTitle.TextScaled             = true
introTitle.Font                   = Enum.Font.Code
introTitle.ZIndex                 = 11
introTitle.Parent                 = intro

local introSub = Instance.new("TextLabel")
introSub.Size                   = UDim2.new(0, 500, 0, 30)
introSub.Position               = UDim2.new(0.5, -250, 0.5, 20)
introSub.BackgroundTransparency = 1
introSub.Text                   = "long-session cleanup + stable trails"
introSub.TextColor3             = Color3.fromRGB(180, 180, 200)
introSub.TextSize               = 16
introSub.Font                   = Enum.Font.Code
introSub.ZIndex                 = 11
introSub.Parent                 = intro

local introBar = Instance.new("Frame")
introBar.Size             = UDim2.new(0, 500, 0, 4)
introBar.Position         = UDim2.new(0.5, -250, 0.5, 70)
introBar.BackgroundColor3 = Color3.fromRGB(40, 40, 50)
introBar.BorderSizePixel  = 0
introBar.ZIndex           = 11
introBar.Parent           = intro

local introBarFill = Instance.new("Frame")
introBarFill.Size             = UDim2.new(0, 0, 1, 0)
introBarFill.BackgroundColor3 = Color3.fromRGB(0, 255, 180)
introBarFill.BorderSizePixel  = 0
introBarFill.ZIndex           = 12
introBarFill.Parent           = introBar

local introKilled = false
local function fadeIntro()
    if introKilled then return end
    introKilled = true
    local fi = TweenInfo.new(0.4, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
    TweenService:Create(intro,        fi, {BackgroundTransparency = 1}):Play()
    TweenService:Create(introTitle,   fi, {TextTransparency = 1}):Play()
    TweenService:Create(introSub,     fi, {TextTransparency = 1}):Play()
    TweenService:Create(introBar,     fi, {BackgroundTransparency = 1}):Play()
    TweenService:Create(introBarFill, fi, {BackgroundTransparency = 1}):Play()
    task.wait(0.45)
    intro:Destroy()
end

local introClick = Instance.new("TextButton")
introClick.Size                   = UDim2.new(1, 0, 1, 0)
introClick.BackgroundTransparency = 1
introClick.Text                   = ""
introClick.ZIndex                 = 13
introClick.Parent                 = intro
introClick.MouseButton1Click:Connect(fadeIntro)

task.spawn(function()
    TweenService:Create(introBarFill,
        TweenInfo.new(1.0, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
        {Size = UDim2.new(1, 0, 1, 0)}):Play()
    task.wait(1.1)
    fadeIntro()
end)

local toggleBtn = Instance.new("TextButton")
toggleBtn.Size             = UDim2.new(0, 150, 0, 42)
toggleBtn.Position         = UDim2.new(1, -170, 1, -60)
toggleBtn.BackgroundColor3 = Color3.fromRGB(20, 20, 28)
toggleBtn.TextColor3       = Color3.fromRGB(0, 255, 180)
toggleBtn.Font             = Enum.Font.Code
toggleBtn.TextSize         = 16
toggleBtn.Text             = "Potato: ON"
toggleBtn.BorderSizePixel  = 0
toggleBtn.AutoButtonColor  = false
toggleBtn.ZIndex           = 5
toggleBtn.Parent           = ScreenGui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 6)
corner.Parent = toggleBtn

local stroke = Instance.new("UIStroke")
stroke.Color        = Color3.fromRGB(0, 255, 180)
stroke.Thickness    = 1
stroke.Transparency = 0.5
stroke.Parent       = toggleBtn

local function refreshButton()
    if enabled then
        toggleBtn.Text       = "Potato: ON"
        toggleBtn.TextColor3 = Color3.fromRGB(0, 255, 180)
        stroke.Color         = Color3.fromRGB(0, 255, 180)
    else
        toggleBtn.Text       = "Potato: OFF"
        toggleBtn.TextColor3 = Color3.fromRGB(255, 100, 100)
        stroke.Color         = Color3.fromRGB(255, 100, 100)
    end
end

toggleBtn.MouseButton1Click:Connect(function()
    if enabled then disableAll() else enableAll() end
    refreshButton()
end)

enableAll()
refreshButton()

print("Potato Graphics v19 ready. Long-session cleanup active.")
