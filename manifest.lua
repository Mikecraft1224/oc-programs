return {
    ghpm            = { version = "1.0.0", description = "Package manager",
                        files = { ["ghpm.lua"] = "/usr/bin/ghpm.lua" } },
    names           = { version = "1.0.0", description = "Name components",
                        files = {
                            ["names/names.lua"] = "usr/lib/names.lua",
                            ["names/label.lua"] = "usr/bin/label.lua"
                        } },
}