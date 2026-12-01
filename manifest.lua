return {
    ghpm  = { version = "1.0.1", files = {
            ["ghpm.lua"] = "/usr/bin/ghpm.lua",
            ["man/ghpm"] = "/usr/man/ghpm" } },

    names = { version = "1.0.1", files = {
            ["names/names.lua"] = "/usr/lib/names.lua",
            ["names/label.lua"] = "/usr/bin/label.lua",
            ["man/label"]       = "/usr/man/label" } },

    prio  = { version = "1.0.2", deps = { "names" }, files = {
            ["prio/priolist.lua"] = "/usr/lib/priolist.lua",
            ["prio/priority.lua"] = "/etc/rc.d/priority.lua",
            ["prio/prio.lua"]     = "/usr/bin/prio.lua",
            ["man/prio"]          = "/usr/man/prio" } },
}