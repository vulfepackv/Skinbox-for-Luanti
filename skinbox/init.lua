local S = core.get_translator("skinbox")
local store = core.get_mod_storage()
local F = core.formspec_escape
local function load(key) return core.deserialize(store:get_string(key)) or {} end
local function save(key, t) store:set_string(key, core.serialize(t)) end

local skins = load("skins")     -- name -> {author, desc, code, owner, private}
local worn = load("worn")       -- player -> code
local removed = load("removed") -- hash -> true (deleted by a moderator)
local blocked = load("blocked") -- player -> true
local limits = load("limits")   -- player -> personal skin limit
local max_skins = tonumber(core.settings:get("skinbox.max_skins_per_player") or 0) or 0
local function number_setting(key, default)
  return tonumber(core.settings:get(key) or default) or default
end
local max_total = number_setting("skinbox.max_skins_total", 300) -- 0: no limit
local arm_days = number_setting("skinbox.arm_expiry_days", 30)   -- 0: never expire
local arms3d = core.settings:get_bool("skinbox.arms_3d", true)
local seen = load("seen")       -- player -> time last online
local drafts = {}

-- Favorites point at a permanent ID, so renaming a skin keeps its star
local function new_uid()
  local n = store:get_int("next_uid") + 1
  store:set_int("next_uid", n)
  return n
end
for _, s in pairs(skins) do s.uid = s.uid or new_uid() end
save("skins", skins)
local mcl = core.global_exists("mcl_player")
local picker = core.settings:get("skinbox.picker_url") or
  "https://vulfepackv.github.io/Skinbox-for-Luanti/"
local need_priv = core.settings:get_bool("skinbox.require_upload_priv", false)

core.register_privilege("skinbox_moderator", {
  description = S("Delete or rename anyone's skin and block uploaders"),
  give_to_singleplayer = false,
})
core.register_privilege("skinbox_upload", {
  description = S("Upload skins when uploading is restricted"),
})

local function is_mod(name)
  return core.check_player_privs(name, {skinbox_moderator = true}) or
    core.check_player_privs(name, {server = true})
end
local function may_upload(name)
  return is_mod(name) or (not blocked[name] and
    (not need_priv or core.check_player_privs(name, {skinbox_upload = true})))
end

local function count(name)
  local n = 0
  for _, s in pairs(skins) do
    if s.owner == name then n = n + 1 end
  end
  return n
end
local function total()
  local n = 0
  for _ in pairs(skins) do n = n + 1 end
  return n
end
-- nil means unlimited; a personal limit overrides the server setting
local function limit_for(name)
  if is_mod(name) then return nil end
  return limits[name] or (max_skins > 0 and max_skins or nil)
end

-- Returns clean base64 and height for a 64x32 or 64x64 PNG
local function check(code)
  code = (code or ""):gsub("%s", "")
  if code:find("^cape[:+]") or code:find("^elytra:") then
    return nil, S("That is a cape code. Use the Capes tab.")
  end
  local slim, data = code:match("^(slim:)(.*)$")
  data = data or code
  if #data > 24000 then return nil, S("That skin code is too large.") end
  local raw = core.decode_base64(data)
  if not raw or raw:sub(1, 8) ~= "\137PNG\r\n\26\n" then
    return nil, S("Paste the code from the skin picker.")
  end
  -- Every complete PNG ends the same way, so a half-copied code fails here
  if raw:sub(-8) ~= "IEND\174B`\130" then
    return nil, S("That code is incomplete. Copy it again.")
  end
  local function u32(i)
    local a, b, c, d = raw:byte(i, i + 3)
    if not d then return 0 end
    return a * 16777216 + b * 65536 + c * 256 + d
  end
  local h = u32(21)
  if u32(17) ~= 64 or (h ~= 32 and h ~= 64) then
    return nil, S("The skin must be 64x32 or 64x64.")
  end
  return code, h, slim ~= nil
end

local function is_slim(code) return code:sub(1, 5) == "slim:" end
local function png(code) return is_slim(code) and code:sub(6) or code end
local function tex(code) return "[png:" .. png(code) end
local function hash(code) return core.sha1(png(code)) end
local function esc(s) return (s:gsub("[\\^:]", "\\%0")) end
-- Decoding a skin just to learn its size is repeated work, so remember it
local heights = {}
local function height(code)
  local h = heights[code]
  if h == nil then
    h = select(2, check(code)) or false
    heights[code] = h
  end
  return h or nil
end

local function arm_image(code)
  local arm = "[combine:" .. (is_slim(code) and 3 or 4) .. "x12:-44,-20=" ..
    esc(tex(code)) .. "^[transformFY"
  return "[combine:16x16:8,4=" .. esc(arm)
end

-- The arm models expect 64x32, and the right arm sits in the top half
local function hand_texture(code)
  if height(code) == 64 then return "[combine:64x32:0,0=" .. esc(tex(code)) end
  return tex(code)
end

local function base_mesh()
  if mcl then return "mcl_armor_character.b3d" end
  if core.global_exists("armor") then return "3d_armor_character.b3d" end
  return "character.b3d"
end
-- Stretch 3 pixel arms to 4 for a model that expects regular arms
local function widened(code)
  local skin = esc(tex(code))
  local out = {"[combine:64x32:0,0=" .. skin}
  for _, f in ipairs({{44, 16, 3, 4, 44}, {47, 16, 3, 4, 48}, {44, 20, 3, 12, 44},
      {47, 20, 4, 12, 48}, {51, 20, 3, 12, 52}}) do
    local piece = "[combine:" .. f[3] .. "x" .. f[4] .. ":-" .. f[1] .. ",-" .. f[2] ..
      "=" .. skin .. "^[resize:4x" .. f[4]
    out[#out + 1] = f[5] .. "," .. f[2] .. "=" .. esc(piece)
  end
  local result = table.concat(out, ":")
  -- Player textures are sent in a field with a hard size limit
  return #result < 60000 and result or hand_texture(code)
end

-- Animation mods bring their own player models. Swapping those out breaks them,
-- so once one is seen, leave every model alone and repaint it with a 64x32 copy.
local foreign = core.get_modpath("character_anim") ~= nil
local function detect(player)
  local mesh = player:get_properties().mesh
  if not mesh or mesh == "" or mesh:find("^skinbox_") then return end
  local female = base_mesh():gsub("%.b3d$", "_female.b3d")
  if mesh ~= base_mesh() and mesh ~= female and mesh ~= "character.b3d" then
    foreign = true
  end
end

local function shown(code)
  if not foreign then return tex(code) end
  return is_slim(code) and widened(code) or hand_texture(code)
end

local function mesh_for(h, slim)
  if foreign then return base_mesh() end
  if slim then
    return (h == 64 and "skinbox_slim_" or "skinbox_slim32_") .. base_mesh()
  end
  return (h == 64 and "skinbox_" or "") .. base_mesh()
end

-- Games keep their own model name (for animations); only the mesh is swapped
local original_mesh = {}
local function set_mesh(player)
  detect(player)
  if foreign then return end
  local code = player:get_meta():get_string("skinbox:code")
  if code == "" then return end
  local h = height(code)
  local name = player:get_player_name()
  local now = player:get_properties().mesh
  if not h or not now or now == "" then return end
  if not now:find("^skinbox_") then original_mesh[name] = original_mesh[name] or now end
  local want = mesh_for(h, is_slim(code))
  if now ~= want and now:find("character") then
    player:set_properties({mesh = want})
  end
end

local function skin_of(player)
  local code = player:get_meta():get_string("skinbox:code")
  return code ~= "" and shown(code) or nil
end

local function wrap(tbl, key, fn)
  local old = tbl[key]
  tbl[key] = function(...) return fn(old, ...) end
end

local hand3d = {}
local wear, unwear

if mcl then
  local templates = {}
  for id, def in pairs(core.registered_nodes) do
    if id:find("^mcl_meshhand:") and def.mesh == "mcl_meshhand.b3d" then
      local m = id:match("_male_(%a+)$") or id:match(":hand_(%a+)$")
      if m then templates[m] = def end
    end
  end
  local function register(code)
    if not code or hand3d[code] or removed[hash(code)] or not height(code)
        or not (templates.surv and templates.crea) then return end
    local prefix = "skinbox:h_" .. core.sha1(code) .. "_"
    for m, template in pairs(templates) do
      local def = table.copy(template)
      def.tiles = {hand_texture(code)}
      if is_slim(code) then def.mesh = "mcl_meshhand_female.b3d" end
      core.register_node(prefix .. m, def)
    end
    hand3d[code] = prefix
  end
  -- Saved skins first, then skins worn by players who were online recently,
  -- never more than the server's skin limit
  local made, now = 0, os.time()
  local function add(code)
    if hand3d[code] or (max_total > 0 and made >= max_total) then return end
    register(code)
    if hand3d[code] then made = made + 1 end
  end
  if arms3d then
    local ids = {}
    for id in pairs(skins) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do add(skins[id].code) end

    local players = {}
    for player in pairs(worn) do
      seen[player] = seen[player] or now -- records from before this setting
      if arm_days == 0 or now - seen[player] <= arm_days * 86400 then
        players[#players + 1] = player
      end
    end
    table.sort(players, function(x, y) return seen[x] > seen[y] end)
    for _, player in ipairs(players) do add(worn[player]) end
    save("seen", seen)
  end

  local function set_hand(player)
    local code = player:get_meta():get_string("skinbox:code")
    if code == "" then return end
    local inv = player:get_inventory()
    local hand = inv:get_stack("hand", 1)
    if hand:is_empty() then return end
    local meta = hand:get_meta():to_table()
    meta.fields.wield_image = nil
    if hand3d[code] then
      local creative = core.is_creative_enabled(player:get_player_name())
      hand = ItemStack(hand3d[code] .. (creative and "crea" or "surv"))
      hand:get_meta():from_table(meta)
    else
      hand:get_meta():set_string("wield_image", arm_image(code))
    end
    inv:set_stack("hand", 1, hand)
  end

  wrap(mcl_player, "player_set_skin", function(old, player, texture)
    old(player, skin_of(player) or texture)
    set_mesh(player)
  end)
  wrap(mcl_player, "player_set_model", function(old, player, model)
    old(player, model)
    set_mesh(player)
  end)
  -- The inventory preview builds its own model[] from the game's model name,
  -- so give it the mesh that matches the skin's layout
  if mcl_player.get_player_formspec_model then
    wrap(mcl_player, "get_player_formspec_model", function(old, player, ...)
      local form = old(player, ...)
      local code = player:get_meta():get_string("skinbox:code")
      local h = code ~= "" and height(code)
      if not h then return form end
      return (form:gsub(";mcl_armor_character[%a_]*%.b3d;",
        ";" .. mesh_for(h, is_slim(code)) .. ";"))
    end)
  end

  if mcl_player.register_on_visual_change then
    mcl_player.register_on_visual_change(set_hand)
  end
  if core.global_exists("mcl_gamemode") then
    mcl_gamemode.register_on_gamemode_change(set_hand)
  end

  wear = function(player, code)
    detect(player) -- before choosing which texture to paint
    mcl_player.player_set_skin(player, shown(code))
    set_hand(player)
  end
  unwear = function(player)
    if core.global_exists("mcl_skins") and mcl_skins.update_player_skin then
      mcl_skins.update_player_skin(player)
    else
      mcl_player.player_set_skin(player, "character.png")
    end
    if core.global_exists("mcl_meshhand") then mcl_meshhand.update_player(player) end
  end
else
  local base = core.registered_items[""] or {}
  core.register_craftitem("skinbox:hand", {
    description = S("Skin hand"),
    inventory_image = "blank.png",
    wield_scale = {x = 1, y = 1, z = 2.5},
    tool_capabilities = base.tool_capabilities,
    range = base.range,
    groups = {not_in_creative_inventory = 1},
  })
  local uses_api = core.global_exists("player_api")
  local uses_armor = core.global_exists("armor") and armor.update_player_visuals
  local function body(player, texture)
    if uses_api then
      player_api.set_texture(player, 1, texture)
    else
      player:set_properties({textures = {texture}})
    end
  end
  if uses_api then
    wrap(player_api, "set_model", function(old, player, model)
      old(player, model)
      set_mesh(player)
    end)
  end
  if uses_armor then
    wrap(armor, "update_player_visuals", function(old, self, player)
      local entry = player and self.textures[player:get_player_name()]
      if entry and skin_of(player) then entry.skin = skin_of(player) end
      old(self, player)
      if player then set_mesh(player) end
    end)
  end

  wear = function(player, code)
    detect(player) -- before choosing which texture to paint
    body(player, shown(code))
    -- The armor repaint already sets the mesh, so only do one of the two
    if uses_armor and armor.textures[player:get_player_name()] then
      armor:update_player_visuals(player)
    else
      set_mesh(player)
    end
    local inv = player:get_inventory()
    inv:set_size("hand", 1)
    local hand = ItemStack("skinbox:hand")
    hand:get_meta():set_string("wield_image", arm_image(code))
    inv:set_stack("hand", 1, hand)
  end
  unwear = function(player)
    body(player, "character.png")
    local name = player:get_player_name()
    if uses_armor and armor.textures[name] then
      armor.textures[name].skin = armor:get_player_skin(name)
      armor:update_player_visuals(player)
    end
    player:get_inventory():set_size("hand", 0)
  end

  -- The hand is saved with the player, so remove it on the way out. Otherwise
  -- it stays behind if the mod is uninstalled. Joining puts it back.
  local function take_hand(player)
    local inv = player:get_inventory()
    if inv:get_size("hand") > 0 and inv:get_stack("hand", 1):get_name() == "skinbox:hand" then
      inv:set_size("hand", 0)
    end
  end
  core.register_on_leaveplayer(take_hand)
  core.register_on_shutdown(function()
    for _, player in ipairs(core.get_connected_players()) do take_hand(player) end
  end)
end

local function reset(player)
  local name = player:get_player_name()
  player:get_meta():set_string("skinbox:code", "")
  unwear(player)
  if original_mesh[name] then player:set_properties({mesh = original_mesh[name]}) end
  worn[name] = nil
  save("worn", worn)
end

local function apply(player, code)
  local name = player:get_player_name()
  player:get_meta():set_string("skinbox:code", code)
  wear(player, code)
  if worn[name] ~= code then
    worn[name] = code
    save("worn", worn)
  end
end

local function visible(id, name)
  local s = skins[id]
  return s and (not s.private or s.owner == name or is_mod(name))
end

local function favorites(player)
  return core.deserialize(player:get_meta():get_string("skinbox:favid")) or {}
end

local PER_PAGE = 8
local MAX_LENGTH = {search = 32, name = 32, author = 32, desc = 120}

-- Shorten text without cutting a multi-byte letter in half
local function cut(text, max)
  if #text <= max then return text end
  return (text:sub(1, max + 1):gsub("[%z\1-\127\194-\244][\128-\191]*$", ""))
end
-- Break up long unspaced text so it can wrap
local function wrapped(text)
  local run = 0
  return (text:gsub("[%z\1-\127\194-\244][\128-\191]*", function(c)
    run = c:match("%s") and 0 or run + 1
    if run > 20 then
      run = 1
      return "\n" .. c
    end
  end))
end

-- Cut one rectangle out of a skin picture
local function crop(code, x, y, w, h)
  return "[combine:" .. w .. "x" .. h .. ":-" .. x .. ",-" .. y .. "=" .. esc(tex(code))
end
-- Face with the hat layer on top
local function head(code)
  local skin = esc(tex(code))
  return "[combine:8x8:-8,-8=" .. skin .. ":-40,-8=" .. skin
end

-- Flat front or back view, built from one image[] per body part
local function flat(code, h, back, left, top)
  local u, a = 0.095, is_slim(code) and 3 or 4
  local out = {}
  local function part(px, py, x, y, w, ht, mirror)
    local t = crop(code, px, py, w, ht) .. (mirror and "^[transformFX" or "")
    out[#out + 1] = "image[" .. (left + x * u) .. "," .. (top + y * u) .. ";" ..
      (w * u) .. "," .. (ht * u) .. ";" .. F(t) .. "]"
  end
  -- The character's right side is on your left from the front
  local rarm, larm = 4 - a, 12
  local rleg, lleg = 4, 8
  if back then
    rarm, larm, rleg, lleg = 12, 4 - a, 8, 4
  end
  part(back and 24 or 8, 8, 4, 0, 8, 8)
  part(back and 56 or 40, 8, 4, 0, 8, 8)
  part(back and 32 or 20, 20, 4, 8, 8, 12)
  local ax, lx = back and (48 + a) or 44, back and 12 or 4
  part(ax, 20, rarm, 8, a, 12)
  part(lx, 20, rleg, 20, 4, 12)
  if h == 64 then
    part(back and (40 + a) or 36, 52, larm, 8, a, 12)
    part(back and 28 or 20, 52, lleg, 20, 4, 12)
  else
    part(ax, 20, larm, 8, a, 12, true)
    part(lx, 20, lleg, 20, 4, 12, true)
  end
  -- Games with a cape panel on their model show this strip on the back
  if back and base_mesh() ~= "character.b3d" then
    part(56, 20, 4, 8, 8, 12)
  end
  return table.concat(out)
end

-- Row of tabs above both menus
local function tabs(current)
  return "tabheader[0,0;16,0.9;tabs;" .. F(S("Skins")) .. "," .. F(S("Capes and elytra")) ..
    ";" .. current .. ";false;true]"
end

local function show(name, msg)
  local player = core.get_player_by_name(name)
  if not player then return end
  local d = drafts[name] or {}
  drafts[name] = d
  local fav, ids, rows = favorites(player), {}, {}
  local query = (d.search or ""):lower()
  for id, s in pairs(skins) do
    if visible(id, name) and (id .. "\n" .. s.author):lower():find(query, 1, true) then
      ids[#ids + 1] = id
    end
  end
  table.sort(ids, function(a, b)
    local x, y = fav[skins[a].uid], fav[skins[b].uid]
    if x ~= y then return x == true end
    return a:lower() < b:lower()
  end)
  local pages = math.max(1, math.ceil(#ids / PER_PAGE))
  d.page = math.max(1, math.min(d.page or 1, pages))
  d.ids = ids
  for row = 1, PER_PAGE do
    local i = (d.page - 1) * PER_PAGE + row
    local id = ids[i]
    if not id then break end
    local y = 1.7 + (row - 1) * 0.7
    local label = (id == d.sel and "> " or "") .. (fav[skins[id].uid] and "* " or "") .. cut(id, 22) ..
      (skins[id].private and (" " .. S("(private)")) or "")
    rows[#rows + 1] = "image[0.4," .. y .. ";0.65,0.65;" .. F(head(skins[id].code)) .. "]" ..
      "button[1.15," .. y .. ";4.25,0.65;pick_" .. i .. ";" .. F(label) .. "]"
  end

  local s = visible(d.sel or "", name) and skins[d.sel]
  local info = s and (wrapped(cut(d.sel, 32)) .. "\n" ..
    S("By @1", wrapped(cut(s.author, 32))) .. "\n\n" .. wrapped(cut(s.desc, 120))) or ""
  local code, h = check(d.code)
  local model = ""
  if code then
    model = "model[5.8,0.4;3.8,4;preview;" .. mesh_for(h, is_slim(code)) .. ";" ..
      F(shown(code)) .. ",blank.png,blank.png;0,180;false;true;0,79]" ..
      flat(code, h, false, 5.95, 4.6) .. flat(code, h, true, 7.95, 4.6)
  end

  local function button(x, y, w, id, label)
    return "button[" .. x .. "," .. y .. ";" .. w .. ",0.8;" .. id .. ";" .. F(label) .. "]"
  end
  d.open = true
  core.show_formspec(name, "skinbox:menu", table.concat({
    "formspec_version[6]size[16,11.6]", tabs(1),
    "field[0.4,0.7;3.4,0.8;search;", F(S("Search")), ";", F(d.search or ""), "]",
    "field_close_on_enter[search;false]",
    button(3.9, 0.7, 1.5, "find", S("Find")),
    table.concat(rows),
    button(0.4, 7.4, 1, "prev", "<"), button(4.4, 7.4, 1, "next", ">"),
    "label[1.7,7.8;", F(S("Page @1 of @2", tostring(d.page), tostring(pages))), "]",
    button(0.4, 8.3, 5, "fav", S("Add or remove favorite")),
    "button_url[0.4,9.2;5,0.8;picker;", F(S("Open skin picker")), ";", F(picker), "]",
    model,
    "textarea[5.8,7.9;3.8,2.6;;;", F(info), "]",
    "field[10,0.7;5.6,0.8;name;", F(S("Skin name")), ";", F(d.name or ""), "]",
    "field[10,2;5.6,0.8;author;", F(S("Author")), ";", F(d.author or name), "]",
    "field[10,3.3;5.6,0.8;desc;", F(S("Description")), ";", F(d.desc or ""), "]",
    "textarea[10,4.6;5.6,2;code;", F(S("Skin code")), ";", F(d.code or ""), "]",
    "checkbox[10,6.95;private;", F(S("Private")), ";",
    tostring(d.private == true), "]",
    -- Wide buttons, because phones draw text much larger
    button(10, 7.4, 2.75, "preview", S("Preview")),
    button(12.85, 7.4, 2.75, "apply", S("Apply")),
    button(10, 8.3, 5.6, "submit", S("Save to server")),
    button(10, 9.2, 2.1, "rename", S("Rename")),
    button(12.2, 9.2, 1.7, "delete", S("Delete")),
    button(14, 9.2, 1.6, "reset", S("Reset")),
    "label[0.4,10.3;", F(S("1. Get your code")), "]",
    "label[0.4,10.75;", F(S("2. Paste the code")), "]",
    "label[0.4,11.2;", F(S("3. Press Apply")), "]",
    "textarea[10,10.25;5.6,1.3;;;", F(msg or S("Or pick a saved skin.")), "]",
  }))
end

local capes = assert(loadfile(core.get_modpath("skinbox") .. "/capes.lua"))({
  S = S, F = F, esc = esc, cut = cut, wrapped = wrapped, load = load, save = save,
  is_mod = is_mod, may_upload = may_upload, limit_for = limit_for, new_uid = new_uid,
  removed = removed, blocked = blocked, max_total = max_total, picker = picker,
  mcl = mcl, tabs = tabs, show_skins = show,
  PER_PAGE = PER_PAGE, MAX_LENGTH = MAX_LENGTH,
})

core.register_chatcommand("skinbox", {
  description = S("Open the skin menu"),
  func = function(name)
    if not core.get_player_by_name(name) then return false, S("Join the game first.") end
    show(name)
    return true
  end,
})

for _, on in ipairs({true, false}) do
  core.register_chatcommand(on and "skinbox_block" or "skinbox_unblock", {
    params = "<player>",
    description = on and S("Block a player from uploading skins") or S("Unblock an uploader"),
    privs = {skinbox_moderator = true},
    func = function(_, target)
      if target == "" then return false, S("Name a player.") end
      if on and is_mod(target) then
        return false, S("@1 is a moderator, so blocking has no effect.", target)
      end
      blocked[target] = on or nil
      save("blocked", blocked)
      return true, S("Done.")
    end,
  })
end

core.register_chatcommand("skinbox_limit", {
  params = "<player> [number|default]",
  description = S("See or set how many skins a player may submit"),
  privs = {skinbox_moderator = true},
  func = function(_, param)
    local target, value = param:match("^(%S+)%s*(%S*)$")
    if not target then return false, S("Name a player.") end
    if value == "default" then
      limits[target] = nil
    elseif value ~= "" then
      local n = tonumber(value)
      if not n or n < 0 or n ~= math.floor(n) then
        return false, S("Use a whole number or the word default.")
      end
      limits[target] = n
    end
    if value ~= "" then save("limits", limits) end
    return true, S("@1 has @2 saved skins. Limit: @3", target, count(target),
      tostring(limit_for(target) or S("none")))
  end,
})

local function remove(id, by_moderator)
  local code = skins[id].code
  skins[id] = nil
  save("skins", skins)
  if not by_moderator then return end
  removed[hash(code)] = true
  save("removed", removed)
  -- The same picture may be saved under other names
  for other, entry in pairs(skins) do
    if hash(entry.code) == hash(code) then skins[other] = nil end
  end
  save("skins", skins)
  for _, p in ipairs(core.get_connected_players()) do
    local current = p:get_meta():get_string("skinbox:code")
    if current ~= "" and hash(current) == hash(code) then reset(p) end
  end
  -- Menus keep their own copy of the skin, so clear that too
  for name, d in pairs(drafts) do
    local copy = check(d.code)
    if copy and hash(copy) == hash(code) then
      d.code, d.sel, d.name, d.desc, d.author = "", nil, "", "", nil
      if d.open then show(name, S("A moderator removed that skin.")) end
    end
  end
end

core.register_on_player_receive_fields(function(player, form, f)
  if form ~= "skinbox:menu" then return end
  local name = player:get_player_name()
  local d = drafts[name]
  if not d then return true end
  if f.quit and f.key_enter_field ~= "search" then d.open = false end
  for _, k in ipairs({"search", "name", "author", "desc", "code"}) do
    if f[k] then
      d[k] = k == "code" and f[k]:sub(1, 24006) or cut(f[k], MAX_LENGTH[k])
    end
  end
  if f.private then
    d.private = f.private == "true"
    return true
  end
  if f.tabs == "2" then
    d.open = false
    capes.show(name)
    return true
  end

  local clicked
  for field in pairs(f) do
    clicked = clicked or tonumber(field:match("^pick_(%d+)$"))
  end
  local id = d.sel
  local s = id and visible(id, name) and skins[id]
  local owns = s and (s.owner == name or is_mod(name))
  local new = (d.name or ""):trim()

  if clicked then
    local pick = d.ids[clicked]
    local p = pick and visible(pick, name) and skins[pick]
    if p then
      d.sel, d.name, d.author, d.desc = pick, pick, p.author, p.desc
      d.code, d.private = p.code, p.private
      show(name)
    end
  elseif f.prev or f.next then
    d.page = (d.page or 1) + (f.next and 1 or -1)
    show(name)
  elseif f.find or f.key_enter_field == "search" or f.preview then
    if not f.preview then d.page = 1 end
    local code, err = check(d.code)
    show(name, f.preview and not code and err or nil)
  elseif f.fav then
    if s then
      local fav = favorites(player)
      fav[s.uid] = not fav[s.uid] or nil
      player:get_meta():set_string("skinbox:favid", core.serialize(fav))
    end
    show(name)
  elseif f.apply then
    local code, err = check(d.code)
    local listed = false
    for _, p in pairs(skins) do
      if p.code == code and not p.private then listed = true end
    end
    if code and removed[hash(code)] then
      show(name, S("A moderator removed that skin."))
    elseif code and blocked[name] and not listed then
      show(name, S("You can only wear listed skins."))
    elseif code then
      apply(player, code)
      show(name, (mcl and arms3d and not hand3d[code]) and
        S("Applied. The 3D arm appears after a restart.") or S("Skin applied."))
    else
      show(name, err)
    end
  elseif f.submit then
    local code, err = check(d.code)
    local old = skins[new]
    local max = limit_for(name)
    -- Don't credit a new upload to whoever made the skin selected earlier
    local author = (d.author or ""):trim()
    if author == "" or (s and s.owner ~= name and author == s.author
        and code ~= s.code) then
      author = name
    end
    if not may_upload(name) then
      show(name, S("You are not allowed to upload skins."))
    elseif not code then
      show(name, err)
    elseif removed[hash(code)] and not is_mod(name) then
      show(name, S("A moderator removed that skin."))
    elseif new == "" then
      show(name, S("Give the skin a name."))
    elseif old and old.owner ~= name and not is_mod(name) then
      show(name, S("Someone else already uses that name."))
    elseif not old and max_total > 0 and total() >= max_total then
      show(name, S("The server's skin list is full."))
    elseif not old and max and count(name) >= max then
      show(name, S("You have reached your limit of @1 skins.", tostring(max)))
    else
      removed[hash(code)] = nil
      save("removed", removed)
      d.author = author
      skins[new] = {uid = old and old.uid or new_uid(), author = author, desc = d.desc, code = code,
        owner = old and old.owner or name, private = d.private or nil}
      save("skins", skins)
      d.sel = new
      show(name, S("Saved to the server."))
    end
  elseif f.rename then
    if not owns or (not may_upload(name)) then
      show(name, S("Select one of your own skins first."))
    elseif new == "" or skins[new] then
      show(name, S("Type an unused name, then press Rename."))
    else
      skins[new], skins[id] = s, nil
      save("skins", skins)
      d.sel = new
      show(name, S("Renamed."))
    end
  elseif f.delete then
    if not owns then
      show(name, S("Select one of your own skins first."))
    elseif d.confirm ~= id then
      d.confirm = id
      show(name, S("Press Delete again to remove @1.", id))
    else
      d.confirm, d.sel = nil, nil
      remove(id, s.owner ~= name)
      show(name, S("Deleted."))
    end
  elseif f.reset then
    reset(player)
    show(name, S("Back to the default skin."))
  end
  return true
end)

local function mark_seen(player)
  seen[player:get_player_name()] = os.time()
  save("seen", seen)
end

core.register_on_joinplayer(function(player)
  mark_seen(player)
  local code = player:get_meta():get_string("skinbox:code")
  if code == "" then return end
  if removed[hash(code)] then return reset(player) end
  wear(player, code)
  local name = player:get_player_name()
  core.after(1, function()
    local p = core.get_player_by_name(name)
    if p and p:get_meta():get_string("skinbox:code") == code then wear(p, code) end
  end)
end)

core.register_on_leaveplayer(function(player)
  mark_seen(player)
  local name = player:get_player_name()
  drafts[name], original_mesh[name] = nil, nil
end)
