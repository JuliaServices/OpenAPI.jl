# Generate a single-file Julia client module from an OpenAPI document.
# The generated module's only imports are HTTP and JSON (plus Dates when the
# API uses date/date-time fields).

isident(s::AbstractString) = Base.isidentifier(s) && !haskey(Base.Docs.keywords, Symbol(s))

function sanitizeident(s::AbstractString)
    isempty(s) && return "op"
    out = replace(String(s), r"[^A-Za-z0-9_]" => "_")
    isdigit(first(out)) && (out = "_" * out)
    isident(out) || (out = "_" * out)
    return out
end

_get(x, key, default=nothing) = x isa AbstractDict || x isa JSON.Object ? get(x, key, default) : default

# Globals the generated module defines or that its code refers to. Struct,
# function, and argument names derived from the document avoid these, so a
# schema named `String` or a parameter named `HTTP` cannot shadow what the
# generated code itself calls. (A test checks that every Base/Core name the
# generated code uses is listed.)
const RESERVED_NAMES = Set([
    # defined by the generated module
    "SERVER", "server!", "TOKEN", "TOKENS", "SCHEMES", "authorization!", "_authorize!", "ApiError",
    "_str", "_enc", "_isobject", "_fields", "_addquery!", "_simple", "_pathvalue", "_addheader!",
    "_addcookie!", "_formbody", "_part", "_multipartbody", "_rawbody",
    # modules and Base/Core names the generated code uses
    "HTTP", "JSON", "Dates", "Base", "Core", "Any", "AbstractDict", "AbstractString",
    "AbstractVector", "Bool", "Dict", "Exception", "Float64", "IO", "Int", "Int32", "Int64", "UInt8",
    "NamedTuple", "Nothing", "Pair", "Ref", "String", "Tuple", "Union", "Vector", "any", "delete!",
    "fieldnames", "foreach", "get", "getfield", "isa", "isempty", "join", "lowercase", "map",
    "nothing", "pairs", "parentmodule", "print", "push!", "rstrip", "something", "string", "throw",
    "typeof", "uppercasefirst", "zip",
    # locals of every generated function that are also Base names
    "url",
])

# A sanitized identifier for `s` not yet in `names`, then recorded there:
# `Foo-Bar` and `Foo_Bar` become `Foo_Bar` and `Foo_Bar_2`.
function claimname!(names::Set{String}, s::AbstractString)
    base = sanitizeident(s)
    name = base
    i = 2
    while name in names
        name = string(base, "_", i)
        i += 1
    end
    push!(names, name)
    return name
end

# ── JSON Schema -> Julia type (as source text) ──────────────────────────────

# `Union{Nothing, T}` for `T` (unchanged when `T` already admits `nothing`)
nullable(t::String) = startswith(t, "Union{Nothing") || t == "Any" ? t : "Union{Nothing, $t}"

function juliatype(schema, typemap::Dict{String, String}, usedates::Ref{Bool})
    t = basetype(schema, typemap, usedates)
    # OpenAPI 3.0 marks nullable schemas with `nullable: true`
    return _get(schema, "nullable") == true ? nullable(t) : t
end

function basetype(schema, typemap::Dict{String, String}, usedates::Ref{Bool})
    (schema === nothing || schema === true) && return "Any"
    ref = _get(schema, "\$ref")
    if ref !== nothing
        return get(typemap, String(ref), "Any")
    end
    # `oneOf`/`anyOf` of one schema and `{"type": "null"}` is that schema, nullable
    for key in ("oneOf", "anyOf")
        alternatives = _get(schema, key)
        alternatives === nothing && continue
        nonnull = [s for s in alternatives if _get(s, "type") != "null"]
        if length(nonnull) == 1 && length(alternatives) == 2
            return nullable(juliatype(nonnull[1], typemap, usedates))
        end
        return "Any"
    end
    t = _get(schema, "type")
    if t isa AbstractVector  # 3.1-style type arrays, e.g. ["integer", "null"]
        nonnull = [x for x in t if x != "null"]
        length(nonnull) == 1 || return "Any"
        inner = juliatype(obj("type" => String(nonnull[1]), "format" => something(_get(schema, "format"), "")), typemap, usedates)
        return length(t) > length(nonnull) ? "Union{Nothing, $inner}" : inner
    end
    t == "integer" && return _get(schema, "format") == "int32" ? "Int32" : "Int64"
    t == "number" && return "Float64"
    t == "boolean" && return "Bool"
    if t == "string"
        f = _get(schema, "format")
        f == "date" && (usedates[] = true; return "Dates.Date")
        f == "date-time" && (usedates[] = true; return "Dates.DateTime")
        f == "time" && (usedates[] = true; return "Dates.Time")
        return "String"
    end
    t == "array" && return "Vector{$(juliatype(_get(schema, "items"), typemap, usedates))}"
    return "Any"
end

# ── components/schemas -> struct definitions ────────────────────────────────

structeligible(schema) =
    _get(schema, "type") == "object" && _get(schema, "properties") !== nothing &&
    all(isident, keys(_get(schema, "properties")))

schemarefs(schema) = begin
    refs = String[]
    _collectrefs!(refs, schema)
    refs
end
function _collectrefs!(refs, schema)
    (schema isa AbstractDict || schema isa JSON.Object) || return
    r = _get(schema, "\$ref")
    r !== nothing && push!(refs, String(r))
    for key in ("items", "additionalProperties")
        s = _get(schema, key)
        s === nothing || _collectrefs!(refs, s)
    end
    for key in ("oneOf", "anyOf", "allOf")
        for s in something(_get(schema, key), [])
            _collectrefs!(refs, s)
        end
    end
    props = _get(schema, "properties")
    if props !== nothing
        for (_, s) in pairs(props)
            _collectrefs!(refs, s)
        end
    end
    return
end

function genstructs(io::IO, components, typemap::Dict{String, String}, usedates::Ref{Bool},
                    names::Set{String})
    schemas = _get(components, "schemas")
    schemas === nothing && return
    done = Set{String}()
    inprogress = Set{String}()
    function emit(name::String)
        name in done && return
        schema = _get(schemas, name)
        (schema === nothing || !structeligible(schema)) && (push!(done, name); return)
        name in inprogress && return
        push!(inprogress, name)
        # Julia has no forward declarations: emit the structs this one refers to first
        for r in schemarefs(schema)
            rn = last(split(r, '/'))
            rn != name && emit(String(rn))
        end
        structname = claimname!(names, name)
        # Mapped only now, so the struct's own fields may refer to it (legal in
        # Julia) but a struct earlier in a reference cycle, still being emitted,
        # sees no mapping and types its field referring to this one as Any.
        typemap["#/components/schemas/$name"] = structname
        props = _get(schema, "properties")
        required = Set(String.(something(_get(schema, "required"), String[])))
        println(io, "struct ", structname)
        for (fname, fschema) in pairs(props)
            ftype = juliatype(fschema, typemap, usedates)
            if !(String(fname) in required) && !startswith(ftype, "Union{Nothing")
                ftype = "Union{Nothing, $ftype}"
            end
            println(io, "    ", fname, "::", ftype)
        end
        println(io, "end\n")
        delete!(inprogress, name)
        push!(done, name)
    end
    for name in keys(schemas)
        emit(String(name))
    end
    return
end

# ── operations -> client functions ──────────────────────────────────────────

"""
    deref(doc, x)

Follow local Reference Objects (`{"\$ref": "#/..."}`, a JSON pointer into `doc`)
until reaching a value that is not a local reference. Throws `ArgumentError` for
a pointer that does not resolve or for a reference cycle.
"""
function deref(doc, x)
    hops = 0
    while x isa AbstractDict && haskey(x, "\$ref")
        ref = x["\$ref"]
        (ref isa AbstractString && startswith(ref, "#/")) || return x
        (hops += 1) > 64 && throw(ArgumentError("`\$ref` cycle through `$ref`"))
        target = doc
        for token in split(ref[3:end], '/')
            key = replace(percentdecode(token), "~1" => "/", "~0" => "~")
            target = target isa AbstractVector ?
                get(target, something(tryparse(Int, key), 0) + 1, nothing) : _get(target, key)
            target === nothing && throw(ArgumentError("`\$ref` does not resolve: `$ref`"))
        end
        x = target
    end
    return x
end

function percentdecode(s::AbstractString)
    occursin('%', s) || return String(s)
    out = UInt8[]
    bytes = codeunits(s)
    i = 1
    while i <= length(bytes)
        b = bytes[i]
        if b == UInt8('%') && i + 2 <= length(bytes)
            v = tryparse(UInt8, String(bytes[i+1:i+2]); base=16)
            if v !== nothing
                push!(out, v)
                i += 3
                continue
            end
        end
        push!(out, b)
        i += 1
    end
    return String(out)
end

# Path template expressions (`{name}`) in order of first appearance. A name may
# hold any characters but braces, and an expression may share its segment with
# literal text (`/files/{name}.{ext}`).
templatenames(path::AbstractString) =
    unique!([String(m.captures[1]) for m in eachmatch(r"\{([^{}]+)\}", path)])

# Header parameters with these names are ignored, as the specification requires:
# the request's own content negotiation and authorization supply them.
const IGNORED_HEADER_PARAMS = ("accept", "content-type", "authorization")

# A parameter's serialization style and explode flag, with the specification's
# defaults: `form` (exploded) for query and cookie, `simple` for path and header.
function paramstyle(p)
    loc = _get(p, "in")
    style = String(something(_get(p, "style"), loc in ("query", "cookie") ? "form" : "simple"))
    explode = _get(p, "explode")
    return style, explode isa Bool ? explode : style == "form"
end

# `application/json` and structured-syntax `+json` types (`application/problem+json`)
function isjsonmedia(ct::AbstractString)
    base = lowercase(strip(first(split(ct, ';'))))
    return base == "application/json" || endswith(base, "+json")
end

# The media type a client uses from a content map: the first JSON one, else the first.
function pickmedia(content)
    isempty(content) && return nothing
    for (ct, media) in pairs(content)
        isjsonmedia(String(ct)) && return (String(ct), media)
    end
    ct, media = first(pairs(content))
    return (String(ct), media)
end

function successresponse(doc, op)
    responses = something(_get(op, "responses"), obj())
    for (status, resp) in pairs(responses)
        s = String(status)
        (s == "204") && continue
        (startswith(s, "2") && length(s) == 3) || continue
        return deref(doc, resp)
    end
    return nothing
end

function genop(io::IO, doc, pathstr::String, methodkey::String, op, pathitemparams,
               typemap::Dict{String, String}, usedates::Ref{Bool}, schemes,
               names::Set{String})
    method = uppercase(methodkey)
    id = something(_get(op, "operationId"), string(methodkey, "_", pathstr))
    fname = claimname!(names, String(id))

    # parameters: operation-level after path-item-level, keyed by (name, in)
    params = Any[]
    for p in [collect(something(pathitemparams, [])); collect(something(_get(op, "parameters"), []))]
        p = deref(doc, p)
        p isa AbstractDict || continue
        i = findfirst(q -> _get(q, "name") == _get(p, "name") && _get(q, "in") == _get(p, "in"), params)
        i === nothing ? push!(params, p) : (params[i] = p)
    end
    placeholders = templatenames(pathstr)
    function paramfor(name)
        i = findfirst(p -> _get(p, "in") == "path" && String(_get(p, "name", "")) == name, params)
        return i === nothing ? nothing : params[i]
    end
    kwparams = [p for p in params if _get(p, "in") in ("query", "cookie") ||
                (_get(p, "in") == "header" && !(lowercase(String(_get(p, "name", ""))) in IGNORED_HEADER_PARAMS))]

    # argument names: sanitized, deduped, and distinct from our own locals and
    # from every global name, so an argument cannot shadow a name the body uses
    used = union(names, ["server", "body", "query", "headers", "cookies", "resp", "url"])
    argname(n) = begin
        a = sanitizeident(n)
        while a in used
            a = a * "_"
        end
        push!(used, a)
        a
    end
    pathargs = map(placeholders) do ph
        p = something(paramfor(ph), obj("in" => "path"))
        (ph, argname(ph), juliatype(_get(p, "schema"), typemap, usedates), paramstyle(p)...)
    end

    requestbody = _get(op, "requestBody")
    requestbody === nothing || (requestbody = deref(doc, requestbody))
    bodytype = "Any"
    bodyct = "application/json"
    if requestbody !== nothing
        media = pickmedia(something(_get(requestbody, "content"), obj()))
        if media !== nothing
            bodyct = media[1]
            # JSON bodies are typed by their schema; other media take any value
            # their encoder accepts (bytes, a string, an IO, a Dict, a struct)
            isjsonmedia(bodyct) && (bodytype = juliatype(_get(media[2], "schema"), typemap, usedates))
        end
    end

    # security requirement alternatives: the operation's own `security` (an
    # empty list means none) or else the document's. Each alternative lists the
    # schemes that must all be satisfied together; alternatives naming a scheme
    # a request cannot satisfy with a credential (e.g. mutualTLS) are skipped.
    requirement = something(_get(op, "security"), _get(doc, "security"), [])
    alternatives = [String[String(k) for k in keys(alt)] for alt in requirement
                    if alt isa AbstractDict && all(k -> haskey(schemes, String(k)), keys(alt))]
    # an empty alternative (anonymous access) is the fallback, not the first choice
    sort!(alternatives; by=isempty)
    secured = !isempty(alternatives)

    # signature
    sig = String[]
    for (_, a, t) in pathargs
        push!(sig, t == "Any" ? a : "$a::$t")
    end
    requestbody === nothing || push!(sig, bodytype == "Any" ? "body" : "body::$bodytype")
    kwsig = String[]
    kwargs = Tuple{String, String, String, String, Bool}[]  # (wire name, arg name, in, style, explode)
    for p in kwparams
        wire = String(_get(p, "name", ""))
        a = argname(wire)
        t = juliatype(_get(p, "schema"), typemap, usedates)
        if _get(p, "required", false) == true
            push!(kwsig, t == "Any" ? a : "$a::$t")
        else
            topt = startswith(t, "Union{Nothing") || t == "Any" ? t : "Union{Nothing, $t}"
            push!(kwsig, "$a::$topt = nothing")
        end
        push!(kwargs, (wire, a, String(_get(p, "in")), paramstyle(p)...))
    end
    push!(kwsig, "server::AbstractString = SERVER[]")

    summary = something(_get(op, "summary"), "")
    println(io, "\"\"\"")
    println(io, "    ", fname, "(...)")
    println(io, "")
    isempty(summary) || println(io, summary, "\n")
    println(io, "`", method, " ", pathstr, "`")
    println(io, "\"\"\"")
    println(io, "function ", fname, "(", join(sig, ", "), "; ", join(kwsig, ", "), ")")

    # url: literal template text with each expression replaced by its serialized argument
    urlparts = String[]
    pos = 1
    for m in eachmatch(r"\{([^{}]+)\}", pathstr)
        pre = pathstr[pos:prevind(pathstr, m.offset)]
        isempty(pre) || push!(urlparts, repr(pre))
        _, a, _, style, explode = pathargs[findfirst(x -> x[1] == m.captures[1], pathargs)]
        push!(urlparts, "_pathvalue($(repr(String(m.captures[1]))), $a, $(repr(style)), $explode)")
        pos = m.offset + ncodeunits(m.match)
    end
    rest = pathstr[pos:end]
    isempty(rest) || push!(urlparts, repr(rest))
    println(io, "    url = string(server, ", join(urlparts, ", "), ")")

    # parameters with a value of `nothing` are omitted
    hasquery = secured || any(k -> k[3] == "query", kwargs)
    hascookie = secured || any(k -> k[3] == "cookie", kwargs)
    hasquery && println(io, "    query = String[]")
    println(io, "    headers = Pair{String, String}[]")
    hascookie && println(io, "    cookies = String[]")
    for (wire, a, loc, style, explode) in kwargs
        target = loc == "query" ? "_addquery!(query, " : loc == "cookie" ? "_addcookie!(cookies, " : "_addheader!(headers, "
        println(io, "    ", a, " === nothing || ", target, repr(wire), ", ", a, ", ", repr(style), ", ", explode, ")")
    end
    secured && println(io, "    _authorize!(headers, query, cookies, ", repr(alternatives), ")")
    hasquery && println(io, "    isempty(query) || (url = string(url, '?', join(query, '&')))")
    hascookie && println(io, "    isempty(cookies) || push!(headers, \"Cookie\" => join(cookies, \"; \"))")
    # a multipart body gets its Content-Type (with the boundary) from HTTP.Form
    multipart = startswith(lowercase(bodyct), "multipart/")
    requestbody === nothing || multipart ||
        println(io, "    push!(headers, \"Content-Type\" => ", repr(bodyct), ")")

    reqkw = String["status_exception = false"]
    if requestbody !== nothing
        bodyexpr = isjsonmedia(bodyct) ? "JSON.json(body)" :
            lowercase(bodyct) == "application/x-www-form-urlencoded" ? "_formbody(body)" :
            multipart ? "_multipartbody(body)" : "_rawbody(body)"
        push!(reqkw, "body = $bodyexpr")
    end
    println(io, "    resp = HTTP.request(", repr(method), ", url, headers; ", join(reqkw, ", "), ")")
    println(io, "    resp.status >= 300 && throw(ApiError(resp.status, String(resp.body)))")
    println(io, "    resp.status == 204 && return nothing")

    success = successresponse(doc, op)
    content = success === nothing ? nothing : _get(success, "content")
    if content === nothing || isempty(content)
        println(io, "    return String(resp.body)")
    else
        ct, media = pickmedia(content)
        schema = _get(media, "schema")
        rt = juliatype(schema, typemap, usedates)
        if isjsonmedia(ct)
            if rt in ("Any",)
                println(io, "    return JSON.parse(String(resp.body))")
            else
                println(io, "    return JSON.parse(String(resp.body), ", rt, ")")
            end
        else
            println(io, "    return String(resp.body)")
        end
    end
    println(io, "end\n")
    return
end

# Runtime helpers emitted into clients whose document declares security schemes.
const AUTH_HELPERS = raw"""
const TOKEN = Ref{Union{Nothing, String}}(nothing)
const TOKENS = Dict{String, String}()

\"\"\"
    authorization!(token)
    authorization!(scheme, token)

Set the credential sent with operations that require a security scheme:
`authorization!(token)` for every scheme, `authorization!(scheme, token)` for
the scheme named `scheme` in the document (taking precedence); `nothing`
clears it. The credential goes where the scheme says: `Authorization: Bearer
<token>` for HTTP bearer, OAuth 2, and OpenID Connect; `Authorization: <Scheme>
<token>` for other HTTP schemes (for `basic`, `token` is the Base64 of
`user:password`); the named header, query parameter, or cookie for an API key.
\"\"\"
authorization!(token::Union{Nothing, AbstractString}) = (TOKEN[] = token === nothing ? nothing : String(token); nothing)
authorization!(scheme::AbstractString, token::Union{Nothing, AbstractString}) =
    (token === nothing ? delete!(TOKENS, scheme) : (TOKENS[String(scheme)] = String(token)); nothing)

# Apply the first alternative whose schemes all have a credential; an empty
# alternative means the operation may also be called anonymously.
function _authorize!(headers, query, cookies, alternatives)
    for schemenames in alternatives
        creds = [get(TOKENS, n, TOKEN[]) for n in schemenames]
        any(c -> c === nothing, creds) && continue
        for (n, cred) in zip(schemenames, creds)
            type, loc, pname = SCHEMES[n]
            if type == "apiKey"
                loc == "query" ? push!(query, string(_enc(pname), '=', _enc(cred))) :
                loc == "cookie" ? push!(cookies, string(pname, '=', _enc(cred))) :
                push!(headers, pname => cred)
            elseif lowercase(pname) == "bearer"
                push!(headers, "Authorization" => "Bearer " * cred)
            else
                push!(headers, "Authorization" => string(uppercasefirst(lowercase(pname)), ' ', cred))
            end
        end
        return
    end
    return
end
"""

# Runtime helpers emitted into every client: OpenAPI parameter serialization.
# Values are percent-encoded; the delimiters a style adds between them are not.
const PARAM_HELPERS = raw"""
_str(x) = string(x)
_enc(x) = HTTP.escapeuri(_str(x))
# objects: dictionaries, named tuples, and this module's generated structs
_isobject(x) = x isa AbstractDict || x isa NamedTuple || parentmodule(typeof(x)) === @__MODULE__
_fields(x::AbstractDict) = [string(k) => v for (k, v) in x if v !== nothing]
_fields(x::NamedTuple) = [string(k) => v for (k, v) in pairs(x) if v !== nothing]
_fields(x) = [string(f) => getfield(x, f) for f in fieldnames(typeof(x)) if getfield(x, f) !== nothing]

function _addquery!(query::Vector{String}, name::String, x, style::String, explode::Bool)
    if x isa AbstractVector
        if style == "form" && explode
            foreach(v -> push!(query, string(_enc(name), '=', _enc(v))), x)
        else
            delim = style == "spaceDelimited" ? "%20" : style == "pipeDelimited" ? "%7C" : ","
            push!(query, string(_enc(name), '=', join(map(_enc, x), delim)))
        end
    elseif _isobject(x)
        kv = _fields(x)
        if style == "deepObject"
            foreach(((k, v),) -> push!(query, string(_enc(name * "[" * k * "]"), '=', _enc(v))), kv)
        elseif explode
            foreach(((k, v),) -> push!(query, string(_enc(k), '=', _enc(v))), kv)
        else
            push!(query, string(_enc(name), '=', join((string(_enc(k), ',', _enc(v)) for (k, v) in kv), ',')))
        end
    else
        push!(query, string(_enc(name), '=', _enc(x)))
    end
    return query
end

# style "simple": comma-separated; exploded objects as key=value
function _simple(x, explode::Bool, enc)
    x isa AbstractVector && return join(map(enc, x), ',')
    _isobject(x) || return enc(x)
    sep = explode ? '=' : ','
    return join((string(enc(k), sep, enc(v)) for (k, v) in _fields(x)), ',')
end

function _pathvalue(name::String, x, style::String, explode::Bool)
    if style == "label"
        return string('.', explode && x isa AbstractVector ? join(map(_enc, x), '.') : _simple(x, explode, _enc))
    elseif style == "matrix"
        x isa AbstractVector && explode && return join((string(';', _enc(name), '=', _enc(v)) for v in x))
        _isobject(x) && explode && return join((string(';', _enc(k), '=', _enc(v)) for (k, v) in _fields(x)))
        return string(';', _enc(name), '=', _simple(x, false, _enc))
    end
    return _simple(x, explode, _enc)
end

# request bodies other than JSON: form fields (arrays repeat the field), multipart
# parts (arrays repeat the part; nested objects are sent as JSON), raw bytes
function _formbody(x)
    x isa AbstractString && return String(x)
    parts = String[]
    for (k, v) in _fields(x)
        foreach(e -> push!(parts, string(_enc(k), '=', _enc(e))), v isa AbstractVector ? v : (v,))
    end
    return join(parts, '&')
end

_part(v) = v isa AbstractString || v isa AbstractVector{UInt8} || v isa IO ? v :
    _isobject(v) ? JSON.json(v) : string(v)
function _multipartbody(x)
    x isa HTTP.Form && return x
    parts = Pair{String, Any}[]
    for (k, v) in _fields(x)
        if v isa AbstractVector && !(v isa AbstractVector{UInt8})
            foreach(e -> push!(parts, k => _part(e)), v)
        else
            push!(parts, k => _part(v))
        end
    end
    return HTTP.Form(parts)
end

_rawbody(x) = x isa AbstractVector{UInt8} || x isa IO ? x : string(x)

_addheader!(headers::Vector{Pair{String, String}}, name::String, x, style::String, explode::Bool) =
    push!(headers, name => _simple(x, explode, _str))

# one cookie per parameter, arrays comma-separated: repeating a cookie name is
# ambiguous to servers (and HTTP.jl keeps only the first of a repeated name). A
# cookie value may not hold a literal comma, so the whole value is percent-encoded.
_addcookie!(cookies::Vector{String}, name::String, x, style::String, explode::Bool) =
    push!(cookies, string(name, '=', _enc(_simple(x, false, _str))))
"""

# ── entry point ─────────────────────────────────────────────────────────────

"""
    OpenAPI.client(doc; name="ApiClient", path=nothing) -> String

Generate a self-contained, single-file Julia client module for an OpenAPI
document (anything [`OpenAPI.read`](@ref) accepts, or a document built by
[`OpenAPI.document`](@ref)). The generated module imports only HTTP and JSON
(plus Dates when the API uses date fields) and defines:

- one function per operation, named after its `operationId`: path parameters as
  typed positional arguments, the request body (if any) as the final positional
  argument, query, header, and cookie parameters as keyword arguments (required
  ones have no default; optional ones default to `nothing`; a `nothing` value is
  omitted from the request). Each parameter is serialized by its `style` and
  `explode` (`form`, `spaceDelimited`, `pipeDelimited`, and `deepObject` for
  query; `simple`, `label`, and `matrix` for path; `simple` for header; one
  `name=value` cookie per cookie parameter, arrays comma-separated), with the
  specification's defaults. Local `\$ref`s to parameters,
  request bodies, responses, and path items are resolved;
- request and response bodies in the first JSON media type the operation
  lists (`application/json` or any `+json` type), else its first: a JSON body
  is typed by its schema and sent with `JSON.json`; an
  `application/x-www-form-urlencoded` body (a `Dict`, `NamedTuple`, generated
  struct, or preformatted string) is sent as encoded fields; a `multipart/*`
  body (the same, or an `HTTP.Form`) as one part per field; any other body
  (bytes, an `IO`, or a value sent as `string(value)`) as is. JSON responses
  are parsed, other responses returned as a `String`;
- a struct per object schema in `components/schemas`, used to materialize typed
  responses via `JSON.parse(body, T)`. Nullable schemas (`nullable: true`, a
  `"null"` type, or `oneOf`/`anyOf` with `{"type": "null"}`) and optional
  properties become `Union{Nothing, T}`; in a reference cycle between structs,
  the field that closes the cycle is typed `Any`;
- struct, function, and argument names derived from schema names,
  `operationId`s, and parameter names; a name that would collide with another
  or with a name the module itself uses (such as `String`, `HTTP`, or
  `ApiError`) gets a `_2`, `_3`, … suffix (arguments get a trailing `_`);
- `server!(url)` to set the default base URL (initialized from the document's
  first server, else `"http://127.0.0.1:8080"`); every function also accepts a
  `server` keyword;
- `authorization!(token)` and `authorization!(scheme, token)` (when the API
  declares security schemes) to set the credential sent with operations that
  require one: by each operation's `security` (or else the document's), as
  `Authorization: Bearer` for HTTP bearer/OAuth 2/OpenID Connect, as
  `Authorization: <Scheme>` for other HTTP schemes, or as the named header,
  query parameter, or cookie for an API key;
- `ApiError(status, body)`, thrown for any ≥300 response.

Pass `path` to also write the module to a file.
"""
function client(doc; name::AbstractString="ApiClient", path::Union{Nothing, AbstractString}=nothing)
    doc isa AbstractString && (doc = read(doc))
    validate(doc)
    modname = sanitizeident(name)
    names = push!(Set(RESERVED_NAMES), modname)  # global names taken so far
    io = IOBuffer()
    body = IOBuffer()
    typemap = Dict{String, String}()
    usedates = Ref(false)
    info = doc["info"]

    components = something(_get(doc, "components"), obj())
    # name => (type, location, parameter name or HTTP scheme), for the schemes
    # a request can satisfy by sending one credential
    schemes = Dict{String, Tuple{String, String, String}}()
    for (n, scheme) in pairs(something(_get(components, "securitySchemes"), obj()))
        scheme = deref(doc, scheme)
        t = String(something(_get(scheme, "type"), ""))
        if t == "apiKey"
            schemes[String(n)] = (t, String(something(_get(scheme, "in"), "header")), String(something(_get(scheme, "name"), "")))
        elseif t == "http"
            schemes[String(n)] = (t, "header", String(something(_get(scheme, "scheme"), "bearer")))
        elseif t in ("oauth2", "openIdConnect")
            schemes[String(n)] = (t, "header", "bearer")
        end
    end
    anysecured = !isempty(schemes)
    genstructs(body, components, typemap, usedates, names)
    paths = something(_get(doc, "paths"), obj())
    methodnames = Set(lowercase(string(m)) for m in METHODS)
    for (pathstr, item) in pairs(paths)
        isextension(pathstr) && continue
        item = deref(doc, item)
        for (key, op) in pairs(item)
            String(key) in methodnames || continue
            genop(body, doc, String(pathstr), String(key), op, _get(item, "parameters"),
                  typemap, usedates, schemes, names)
        end
    end

    servers = something(_get(doc, "servers"), [])
    defaultserver = isempty(servers) ? "http://127.0.0.1:8080" :
        String(rstrip(String(_get(servers[1], "url", "http://127.0.0.1:8080")), '/'))

    println(io, "# Generated by OpenAPI.jl from \"", _get(info, "title", "API"),
            "\" version ", _get(info, "version", "?"), " — do not edit.")
    println(io, "module ", modname, "\n")
    print(io, "using HTTP, JSON\n")
    usedates[] && print(io, "using Dates\n")
    println(io, "")
    println(io, "\"base URL used when `server` is not passed per call\"")
    println(io, "const SERVER = Ref{String}(", repr(defaultserver), ")")
    println(io, "server!(url::AbstractString) = (SERVER[] = String(rstrip(url, '/')); nothing)\n")
    if anysecured
        println(io, "const SCHEMES = ", repr(schemes))
        println(io, AUTH_HELPERS)
    end
    println(io, "struct ApiError <: Exception")
    println(io, "    status::Int")
    println(io, "    body::String")
    println(io, "end")
    println(io, "Base.showerror(io::IO, e::ApiError) = print(io, \"ApiError(\", e.status, \"): \", e.body)\n")
    println(io, PARAM_HELPERS)
    write(io, take!(body))
    println(io, "end # module ", modname)

    out = String(take!(io))
    path === nothing || write(path, out)
    return out
end
