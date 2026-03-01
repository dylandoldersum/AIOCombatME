ScriptName = "AIO Combat"
Author = "MemoryError"
ScriptVersion = "1.3.0"
ReleaseDate = "01-03-2026"

---@diagnostic disable: undefined-global
local API = require("api")
local GUILib = require("gui_lib")

--------------------------------------------------------------------------------
-- STATE
--------------------------------------------------------------------------------

local gui = GUILib.new()

-- Target
local capturedNames   = {}
local capturedDisplay = {}
local selectedIndex   = 1
local scanDistance    = 30
local running         = false
local currentStatus   = "Idle"
local manualName      = ""

-- XP tracking
local COMBAT_SKILLS      = { "ATTACK", "STRENGTH", "DEFENCE", "CONSTITUTION", "RANGED", "MAGIC", "NECROMANCY", "PRAYER" }
local skillSelectedIndex = 1
local xpStartValue       = 0
local xpStartTime        = 0
local xpTracking         = false

-- Loot
local lootEnabled  = true
local lootList     = {}   -- { id=number, name=string, price=number }
local newItemIdStr = ""   -- text field input

--------------------------------------------------------------------------------
-- HELPERS — Target
--------------------------------------------------------------------------------

local function getTargetName()
    if manualName ~= "" then return manualName end
    return capturedNames[selectedIndex]
end

local function scanNearbyNPCs()
    local found = API.ReadAllObjectsArray({1}, {-1}, {})
    if not found or #found == 0 then currentStatus = "No NPCs found in range"; return end

    local seen, added = {}, 0
    for _, obj in ipairs(found) do
        local name = obj.Name
        if name and name ~= "" and not seen[name] and (obj.Distance or 999) <= scanDistance then
            seen[name] = true
            local exists = false
            for _, e in ipairs(capturedNames) do if e == name then exists = true; break end end
            if not exists then
                capturedNames[#capturedNames + 1]   = name
                local lvl = (obj.Cmb_lv and obj.Cmb_lv > 0) and obj.Cmb_lv or "?"
                capturedDisplay[#capturedDisplay + 1] =
                    name .. "  (Lv." .. lvl .. "  |  " .. math.floor(obj.Distance or 0) .. " tiles)"
                added = added + 1
            end
        end
    end
    selectedIndex = math.min(selectedIndex, math.max(1, #capturedNames))
    currentStatus = added > 0 and ("Scan: +" .. added .. " NPC(s) added") or "Scan: no new NPCs"
end

local function removeSelected()
    if #capturedNames == 0 then return end
    table.remove(capturedNames, selectedIndex)
    table.remove(capturedDisplay, selectedIndex)
    selectedIndex = math.max(1, selectedIndex - 1)
    currentStatus = "Entry removed"
end

local function attackTarget(name)
    API.DoAction_NPC_str(API.OFF_ACT_AttackNPC_route, API.OFF_ACT_AttackNPC_route, { name }, scanDistance, true, -1)
end

local function startTracking()
    xpStartValue = API.GetSkillXP(COMBAT_SKILLS[skillSelectedIndex])
    xpStartTime  = os.clock()
    xpTracking   = true
end

--------------------------------------------------------------------------------
-- HELPERS — Loot
--------------------------------------------------------------------------------

local function addLootItem(idStr)
    local id = tonumber(idStr)
    if not id or id <= 0 then currentStatus = "Invalid item ID"; return end

    for _, entry in ipairs(lootList) do
        if entry.id == id then currentStatus = "ID " .. id .. " already in list"; return end
    end

    -- Resolve name + price via API
    local itemData = Item:Get(id, false)
    local name  = (itemData and itemData.name and itemData.name ~= "") and itemData.name or ("ID " .. id)
    local price = API.GetExchangePrice(id) or 0
    if price < 0 then price = 0 end

    lootList[#lootList + 1] = { id = id, name = name, price = price }
    currentStatus = "Added: " .. name
end

local function removeLootItem(index)
    table.remove(lootList, index)
end

-- Called after each kill: picks up ground items matching the loot list.
local function lootGroundItems()
    if not lootEnabled or #lootList == 0 then return end

    local ground = API.ReadAllObjectsArray({3}, {-1}, {})
    if not ground or #ground == 0 then return end

    -- Build lookup set
    local wantedIds = {}
    for _, entry in ipairs(lootList) do wantedIds[entry.id] = true end

    -- Pick up matching items one by one
    for _, item in ipairs(ground) do
        if wantedIds[item.Id] then
            API.DoAction_G_Items1(0x29, { item.Id }, 50)
            API.RandomSleep2(900, 200, 100)
        end
    end
end

--------------------------------------------------------------------------------
-- HELPERS — Formatting
--------------------------------------------------------------------------------

local function formatTime(hours)
    if not hours or hours ~= hours or hours == math.huge or hours <= 0 then return "--:--:--" end
    local s = math.floor(hours * 3600)
    return string.format("%02d:%02d:%02d", math.floor(s / 3600), math.floor((s % 3600) / 60), s % 60)
end

local function formatXP(n)
    if n >= 1e6 then return string.format("%.2fm", n / 1e6)
    elseif n >= 1e3 then return string.format("%.1fk", n / 1e3)
    end
    return tostring(math.floor(n))
end

local function formatGP(n)
    if n >= 1e9 then return string.format("%.2fb", n / 1e9)
    elseif n >= 1e6 then return string.format("%.2fm", n / 1e6)
    elseif n >= 1e3 then return string.format("%.1fk", n / 1e3)
    end
    return tostring(math.floor(n))
end

--------------------------------------------------------------------------------
-- GUI — Target tab
--------------------------------------------------------------------------------

local function drawTargetTab()
    gui:text("NPC List", "hint")
    gui:spacing(1)

    if gui:beginColumns("##caprow", { 0.75, 0.25 }) then
        gui:nextRow()
        if gui:button("Scan Nearby") then scanNearbyNPCs() end
        gui:nextColumn()
        if gui:buttonSecondary("X  Remove") then removeSelected(); running = false end
    end
    gui:endColumns()
    gui:spacing(2)

    local comboItems = #capturedDisplay > 0 and capturedDisplay or { "-- No NPCs found yet --" }
    local newIdx, changed = gui:combo("##npccombo", selectedIndex, comboItems, 12)
    if changed and #capturedNames > 0 then
        selectedIndex = newIdx; manualName = ""; running = false; currentStatus = "Target changed"
    end
    gui:spacing(2)

    if gui:beginColumns("##distrow", { 0.45, 0.55 }) then
        gui:nextRow()
        gui:text("Attack distance:", "label")
        gui:nextColumn()
        local newDist, dc = gui:inputInt("##dist", scanDistance, 5, 10)
        if dc then scanDistance = math.max(5, math.min(newDist, 100)) end
    end
    gui:endColumns()
    gui:separator()

    if gui:collapsingHeader("Manual name (case-sensitive)") then
        gui:spacing(1)
        local newName, nc = gui:inputText("##manualname", manualName)
        if nc then manualName = newName; if manualName ~= "" then running = false end end
        gui:spacing(1)
        if manualName ~= "" then gui:statusText("Using manual: " .. manualName, "info") end
    end
    gui:separator()

    local targetName = getTargetName()
    local canStart   = targetName ~= nil and targetName ~= ""

    if running then
        if gui:buttonDanger("  Stop  ") then running = false; xpTracking = false; currentStatus = "Stopped" end
    else
        if canStart then
            if gui:buttonSuccess("  Start Fighting  ") then running = true; currentStatus = "Starting..."; startTracking() end
        else
            gui:text("Scan for NPCs or enter a name first.", "hint")
        end
    end
    gui:separator()

    local statusKind = "info"
    if running then statusKind = "success" elseif currentStatus == "Stopped" then statusKind = "error" end
    gui:statusText(currentStatus, statusKind)

    if canStart then
        gui:spacing(1)
        if gui:beginInfoTable("##combatinfo") then
            gui:tableRow("Target",   targetName)
            gui:tableRow("Distance", scanDistance .. " tiles")
            gui:tableRow("Looting",  lootEnabled and (#lootList .. " item(s)") or "disabled")
            gui:tableRow("State",    running and "Fighting" or "Idle")
        end
        gui:endColumns()
    end
end

--------------------------------------------------------------------------------
-- GUI — Stats tab
--------------------------------------------------------------------------------

local function drawStatsTab()
    gui:text("Tracked skill", "label")
    gui:spacing(1)
    local newSkillIdx, skillChanged = gui:combo("##skillcombo", skillSelectedIndex, COMBAT_SKILLS, 8)
    if skillChanged then skillSelectedIndex = newSkillIdx; if running then startTracking() end end
    gui:separator()

    local skill      = COMBAT_SKILLS[skillSelectedIndex]
    local currentXP  = API.GetSkillXP(skill)
    local gained     = xpTracking and math.max(0, currentXP - xpStartValue) or 0
    local elapsed    = xpTracking and (os.clock() - xpStartTime) or 0
    local xpPerHour  = (elapsed > 5) and (gained / elapsed * 3600) or 0
    local currentLvl = API.XPLevelTable(currentXP)
    local xpForNext  = (currentLvl < 120) and API.XPForLevel(currentLvl + 1) or currentXP
    local xpToNext   = math.max(0, xpForNext - currentXP)
    local timeToNext = (xpPerHour > 0) and (xpToNext / xpPerHour) or math.huge

    gui:text("Session stats", "header")
    gui:spacing(2)
    if gui:beginInfoTable("##xpstats") then
        gui:tableRow("Current level",    tostring(currentLvl))
        gui:tableRow("XP gained",        formatXP(gained))
        gui:tableRow("XP / hour",        xpPerHour > 0 and formatXP(xpPerHour) or "--")
        gui:tableRow("XP to next level", formatXP(xpToNext))
        gui:tableRow("Time to level",    formatTime(timeToNext))
    end
    gui:endColumns()
    gui:separator()

    local xpForCurrent = API.XPForLevel(currentLvl)
    local levelRange   = math.max(1, xpForNext - xpForCurrent)
    local progress     = math.min(1.0, (currentXP - xpForCurrent) / levelRange)
    gui:text("Level progress", "label")
    gui:spacing(1)
    gui:progressBar(progress, 24, string.format("Lv %d  —  %.1f%%", currentLvl, progress * 100))
    gui:spacing(2)

    if not xpTracking then gui:statusText("Start fighting to begin tracking.", "info")
    elseif elapsed < 6 then gui:statusText("Gathering data...", "info")
    else gui:statusText("Tracking " .. skill .. " — " .. string.format("%.0fs elapsed", elapsed), "success") end
end

--------------------------------------------------------------------------------
-- GUI — Loot tab
--------------------------------------------------------------------------------

local function drawLootTab()
    -- Enable toggle + add row
    lootEnabled, _ = gui:checkbox("Enable looting", lootEnabled)

    gui:separator()

    gui:text("Add item by ID", "label")
    gui:spacing(1)

    if gui:beginColumns("##lootadd", { 0.70, 0.30 }) then
        gui:nextRow()
        local newStr, strChanged = gui:inputText("##newitemid", newItemIdStr)
        if strChanged then newItemIdStr = newStr end
        gui:nextColumn()
        if gui:button("Add") then
            addLootItem(newItemIdStr)
            newItemIdStr = ""
        end
    end
    gui:endColumns()
    gui:spacing(2)

    -- Item table
    if #lootList == 0 then
        gui:text("No items in loot list.", "hint")
    else
        gui:text("Loot list", "label")
        gui:spacing(1)

        if ImGui.BeginTable("##lootitems", 4, 0) then
            -- Headers
            ImGui.TableSetupColumn("ID",    ImGuiTableColumnFlags.WidthFixed,   60)
            ImGui.TableSetupColumn("Name",  ImGuiTableColumnFlags.WidthStretch, 1)
            ImGui.TableSetupColumn("GE",    ImGuiTableColumnFlags.WidthFixed,   80)
            ImGui.TableSetupColumn("",      ImGuiTableColumnFlags.WidthFixed,   36)
            ImGui.TableHeadersRow()

            local toRemove = nil
            for i, entry in ipairs(lootList) do
                ImGui.TableNextRow()
                ImGui.TableNextColumn(); ImGui.Text(tostring(entry.id))
                ImGui.TableNextColumn(); ImGui.Text(entry.name)
                ImGui.TableNextColumn(); ImGui.Text(entry.price > 0 and formatGP(entry.price) .. " gp" or "—")
                ImGui.TableNextColumn()
                if ImGui.SmallButton("X##r" .. i) then toRemove = i end
            end
            ImGui.EndTable()

            if toRemove then removeLootItem(toRemove) end
        end
    end

    gui:separator()
    if lootEnabled then
        gui:statusText("Looting " .. #lootList .. " item type(s) after each kill.", "success")
    else
        gui:statusText("Looting disabled.", "info")
    end
end

--------------------------------------------------------------------------------
-- GUI — Main window
--------------------------------------------------------------------------------

local function drawGUI()
    local colorCount, styleCount = gui:pushTheme()
    gui:setupWindow("AIO Combat###aiocombat", 440, 0)

    if gui:beginWindow("AIO Combat###aiocombat") then
        gui:sectionHeader("AIO Combat")

        if gui:beginTabBar("##maintabs") then
            if gui:beginTab("  Target  ")     then gui:spacing(2); drawTargetTab(); gui:endTab() end
            if gui:beginTab("  Stats  ")      then gui:spacing(2); drawStatsTab();  gui:endTab() end
            if gui:beginTab("  Loot  ")       then gui:spacing(2); drawLootTab();   gui:endTab() end
            gui:endTabBar()
        end
    end
    gui:endWindow()
    gui:popTheme(colorCount, styleCount)
end

--------------------------------------------------------------------------------
-- MAIN LOOP
--------------------------------------------------------------------------------

ClearRender()
DrawImGui(function() drawGUI() end)

while API.Read_LoopyLoop() do
    if running then
        local target = getTargetName()

        if not target or target == "" then
            running = false; currentStatus = "No target set"
        else
            local info       = API.ReadTargetInfo99(true)
            local targetDead = info.Hitpoints <= 0 or info.Target_Name == ""

            if targetDead then
                lootGroundItems()
                currentStatus = "Attacking: " .. target
                attackTarget(target)
                API.RandomSleep2(600, 200, 50)
            else
                currentStatus = "In combat: " .. target .. "  HP: " .. info.Hitpoints
                API.RandomSleep2(400, 100, 0)
            end
        end
    else
        API.RandomSleep2(200, 0, 0)
    end
end

ClearRender()
