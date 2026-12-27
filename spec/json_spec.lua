local Json = require("lib.json")

describe("Json.decode", function()
    it("decodes scalars, objects and arrays", function()
        local value = Json.decode('{"a":1,"b":[1,2,3],"d":"x\\ty","e":true,"f":-2.5e3}')
        assert_.equal(1, value.a)
        assert_.len(3, value.b)
        assert_.equal("x\ty", value.d)
        assert_.equal(true, value.e)
        assert_.equal(-2500, value.f)
    end)

    it("omits null object values so absence is testable", function()
        local value = Json.decode('{"geo_lat":null,"name":"x"}')
        assert_.nil_(value.geo_lat)
        assert_.equal("x", value.name)
    end)

    it("keeps array nulls as a sentinel so indices do not shift", function()
        local value = Json.decode("[1,null,3]")
        assert_.len(3, value)
        assert_.equal(Json.null, value[2])
        assert_.equal(3, value[3])
    end)

    it("joins surrogate pairs, which station names really do contain", function()
        local value = Json.decode('["Caf\\u00e9 \\ud83c\\udfb5"]')
        assert_.equal("Caf\195\169 \240\159\142\181", value[1])
    end)

    it("replaces unpaired UTF-16 surrogates with U+FFFD instead of invalid UTF-8", function()
        assert_.equal("\239\191\189", Json.decode('"\\uD800"'))
        assert_.equal("\239\191\189", Json.decode('"\\uDC00"'))
        assert_.equal("\239\191\189A", Json.decode('"\\uD800\\u0041"'))
    end)

    it("returns an error rather than raising on malformed input", function()
        assert_.nil_((Json.decode('{"bad":')))
        assert_.truthy(select(2, Json.decode('{"bad":')))
        assert_.truthy(select(2, Json.decode("{} trailing")))
        assert_.truthy(select(2, Json.decode("")))
    end)
end)

describe("Json.decode on hostile input", function()
    it("requires exactly four hex digits in a \\u escape", function()
        -- tonumber("-001", 16) is -1, which string.char then raised on.
        local ok, value, err = pcall(Json.decode, '"\\u-001"')
        assert_.truthy(ok, "must not raise")
        assert_.nil_(value)
        assert_.truthy(err)
        assert_.nil_((Json.decode('"\\u+041"')), "a sign is not a hex digit")
        assert_.nil_((Json.decode('"\\u 041"')))
        assert_.equal("A", Json.decode('"\\u0041"'))
    end)

    it("refuses absurd nesting instead of overflowing the stack", function()
        local depth = 100000
        local ok, value, err = pcall(Json.decode, string.rep("[", depth) .. string.rep("]", depth))
        assert_.truthy(ok, "must not raise")
        assert_.nil_(value)
        assert_.contains(err, "nesting too deep")
    end)

    it("still decodes nesting up to the cap", function()
        local depth = Json.MAX_DEPTH
        local value = Json.decode(string.rep("[", depth) .. string.rep("]", depth))
        assert_.equal("table", type(value))
        assert_.nil_((Json.decode(string.rep("[", depth + 1) .. string.rep("]", depth + 1))))
    end)

    it("rejects overflowing non-finite numbers instead of returning inf", function()
        for _, bad in ipairs({ "1e999", "-1e999", "[1e999]" }) do
            local value, err = Json.decode(bad)
            assert_.nil_(value, "accepted " .. bad)
            assert_.truthy(err, "missing error for " .. bad)
        end
    end)
end)
