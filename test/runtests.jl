using Test, OpenAPI, JSON, Dates
import HTTP, Servo

# ── domain types used across the tests ──────────────────────────────────────

struct TWidget
    id::Int
    tags::Vector{String}
end

struct TOrder
    widget::TWidget
    count::Int
    note::Union{Nothing, String}
    placed::Date
end

@enum TColor tred tgreen tblue

struct TNode
    value::Int
    next::Union{Nothing, TNode}
end

struct TTagged
    id::Base.UUID
    tags::Set{String}
    version::VersionNumber
end

struct BearerAuth <: Servo.AuthScheme
    token::String
end
Servo.authenticate(a::BearerAuth, req::HTTP.Request) =
    HTTP.header(req, "Authorization", "") == "Bearer $(a.token)" ? "token-user" : nothing

# the end-to-end app: declared at top level, as a real app module would (locally
# declared endpoints capture boxed function bindings, defeating response-type
# inference — and real registration always happens at module load time anyway)
const ROUTER = Servo.Router()

Servo.@GET ROUTER "/api/widgets/{id}" public function getwidget(id::Int; tags::Vector{String}=String[])
    TWidget(id, tags)
end
Servo.@POST ROUTER "/api/orders" public function neworder(order::TOrder; dry::Bool=false)
    (; ok = !dry, count = order.count, note = order.note)
end
Servo.@DELETE ROUTER "/api/widgets/{id}" public function rmwidget(id::Int)
    nothing
end
Servo.@GET ROUTER "/api/secret" BearerAuth("sesame") function secret()
    (; principal = Servo.principal())
end
# named catch-all: documented as the `/api/docs/{page}` template
Servo.@GET ROUTER "/api/docs/{page...}" public function docpage(page::String)
    (; page)
end
# types JSON.jl writes as strings and arrays rather than by their fields
Servo.@GET ROUTER "/api/tagged" public function tagged()
    TTagged(Base.UUID("a1b2c3d4-0000-4000-8000-000000000000"), Set(["a", "b"]), v"1.2.3")
end
# raw handler: documented with its captures, response unknown
Servo.register!(ROUTER, :GET, "/api/ping/{name}", req -> "pong:$(Servo.pathparams()[:name])";
                auth=Servo.Public(), name="ping")
# anonymous wildcards: real routes, but undescribable -> omitted from the document
Servo.register!(ROUTER, :GET, "/api/static/**", req -> Servo.Response(200, "blob");
                auth=Servo.Public(), name="static")
OpenAPI.register!(ROUTER; title="E2E API", version="0.0.1")

getschema(reg, T) = OpenAPI.schemaof(reg, T)

# A local server that records each request the generated clients send.
const RECORDED = Ref{Any}(nothing)
const REPLY = Ref{String}("{}")
function recordrequest(req::HTTP.Request)
    RECORDED[] = (method=String(req.method), target=String(req.target),
                  headers=Dict(lowercase(String(k)) => String(v) for (k, v) in req.headers),
                  body=String(copy(req.body)))
    return HTTP.Response(200, ["Content-Type" => "application/json"], REPLY[])
end

# generate a client for `doc`, point it at `base`, and return its module
function loadclient(doc, base; name="ParamClient")
    host = Module(:ParamHost)
    Base.include_string(host, OpenAPI.client(doc; name), "$name.jl")
    C = Base.invokelatest(getfield, host, Symbol(name))
    Base.invokelatest(() -> C.server!(base))
    return C
end

@testset "OpenAPI" begin

@testset "Julia types -> JSON Schema" begin
    reg = OpenAPI.SchemaRegistry()
    @test getschema(reg, Int)["type"] == "integer"
    @test getschema(reg, Int)["format"] == "int64"
    @test getschema(reg, Float64) == OpenAPI.obj("type" => "number", "format" => "double")
    @test getschema(reg, Bool)["type"] == "boolean"
    @test getschema(reg, String)["type"] == "string"
    @test getschema(reg, Symbol)["type"] == "string"
    @test getschema(reg, Date) == OpenAPI.obj("type" => "string", "format" => "date")
    @test getschema(reg, DateTime)["format"] == "date-time"
    @test getschema(reg, Any) == OpenAPI.obj()
    @test getschema(reg, Vector{Int}) ==
        OpenAPI.obj("type" => "array", "items" => OpenAPI.obj("type" => "integer", "format" => "int64"))
    @test getschema(reg, Dict{String, Bool})["additionalProperties"]["type"] == "boolean"
    @test getschema(reg, TColor)["enum"] == ["tred", "tgreen", "tblue"]

    nullable = getschema(reg, Union{Nothing, Int})
    @test haskey(nullable, "anyOf")
    @test OpenAPI.obj("type" => "null") in nullable["anyOf"]
    # anyOf, because one value may match several members; duplicates collapse
    @test length(getschema(reg, Union{Date, String})["anyOf"]) == 2
    @test getschema(reg, Union{Nothing, Missing, Int})["anyOf"] ==
        [OpenAPI.obj("type" => "null"), OpenAPI.obj("type" => "integer", "format" => "int64")]

    # types JSON.jl writes in a form other than their fields
    @test getschema(reg, Base.UUID) == OpenAPI.obj("type" => "string", "format" => "uuid")
    @test getschema(reg, VersionNumber) == OpenAPI.obj("type" => "string")
    @test getschema(reg, Set{String}) == OpenAPI.obj("type" => "array",
        "items" => OpenAPI.obj("type" => "string"), "uniqueItems" => true)
    @test !haskey(reg.schemas, "UUID") && !haskey(reg.schemas, "Set")

    # component names are limited to OpenAPI's ^[a-zA-Z0-9._-]+$
    @eval struct Résumé
        title::String
    end
    @test getschema(reg, Résumé) == OpenAPI.obj("\$ref" => "#/components/schemas/R_sum_")

    # named tuples become inline object schemas
    nt = getschema(reg, typeof((; ok = true, n = 1)))
    @test nt["type"] == "object"
    @test nt["required"] == ["ok", "n"]

    # structs register once and are referenced
    @test getschema(reg, TWidget) == OpenAPI.obj("\$ref" => "#/components/schemas/TWidget")
    @test getschema(reg, TWidget) == OpenAPI.obj("\$ref" => "#/components/schemas/TWidget")
    tw = reg.schemas["TWidget"]
    @test tw["properties"]["id"]["type"] == "integer"
    @test tw["properties"]["tags"]["type"] == "array"
    @test tw["required"] == ["id", "tags"]

    # nested refs, optional (Union{Nothing}) fields, date formats
    getschema(reg, TOrder)
    to = reg.schemas["TOrder"]
    @test to["properties"]["widget"]["\$ref"] == "#/components/schemas/TWidget"
    @test to["properties"]["placed"]["format"] == "date"
    @test to["required"] == ["widget", "count", "placed"]  # note is optional

    # self-referential types terminate
    getschema(reg, TNode)
    @test haskey(reg.schemas, "TNode")
end

ops = [
    OpenAPI.Operation(; id="getwidget", method=:GET, path="/w/{id}", summary="Get a widget",
        params=[OpenAPI.Param("id", :path, Int),
                OpenAPI.Param("owner", :query, String),
                OpenAPI.Param("verbose", :query, Bool; required=false)],
        responsetype=TWidget),
    OpenAPI.Operation(; id="neworder", method=:POST, path="/orders",
        bodytype=TOrder, responsetype=TOrder, secured=true),
    OpenAPI.Operation(; id="rmorder", method=:DELETE, path="/orders/{id}",
        params=[OpenAPI.Param("id", :path, Int)], responsetype=Nothing),
    OpenAPI.Operation(; id="getwidget", method=:GET, path="/w2/{id}",
        params=[OpenAPI.Param("id", :path, Int)]),
]
doc = OpenAPI.document(ops; title="Test API", version="1.2.3",
                       description="a test api", servers=["http://api.example"])

@testset "document generation" begin
    @test doc["openapi"] == "3.2.0"
    @test doc["info"]["title"] == "Test API"
    @test doc["info"]["version"] == "1.2.3"
    @test doc["servers"][1]["url"] == "http://api.example"

    get1 = doc["paths"]["/w/{id}"]["get"]
    @test get1["operationId"] == "getwidget"
    @test get1["summary"] == "Get a widget"
    p1, p2, p3 = get1["parameters"]
    @test p1["name"] == "id" && p1["in"] == "path" && p1["required"] === true
    @test p2["name"] == "owner" && p2["in"] == "query" && p2["required"] === true
    @test p3["name"] == "verbose" && p3["required"] === false
    @test !haskey(p2, "explode")
    # array query values are documented as comma-separated, the form Servo reads
    arrdoc = OpenAPI.document([OpenAPI.Operation(; id="list", method=:GET, path="/list",
        params=[OpenAPI.Param("ids", :query, Vector{Int}; required=false)])])
    ids = only(arrdoc["paths"]["/list"]["get"]["parameters"])
    @test ids["style"] == "form" && ids["explode"] === false
    @test get1["responses"]["200"]["content"]["application/json"]["schema"]["\$ref"] ==
        "#/components/schemas/TWidget"
    @test haskey(get1["responses"], "default")

    post = doc["paths"]["/orders"]["post"]
    @test post["requestBody"]["required"] === true
    @test post["requestBody"]["content"]["application/json"]["schema"]["\$ref"] ==
        "#/components/schemas/TOrder"
    @test post["security"] == [OpenAPI.obj("bearerAuth" => String[])]

    del = doc["paths"]["/orders/{id}"]["delete"]
    @test haskey(del["responses"], "204")
    @test !haskey(del["responses"], "200")

    # duplicate operationIds are deduped
    @test doc["paths"]["/w2/{id}"]["get"]["operationId"] == "getwidget_2"

    @test haskey(doc["components"]["schemas"], "TWidget")
    @test haskey(doc["components"]["schemas"], "TOrder")
    @test doc["components"]["securitySchemes"]["bearerAuth"]["scheme"] == "bearer"

    @test OpenAPI.validate(doc) === doc

    # invalid operations fail at construction
    @test_throws ArgumentError OpenAPI.Operation(; id="x", method=:FETCH, path="/x")
    @test_throws ArgumentError OpenAPI.Operation(; id="x", method=:GET, path="nope")
    @test_throws ArgumentError OpenAPI.Operation(; id="x", method=:GET, path="/a/{b}")
    @test_throws ArgumentError OpenAPI.Operation(; id="x", method=:GET, path="/a",
        params=[OpenAPI.Param("b", :path, Int)])
    @test_throws ArgumentError OpenAPI.Param("x", :header)
    @test_throws ArgumentError OpenAPI.Param("x", :path; required=false)
end

@testset "read & validate" begin
    # JSON string round trip
    doc2 = OpenAPI.read(JSON.json(doc))
    @test doc2["info"]["title"] == "Test API"
    @test doc2["paths"]["/w/{id}"]["get"]["operationId"] == "getwidget"

    # file round trip
    dir = mktempdir()
    file = joinpath(dir, "api.json")
    write(file, JSON.json(doc; pretty=2))
    @test OpenAPI.read(file)["info"]["version"] == "1.2.3"

    @test_throws ArgumentError OpenAPI.read("""{"openapi": "2.0", "info": {}}""")
    @test_throws ArgumentError OpenAPI.read("""{"openapi": "3.1.0"}""")
    @test_throws ArgumentError OpenAPI.read("definitely not a document")
    # 3.0 requires responses on every operation; 3.1 and 3.2 do not
    noresponses(v) = OpenAPI.obj("openapi" => v,
        "info" => OpenAPI.obj("title" => "t", "version" => "1"),
        "paths" => OpenAPI.obj("/x" => OpenAPI.obj("get" => OpenAPI.obj("operationId" => "f"))))
    e = @test_throws ArgumentError OpenAPI.validate(noresponses("3.0.3"))
    @test occursin("responses", e.value.msg)
    @test OpenAPI.validate(noresponses("3.1.0")) isa JSON.Object
    @test OpenAPI.validate(noresponses("3.2.0")) isa JSON.Object
end

@testset "validate accepts extensions and references" begin
    ok = OpenAPI.obj("200" => OpenAPI.obj("description" => "ok"))
    valid(v, paths; components=OpenAPI.obj()) = OpenAPI.obj("openapi" => v,
        "info" => OpenAPI.obj("title" => "t", "version" => "1"), "paths" => paths,
        "components" => components)
    for v in ("3.0.3", "3.1.0", "3.2.0")
        # `x-` extensions on Paths, Path Item, and Responses objects
        @test OpenAPI.validate(valid(v, OpenAPI.obj("x-meta" => true,
            "/x" => OpenAPI.obj("x-internal" => true,
                "get" => OpenAPI.obj("responses" => OpenAPI.obj("200" => OpenAPI.obj("description" => "ok"), "x-note" => "hi")))))) isa JSON.Object
        # a Reference Object stands in for a response (it has no description of its own)
        @test OpenAPI.validate(valid(v, OpenAPI.obj("/r" => OpenAPI.obj("get" => OpenAPI.obj(
                "responses" => OpenAPI.obj("200" => OpenAPI.obj("\$ref" => "#/components/responses/OK")))));
            components=OpenAPI.obj("responses" => OpenAPI.obj("OK" => OpenAPI.obj("description" => "ok"))))) isa JSON.Object
        # a Reference Object stands in for a path item
        @test OpenAPI.validate(valid(v, OpenAPI.obj("/p" => OpenAPI.obj("\$ref" => "#/components/pathItems/P")))) isa JSON.Object
        # a Responses object holding only extensions has no responses
        @test_throws ArgumentError OpenAPI.validate(valid(v, OpenAPI.obj("/x" => OpenAPI.obj(
            "get" => OpenAPI.obj("responses" => OpenAPI.obj("x-note" => "hi"))))))
        # malformed shapes are ArgumentErrors, not Base exceptions
        @test_throws ArgumentError OpenAPI.validate(valid(v, OpenAPI.obj("/x" => OpenAPI.obj(
            "get" => OpenAPI.obj("responses" => OpenAPI.obj("200" => "ok"))))))
        @test_throws ArgumentError OpenAPI.validate(valid(v, OpenAPI.obj("/x" => true)))
        @test_throws ArgumentError OpenAPI.validate(valid(v, OpenAPI.obj("/x" => OpenAPI.obj("get" => true))))
    end
    # response descriptions: required through 3.1, optional in 3.2
    nodesc(v) = valid(v, OpenAPI.obj("/x" => OpenAPI.obj("get" => OpenAPI.obj("responses" => OpenAPI.obj("204" => OpenAPI.obj())))))
    @test_throws ArgumentError OpenAPI.validate(nodesc("3.0.3"))
    @test_throws ArgumentError OpenAPI.validate(nodesc("3.1.0"))
    @test OpenAPI.validate(nodesc("3.2.0")) isa JSON.Object
    # clients generate from documents with extensions and without responses
    src = OpenAPI.client(valid("3.1.0", OpenAPI.obj("x-meta" => true,
        "/x" => OpenAPI.obj("x-internal" => true, "get" => OpenAPI.obj("operationId" => "getx")))))
    @test occursin("function getx(", src)
end

@testset "client generation (static)" begin
    src = OpenAPI.client(doc; name="TestClient")
    @test occursin("module TestClient", src)
    host = Module(:TestClientHost)
    Base.include_string(host, src, "TestClient.jl")
    C = getfield(host, :TestClient)

    @test C.SERVER[] == "http://api.example"
    for f in (:getwidget, :neworder, :rmorder, :getwidget_2, :server!, :authorization!)
        @test isdefined(C, f)
    end
    # generated structs mirror the schemas
    @test fieldnames(C.TWidget) == (:id, :tags)
    @test fieldtype(C.TWidget, :id) == Int64
    @test fieldtype(C.TWidget, :tags) == Vector{String}
    @test fieldtype(C.TOrder, :note) == Union{Nothing, String}
    @test fieldtype(C.TOrder, :placed) == Dates.Date
    @test fieldtype(C.TOrder, :widget) == C.TWidget

    # required query params are required keywords; optional default to nothing
    m = only(methods(C.getwidget))
    @test Base.kwarg_decl(m) isa Vector
    @test :owner in Base.kwarg_decl(m)
end

@testset "generated client parameters" begin
    o = OpenAPI.obj
    str = o("type" => "string")
    int = o("type" => "integer")
    arr(items) = o("type" => "array", "items" => items)
    p(name, loc, schema; kw...) = (x = o("name" => name, "in" => loc, "schema" => schema,
        "required" => loc == "path"); foreach(((k, v),) -> (x[String(k)] = v), kw); x)
    ok = o("200" => o("description" => "ok", "content" => o("application/json" => o("schema" => o("type" => "object")))))
    doc = o("openapi" => "3.1.0", "info" => o("title" => "params", "version" => "1"),
        "paths" => o(
            # template names with any characters but braces, sharing segments with literal text
            "/users/{user-id}/files/{name}.{ext}" => o("get" => o("operationId" => "getfile",
                "parameters" => Any[p("user-id", "path", str), p("name", "path", str), p("ext", "path", str)],
                "responses" => ok)),
            "/sets/{ids}/{coords}" => o("get" => o("operationId" => "getset",
                "parameters" => Any[p("ids", "path", arr(int)), p("coords", "path", o("type" => "object"); style="matrix", explode=true)],
                "responses" => ok)),
            "/search" => o("get" => o("operationId" => "search",
                "parameters" => Any[
                    o("\$ref" => "#/components/parameters/limit"),
                    p("ids", "query", arr(int)),                                   # form, exploded
                    p("tags", "query", arr(str); explode=false),                   # form, comma-joined
                    p("pipes", "query", arr(str); style="pipeDelimited", explode=false),
                    p("filter", "query", o("type" => "object"); style="deepObject", explode=true),
                    p("X-Request-Id", "header", str; required=true),
                    p("X-Flags", "header", arr(str)),
                    p("Accept", "header", str),                                   # ignored by the spec
                    p("session", "cookie", str; required=true),
                    p("prefs", "cookie", arr(str))],
                "responses" => ok)),
            "/linked" => o("\$ref" => "#/components/pathItems/Linked")),
        "components" => o(
            "schemas" => o("Thing" => o("type" => "object", "required" => ["id"], "properties" => o("id" => int))),
            "parameters" => o("limit" => p("limit", "query", int; required=true)),
            "requestBodies" => o("Thing" => o("required" => true,
                "content" => o("application/json" => o("schema" => o("\$ref" => "#/components/schemas/Thing"))))),
            "responses" => o("Thing" => o("description" => "a thing",
                "content" => o("application/json" => o("schema" => o("\$ref" => "#/components/schemas/Thing"))))),
            "pathItems" => o("Linked" => o("post" => o("operationId" => "postlinked",
                "requestBody" => o("\$ref" => "#/components/requestBodies/Thing"),
                "responses" => o("200" => o("\$ref" => "#/components/responses/Thing")))))))

    server = HTTP.serve!(recordrequest, "127.0.0.1", 0; listenany=true)
    try
        C = loadclient(doc, "http://127.0.0.1:$(HTTP.port(server))")
        # the client was defined after this testset began: call it in the latest world
        Base.invokelatest() do
            C.getfile("u 1", "a/b", "txt")
            @test RECORDED[].target == "/users/u%201/files/a%2Fb.txt"

            C.getset([1, 2], Dict("x" => 1))
            @test RECORDED[].target == "/sets/1,2/;x=1"

            C.search(; limit=5, ids=[1, 2], tags=["a,b", "c"], pipes=["p", "q"],
                filter=Dict("k" => "v w"), X_Request_Id="r-1", X_Flags=["f1", "f2"],
                session="s 1", prefs=["x", "y"])
            r = RECORDED[]
            @test r.target == "/search?limit=5&ids=1&ids=2&tags=a%2Cb,c&pipes=p%7Cq&filter%5Bk%5D=v%20w"
            @test r.headers["x-request-id"] == "r-1"
            @test r.headers["x-flags"] == "f1,f2"
            @test r.headers["cookie"] == "session=s%201; prefs=x%2Cy"
            # an `Accept` header parameter is ignored, as the specification requires
            @test !(:Accept in Base.kwarg_decl(only(methods(C.search))))

            # optional parameters left as `nothing` are omitted; required ones must be passed
            C.search(; limit=1, X_Request_Id="r-2", session="s")
            @test RECORDED[].target == "/search?limit=1"
            @test_throws UndefKeywordError C.search(; X_Request_Id="r", session="s")

            # path item, request body, and response references resolve to typed code
            REPLY[] = """{"id": 7}"""
            thing = C.postlinked(C.Thing(3))
            @test thing isa C.Thing && thing.id == 7
            @test RECORDED[].body == """{"id":3}"""
            @test RECORDED[].headers["content-type"] == "application/json"
        end
    finally
        REPLY[] = "{}"
        close(server)
    end
end

@testset "generated clients compile for any names and shapes" begin
    o = OpenAPI.obj
    obj(props; required=String[]) = o("type" => "object", "properties" => props, "required" => required)
    ref(n) = o("\$ref" => "#/components/schemas/$n")
    okref(n) = o("200" => o("description" => "ok", "content" => o("application/json" => o("schema" => ref(n)))))
    reserved = sort!(collect(OpenAPI.RESERVED_NAMES))
    paths = o(
        # mutually recursive structs
        "/a" => o("get" => o("operationId" => "geta", "responses" => okref("A"))),
        # 3.0 `nullable` and 3.1 `anyOf` with null
        "/n" => o("get" => o("operationId" => "getn", "responses" => okref("N"))),
        # operationIds that sanitize to the same name
        "/x1" => o("get" => o("operationId" => "get-x", "responses" => o("200" => o("description" => "ok")))),
        "/x2" => o("get" => o("operationId" => "get_x", "responses" => o("200" => o("description" => "ok")))))
    # every reserved name as a schema, an operationId, and a query parameter
    schemas = o("A" => obj(o("b" => ref("B"))), "B" => obj(o("a" => ref("A"))),
        "N" => obj(o("s" => o("type" => "string", "nullable" => true),
                     "t" => o("anyOf" => [o("type" => "string"), o("type" => "null")])); required=["s", "t"]),
        "Foo-Bar" => obj(o("a" => o("type" => "integer"))), "Foo_Bar" => obj(o("b" => o("type" => "string"))))
    for (i, n) in enumerate(reserved)
        schemas[n] = obj(o("v" => o("type" => "integer")))
        paths["/r$i"] = o("get" => o("operationId" => n,
            "parameters" => Any[o("name" => n, "in" => "query", "schema" => o("type" => "string"))],
            "responses" => okref(n)))
    end
    doc = o("openapi" => "3.1.0", "info" => o("title" => "names", "version" => "1"),
        "paths" => paths, "components" => o("schemas" => schemas))
    src = OpenAPI.client(doc; name="NameClient")

    # every Base/Core name the generated code uses is reserved, so no name taken
    # from a document can shadow it
    syms = Set{Symbol}()
    collect!(x) = x isa Symbol ? push!(syms, x) : x isa Expr ? foreach(collect!, x.args) : nothing
    collect!(Meta.parseall(src))
    fromdoc = Set(["geta", "getn", "get_x", "get_x_2", "A", "B", "N", "Foo_Bar", "Foo_Bar_2"])
    for sym in syms
        name = String(sym)
        (Base.isidentifier(name) && (isdefined(Base, sym) || isdefined(Core, sym))) || continue
        name in fromdoc && continue
        @test name in OpenAPI.RESERVED_NAMES
    end

    server = HTTP.serve!(recordrequest, "127.0.0.1", 0; listenany=true)
    try
        C = loadclient(doc, "http://127.0.0.1:$(HTTP.port(server))"; name="NameClient")
        Base.invokelatest() do
            # the cycle's closing field is untyped; the other side stays typed
            @test fieldtype(C.B, :a) === Union{Nothing, Any}
            @test fieldtype(C.A, :b) === Union{Nothing, C.B}
            @test fieldtype(C.N, :s) === Union{Nothing, String}
            @test fieldtype(C.N, :t) === Union{Nothing, String}
            REPLY[] = """{"s": null, "t": null}"""
            @test C.getn() == C.N(nothing, nothing)
            @test fieldnames(C.Foo_Bar) == (:a,) && fieldnames(C.Foo_Bar_2) == (:b,)
            C.get_x()
            @test RECORDED[].target == "/x1"
            C.get_x_2()
            @test RECORDED[].target == "/x2"
            # reserved names were renamed, and the renamed operations still work
            REPLY[] = """{"v": 1}"""
            for (i, n) in enumerate(reserved)
                # the renamed function and argument, read from the generated signature
                m = match(Regex("`GET /r$i`\n\"\"\"\nfunction (\\S+?)\\(; (\\S+?)::"), src)
                @test m !== nothing && m.captures[1] != n && m.captures[2] != n
                f = getfield(C, Symbol(m.captures[1]))
                res = f(; (Symbol(m.captures[2]) => "q",)...)
                @test RECORDED[].target == "/r$i?$(HTTP.escapeuri(n))=q"
                @test getfield(res, :v) == 1
            end
            @test C.ApiError <: Exception
        end
    finally
        REPLY[] = "{}"
        close(server)
    end
end

@testset "generated client security schemes" begin
    o = OpenAPI.obj
    getop(id; security=nothing, params=Any[]) = (x = o("operationId" => id, "parameters" => params,
        "responses" => o("200" => o("description" => "ok"))); security === nothing || (x["security"] = security); o("get" => x))
    req(names...) = o((n => String[] for n in names)...)
    doc = o("openapi" => "3.1.0", "info" => o("title" => "auth", "version" => "1"),
        "security" => [req("bearer")],
        "paths" => o(
            "/inherit" => getop("inherit"),                    # the document's requirement
            "/public" => getop("public"; security=[]),          # explicitly none
            "/key" => getop("key"; security=[req("key")]),
            "/qkey" => getop("qkey"; security=[req("qkey")],
                params=Any[o("name" => "x", "in" => "query", "schema" => o("type" => "string"))]),
            "/ckey" => getop("ckey"; security=[req("ckey")]),
            "/basic" => getop("basic"; security=[req("basic")]),
            "/either" => getop("either"; security=[req("key"), req("oauth")]),
            "/both" => getop("both"; security=[req("key", "qkey")]),
            "/optional" => getop("optional"; security=[o(), req("key")]),
            "/mtls" => getop("mtls"; security=[req("mtls")])),
        "components" => o("securitySchemes" => o(
            "bearer" => o("type" => "http", "scheme" => "bearer"),
            "key" => o("type" => "apiKey", "in" => "header", "name" => "X-API-Key"),
            "qkey" => o("type" => "apiKey", "in" => "query", "name" => "api_key"),
            "ckey" => o("type" => "apiKey", "in" => "cookie", "name" => "sid"),
            "basic" => o("type" => "http", "scheme" => "basic"),
            "oauth" => o("type" => "oauth2", "flows" => o()),
            "mtls" => o("type" => "mutualTLS"))))
    src = OpenAPI.client(doc; name="AuthClient")
    # the auth helpers use only reserved Base/Core names
    syms = Set{Symbol}()
    collect!(x) = x isa Symbol ? push!(syms, x) : x isa Expr ? foreach(collect!, x.args) : nothing
    collect!(Meta.parseall(src))
    for sym in syms
        name = String(sym)
        (Base.isidentifier(name) && (isdefined(Base, sym) || isdefined(Core, sym))) || continue
        @test name in OpenAPI.RESERVED_NAMES
    end

    server = HTTP.serve!(recordrequest, "127.0.0.1", 0; listenany=true)
    try
        C = loadclient(doc, "http://127.0.0.1:$(HTTP.port(server))"; name="AuthClient")
        Base.invokelatest() do
            sent(f; kw...) = (f(; kw...); RECORDED[])
            auth(r) = get(r.headers, "authorization", nothing)
            @test auth(sent(C.inherit)) === nothing  # no credential yet

            C.authorization!("T")
            @test auth(sent(C.inherit)) == "Bearer T"
            @test auth(sent(C._public)) === nothing  # `public` is a keyword
            r = sent(C.key)
            @test r.headers["x-api-key"] == "T" && auth(r) === nothing
            @test sent(C.qkey; x="1").target == "/qkey?x=1&api_key=T"
            @test sent(C.ckey).headers["cookie"] == "sid=T"
            @test auth(sent(C.basic)) == "Basic T"
            @test sent(C.either).headers["x-api-key"] == "T"
            r = sent(C.both)
            @test r.headers["x-api-key"] == "T" && r.target == "/both?api_key=T"
            @test sent(C.optional).headers["x-api-key"] == "T"
            r = sent(C.mtls)
            @test auth(r) === nothing && !haskey(r.headers, "x-api-key")

            # per-scheme credentials take precedence; alternatives fall through
            C.authorization!(nothing)
            C.authorization!("oauth", "O")
            r = sent(C.either)
            @test auth(r) == "Bearer O" && !haskey(r.headers, "x-api-key")
            @test !haskey(sent(C.optional).headers, "x-api-key")  # anonymous allowed
            C.authorization!("D")
            C.authorization!("key", "K")
            @test sent(C.key).headers["x-api-key"] == "K"
            @test auth(sent(C.inherit)) == "Bearer D"
            C.authorization!("key", nothing)
            @test sent(C.key).headers["x-api-key"] == "D"
        end
    finally
        close(server)
    end
end

@testset "generated client request bodies" begin
    o = OpenAPI.obj
    body(ct, schema) = o("required" => true, "content" => o(ct => o("schema" => schema)))
    post(id, rb; responses=o("200" => o("description" => "ok"))) =
        o("post" => o("operationId" => id, "requestBody" => rb, "responses" => responses))
    W = o("type" => "object", "properties" => o("id" => o("type" => "integer")))
    Wref = o("\$ref" => "#/components/schemas/W")
    doc = o("openapi" => "3.1.0", "info" => o("title" => "bodies", "version" => "1"),
        "paths" => o(
            "/form" => post("form", body("application/x-www-form-urlencoded", Wref)),
            "/multi" => post("multi", body("multipart/form-data", o("type" => "object"))),
            "/bin" => post("bin", body("application/octet-stream", o("type" => "string", "format" => "binary"))),
            # JSON is chosen over an earlier-listed XML type, for the request and the response
            "/pick" => post("pick", o("content" => o("application/xml" => o("schema" => Wref), "application/json" => o("schema" => Wref)));
                responses=o("200" => o("description" => "ok", "content" => o(
                    "application/xml" => o("schema" => Wref), "application/problem+json" => o("schema" => Wref)))))),
        "components" => o("schemas" => o("W" => W)))

    server = HTTP.serve!(recordrequest, "127.0.0.1", 0; listenany=true)
    try
        C = loadclient(doc, "http://127.0.0.1:$(HTTP.port(server))"; name="BodyClient")
        Base.invokelatest() do
            C.form(Dict("name" => "a b", "tags" => ["x", "y"]))
            r = RECORDED[]
            @test r.headers["content-type"] == "application/x-www-form-urlencoded"
            @test Set(split(r.body, '&')) == Set(["name=a%20b", "tags=x", "tags=y"])
            C.form(C.W(3))
            @test RECORDED[].body == "id=3"

            C.multi(Dict("file" => UInt8[0x00, 0xff], "tags" => ["x", "y"], "meta" => Dict("k" => 1)))
            r = RECORDED[]
            @test startswith(r.headers["content-type"], "multipart/form-data; boundary=")
            @test count("name=\"tags\"", r.body) == 2
            @test occursin("\0\xff", r.body)
            @test occursin("{\"k\":1}", r.body)

            C.bin(UInt8[0x00, 0x01, 0xff])
            r = RECORDED[]
            @test codeunits(r.body) == UInt8[0x00, 0x01, 0xff]
            @test r.headers["content-type"] == "application/octet-stream"

            REPLY[] = """{"id": 9}"""
            res = C.pick(C.W(4))
            @test res isa C.W && res.id == 9
            @test RECORDED[].headers["content-type"] == "application/json"
            @test RECORDED[].body == """{"id":4}"""
        end
    finally
        REPLY[] = "{}"
        close(server)
    end
end

@testset "Servo integration end-to-end" begin
    router = ROUTER

    # static: operations & document straight from the router
    sops = OpenAPI.operations(router)
    # openapi discovery endpoint + the anonymous-wildcard route are skipped
    @test length(sops) == 7
    byid = Dict(op.id => op for op in sops)
    @test byid["getwidget"].responsetype == TWidget
    @test byid["getwidget"].params[1].location == :path
    @test byid["neworder"].bodytype == TOrder
    @test byid["neworder"].responsetype <: NamedTuple
    @test byid["rmwidget"].responsetype === Nothing
    @test byid["secret"].secured
    # named catch-all: template rewritten, param typed as its String remainder
    @test byid["docpage"].path == "/api/docs/{page}"
    @test byid["docpage"].params[1].name == "page" && byid["docpage"].params[1].type === String
    # raw handler: captures documented, response unknown
    @test byid["ping"].path == "/api/ping/{name}"
    @test byid["ping"].params[1].location == :path
    @test byid["ping"].responsetype === nothing
    @test !haskey(byid, "static")

    sdoc = OpenAPI.document(router; title="E2E API", version="0.0.1")
    @test sdoc["paths"]["/api/widgets/{id}"]["get"]["responses"]["200"]["content"]["application/json"]["schema"]["\$ref"] ==
        "#/components/schemas/TWidget"
    @test haskey(sdoc["paths"]["/api/widgets/{id}"]["delete"]["responses"], "204")
    @test OpenAPI.validate(sdoc) === sdoc

    # discoverable from the running app
    server = Servo.serve!(router; host="127.0.0.1", port=0)
    try
        port = Servo.port(server)
        base = "http://127.0.0.1:$port"
        rdoc = OpenAPI.read("$base/openapi.json")
        @test rdoc["info"]["title"] == "E2E API"
        @test !haskey(rdoc["paths"], "/openapi.json")
        @test Set(keys(rdoc["paths"])) ==
            Set(["/api/widgets/{id}", "/api/orders", "/api/secret",
                 "/api/docs/{page}", "/api/tagged", "/api/ping/{name}"])

        # generate a client from the running app's document and call through it
        dir = mktempdir()
        src = OpenAPI.client(rdoc; name="E2EClient", path=joinpath(dir, "E2EClient.jl"))
        @test isfile(joinpath(dir, "E2EClient.jl"))
        host = Module(:E2EHost)
        Base.include_string(host, src, "E2EClient.jl")
        C = getfield(host, :E2EClient)
        # the client module was just defined, so its methods live in a newer
        # world than this top-level testset block: call via @invokelatest
        Base.@invokelatest C.server!(base)

        w = Base.@invokelatest C.getwidget(5; tags=["a", "b"])
        @test w isa C.TWidget
        @test w.id == 5 && w.tags == ["a", "b"]
        w = Base.@invokelatest C.getwidget(7)  # optional query param omitted -> server default
        @test w.id == 7 && isempty(w.tags)

        order = Base.@invokelatest C.TOrder(Base.@invokelatest(C.TWidget(1, ["x"])), 3, nothing, Date(2026, 1, 15))
        res = Base.@invokelatest C.neworder(order)
        @test res.ok == true && res.count == 3

        @test Base.@invokelatest(C.rmwidget(5)) === nothing

        # UUID, Set, and VersionNumber fields decode from the strings and arrays
        # the server writes
        t = Base.@invokelatest C.tagged()
        @test t.id == "a1b2c3d4-0000-4000-8000-000000000000"
        @test sort(t.tags) == ["a", "b"]
        @test t.version == "1.2.3"

        # catch-all endpoint through the generated client (single-segment value;
        # multi-segment values don't survive the client's percent-encoding)
        @test Base.@invokelatest(C.docpage("intro")).page == "intro"

        # auth: 401 without a token, principal with one
        err = @test_throws C.ApiError Base.@invokelatest(C.secret())
        @test err.value.status == 401
        Base.@invokelatest C.authorization!("sesame")
        @test Base.@invokelatest(C.secret()).principal == "token-user"
        Base.@invokelatest C.authorization!(nothing)
    finally
        close(server)
    end
end

end # @testset "OpenAPI"
