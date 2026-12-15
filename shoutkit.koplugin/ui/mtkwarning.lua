--[[--
The one-time warning about MediaTek's Bluetooth driver.

What is known, from docs/BACKENDS.md: on MTK Kobos (Clara Colour, Clara BW,
Libra Colour), returning to Nickel after Bluetooth has been used can panic the
kernel, and the device reboots. It is a driver bug in the firmware, not
something a plugin can fix or work around, and nothing documented so far says
what avoids it -- so the warning says what can happen and stops there. It does
not claim that stopping playback first helps, because nobody has shown that.

It is shown once, before the first station plays on an MTK Kobo, and then the
setting that asks for it is turned off. Radio → Settings turns it back on.

Pure logic plus the text, so spec/mtkwarning_spec.lua can check both without
KOReader; main.lua shows the dialog.
]]

local MtkWarning = {}

MtkWarning.SETTING = "mtk_bluetooth_warning"

--- Whether to show it before playing: only on the MTK GStreamer route, and
-- only while the setting asks for it.
function MtkWarning.should_show(config, backend_module)
    if not config or config:get(MtkWarning.SETTING) == false then return false end
    if type(backend_module) ~= "table" or type(backend_module.is_mtk_kobo) ~= "function" then
        return false
    end
    local ok, mtk = pcall(backend_module.is_mtk_kobo)
    return ok and mtk == true
end

--- Records that it has been shown, so it is not shown again.
function MtkWarning.acknowledge(config)
    config:set(MtkWarning.SETTING, false)
end

--- The text, through the caller's gettext.
function MtkWarning.text(_)
    return _("Before you return to Kobo's own reading app (Nickel):") .. "\n\n"
        .. _("On MediaTek Kobos such as the Clara Colour, Clara BW and Libra Colour, a known bug in the Bluetooth driver can make the Kobo restart by itself when you go back to Nickel after Bluetooth audio has been used.") .. "\n\n"
        .. _("It is a firmware problem, and this plugin cannot prevent it.") .. "\n\n"
        .. _("This message is shown once. Radio → Settings can show it again.")
end

return MtkWarning
