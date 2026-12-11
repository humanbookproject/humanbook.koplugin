local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local Font = require("ui/font")
local QRWidget = require("ui/widget/qrwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")

local LoginDialog = {}

function LoginDialog.show(device_code, on_cancel)
    local dialog
    dialog = ButtonDialog:new{
        title = device_code and _("Sign in to Human Book") or _("Connecting to Human Book…"),
        title_align = "center",
        modal = true,
        buttons = {{ { text = _("Cancel"), callback = function() UIManager:close(dialog) end } }},
    }
    local original_close = dialog.onCloseWidget
    dialog.onCloseWidget = function(widget)
        original_close(widget)
        if not widget.finished then on_cancel() end
    end
    function dialog:finish()
        self.finished = true
        UIManager:close(self)
    end
    if device_code then
        local width = dialog:getAddedWidgetAvailableWidth()
        local qr_size = math.floor(math.min(width * 0.85, Device.screen:getHeight() * 0.34))
        dialog:addWidget(VerticalGroup:new{
            parent = dialog,
            not_focusable = true,
            align = "center",
            TextBoxWidget:new{
                text = _("Scan with your phone, then confirm the code."),
                width = width, alignment = "center", face = Font:getFace("smallinfofont"),
            },
            VerticalSpan:new{ width = Device.screen:scaleBySize(12) },
            QRWidget:new{
                text = device_code.qr_uri or device_code.verification_uri_complete,
                width = qr_size, height = qr_size,
            },
            VerticalSpan:new{ width = Device.screen:scaleBySize(12) },
            TextBoxWidget:new{
                text = device_code.user_code,
                width = width, alignment = "center", face = Font:getFace("tfont", 26),
            },
            TextBoxWidget:new{
                text = _("Or open:") .. "\n" .. device_code.verification_uri,
                width = width, alignment = "center", face = Font:getFace("smallinfofont"),
            },
        })
    end
    UIManager:show(dialog)
    return dialog
end

return LoginDialog
