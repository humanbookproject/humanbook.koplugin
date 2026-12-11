--[[--
Human Book's own tab in KOReader's menu, first in the row of tab icons.

KOReader has no plugin API for tabs: the tab row and each tab's items come
from its menu order tables (ui/elements/reader_menu_order and
filemanager_menu_order), so the plugin adds its tab to them. When a KOReader
release changes their shape, installTab says so and the plugin falls back to
a Human Book item under Tools.
]]

local Menu = {}

Menu.TAB = "humanbook_tab"
Menu.SEPARATOR = "----------------------------"

--- Put `tab` first in the tab row of a menu order table, with `ids` as its
-- items. Safe to call again. Returns false when the table has no tab row.
function Menu.installTab(order, tab, ids)
    local buttons = type(order) == "table" and order["KOMenu:menu_buttons"]
    if type(buttons) ~= "table" then return false end
    for i = #buttons, 1, -1 do
        if buttons[i] == tab then table.remove(buttons, i) end
    end
    table.insert(buttons, 1, tab)
    order[tab] = ids
    return true
end

--- The name to give KOReader's icon lookup for an icon in the plugin's icons
-- folder, the H icon unless `name` says otherwise. The lookup only takes names, which it joins onto its own icon
-- folders (resources/icons/mdlight first, relative to KOReader's working
-- directory `cwd`), so the name climbs out of that folder to the plugin's.
function Menu.iconName(plugin_dir, cwd, name)
    local icon = plugin_dir .. "/icons/" .. (name or "humanbook")
    local up = "../../../"
    if icon:sub(1, 1) == "/" then
        local depth = select(2, (cwd:gsub("/+$", "")):gsub("/[^/]+", ""))
        return up .. ("../"):rep(depth) .. icon:sub(2)
    end
    return up .. icon:gsub("^%./", "")
end

return Menu
