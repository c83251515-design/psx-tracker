-- PSX notifier. Set getgenv().PSX_WEBHOOK and getgenv().PSX_DISCORD_ID first (the bot's /setup gives both).
local CFG = {
    BEAT_SECONDS = 60,
    SCAN_SECONDS = 3,
    MERCHANT_WORD = "merchant",  -- looked for in the game's system chat messages
    MERCHANT_COOLDOWN = 60,
}

local env = getgenv and getgenv() or _G
local url, user_id = env.PSX_WEBHOOK, env.PSX_DISCORD_ID
local send_request = request or http_request or (syn and syn.request) or (http and http.request)
if type(url) ~= "string" or not string.match(url, "^https://[%w%.]*discord%.com/api/webhooks/%d+/[%w_%-]+$") then
    warn("[PSX notify] PSX_WEBHOOK is missing or not a Discord webhook link")
    return
end
if not send_request then warn("[PSX notify] executor has no request function") return end

if env.psx_notify_stop then env.psx_notify_stop() end
local alive, connections = true, {}
env.psx_notify_stop = function()
    alive = false
    for _, connection in ipairs(connections) do connection:Disconnect() end
end

local HttpService = game:GetService("HttpService")
local GuiService = game:GetService("GuiService")
if not game:IsLoaded() then game.Loaded:Wait() end
local Player = game:GetService("Players").LocalPlayer
local library = require(game:GetService("ReplicatedStorage"):WaitForChild("Framework"):WaitForChild("Library"))

-- returns the response, or nil and the HTTP status when there was one
local function call(method, target, body)
    for _ = 1, 3 do
        local ok, response = pcall(send_request, { Url = target, Method = method,
            Headers = { ["Content-Type"] = "application/json" }, Body = HttpService:JSONEncode(body) })
        if not ok or type(response) ~= "table" then
            warn("[PSX notify] request failed: " .. tostring(response))
            return nil
        end
        local code = tonumber(response.StatusCode or response.status_code)
        if code ~= 429 then
            if not code or code >= 300 then
                warn("[PSX notify] Discord answered " .. tostring(code))
                return nil, code
            end
            return response
        end
        local decoded, data = pcall(HttpService.JSONDecode, HttpService, response.Body)
        task.wait(decoded and type(data) == "table" and tonumber(data.retry_after) or 5)
    end
    return nil, 429
end

local function notify(title, text, color, ping)
    local mention = ping and type(user_id) == "string" and string.match(user_id, "^%d+$") ~= nil
    return call("POST", url, {
        content = mention and ("<@" .. user_id .. ">") or "",
        allowed_mentions = { parse = {}, users = mention and { user_id } or nil },
        embeds = { { title = title, description = text, color = color,
            footer = { text = Player.Name }, timestamp = DateTime.now():ToIsoDate() } },
    })
end

local function get_save()
    local ok, save = pcall(function() return library.Save.Get() end)
    if ok and type(save) == "table" and type(save.Pets) == "table" then return save end
end

local function huge_name(pet)
    local info = library.Directory.Pets[tostring(pet.id)]
    if not (info and info.huge) then return nil end
    local variant = pet.dm and "Dark Matter " or pet.r and "Rainbow " or pet.g and "Golden " or ""
    return variant .. tostring(info.name or pet.id)
end

local save = get_save()
while alive and not save do task.wait(1) save = get_save() end
if not alive then return end

local known = {} -- pet uid -> true; what is owned at start is never announced
for _, pet in pairs(save.Pets) do
    if pet.uid then known[pet.uid] = true end
end

local started, was_full = os.clock(), false
local function status_text()
    local hook = env.psx_hook
    local hatches = hook and hook.stats and hook.stats.hatches
    local current = get_save()
    local count = 0
    if current then for _ in pairs(current.Pets) do count = count + 1 end end
    return string.format("🟢 Online as %s | %d min | pets %d%s | updated <t:%d:R>",
        Player.Name, math.floor((os.clock() - started) / 60), count,
        hatches and (" | hatched " .. hatches) or "", os.time())
end

-- the status message id is kept on disk, so a rejoin or re-run edits the same message
local ID_FILE = "psx_notify_" .. Player.Name .. ".txt"
local hook_id = string.match(url, "/webhooks/(%d+)/")
local message_id
if isfile and readfile then
    local ok, text = pcall(function() return isfile(ID_FILE) and readfile(ID_FILE) end)
    if ok and type(text) == "string" then
        local saved_hook, saved_message = string.match(text, "^(%d+):(%d+)$")
        if saved_hook == hook_id then message_id = saved_message end
    end
end

local function beat()
    if not message_id then
        local response = call("POST", url .. "?wait=true", { content = status_text() })
        if not response then return end
        local ok, data = pcall(HttpService.JSONDecode, HttpService, response.Body)
        if not (ok and type(data) == "table" and data.id) then return end
        message_id = data.id
        if writefile then pcall(writefile, ID_FILE, hook_id .. ":" .. message_id) end
    end
    -- the bot counts edits, so a new message is edited at once
    local response, code = call("PATCH", url .. "/messages/" .. message_id, { content = status_text() })
    -- only a deleted message is replaced; a network error keeps the id for the next beat
    if not response and code == 404 then message_id = nil end
end

task.spawn(function()
    while alive do
        local ok, err = pcall(beat)
        if not ok then warn("[PSX notify] heartbeat: " .. tostring(err)) end
        task.wait(CFG.BEAT_SECONDS)
    end
end)

task.spawn(function()
    while alive do
        local current = get_save()
        if current then
            local count = 0
            for _, pet in pairs(current.Pets) do
                count = count + 1
                if pet.uid and not known[pet.uid] then
                    known[pet.uid] = true
                    local name = huge_name(pet)
                    if name then notify("🎉 New huge pet", name, 0xFF286E, true) end
                end
            end
            local full = type(current.MaxSlots) == "number" and count >= current.MaxSlots
            if full and not was_full then
                notify("📦 Inventory full", count .. "/" .. current.MaxSlots, 0xE0A020, true)
            end
            was_full = full
        end
        task.wait(CFG.SCAN_SECONDS)
    end
end)

table.insert(connections, GuiService.ErrorMessageChanged:Connect(function()
    local message = GuiService:GetErrorMessage()
    if message == "" then return end
    -- a failed teleport (server hop) shows an error too, but the account is still in the game
    local ok, kind = pcall(function() return GuiService:GetErrorType() end)
    if ok and string.find(tostring(kind), "Teleport", 1, true) then return end
    env.psx_notify_stop()
    notify("🔴 Disconnected", message, 0xC84141, true)
end))

-- the game announces the merchant in system chat, wrapped in rich text tags
local next_merchant = {}
local ok, err = pcall(function()
    table.insert(connections, game:GetService("TextChatService").MessageReceived:Connect(function(message)
        if message.TextSource ~= nil then return end -- a player typed it
        local text = string.gsub(message.Text, "<[^<>]*>", "")
        local lower = string.lower(text)
        if not string.find(lower, CFG.MERCHANT_WORD, 1, true) then return end
        local left = string.find(lower, "departed", 1, true) ~= nil
        if os.clock() < (next_merchant[left] or 0) then return end
        next_merchant[left] = os.clock() + CFG.MERCHANT_COOLDOWN
        if not left then notify("🛒 Merchant arrived", text, 0x408CFF, true) end
    end))
end)
if not ok then warn("[PSX notify] merchant alerts unavailable: " .. tostring(err)) end

notify("✅ Tracker connected", "Huge pets, merchant, full inventory and disconnects will show here.", 0x2EAA5A, false)
