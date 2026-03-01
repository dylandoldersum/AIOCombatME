ScriptName               = "AIO Combat"
Author                   = "MemoryError"
ScriptVersion            = "1.3.0"
ReleaseDate              = "01-03-2026"

---@diagnostic disable: undefined-global
local API                = require("api")
local GUILib             = require("gui_lib")

--------------------------------------------------------------------------------
-- STATE
--------------------------------------------------------------------------------

local gui                = GUILib.new()

-- Target
local capturedNames      = {}
local capturedDisplay    = {}
local selectedIndex      = 1
local scanDistance       = 30
local running            = false
local currentStatus      = "Idle"
local manualName         = ""
local wasInCombat        = false

-- XP tracking
local COMBAT_SKILLS      = { "ATTACK", "STRENGTH", "DEFENCE", "CONSTITUTION", "RANGED", "MAGIC", "NECROMANCY", "PRAYER" }
local skillSelectedIndex = 1
local xpStartValue       = 0
local xpStartTime        = 0
local xpTracking         = false

-- Gear / Food
local eatFood            = false
local eatThreshold       = 50  -- HP% below which food is eaten
local foodList           = {} -- { id=number, name=string }
local newFoodIdStr       = ""

-- Loot
local lootEnabled        = true
local buryBones          = false
local lootList           = {} -- { id=number, name=string, price=number }
local newItemIdStr       = "" -- text field input

-- Loot log (session)
local lootLog            = {} -- [id] = { name, qty, gpEach, gpTotal }
local lootTotalGP        = 0
local lootSessionStart   = 0

-- Presets
local saveName           = ""
local savesList          = {}
local selectedSaveIdx    = 1

--------------------------------------------------------------------------------
-- HELPERS — Target
--------------------------------------------------------------------------------

local function getTargetName()
    if manualName ~= "" then return manualName end
    return capturedNames[selectedIndex]
end

local function scanNearbyNPCs()
    local found = API.ReadAllObjectsArray({ 1 }, { -1 }, {})
    if not found or #found == 0 then
        currentStatus = "No NPCs found in range"; return
    end

    local seen, added = {}, 0
    for _, obj in ipairs(found) do
        local name = obj.Name
        if name and name ~= "" and not seen[name] and (obj.Distance or 999) <= scanDistance then
            seen[name] = true
            local exists = false
            for _, e in ipairs(capturedNames) do
                if e == name then
                    exists = true; break
                end
            end
            if not exists then
                capturedNames[#capturedNames + 1]     = name
                local lvl                             = (obj.Cmb_lv and obj.Cmb_lv > 0) and obj.Cmb_lv or "?"
                capturedDisplay[#capturedDisplay + 1] =
                    name .. "  (Lv." .. lvl .. "  |  " .. math.floor(obj.Distance or 0) .. " tiles)"
                added                                 = added + 1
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
    xpStartValue     = API.GetSkillXP(COMBAT_SKILLS[skillSelectedIndex])
    xpStartTime      = os.clock()
    xpTracking       = true
    lootSessionStart = os.clock()
    lootLog          = {}
    lootTotalGP      = 0
end

--------------------------------------------------------------------------------
-- HELPERS — Gear / Food
--------------------------------------------------------------------------------

local function addFoodItem(input)
    local id, name
    local asNumber = tonumber(input)
    if asNumber then
        id   = math.floor(asNumber)
        if id <= 0 then currentStatus = "Invalid food ID"; return end
        name = "ID " .. id
    else
        local trimmed    = input:match("^%s*(.-)%s*$")
        if trimmed == "" then currentStatus = "Enter a food ID or name"; return end
        local titleCased = trimmed:gsub("(%a)([%w]*)", function(f, r) return f:upper() .. r end)
        local results    = Item:GetAll(trimmed, false)
        if not results or #results == 0 then results = Item:GetAll(titleCased, false) end
        if not results or #results == 0 then currentStatus = "Food not found: " .. trimmed; return end
        local best = results[1]
        for _, d in ipairs(results) do if d.id < best.id then best = d end end
        id   = best.id
        name = (best.name and best.name ~= "") and best.name or trimmed
    end
    for _, entry in ipairs(foodList) do
        if entry.id == id then currentStatus = "Already in list: " .. name; return end
    end
    foodList[#foodList + 1] = { id = id, name = name }
    currentStatus = "Food added: " .. name
end

local function removeFoodItem(index)
    table.remove(foodList, index)
end

local function eatFoodFromInv()
    if not eatFood or #foodList == 0 then return end
    local hpPct = API.GetHPrecent()
    if hpPct > eatThreshold then return end

    -- Find first food item in inventory that matches our list
    local foodIds = {}
    for _, entry in ipairs(foodList) do foodIds[entry.id] = true end

    for _, item in ipairs(Inventory:GetItems()) do
        if item.id and foodIds[item.id] then
            print("[Food] Eating " .. (item.name or item.id) .. " at " .. string.format("%.0f", hpPct) .. "% HP")
            API.DoAction_Inventory1(item.id, 0, 2, API.OFF_ACT_GeneralInterface_route)
            API.RandomSleep2(300, 50, 30)
            return
        end
    end
end

--------------------------------------------------------------------------------
-- HELPERS — Loot
--------------------------------------------------------------------------------

local function snapshotInv()
    local snap = {}
    for _, item in ipairs(Inventory:GetItems()) do
        if item.id and item.id > 0 then
            snap[item.id] = (snap[item.id] or 0) + item.amount
        end
    end
    return snap
end

local function addLootItem(input)
    local id, name

    local asNumber = tonumber(input)
    if asNumber then
        -- Numeric input: store as-is; name is just for display
        id = math.floor(asNumber)
        if id <= 0 then
            currentStatus = "Invalid item ID"; return
        end
        name = "ID " .. id
    else
        -- Name input: look up by name (strict match, no partial search to avoid engine crash)
        local trimmed = input:match("^%s*(.-)%s*$")
        if trimmed == "" then
            currentStatus = "Enter an item ID or name"; return
        end
        -- Try as-is first, then title-cased (e.g. "bones" -> "Bones", "dragon bones" -> "Dragon Bones")
        local titleCased = trimmed:gsub("(%a)([%w]*)", function(f, r) return f:upper() .. r end)
        local results = Item:GetAll(trimmed, false)
        if not results or #results == 0 then
            results = Item:GetAll(titleCased, false)
        end
        if not results or #results == 0 then
            currentStatus = "Item not found: " .. trimmed; return
        end
        -- Pick the entry with the lowest ID (base item, not noted/variant)
        local best = results[1]
        for _, d in ipairs(results) do
            if d.id < best.id then best = d end
        end
        id   = best.id
        name = (best.name and best.name ~= "") and best.name or trimmed
    end

    for _, entry in ipairs(lootList) do
        if entry.id == id then
            currentStatus = "Already in list: " .. name; return
        end
    end

    local price = API.GetExchangePrice(id) or 0
    if price < 0 then price = 0 end

    lootList[#lootList + 1] = { id = id, name = name, price = price }
    currentStatus = "Added: " .. name
end

local function removeLootItem(index)
    table.remove(lootList, index)
end

local function buryBonesFromInv()
    print("[Bury] Start")
    local buried = 0
    for _ = 1, 28 do
        local boneId, boneName = nil, nil
        for _, item in ipairs(Inventory:GetItems()) do
            if item.name and item.name:lower():find("bones") then
                boneId = item.id; boneName = item.name; break
            end
        end
        if not boneId then
            print("[Bury] No more bones found, done (" .. buried .. " buried)")
            break
        end

        print("[Bury] Burying: " .. boneName .. " (id=" .. boneId .. ")")
        API.DoAction_Inventory1(boneId, 0, 1, API.OFF_ACT_GeneralInterface_route)
        API.RandomSleep2(200, 40, 30)

        local timeout = 10
        repeat
            API.RandomSleep2(80, 15, 10)
            timeout = timeout - 1
        until not API.CheckAnim(1) or timeout <= 0
        if timeout <= 0 then print("[Bury] Anim timeout hit") end

        buried = buried + 1
        API.RandomSleep2(80, 20, 10)
    end
    print("[Bury] Done")
end

-- Called after each kill: picks up ground items matching the loot list.
local function lootGroundItems()
    if not lootEnabled or #lootList == 0 then
        print("[Loot] Skipped: lootEnabled=" .. tostring(lootEnabled) .. " lootList#=" .. #lootList)
        return
    end

    -- Build flat ID list and lookup set
    local wantedIds = {}
    local idList    = {}
    for _, entry in ipairs(lootList) do
        wantedIds[entry.id] = true
        idList[#idList + 1] = entry.id
    end

    if buryBones and Inventory:IsFull() then
        print("[Loot] Inventory full, burying bones first")
        buryBonesFromInv()
    end

    local invBefore = snapshotInv()
    print("[Loot] Calling DoAction_Loot_w for " .. #idList .. " item type(s)")

    API.DoAction_Loot_w(idList, 10, API.PlayerCoordfloat(), 10)

    -- Wait for player to walk to pile and finish picking up
    API.WaitUntilMovingandAnimEnds(6, 40)
    API.RandomSleep2(300, 50, 50)

    -- Diff inventory to track what was actually looted
    local invAfter = snapshotInv()
    local idToName = {}
    for _, item in ipairs(Inventory:GetItems()) do
        if item.id then idToName[item.id] = item.name end
    end

    for id, amtAfter in pairs(invAfter) do
        local gained = amtAfter - (invBefore[id] or 0)
        if gained > 0 then
            local name  = idToName[id] or ("ID " .. id)
            local price = API.GetExchangePrice(id) or 0
            if price < 0 then price = 0 end
            -- Only log items that were intentionally looted
            if wantedIds[id] then
                local gpGained = price * gained
                lootTotalGP = lootTotalGP + gpGained
                if not lootLog[id] then
                    lootLog[id] = { name = name, qty = 0, gpEach = price, gpTotal = 0 }
                end
                lootLog[id].qty     = lootLog[id].qty + gained
                lootLog[id].gpTotal = lootLog[id].gpTotal + gpGained
            else
                -- Drop items not in the loot list (accidentally taken from pile)
                print("[Loot] Dropping unwanted: " .. name .. " x" .. gained)
                for _, item in ipairs(Inventory:GetItems()) do
                    if item.id == id and item.slot then
                        API.DoAction_Interface(0x24, item.id, 8, 1473, 5, item.slot, API.OFF_ACT_GeneralInterface_route2, 0, 0)
                        API.RandomSleep2(70, 80, 40)
                    end
                end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- HELPERS — Presets
--------------------------------------------------------------------------------

local function getSavesDir()
    local src = debug.getinfo(1, "S").source:sub(2) -- strip leading @
    local dir = src:match("^(.*[\\/])") or ""
    return dir .. "saves/"
end

local function refreshSavesList()
    local dir    = getSavesDir()
    local winDir = dir:gsub("/", "\\")
    savesList    = {}
    local handle = io.popen('dir /b "' .. winDir .. '*.txt" 2>nul')
    if handle then
        for line in handle:lines() do
            local name = line:match("^(.+)%.txt$")
            if name then savesList[#savesList + 1] = name end
        end
        handle:close()
    end
    selectedSaveIdx = math.min(selectedSaveIdx, math.max(1, #savesList))
end

local function savePreset(name)
    if name == "" then currentStatus = "Enter a preset name"; return end
    local dir    = getSavesDir()
    local winDir = dir:gsub("/", "\\")
    os.execute('mkdir "' .. winDir .. '" 2>nul')
    local path = dir .. name .. ".txt"
    local f    = io.open(path, "w")
    if not f then currentStatus = "Could not write preset"; return end
    f:write("return {\n")
    -- Target
    f:write("    manualName      = " .. string.format("%q", manualName) .. ",\n")
    f:write("    selectedIndex   = " .. tostring(selectedIndex) .. ",\n")
    f:write("    scanDistance    = " .. tostring(scanDistance) .. ",\n")
    f:write("    trackedSkill    = " .. tostring(skillSelectedIndex) .. ",\n")
    f:write("    capturedNames   = {\n")
    for _, n in ipairs(capturedNames) do
        f:write(string.format("        %q,\n", n))
    end
    f:write("    },\n")
    f:write("    capturedDisplay = {\n")
    for _, d in ipairs(capturedDisplay) do
        f:write(string.format("        %q,\n", d))
    end
    f:write("    },\n")
    -- Gear / Food
    f:write("    eatFood         = " .. tostring(eatFood) .. ",\n")
    f:write("    eatThreshold    = " .. tostring(eatThreshold) .. ",\n")
    f:write("    foodList        = {\n")
    for _, entry in ipairs(foodList) do
        f:write(string.format("        { id = %d, name = %q },\n", entry.id, entry.name))
    end
    f:write("    },\n")
    -- Loot
    f:write("    lootEnabled     = " .. tostring(lootEnabled) .. ",\n")
    f:write("    buryBones       = " .. tostring(buryBones) .. ",\n")
    f:write("    lootList        = {\n")
    for _, entry in ipairs(lootList) do
        f:write(string.format("        { id = %d, name = %q, price = %d },\n",
            entry.id, entry.name, entry.price))
    end
    f:write("    },\n")
    f:write("}\n")
    f:close()
    currentStatus = "Saved: " .. name
    refreshSavesList()
end

local function loadPreset(name)
    if name == "" then currentStatus = "No preset selected"; return end
    local path       = getSavesDir() .. name .. ".txt"
    local chunk, err = loadfile(path)
    if not chunk then currentStatus = "Load error: " .. (err or "?"); return end
    local ok, data   = pcall(chunk)
    if not ok or type(data) ~= "table" then currentStatus = "Invalid preset file"; return end
    -- Target
    if type(data.manualName)    == "string"  then manualName         = data.manualName    end
    if type(data.scanDistance)  == "number"  then scanDistance       = data.scanDistance  end
    if type(data.trackedSkill)  == "number"  then skillSelectedIndex = data.trackedSkill  end
    if type(data.capturedNames) == "table" then
        capturedNames   = {}
        capturedDisplay = {}
        for i, n in ipairs(data.capturedNames) do
            if type(n) == "string" then
                capturedNames[#capturedNames + 1]     = n
                capturedDisplay[#capturedDisplay + 1] =
                    (type(data.capturedDisplay) == "table" and data.capturedDisplay[i]) or n
            end
        end
    end
    if type(data.selectedIndex) == "number" then
        selectedIndex = math.min(data.selectedIndex, math.max(1, #capturedNames))
    end
    -- Gear / Food
    if type(data.eatFood)      == "boolean" then eatFood      = data.eatFood      end
    if type(data.eatThreshold) == "number"  then eatThreshold = data.eatThreshold end
    if type(data.foodList)     == "table" then
        foodList = {}
        for _, entry in ipairs(data.foodList) do
            if type(entry.id) == "number" and type(entry.name) == "string" then
                foodList[#foodList + 1] = { id = entry.id, name = entry.name }
            end
        end
    end
    -- Loot
    if type(data.lootEnabled) == "boolean" then lootEnabled = data.lootEnabled end
    if type(data.buryBones)   == "boolean" then buryBones   = data.buryBones   end
    if type(data.lootList)    == "table" then
        lootList = {}
        for _, entry in ipairs(data.lootList) do
            if type(entry.id) == "number" and type(entry.name) == "string" then
                lootList[#lootList + 1] = {
                    id    = entry.id,
                    name  = entry.name,
                    price = type(entry.price) == "number" and entry.price or 0,
                }
            end
        end
    end
    currentStatus = "Loaded: " .. name
end

local function deletePreset(name)
    if name == "" then return end
    os.remove(getSavesDir() .. name .. ".txt")
    currentStatus = "Deleted: " .. name
    refreshSavesList()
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
    if n >= 1e6 then
        return string.format("%.2fm", n / 1e6)
    elseif n >= 1e3 then
        return string.format("%.1fk", n / 1e3)
    end
    return tostring(math.floor(n))
end

local function formatGP(n)
    if n >= 1e9 then
        return string.format("%.2fb", n / 1e9)
    elseif n >= 1e6 then
        return string.format("%.2fm", n / 1e6)
    elseif n >= 1e3 then
        return string.format("%.1fk", n / 1e3)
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
        if gui:buttonSecondary("X  Remove") then
            removeSelected(); running = false
        end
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
        if nc then
            manualName = newName; if manualName ~= "" then running = false end
        end
        gui:spacing(1)
        if manualName ~= "" then gui:statusText("Using manual: " .. manualName, "info") end
    end
    gui:separator()

    local targetName = getTargetName()
    local canStart   = targetName ~= nil and targetName ~= ""

    if running then
        if gui:buttonDanger("  Stop  ") then
            running = false; xpTracking = false; currentStatus = "Stopped"
        end
    else
        if canStart then
            if gui:buttonSuccess("  Start Fighting  ") then
                running = true; currentStatus = "Starting..."; startTracking()
            end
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
            gui:tableRow("Target", targetName)
            gui:tableRow("Distance", scanDistance .. " tiles")
            gui:tableRow("Looting", lootEnabled and (#lootList .. " item(s)") or "disabled")
            gui:tableRow("State", running and "Fighting" or "Idle")
        end
        gui:endColumns()
    end
end

--------------------------------------------------------------------------------
-- GUI — Gear tab
--------------------------------------------------------------------------------

local function drawGearTab()
    -- Eat food toggle
    eatFood, _ = gui:checkbox("Eat food", eatFood)
    gui:separator()

    -- Threshold slider (only useful when enabled)
    gui:text("Eat threshold", "label")
    gui:spacing(1)
    local newThresh, tc = gui:sliderInt("##eatthresh", eatThreshold, 1, 99, eatThreshold .. "%%")
    if tc then eatThreshold = newThresh end
    gui:spacing(1)
    gui:statusText("Eat when HP drops below " .. eatThreshold .. "%", eatFood and "info" or "warning")
    gui:separator()

    -- Food input
    gui:text("Add food by ID or name", "label")
    gui:spacing(1)
    if gui:beginColumns("##foodadd", { 0.70, 0.30 }) then
        gui:nextRow()
        local newStr, sc = gui:inputText("##newfoodid", newFoodIdStr)
        if sc then newFoodIdStr = newStr end
        gui:nextColumn()
        if gui:button("Add") then
            addFoodItem(newFoodIdStr)
            newFoodIdStr = ""
        end
    end
    gui:endColumns()
    gui:spacing(2)

    -- Food list
    if #foodList == 0 then
        gui:text("No food in list.", "hint")
    else
        gui:text("Food list", "label")
        gui:spacing(1)
        if ImGui.BeginTable("##fooditems", 3, 0) then
            ImGui.TableSetupColumn("ID",   ImGuiTableColumnFlags.WidthFixed,   60)
            ImGui.TableSetupColumn("Name", ImGuiTableColumnFlags.WidthStretch, 1)
            ImGui.TableSetupColumn("",     ImGuiTableColumnFlags.WidthFixed,   36)
            ImGui.TableHeadersRow()
            local toRemove = nil
            for i, entry in ipairs(foodList) do
                ImGui.TableNextRow()
                ImGui.TableNextColumn(); ImGui.Text(tostring(entry.id))
                ImGui.TableNextColumn(); ImGui.Text(entry.name)
                ImGui.TableNextColumn()
                if ImGui.SmallButton("X##f" .. i) then toRemove = i end
            end
            ImGui.EndTable()
            if toRemove then removeFoodItem(toRemove) end
        end
    end
end

--------------------------------------------------------------------------------
-- GUI — Stats tab
--------------------------------------------------------------------------------

local function drawStatsTab()
    gui:text("Tracked skill", "label")
    gui:spacing(1)
    local newSkillIdx, skillChanged = gui:combo("##skillcombo", skillSelectedIndex, COMBAT_SKILLS, 8)
    if skillChanged then
        skillSelectedIndex = newSkillIdx; if running then startTracking() end
    end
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
        gui:tableRow("Current level", tostring(currentLvl))
        gui:tableRow("XP gained", formatXP(gained))
        gui:tableRow("XP / hour", xpPerHour > 0 and formatXP(xpPerHour) or "--")
        gui:tableRow("XP to next level", formatXP(xpToNext))
        gui:tableRow("Time to level", formatTime(timeToNext))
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

    if not xpTracking then
        gui:statusText("Start fighting to begin tracking.", "info")
    elseif elapsed < 6 then
        gui:statusText("Gathering data...", "info")
    else
        gui:statusText("Tracking " .. skill .. " — " .. string.format("%.0fs elapsed", elapsed), "success")
    end
end

--------------------------------------------------------------------------------
-- GUI — Loot tab
--------------------------------------------------------------------------------

local function drawLootTab()
    -- Enable toggle + bury toggle side by side
    if gui:beginColumns("##lootswitches", { 0.5, 0.5 }) then
        gui:nextRow()
        lootEnabled, _ = gui:checkbox("Enable looting", lootEnabled)
        gui:nextColumn()
        buryBones, _ = gui:checkbox("Bury bones", buryBones)
    end
    gui:endColumns()

    gui:separator()

    gui:text("Add item by ID or name", "label")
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
            ImGui.TableSetupColumn("ID", ImGuiTableColumnFlags.WidthFixed, 60)
            ImGui.TableSetupColumn("Name", ImGuiTableColumnFlags.WidthStretch, 1)
            ImGui.TableSetupColumn("GE", ImGuiTableColumnFlags.WidthFixed, 80)
            ImGui.TableSetupColumn("", ImGuiTableColumnFlags.WidthFixed, 36)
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

    -- Loot log
    gui:separator()
    if gui:beginColumns("##lootlogheader", { 0.6, 0.4 }) then
        gui:nextRow()
        gui:text("Loot log", "label")
        gui:nextColumn()
        if gui:buttonSecondary("Reset log") then
            lootLog = {}; lootTotalGP = 0; lootSessionStart = os.clock()
        end
    end
    gui:endColumns()
    gui:spacing(1)

    local elapsed   = lootSessionStart > 0 and (os.clock() - lootSessionStart) or 0
    local gpPerHour = (elapsed > 5) and (lootTotalGP / elapsed * 3600) or 0

    -- Sort log entries by gpTotal descending
    local sorted    = {}
    for id, entry in pairs(lootLog) do
        sorted[#sorted + 1] = {
            id = id,
            name = entry.name,
            qty = entry.qty,
            gpEach = entry.gpEach,
            gpTotal = entry
                .gpTotal
        }
    end
    table.sort(sorted, function(a, b) return a.gpTotal > b.gpTotal end)

    if #sorted == 0 then
        gui:text("No loot recorded yet.", "hint")
    else
        if ImGui.BeginTable("##lootlog", 4, 0) then
            ImGui.TableSetupColumn("Item", ImGuiTableColumnFlags.WidthStretch, 1)
            ImGui.TableSetupColumn("Qty", ImGuiTableColumnFlags.WidthFixed, 36)
            ImGui.TableSetupColumn("GP/ea", ImGuiTableColumnFlags.WidthFixed, 60)
            ImGui.TableSetupColumn("Total", ImGuiTableColumnFlags.WidthFixed, 64)
            ImGui.TableHeadersRow()
            for _, e in ipairs(sorted) do
                ImGui.TableNextRow()
                ImGui.TableNextColumn(); ImGui.Text(e.name)
                ImGui.TableNextColumn(); ImGui.Text(tostring(e.qty))
                ImGui.TableNextColumn(); ImGui.Text(e.gpEach > 0 and formatGP(e.gpEach) or "—")
                ImGui.TableNextColumn(); ImGui.Text(e.gpTotal > 0 and formatGP(e.gpTotal) .. " gp" or "—")
            end
            ImGui.EndTable()
        end
        gui:spacing(1)
        if gui:beginInfoTable("##loottotals") then
            gui:tableRow("Total GP", lootTotalGP > 0 and formatGP(lootTotalGP) .. " gp" or "—")
            gui:tableRow("GP / hr", gpPerHour > 0 and formatGP(gpPerHour) .. " gp" or "—")
        end
        gui:endColumns()
    end
end

--------------------------------------------------------------------------------
-- GUI — Presets tab
--------------------------------------------------------------------------------

local function drawPresetsTab()
    gui:text("Save / load a preset", "label")
    gui:spacing(1)

    -- Name input + Save button
    if gui:beginColumns("##presetsave", { 0.68, 0.32 }) then
        gui:nextRow()
        local newName, nameChanged = gui:inputText("##savename", saveName)
        if nameChanged then saveName = newName end
        gui:nextColumn()
        if gui:buttonSuccess("Save") then savePreset(saveName) end
    end
    gui:endColumns()
    gui:separator()

    -- Saved-file list + Refresh
    gui:text("Saved presets", "label")
    gui:spacing(1)

    if gui:beginColumns("##presetlist", { 0.68, 0.32 }) then
        gui:nextRow()
        local opts = #savesList > 0 and savesList or { "-- no saves --" }
        local newIdx, changed = gui:combo("##savescombo", selectedSaveIdx, opts, 8)
        if changed and #savesList > 0 then selectedSaveIdx = newIdx end
        gui:nextColumn()
        if gui:button("Refresh") then refreshSavesList() end
    end
    gui:endColumns()
    gui:spacing(1)

    -- Load + Delete
    if gui:beginColumns("##presetactions", { 0.5, 0.5 }) then
        gui:nextRow()
        if gui:button("Load selected") then
            if #savesList > 0 then loadPreset(savesList[selectedSaveIdx]) end
        end
        gui:nextColumn()
        if gui:buttonDanger("Delete") then
            if #savesList > 0 then deletePreset(savesList[selectedSaveIdx]) end
        end
    end
    gui:endColumns()
    gui:separator()

    local statusKind = currentStatus:find("^Saved:") and "success"
        or currentStatus:find("^Loaded:") and "success"
        or currentStatus:find("^Deleted:") and "error"
        or "info"
    gui:statusText(currentStatus, statusKind)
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
            if gui:beginTab("  Target  ") then
                gui:spacing(2); drawTargetTab(); gui:endTab()
            end
            if gui:beginTab("  Gear  ") then
                gui:spacing(2); drawGearTab(); gui:endTab()
            end
            if gui:beginTab("  Stats  ") then
                gui:spacing(2); drawStatsTab(); gui:endTab()
            end
            if gui:beginTab("  Loot  ") then
                gui:spacing(2); drawLootTab(); gui:endTab()
            end
            if gui:beginTab("  Presets  ") then
                gui:spacing(2); drawPresetsTab(); gui:endTab()
            end
            gui:endTabBar()
        end
    end
    gui:endWindow()
    gui:popTheme(colorCount, styleCount)
end

--------------------------------------------------------------------------------
-- MAIN LOOP
--------------------------------------------------------------------------------

refreshSavesList()
ClearRender()
DrawImGui(function() drawGUI() end)

while API.Read_LoopyLoop() do
    if running then
        local target = getTargetName()

        if not target or target == "" then
            running = false; currentStatus = "No target set"
        else
            eatFoodFromInv()

            local targetHP = API.GetTargetHealth()
            local alive    = targetHP > 0

            print("[Loop] alive=" .. tostring(alive) .. " HP=" .. targetHP .. " wasInCombat=" .. tostring(wasInCombat))

            if alive then
                wasInCombat = true
                currentStatus = "In combat: " .. target .. "  HP: " .. targetHP
                API.RandomSleep2(300, 50, 0)
            elseif wasInCombat then
                -- Target just died: loot + bury, then find next
                print("[Loop] Target died, starting loot phase")
                wasInCombat = false
                lootGroundItems()
                if buryBones then buryBonesFromInv() end
                print("[Loop] Loot phase done, attacking next")
                attackTarget(target)
                currentStatus = "Attacking: " .. target
                API.RandomSleep2(400, 100, 50)
            else
                -- No target locked yet: keep attacking
                print("[Loop] No target, attacking")
                attackTarget(target)
                currentStatus = "Attacking: " .. target
                API.RandomSleep2(400, 100, 50)
            end
        end
    else
        API.RandomSleep2(200, 0, 0)
    end
end

ClearRender()
