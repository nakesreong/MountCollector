local _, addon = ...

-- ============================================================================
-- MountCollector — RareRadar.lua
-- Модуль детектора рарников и ворлдбоссов в открытом мире и всплывающего баннера:
--   * Жёсткий фильтр инстансов (IsPlayerInInstancedContent, IsOpenWorldRareOrWorldBossMount) —
--     гарантирует отсутствие спама плашки внутри подземелий и рейдов!
--   * Детектор рарников по неймплейтам, таргету, маусоверу, виньеткам миникарты и крикам
--     (CheckUnitForMountDrop, CheckVignetteForMountDrop, ScanAllActiveVignettes, CheckMonsterChatForMountDrop)
--   * Всплывающий радар-баннер MountCollectorAlertFrame с защищённым SecureActionButton-оверлеем
--     (ЛКМ — взятие рарника в цель и метка без ADDON_ACTION_FORBIDDEN)
--   * Временный авто-перехват клавиши Target Nearest Enemy (Tab) на подлёте к рарнику вне боя
-- ============================================================================

local L = addon.L
local SafeNotSecret = addon.SafeNotSecret
local IsValidNpcName = addon.IsValidNpcName
local ApplyFlatBackdrop = addon.ApplyFlatBackdrop
local CreateFlatButton = addon.CreateFlatButton

-- Всплывающий радар-алерт должен срабатывать ТОЛЬКО в открытом мире на рарниках и мировых боссах,
-- никогда не спамя на боссах внутри подземелий и рейдов!
function addon:IsPlayerInInstancedContent()
    if not IsInInstance then return false end
    local ok, inInstance, instanceType = pcall(IsInInstance)
    if not ok then return false end
    if inInstance and instanceType and instanceType ~= "none" then
        return true
    end
    return false
end

-- Точный список NPC ID групповых элитных рарников-боссов актуального контента (Midnight 12.x / TWW 11.x)
-- из официальной таблицы Vignette.db2 (QuestFeedbackEffectID = 1113 / 1313 — VignetteKillElite / Boss),
-- которых нельзя убить в одиночку на квестах (требуется группа), в отличие от обычных сольных рарников (QuestFeedbackEffectID = 1114):
local GroupRareBossNpcIDs = {
    -- The War Within (qfe = 1113)
    [207802] = true, -- Beledar's Spawn
    [216046] = true, -- Tka'ktath
    [219281] = true, -- Alunira
    [220285] = true, -- Lurker of the Deeps
    [231310] = true, -- Darkfuse Precipitant
    [234621] = true, -- Gallagio Garbage
    [234845] = true, -- Sthaarbs
    -- Midnight 12.x (qfe = 1113 / 1313 — групповые рарники-боссы с черепом/элитной звездой)
    [245691] = true, -- The Decaying Diamondback
    [245692] = true, -- Ash'an the Empowered
    [248068] = true, -- Nullspiral
    [248459] = true, -- The Many-Broken
    [248700] = true, -- Abysslick
    [248791] = true, -- Voidseer Orivane
    [248823] = true, -- Blackcore
    [250086] = true, -- Stumpy
    [250317] = true, -- Oro'ohna
    [250358] = true, -- Annulus the Worldshaker
    [255087] = true, -- Malformed Leviathan
    [255088] = true, -- Looming Mutagenitor
    [255927] = true, -- Venom Lancer Ori'kassi
    [256808] = true, -- Ravengerus
    [256821] = true, -- Far'thana the Mad (Фар'тана Безумная)
    [257199] = true, -- Hardin Steellock
    [257231] = true, -- Gar'chak Skullcleave
    [257863] = true, -- Vassti, the Exalted Broodmother
}

-- Проверить, является ли маунт / NPC боссом или групповым элитным рарником-боссом (требующим группу),
-- а не обычным сольным рарником открытого мира
function addon:IsBossOrWorldBossMount(mountID, npcID, unit, vignetteAtlasName)
    if not mountID then return false end
    if npcID and GroupRareBossNpcIDs[npcID] then
        return true
    end
    local dEntry = self.MountDungeonsByMountID and self.MountDungeonsByMountID[mountID]
    if dEntry then
        return true
    end
    local info = self.DropInfoByMount and self.DropInfoByMount[mountID]
    if info then
        if info.method == "BOSS" or info.method == "ENCOUNTER" then
            return true
        end
        if type(info.stats) == "table" and #info.stats > 0 then
            return true
        end
    end
    if vignetteAtlasName and SafeNotSecret(vignetteAtlasName) and type(vignetteAtlasName) == "string" then
        local lowAtlas = string.lower(vignetteAtlasName)
        if string.find(lowAtlas, "elite", 1, true) or string.find(lowAtlas, "worldboss", 1, true) then
            local curMap = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
            if not curMap or curMap >= 2200 then
                return true
            end
        end
    end
    if unit and SafeNotSecret(unit) and UnitExists and UnitExists(unit) and UnitClassification then
        local okCls, uClass = pcall(UnitClassification, unit)
        if okCls then
            if uClass == "worldboss" then
                return true
            elseif uClass == "rareelite" then
                local curMap = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
                if not curMap or curMap >= 2200 then
                    return true
                end
            end
        end
    end
    return false
end

-- Проверить, разрешён ли радар-алерт для данного маунта согласно настройкам:
--   * Рарники открытого мира проверяют alertRares (вкл. по умолчанию)
--   * Боссы и групповые рарники-боссы проверяют alertBosses (выкл. по умолчанию — включаются отдельно в Настройках!)
function addon:IsOpenWorldRareOrWorldBossMount(mountID, npcID, unit, vignetteAtlasName)
    if not mountID then return false end
    local info = self.DropInfoByMount and self.DropInfoByMount[mountID]
    if info and (info.method == "COLLECTION" or info.method == "ACHIEVEMENT") then
        return false
    end
    local isBoss = self:IsBossOrWorldBossMount(mountID, npcID, unit, vignetteAtlasName)
    if isBoss then
        return (self.db and self.db.settings and self.db.settings.alertBosses == true) or false
    end
    if self:IsPlayerInInstancedContent() then
        return false
    end
    return (not self.db or not self.db.settings or self.db.settings.alertRares ~= false)
end

function addon:CheckUnitForMountDrop(unit, isRetry)
    if not unit or not SafeNotSecret(unit) or not UnitExists(unit) then return end
    if UnitIsPlayer(unit) then
        self:ScanUnitMount(unit)
        return
    end

    -- Никогда не спамим радар-баннерами внутри данжей, рейдов, сценариев и PvP-инстансов (если не включены алерты на боссов)!
    if self:IsPlayerInInstancedContent() and not (self.db and self.db.settings and self.db.settings.alertBosses == true) then
        return
    end

    local guid = UnitGUID(unit)
    local npcID = self:GetNPCIDFromGUID(guid)
    if not npcID then return end

    local mounts = self.MountsByNpc[npcID]
    local isAlive = not UnitIsDead(unit)
    if isAlive and mounts then
        local isLockedNow, lockQid = self:IsNpcLockedToday(npcID)
        if not isLockedNow then
            self.RecentlySpottedUnlockedRares = self.RecentlySpottedUnlockedRares or {}
            self.RecentlySpottedUnlockedRares[npcID] = GetTime()
            if lockQid then
                self.CompletedRareQuestsSnapshot = self.CompletedRareQuestsSnapshot or {}
                self.CompletedRareQuestsSnapshot[lockQid] = false
            end
        end
    end

    local npcName = UnitName(unit)
    if IsValidNpcName(npcName) then
        self.KnownNpcNames = self.KnownNpcNames or {}
        self.KnownNpcNames[npcID] = npcName
        self.NpcByRareName = self.NpcByRareName or {}
        self.NpcByRareName[string.lower(npcName)] = npcID
    else
        if isAlive and mounts and not isRetry then
            C_Timer.After(0.25, function()
                if UnitExists(unit) then
                    self:CheckUnitForMountDrop(unit, true)
                end
            end)
            return
        end
        local rs = self.RareScannerNpcToMounts and self.RareScannerNpcToMounts[npcID]
        npcName = (self.KnownNpcNames and self.KnownNpcNames[npcID]) or (rs and rs.name) or "Rare NPC"
    end

    if not isAlive or not mounts then
        if not isAlive and mounts then
            local _, lockQid = self:IsNpcLockedToday(npcID)
            local isRareNpc = (self.RareScannerNpcToMounts and self.RareScannerNpcToMounts[npcID] ~= nil) or (lockQid ~= nil)
            if isRareNpc and self.RecentlySpottedUnlockedRares and self.RecentlySpottedUnlockedRares[npcID] then
                if self.RecordRareKillTimestamp then
                    self:RecordRareKillTimestamp(npcID)
                else
                    self.KilledRareNpcIDsToday = self.KilledRareNpcIDsToday or {}
                    self.KilledRareNpcIDsToday[npcID] = GetTime()
                end
            end
            if self.RefreshWorldMapPins then
                self:RefreshWorldMapPins()
            end
            if self.SyncActiveTourAfterKillOrAlert then
                self:SyncActiveTourAfterKillOrAlert(npcID)
            end
        end
        return
    end

    -- Если этот конкретный рарник уже убит сегодня этим персонажем (КД до сброса), не вопим и не ставим метку на второй круг!
    local isLockedToday, lockQuestID = self:IsNpcLockedToday(npcID)
    if isLockedToday then return end

    local rsEntry = self.RareScannerNpcToMounts and self.RareScannerNpcToMounts[npcID]
    if not rsEntry and not lockQuestID and UnitClassification then
        local okCls, uClass = pcall(UnitClassification, unit)
        if okCls and uClass ~= "rare" and uClass ~= "rareelite" and uClass ~= "worldboss" then
            -- Обычные мобы в зоне (например, динозавры на Острове Великанов или мобы BfA) не должны спамить баннером рарника!
            return
        end
    end

    local npcMapID, npcX, npcY = nil, nil, nil
    if rsEntry and type(rsEntry.coords) == "table" and rsEntry.coords[1] then
        local rc = rsEntry.coords[1]
        npcMapID, npcX, npcY = rc.m, rc.x, rc.y
    end

    for _, mountID in ipairs(mounts) do
        local info = self.DropInfoByMount and self.DropInfoByMount[mountID]
        if (not info or info.method ~= "COLLECTION") and self:IsOpenWorldRareOrWorldBossMount(mountID, npcID, unit) and not self:IsMountRareLockedToday(mountID) then
            local _, _, _, _, _, _, _, _, _, _, isCollected = self:GetMountInfoByID(mountID)
            if not isCollected then
                self:TriggerRareMountAlert(mountID, npcID, npcName, false, npcMapID, npcX, npcY, unit)
                break
            end
        end
    end
end

-- Пространственный фоллбэк для призываемых рарников-объектов (GameObject: подсолнухи, алтари, колокола, спящие формы),
-- если их vignetteID ещё не добавлен в VignetteToNpcID или виньетка названа именем предмета-призывалки
local function IsAllowedRareVignetteAtlas(atlasName, isObjectTrigger)
    if atlasName and SafeNotSecret(atlasName) and type(atlasName) == "string" then
        local low = string.lower(atlasName)
        if string.find(low, "vignetteloot", 1, true)
            or string.find(low, "portal", 1, true)
            or string.find(low, "taxi", 1, true)
            or string.find(low, "flight", 1, true)
            or string.find(low, "quest", 1, true)
            or string.find(low, "delve", 1, true)
            or string.find(low, "vendor", 1, true)
            or string.find(low, "mailbox", 1, true)
            or string.find(low, "innkeeper", 1, true) then
            return false
        end
        if string.find(low, "vignettekill", 1, true)
            or string.find(low, "vignetteevent", 1, true)
            or string.find(low, "rare", 1, true)
            or string.find(low, "skull", 1, true) then
            return true
        end
    end
    return isObjectTrigger == true
end

function addon:MatchRareNpcByVignetteCoords(mapID, liveX, liveY, atlasName, isObjectTrigger)
    if not mapID or not liveX or not liveY or not self.RareScannerNpcToMounts then return nil end
    if not IsAllowedRareVignetteAtlas(atlasName, isObjectTrigger) then return nil end

    local bestNpcID, bestDistSq = nil, 4.84 -- ~2.2 map units (~25-45 yards)
    for npcID, rsData in pairs(self.RareScannerNpcToMounts) do
        if type(rsData.coords) == "table" and self.MountsByNpc and self.MountsByNpc[npcID] then
            for _, rc in ipairs(rsData.coords) do
                if rc.m == mapID and rc.x and rc.y and rc.x > 0 and rc.y > 0 then
                    local dx = liveX - rc.x
                    local dy = liveY - rc.y
                    local dSq = dx * dx + dy * dy
                    if dSq < bestDistSq then
                        bestDistSq = dSq
                        bestNpcID = npcID
                    end
                end
            end
        end
    end
    return bestNpcID
end

function addon:CheckVignetteForMountDrop(vignetteGUID, isRetry)
    if self:IsPlayerInInstancedContent() and not (self.db and self.db.settings and self.db.settings.alertBosses == true) then return end
    if not vignetteGUID or not SafeNotSecret(vignetteGUID) then return end
    if not C_VignetteInfo or not C_VignetteInfo.GetVignetteInfo then return end
    local vInfo = C_VignetteInfo.GetVignetteInfo(vignetteGUID)
    if not vInfo then
        if not isRetry then
            C_Timer.After(0.35, function()
                self:CheckVignetteForMountDrop(vignetteGUID, true)
            end)
        end
        return
    end

    local mapID = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
    local liveX, liveY = nil, nil
    if mapID and C_VignetteInfo.GetVignettePosition then
        local tryMaps = { mapID }
        if C_Map.GetMapInfo then
            local mInfo = C_Map.GetMapInfo(mapID)
            if mInfo and mInfo.parentMapID and mInfo.parentMapID > 0 then
                table.insert(tryMaps, mInfo.parentMapID)
            end
        end
        for _, candMap in ipairs(tryMaps) do
            local ok, pos = pcall(C_VignetteInfo.GetVignettePosition, vignetteGUID, candMap)
            if ok and pos and pos.GetXY then
                local vx, vy = pos:GetXY()
                if SafeNotSecret(vx) and SafeNotSecret(vy) and vx and vy and vx > 0 and vy > 0 then
                    mapID = candMap
                    liveX = vx * 100.0
                    liveY = vy * 100.0
                    break
                end
            end
        end
    end

    local vID = SafeNotSecret(vInfo.vignetteID) and tonumber(vInfo.vignetteID) or nil
    local vAtlas = SafeNotSecret(vInfo.atlasName) and vInfo.atlasName or nil
    local objGUID = SafeNotSecret(vInfo.objectGUID) and vInfo.objectGUID or nil
    local isObjectTrigger = (type(objGUID) == "string" and string.sub(objGUID, 1, 11) == "GameObject-") or false

    -- 4-ступенчатый детект рарника:
    --   1. Прямой GUID NPC (Creature / Vehicle / Vignette)
    --   2. Официальный Blizzard Vignette.db2 vignetteID (языконезависимо, ловит GameObject-призывалки вроде подсолнуха Волнуша!)
    --   3. Совпадение по локализованному/английскому имени виньетки
    --   4. Пространственный матч координат виньетки-триггера с известной точкой спавна рарника
    local npcID = objGUID and self:GetNPCIDFromGUID(objGUID) or nil
    if not npcID and vID and self.VignetteToNpcID then
        npcID = self.VignetteToNpcID[vID]
    end
    if not npcID and IsValidNpcName(vInfo.name) and self.NpcByRareName then
        npcID = self.NpcByRareName[string.lower(vInfo.name)]
    end
    if not npcID and mapID and liveX and liveY then
        npcID = self:MatchRareNpcByVignetteCoords(mapID, liveX, liveY, vAtlas, isObjectTrigger)
    end
    if not npcID then
        if not isRetry then
            C_Timer.After(0.35, function()
                self:CheckVignetteForMountDrop(vignetteGUID, true)
            end)
        end
        return
    end

    local mounts = self.MountsByNpc[npcID]
    if not mounts then return end

    -- Если этот конкретный рарник уже убит сегодня (КД до сброса), игнорируем его звезду на миникарте
    local isLockedNow, lockQid = self:IsNpcLockedToday(npcID)
    if isLockedNow then return end

    self.RecentlySpottedUnlockedRares = self.RecentlySpottedUnlockedRares or {}
    self.RecentlySpottedUnlockedRares[npcID] = GetTime()
    if lockQid then
        self.CompletedRareQuestsSnapshot = self.CompletedRareQuestsSnapshot or {}
        self.CompletedRareQuestsSnapshot[lockQid] = false
    end

    local vName = IsValidNpcName(vInfo.name) and vInfo.name or nil
    if vName then
        if not isObjectTrigger or not (self.KnownNpcNames and self.KnownNpcNames[npcID]) then
            self.KnownNpcNames = self.KnownNpcNames or {}
            self.KnownNpcNames[npcID] = vName
        end
        if not isObjectTrigger then
            self.NpcByRareName = self.NpcByRareName or {}
            self.NpcByRareName[string.lower(vName)] = npcID
        end
    else
        local rs = self.RareScannerNpcToMounts and self.RareScannerNpcToMounts[npcID]
        vName = (self.KnownNpcNames and self.KnownNpcNames[npcID]) or (rs and rs.name) or "Rare NPC"
    end

    for _, mountID in ipairs(mounts) do
        if self:IsOpenWorldRareOrWorldBossMount(mountID, npcID, nil, vAtlas) and not self:IsMountRareLockedToday(mountID) then
            local _, _, _, _, _, _, _, _, _, _, isCollected = C_MountJournal.GetMountInfoByID(mountID)
            if not isCollected then
                self:TriggerRareMountAlert(mountID, npcID, vName, false, mapID, liveX, liveY, nil, vAtlas, isObjectTrigger)
                break
            end
        end
    end
end

-- Просканировать все активные виньетки миникарты/карты (радиус 250-400+ ярдов, как в RareScanner)
function addon:ScanAllActiveVignettes()
    if self:IsPlayerInInstancedContent() and not (self.db and self.db.settings and self.db.settings.alertBosses == true) then return end
    if not C_VignetteInfo or not C_VignetteInfo.GetVignettes then return end
    local ok, vignettes = pcall(C_VignetteInfo.GetVignettes)
    if not ok or type(vignettes) ~= "table" then return end
    for _, vGUID in ipairs(vignettes) do
        self:CheckVignetteForMountDrop(vGUID, false)
    end
end

-- Дальнобойный детект рарников по крику / эмоции / фразе в чат на всю локацию
function addon:CheckMonsterChatForMountDrop(senderName)
    if self:IsPlayerInInstancedContent() and not (self.db and self.db.settings and self.db.settings.alertBosses == true) then return end
    if not IsValidNpcName(senderName) or not self.NpcByRareName then return end
    local npcID = self.NpcByRareName[string.lower(senderName)]
    if not npcID then return end
    local mounts = self.MountsByNpc and self.MountsByNpc[npcID]
    if not mounts then return end
    if self:IsNpcLockedToday(npcID) then return end

    self.KnownNpcNames = self.KnownNpcNames or {}
    self.KnownNpcNames[npcID] = senderName

    local mapID = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
    for _, mountID in ipairs(mounts) do
        if self:IsOpenWorldRareOrWorldBossMount(mountID, npcID, nil) and not self:IsMountRareLockedToday(mountID) then
            local _, _, _, _, _, _, _, _, _, _, isCollected = C_MountJournal.GetMountInfoByID(mountID)
            if not isCollected then
                local c = self:GetBestMountCoords(mountID, mapID)
                self:TriggerRareMountAlert(mountID, npcID, senderName, false, c and c.m or mapID, c and c.x, c and c.y)
                break
            end
        end
    end
end


-- ============================================================================
-- 1. ВСПЛЫВАЮЩИЙ РАДАР-БАННЕР ПРИ ОБНАРУЖЕНИИ РАРНИКА / БОССА
-- ============================================================================
local alertFrame = CreateFrame("Button", "MountCollectorAlertFrame", UIParent, "BackdropTemplate")
alertFrame:SetSize(440, 82)
alertFrame:SetPoint("TOP", UIParent, "TOP", 0, -130)
alertFrame:SetFrameStrata("HIGH")
ApplyFlatBackdrop(alertFrame, 0.05, 0.05, 0.07, 0.97, 1.0, 0.82, 0.0, 1.0)
alertFrame:EnableMouse(true)
alertFrame:SetMovable(true)
alertFrame:RegisterForDrag("LeftButton")
alertFrame:RegisterForClicks("LeftButtonUp", "RightButtonUp")
alertFrame:SetScript("OnDragStart", alertFrame.StartMoving)
alertFrame:SetScript("OnDragStop", alertFrame.StopMovingOrSizing)
alertFrame:Hide()

local alertIconBorder = CreateFrame("Frame", nil, alertFrame, "BackdropTemplate")
alertIconBorder:SetSize(54, 54)
alertIconBorder:SetPoint("TOPLEFT", alertFrame, "TOPLEFT", 10, -10)
ApplyFlatBackdrop(alertIconBorder, 0.02, 0.02, 0.03, 1.0, 0.85, 0.68, 0.15, 1.0)

local alertIcon = alertIconBorder:CreateTexture(nil, "ARTWORK")
alertIcon:SetPoint("TOPLEFT", alertIconBorder, "TOPLEFT", 2, -2)
alertIcon:SetPoint("BOTTOMRIGHT", alertIconBorder, "BOTTOMRIGHT", -2, 2)
alertIcon:SetTexCoord(0.08, 0.92, 0.08, 0.92)

local alertHeader = alertFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
alertHeader:SetPoint("TOPLEFT", alertIconBorder, "TOPRIGHT", 10, -1)
alertHeader:SetPoint("RIGHT", alertFrame, "RIGHT", -30, 0)
alertHeader:SetJustifyH("LEFT")
alertHeader:SetWordWrap(true)

local alertMountName = alertFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
alertMountName:SetPoint("TOPLEFT", alertHeader, "BOTTOMLEFT", 0, -4)
alertMountName:SetPoint("RIGHT", alertFrame, "RIGHT", -12, 0)
alertMountName:SetJustifyH("LEFT")
alertMountName:SetWordWrap(true)

local alertStats = alertFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
alertStats:SetPoint("TOPLEFT", alertMountName, "BOTTOMLEFT", 0, -4)
alertStats:SetPoint("RIGHT", alertFrame, "RIGHT", -12, 0)
alertStats:SetJustifyH("LEFT")
alertStats:SetWordWrap(true)

local closeAlertBtn = CreateFlatButton(alertFrame, 20, 20, "X", false)
closeAlertBtn:SetPoint("TOPRIGHT", alertFrame, "TOPRIGHT", -5, -5)
closeAlertBtn:SetFrameLevel(alertFrame:GetFrameLevel() + 6)
closeAlertBtn:SetScript("OnClick", function() alertFrame:Hide() end)

-- Защищённая кнопка SecureActionButtonTemplate поверх баннера для взятия рарника в цель (/targetexact) по клику ЛКМ!
-- ВАЖНО: крепим к UIParent (не к alertFrame!), чтобы сам alertFrame никогда не становился защищённым и спокойно скрывался в бою!
local secureTargetBtn = CreateFrame("Button", "MountCollectorAlertSecureBtn", UIParent, "SecureActionButtonTemplate")
secureTargetBtn:SetSize(440, 82)
secureTargetBtn:SetPoint("TOP", UIParent, "TOP", 0, -130)
secureTargetBtn:SetFrameStrata("HIGH")
secureTargetBtn:SetFrameLevel(alertFrame:GetFrameLevel() + 2)
secureTargetBtn:RegisterForClicks("AnyUp", "AnyDown")
secureTargetBtn:RegisterForDrag("LeftButton")
secureTargetBtn:Hide()

local function SyncSecureAlertOverlay()
    if InCombatLockdown and InCombatLockdown() then
        addon.pendingAlertOverlaySync = true
        return
    end
    addon.pendingAlertOverlaySync = false
    if not alertFrame:IsShown() or alertFrame.alertMode == "VENDOR" then
        secureTargetBtn:Hide()
        return
    end
    local w, h = alertFrame:GetSize()
    secureTargetBtn:SetSize(math.max(200, (w or 440) - 28), h or 82)
    secureTargetBtn:ClearAllPoints()
    local cx, cy = alertFrame:GetCenter()
    local ux, uy = UIParent:GetCenter()
    if cx and cy and ux and uy then
        secureTargetBtn:SetPoint("CENTER", UIParent, "CENTER", cx - ux - 14, cy - uy)
    else
        secureTargetBtn:SetPoint("TOP", UIParent, "TOP", -14, -130)
    end
    secureTargetBtn:Show()
end

secureTargetBtn:SetScript("OnDragStart", function()
    alertFrame:StartMoving()
end)
secureTargetBtn:SetScript("OnDragStop", function()
    alertFrame:StopMovingOrSizing()
    SyncSecureAlertOverlay()
end)
alertFrame:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    SyncSecureAlertOverlay()
end)

secureTargetBtn:SetScript("OnEnter", function()
    alertFrame:SetBackdropBorderColor(0.0, 0.95, 1.0, 1.0)
end)
secureTargetBtn:SetScript("OnLeave", function()
    if alertFrame.alertMode == "VENDOR" then
        alertFrame:SetBackdropBorderColor(0.20, 0.92, 0.52, 1.0)
    else
        alertFrame:SetBackdropBorderColor(1.0, 0.82, 0.0, 1.0)
    end
end)

alertFrame:SetScript("OnEnter", function(self)
    self:SetBackdropBorderColor(0.0, 0.95, 1.0, 1.0)
end)
alertFrame:SetScript("OnLeave", function(self)
    if self.alertMode == "VENDOR" then
        self:SetBackdropBorderColor(0.20, 0.92, 0.52, 1.0)
    else
        self:SetBackdropBorderColor(1.0, 0.82, 0.0, 1.0)
    end
end)

function addon:ClearAutoTargetOverrideBinding()
    if self.autoTargetOverrideTimer then
        self.autoTargetOverrideTimer:Cancel()
        self.autoTargetOverrideTimer = nil
    end
    if not self.hasAutoTargetOverride then return end
    if InCombatLockdown and InCombatLockdown() then
        self.pendingClearAutoTargetOverride = true
        return
    end
    self.pendingClearAutoTargetOverride = false
    self.hasAutoTargetOverride = false
    if ClearOverrideBindings then
        pcall(ClearOverrideBindings, secureTargetBtn)
    end
end

function addon:EnableAutoTargetOverrideBinding(cleanName)
    if not cleanName or cleanName == "" then return end
    if not self.db or not self.db.settings or self.db.settings.autoTargetOnApproach == false then return end
    if InCombatLockdown and InCombatLockdown() then return end
    if SetOverrideBindingClick then
        pcall(SetOverrideBindingClick, secureTargetBtn, true, "MOUSEWHEELUP", "MountCollectorAlertSecureBtn", "LeftButton")
        pcall(SetOverrideBindingClick, secureTargetBtn, true, "MOUSEWHEELDOWN", "MountCollectorAlertSecureBtn", "LeftButton")
        self.hasAutoTargetOverride = true
        if self.autoTargetOverrideTimer then
            self.autoTargetOverrideTimer:Cancel()
        end
        self.autoTargetOverrideTimer = C_Timer.NewTimer(10, function()
            addon:ClearAutoTargetOverrideBinding()
        end)
    end
end

function addon:UpdateAlertSecureTarget(npcName, suppressAutoWheel)
    local cleanName = (type(npcName) == "string") and npcName:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("%s*%b()", "") or ""
    if cleanName == "" or cleanName == "Rare NPC" or cleanName == "Неизвестно" or cleanName:find("^NPC #") then
        cleanName = ""
    end
    if InCombatLockdown and InCombatLockdown() then
        self.pendingAlertTargetName = cleanName
        self.pendingAlertOverlaySync = true
        return
    end
    self.pendingAlertTargetName = nil
    secureTargetBtn:SetAttribute("type1", "macro")
    if cleanName ~= "" then
        secureTargetBtn:SetAttribute("macrotext1", "/targetexact " .. cleanName .. "\n/target " .. cleanName)
    else
        secureTargetBtn:SetAttribute("macrotext1", "")
    end
    secureTargetBtn:SetAttribute("type2", "macro")
    secureTargetBtn:SetAttribute("macrotext2", "")
    SyncSecureAlertOverlay()
    if cleanName ~= "" and not suppressAutoWheel then
        self:EnableAutoTargetOverrideBinding(cleanName)
    else
        self:ClearAutoTargetOverrideBinding()
    end
end

function addon:FlushPendingAlertTarget()
    if InCombatLockdown and InCombatLockdown() then return end
    if self.pendingClearAutoTargetOverride then
        self:ClearAutoTargetOverrideBinding()
    end
    if self.pendingAlertTargetName ~= nil then
        self:UpdateAlertSecureTarget(self.pendingAlertTargetName)
    end
    if self.pendingAlertOverlaySync then
        SyncSecureAlertOverlay()
    end
end

local function HandleAlertClick(_, button)
    addon:ClearAutoTargetOverrideBinding()
    if button == "RightButton" then
        alertFrame:Hide()
    elseif alertFrame.currentMountID then
        if alertFrame.alertMode == "VENDOR" then
            if IsShiftKeyDown and IsShiftKeyDown() and addon.InspectMountInCollector then
                addon:InspectMountInCollector(alertFrame.currentMountID)
            elseif addon.NavigateMountTarget then
                addon:NavigateMountTarget(alertFrame.currentMountID, false)
            end
        else
            addon:SetMountWaypoint(alertFrame.currentMountID, alertFrame.alertMapID, alertFrame.alertX, alertFrame.alertY, alertFrame.alertNpcName, false, nil, alertFrame.alertNpcID)
            if IsShiftKeyDown and IsShiftKeyDown() then
                addon:OpenMountInJournal(alertFrame.currentMountID)
            end
        end
    end
end

secureTargetBtn:HookScript("PostClick", function(self, button, down)
    local useKeyDown = C_CVar and C_CVar.GetCVarBool and C_CVar.GetCVarBool("ActionButtonUseKeyDown")
    if (down and not useKeyDown) or (not down and useKeyDown) then return end
    HandleAlertClick(self, button)
end)

alertFrame:SetScript("OnClick", HandleAlertClick)
alertFrame:SetScript("OnShow", function()
    SyncSecureAlertOverlay()
end)
alertFrame:SetScript("OnHide", function()
    addon:ClearAutoTargetOverrideBinding()
    SyncSecureAlertOverlay()
    if addon.SyncActiveTourAfterKillOrAlert then
        addon:SyncActiveTourAfterKillOrAlert()
    end
end)

function addon:TriggerRareMountAlert(mountID, npcID, npcName, forceShow, mapID, liveX, liveY, unit, vignetteAtlasName, isObjectTrigger)
    if not forceShow then
        if not self.db or not self.db.settings then return end
        if not self:IsOpenWorldRareOrWorldBossMount(mountID, npcID, unit, vignetteAtlasName) then return end
    end
    local key = (npcID and npcID > 0 and npcID ~= 99999) and ("npc:" .. tostring(npcID)) or (tostring(npcID or 0) .. ":" .. tostring(mountID or 0))
    local now = GetTime()
    if not forceShow and self.RecentAlertLock[key] and (now - self.RecentAlertLock[key]) < 120 then
        return
    end
    self.RecentAlertLock[key] = now

    local name, _, icon, _, _, _, _, _, _, _, isCollected = self:GetMountInfoByID(mountID)
    if not name or (isCollected and not forceShow) then return end

    -- Если с этого NPC падает сразу несколько несобранных маунтов, объединяем их названия в один алерт и одну метку
    local displayMountNames = name
    if not forceShow and npcID and self.MountsByNpc and self.MountsByNpc[npcID] and #self.MountsByNpc[npcID] > 1 then
        local namesList = {}
        for _, mID in ipairs(self.MountsByNpc[npcID]) do
            local mName, _, _, _, _, _, _, _, _, _, mCol = self:GetMountInfoByID(mID)
            if mName and not mCol then
                table.insert(namesList, mName)
            end
        end
        if #namesList > 1 then
            displayMountNames = table.concat(namesList, ", ")
        end
    end

    local attempts, _, dropInfo = self:GetMountAttempts(mountID)
    local globalPct = self:GetGlobalRarity(mountID)
    local pctText = self:FormatRarityTier(globalPct)
    local chanceStr = (dropInfo and dropInfo.chance) and string.format("1/%d | ", dropInfo.chance) or ""

    local displayNpcName = (npcID and npcID ~= 99999 and self:GetNpcDisplayName(npcID, npcName)) or npcName or "Rare NPC"
    local headerNpcLabel = displayNpcName
    if isObjectTrigger then
        local summonTag = (L and L.ALERT_SUMMON_TAG) or "[Summon Object]"
        headerNpcLabel = displayNpcName .. " |cff00ff96" .. summonTag .. "|r"
    end

    alertFrame.alertMode = "RARE"
    alertFrame:SetBackdropBorderColor(1.0, 0.82, 0.0, 1.0)
    alertFrame.currentMountID = mountID
    alertFrame.alertNpcID = npcID
    alertFrame.alertMapID = mapID
    alertFrame.alertX = liveX
    alertFrame.alertY = liveY
    alertFrame.alertNpcName = displayNpcName

    local clientTargetName = (npcID and self.KnownNpcNames and self.KnownNpcNames[npcID]) or npcName
    self:UpdateAlertSecureTarget(clientTargetName, isObjectTrigger)

    alertIcon:SetTexture(icon or "Interface\\ICONS\\Ability_Mount_SpectralTiger")
    alertHeader:SetText(string.format(L.ALERT_HEADER_NEARBY, headerNpcLabel))
    alertMountName:SetText(string.format(L.ALERT_NOT_COLLECTED, displayMountNames))
    alertStats:SetText(string.format(L.ALERT_STATS_LINE, attempts, chanceStr, pctText))

    local h1 = alertHeader:GetStringHeight() or 16
    local h2 = alertMountName:GetStringHeight() or 16
    local h3 = alertStats:GetStringHeight() or 16
    local contentH = math.max(74, 10 + h1 + 4 + h2 + 4 + h3 + 12)
    alertFrame:SetHeight(contentH)

    local shouldShowBanner = forceShow or (not self.db or not self.db.settings or self.db.settings.showAlertBanner ~= false)
    if shouldShowBanner then
        alertFrame:Show()
        SyncSecureAlertOverlay()
    else
        alertFrame:Hide()
    end

    if self.db and self.db.settings.alertSound and PlaySound then
        PlaySound(8959, "Master")
    end

    if self.db and self.db.settings.autoWaypoint then
        self:SetMountWaypoint(mountID, mapID, liveX, liveY, npcName, false, displayMountNames, npcID)
    end

    if self.alertHideTimer then
        self.alertHideTimer:Cancel()
    end
    self.alertHideTimer = C_Timer.NewTimer(15, function()
        addon:ClearAutoTargetOverrideBinding()
        if alertFrame:IsShown() then
            alertFrame:Hide()
        end
    end)
end

function addon:TriggerVendorMountReadyAlert(mountID, vStatus, combinedNames)
    if not mountID or not vStatus then return end
    local name, _, icon, _, _, _, _, _, _, _, isCollected = self:GetMountInfoByID(mountID)
    if not name or isCollected then return end

    alertFrame.alertMode = "VENDOR"
    alertFrame:SetBackdropBorderColor(0.20, 0.92, 0.52, 1.0)
    alertFrame.currentMountID = mountID
    alertFrame.alertNpcID = nil
    alertFrame.alertMapID = vStatus.routeMapID or vStatus.mapID
    alertFrame.alertX = vStatus.x
    alertFrame.alertY = vStatus.y
    alertFrame.alertNpcName = vStatus.vendorTitle

    self:UpdateAlertSecureTarget("")

    local zDisp = (vStatus.zoneTitle and vStatus.zoneTitle ~= "") and vStatus.zoneTitle or ((vStatus.mapID and self:GetMapName(vStatus.mapID)) or "")
    alertIcon:SetTexture(icon or "Interface\\ICONS\\Ability_Mount_SpectralTiger")
    alertHeader:SetText(string.format(L.ALERT_HEADER_VENDOR_READY, vStatus.vendorTitle or "Vendor", zDisp))
    alertMountName:SetText(string.format("|cffa335ee[%s]|r %s", combinedNames or name, L.VENDOR_READY_BADGE))
    alertStats:SetText(string.format(L.ALERT_VENDOR_STATS_LINE, vStatus.shortCostText or ""))

    local h1 = alertHeader:GetStringHeight() or 16
    local h2 = alertMountName:GetStringHeight() or 16
    local h3 = alertStats:GetStringHeight() or 16
    local contentH = math.max(74, 10 + h1 + 4 + h2 + 4 + h3 + 12)
    alertFrame:SetHeight(contentH)

    local shouldShowBanner = (not self.db or not self.db.settings or self.db.settings.showAlertBanner ~= false)
    if shouldShowBanner then
        alertFrame:Show()
        SyncSecureAlertOverlay()
    end

    if self.db and self.db.settings and self.db.settings.alertSound and PlaySound then
        local soundID = (SOUNDKIT and SOUNDKIT.UI_GARRISON_TOAST_FOLLOWER_GAINED) or 8959
        pcall(PlaySound, soundID, "Master")
    end

    if self.alertHideTimer then
        self.alertHideTimer:Cancel()
    end
    self.alertHideTimer = C_Timer.NewTimer(16, function()
        if alertFrame:IsShown() then
            alertFrame:Hide()
        end
    end)
end

-- ============================================================================
