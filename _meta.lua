local _ = require("gettext")
return {
    name = "humanbook",
    fullname = _("Human Book"),
    description = _([[Read your Human Book library, in step with your phone and the web.]]),
    -- `make dist` stamps the release version here. The KOReader App Store
    -- reads it to tell whether an installed copy is behind the latest release.
    version = "0.9.11",
}
