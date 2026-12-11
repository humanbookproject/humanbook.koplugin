-- LuaSec defaults to no certificate verification. Use KOReader's CA bundle
-- and verify DNS subject alternative names before sending any credentials.
local TLS = {}

function TLS.matchesHost(host, name)
    if type(host) ~= "string" or type(name) ~= "string" or name:find("%z") then return false end
    host, name = host:lower(), name:lower()
    if host == name then return true end
    if name:sub(1, 2) ~= "*." or not name:sub(3):find("%.") then return false end
    return host:match("^[^.]+(%..+)$") == name:sub(2)
end

function TLS.create()
    local https = require("ssl.https")
    local factory = https.tcp{
        verify = "peer",
        cafile = "data/ca-bundle.crt",
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
    }
    return function()
        local connection = factory()
        local connect = connection.connect
        function connection:connect(host, port)
            local ok, err = connect(self, host, port)
            if not ok then return nil, err end
            local certificate = self.sock:getpeercertificate()
            local extensions = certificate and certificate:extensions() or {}
            local names = extensions["2.5.29.17"] or {}
            for _, name in ipairs(names.dNSName or {}) do
                if TLS.matchesHost(host, name) then return 1 end
            end
            self.sock:close()
            return nil, "TLS certificate does not match the server name"
        end
        return connection
    end
end

return TLS
