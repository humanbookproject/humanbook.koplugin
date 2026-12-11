--[[--
Whether to ask the reader to let KOReader reconnect Wi-Fi when the Kobo wakes.

Kobo turns Wi-Fi off on every sleep, and KOReader reconnects on wake only when
its "Restore Wi-Fi connection on resume" setting (`auto_restore_wifi`) is on,
which it is not by default. Without it, everything read after waking stays in
the queue, so other devices never see it. The plugin asks once rather than
setting it quietly, since it is KOReader's setting and costs battery.
]]

local Wifi = {}

--- `has_restore`: the device can restore Wi-Fi (Device:hasWifiRestore()).
-- `restore_on`: auto_restore_wifi is already set. `asked`: the reader has
-- answered before. `signed_in`: there is an account to sync to.
function Wifi.shouldOffer(state)
    return state.has_restore == true and state.signed_in == true
        and not state.restore_on and not state.asked
end

return Wifi
