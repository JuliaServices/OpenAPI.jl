"""
    OpenAPI.read(source) -> JSON.Object

Read and structurally validate an OpenAPI document. `source` may be:

- a JSON string (starts with `{`),
- a path to a `.json` file,
- an `http(s)://` URL (requires the HTTP package to be loaded) — e.g. the
  `/openapi.json` endpoint a Servo app exposes via [`OpenAPI.register!`](@ref).
"""
function read(source::AbstractString)
    s = strip(source)
    if startswith(s, "{")
        return parse(s)
    elseif startswith(s, "http://") || startswith(s, "https://")
        Base.get_extension(@__MODULE__, :OpenAPIHTTPExt) === nothing &&
            throw(ArgumentError("reading a document from a URL requires the HTTP package: `using HTTP`"))
        return parse(fetchurl(String(s)))
    elseif isfile(s)
        return parse(Base.read(String(s), String))
    else
        throw(ArgumentError("`source` is not a JSON document, an existing file, or a URL: $(first(s, 100))"))
    end
end

parse(s::AbstractString) = validate(JSON.parse(s))

"""
    OpenAPI.validate(doc) -> doc

Structural validation of an OpenAPI document (works on both parsed and
freshly-built documents): spec version, required `info` fields, `paths` shape,
known methods, and response shape. Specification extensions (`x-` keys) are
allowed wherever the specification allows them, and Reference Objects
(`{"\$ref": ...}`) stand in for path items and responses. Version-specific
rules follow the document's `openapi` version: 3.0 requires `responses` on every
operation, 3.0 and 3.1 require a `description` on every response, and 3.2
requires neither. Throws `ArgumentError` on the first problem; returns the
document otherwise.
"""
function validate(doc)
    doc isa AbstractDict ||
        throw(ArgumentError("expected a JSON object document, got $(typeof(doc))"))
    v = get(doc, "openapi", nothing)
    v isa AbstractString && startswith(v, "3.") ||
        throw(ArgumentError("not an OpenAPI 3.x document: `openapi` = $(repr(v))"))
    responsesrequired = startswith(v, "3.0.")
    descriptionrequired = startswith(v, "3.0.") || startswith(v, "3.1.")
    info = get(doc, "info", nothing)
    info isa AbstractDict || throw(ArgumentError("missing required `info` object"))
    get(info, "title", nothing) isa AbstractString ||
        throw(ArgumentError("missing required `info.title`"))
    get(info, "version", nothing) isa AbstractString ||
        throw(ArgumentError("missing required `info.version`"))
    paths = get(doc, "paths", nothing)
    paths === nothing && return doc  # valid: a doc may have no paths
    paths isa AbstractDict || throw(ArgumentError("`paths` must be an object"))
    methodnames = Set(lowercase(string(m)) for m in METHODS)
    for (path, item) in pairs(paths)
        isextension(path) && continue
        startswith(String(path), "/") ||
            throw(ArgumentError("path `$path` must start with '/'"))
        item isa AbstractDict || throw(ArgumentError("path `$path` must be an object"))
        for (key, op) in pairs(item)
            (key in PATH_ITEM_FIELDS || isextension(key)) && continue
            key in methodnames ||
                throw(ArgumentError("path `$path`: unknown operation method `$key`"))
            op isa AbstractDict || throw(ArgumentError("operation `$key $path` must be an object"))
            responses = get(op, "responses", nothing)
            if responses === nothing
                responsesrequired || continue
                throw(ArgumentError("operation `$key $path` has no responses"))
            end
            responses isa AbstractDict ||
                throw(ArgumentError("`responses` of `$key $path` must be an object"))
            any(!isextension, keys(responses)) ||
                throw(ArgumentError("operation `$key $path` has no responses"))
            for (status, resp) in pairs(responses)
                isextension(status) && continue
                resp isa AbstractDict ||
                    throw(ArgumentError("response `$status` of `$key $path` must be an object"))
                (haskey(resp, "\$ref") || !descriptionrequired) && continue
                get(resp, "description", nothing) isa AbstractString ||
                    throw(ArgumentError("response `$status` of `$key $path` is missing its required description"))
            end
        end
    end
    return doc
end

# Path Item fields that are not operations (`additionalOperations` is OpenAPI 3.2's
# map of non-standard methods, which this package does not generate calls for).
const PATH_ITEM_FIELDS = ("\$ref", "summary", "description", "parameters", "servers", "additionalOperations")

# Specification extensions: `x-`-prefixed keys, allowed in most OpenAPI objects.
isextension(key) = startswith(String(key), "x-")
