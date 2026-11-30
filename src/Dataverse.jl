# Depositing records on a Dataverse installation and fetching them back, through its native
# API (Dataverse API Guide v6.12): listing the files of a dataset version, downloading one
# with its checksum verified, adding a file to a dataset and replacing one. Publishing a
# version is left to the web interface on purpose: it makes the deposit public and permanent.
#
# A record is deposited byte for byte: files are added with `"tabIngest": "false"`, which
# skips Dataverse's tabular ingest, so a TSV is not converted to its own tabular format.

export DATAVERSE_HARVARD, DATAVERSE_TOKEN_CMD, DataverseFile, dataverse_files,
       dataverse_download, dataverse_add, dataverse_delete, file_checksum
# dataverse_replace is not exported until it has been run against an installation; see its
# docstring. dataverse_add was first run on 2026-11-20, 49 files into the draft of
# doi:10.7910/DVN/OWADFA on dataverse.harvard.edu, each downloaded back byte for byte.

const DATAVERSE_HARVARD = "https://dataverse.harvard.edu"

"""
    DATAVERSE_TOKEN_CMD

The command whose standard output is the API token, `pass show dataverse/api-token`: the
token is kept in the password store, encrypted, and decrypted only when a request needs it.

Every function of this package that authenticates finds the token in this order: the `token`
keyword if one is given; the environment variable `DATAVERSE_API_TOKEN` if it is set and not
empty; the output of the `token_cmd` keyword, by default this command, with surrounding white
space stripped. The token goes into the request header and nowhere else: it is not returned,
printed or logged, and no error message carries it; an HTTP error is reported by its status
and Dataverse's message, never with the request. A token is specific to one installation.
"""
const DATAVERSE_TOKEN_CMD = `pass show dataverse/api-token`

function _dataverse_key(token, token_cmd::Cmd)
    token === nothing || return String(token)
    t = get(ENV, "DATAVERSE_API_TOKEN", "")
    isempty(t) || return t
    t = try
        strip(read(token_cmd, String))
    catch
        error("no Dataverse API token: DATAVERSE_API_TOKEN is not set and $(token_cmd) failed")
    end
    isempty(t) && error("no Dataverse API token: $(token_cmd) printed nothing")
    return String(t)
end

"""
    DataverseFile

One file of a dataset version, as the native API lists it: the datafile `id`, the `label`
(its name in the dataset), the `directory` (`directoryLabel`, empty if none), the `size`
in bytes, the checksum `checksum_type` and `checksum`, and whether Dataverse ingested it as
`tabular`, in which case `checksum` is that of the file as uploaded.
"""
struct DataverseFile
    id::Int
    label::String
    directory::String
    size::Int
    checksum_type::String
    checksum::String
    tabular::Bool
end

function DataverseFile(f::AbstractDict)
    d = f["dataFile"]
    return DataverseFile(d["id"], f["label"], get(f, "directoryLabel", ""), d["filesize"],
                         d["checksum"]["type"], d["checksum"]["value"],
                         get(d, "tabularData", false))
end

# the header of an authenticated request, or none
_headers(auth::Bool, token, token_cmd::Cmd) =
    auth ? ["X-Dataverse-key" => _dataverse_key(token, token_cmd)] : Pair{String,String}[]

# an HTTP request that raises no exception carrying the request (and with it the header): a
# status outside 2xx is reported by its code and the body Dataverse sent
function _request(method, url, headers, body = UInt8[]; kw...)
    r = HTTP.request(method, url, headers, body; status_exception = false, kw...)
    200 <= r.status < 300 || error("Dataverse: HTTP $(r.status) for $method $(split(url, '?')[1]): " *
                                   _message(r))
    return r
end
function _message(r)
    b = String(copy(r.body))
    d = try JSON.parse(b) catch; nothing end
    return d isa AbstractDict ? string(get(d, "message", b)) : first(b, 500)
end

function _json(r)
    d = JSON.parse(String(r.body))
    get(d, "status", "") == "OK" || error("Dataverse: $(get(d, "message", d))")
    return d["data"]
end

"""
    dataverse_files(doi; version = ":latest-published", server, auth = false, token, token_cmd)

The files of one version of the dataset `doi` (e.g. `"doi:10.7910/DVN/XXXXXX"`), as
[`DataverseFile`](@ref)s. `version` is `":latest-published"`, `":latest"` (the draft if
there is one), `":draft"` or a number such as `"1.0"`; a draft needs `auth = true`, with the
token found as [`DATAVERSE_TOKEN_CMD`](@ref) says.
"""
function dataverse_files(doi::AbstractString; version::AbstractString = ":latest-published",
                         server::AbstractString = DATAVERSE_HARVARD, auth::Bool = false,
                         token = nothing, token_cmd::Cmd = DATAVERSE_TOKEN_CMD)
    url = "$server/api/datasets/:persistentId/versions/$version"
    r = _request("GET", url, _headers(auth, token, token_cmd);
                 query = ["persistentId" => doi, "excludeFiles" => "false"])
    return [DataverseFile(f) for f in _json(r)["files"]]
end

"""
    file_checksum(path, type) -> String

The checksum of the file at `path`, in lower-case hexadecimal, for the checksum `type`
Dataverse reports: `"MD5"`, `"SHA-1"`, `"SHA-256"` or `"SHA-512"`.
"""
function file_checksum(path::AbstractString, type::AbstractString)
    h = type == "MD5"     ? MD5.md5 :
        type == "SHA-1"   ? SHA.sha1 :
        type == "SHA-256" ? SHA.sha256 :
        type == "SHA-512" ? SHA.sha512 :
        throw(ArgumentError("unknown checksum type $type"))
    return bytes2hex(open(h, path))
end

"""
    dataverse_download(f::DataverseFile, dest; server, auth = false, token, token_cmd) -> dest

Download `f` to the path `dest` and verify its size and checksum against the listing;
an ingested tabular file is downloaded in its original uploaded form (`format=original`),
the one the checksum is of. The download goes to a temporary file beside `dest`, which is
moved onto `dest` only once it verifies; if the transfer fails or the file does not verify,
the temporary file is removed, `dest` is left as it was, and an error is raised.
"""
function dataverse_download(f::DataverseFile, dest::AbstractString;
                            server::AbstractString = DATAVERSE_HARVARD, auth::Bool = false,
                            token = nothing, token_cmd::Cmd = DATAVERSE_TOKEN_CMD)
    url = "$server/api/access/datafile/$(f.id)"
    query = f.tabular ? ["format" => "original"] : Pair{String,String}[]
    dir = dirname(abspath(dest))
    mkpath(dir)
    tmp, io = mktemp(dir)
    try
        try
            r = HTTP.get(url, _headers(auth, token, token_cmd); query = query, response_stream = io,
                         status_exception = false)
            200 <= r.status < 300 || error("$(f.label): HTTP $(r.status) for GET $url")
        finally
            close(io)
        end
        got = file_checksum(tmp, f.checksum_type)
        (got == f.checksum && (f.tabular || filesize(tmp) == f.size)) ||
            error("$(f.label): downloaded $(f.checksum_type) $got and $(filesize(tmp)) bytes, listed $(f.checksum) and $(f.size)")
        mv(tmp, dest; force = true)
    finally
        rm(tmp; force = true)
    end
    return dest
end

# the jsonData of an add or a replace; directory and description are optional
function _json_data(directory, description; replace = false)
    d = Dict{String,Any}("description" => description, "tabIngest" => "false",
                         "restrict" => "false")
    isempty(directory) || (d["directoryLabel"] = directory)
    replace && (delete!(d, "restrict"); d["forceReplace"] = false)
    return JSON.json(d)
end

function _upload(url, path, json, token, token_cmd)
    f = open(path) do io
        form = HTTP.Form(["file" => HTTP.Multipart(basename(path), io, "application/octet-stream"),
                          "jsonData" => json])
        DataverseFile(only(_json(_request("POST", url, _headers(true, token, token_cmd), form))["files"]))
    end
    got = file_checksum(path, f.checksum_type)
    (got == f.checksum && f.size == filesize(path)) ||
        error("$(f.label): Dataverse stored $(f.checksum_type) $(f.checksum) and $(f.size) bytes, the local file has $got and $(filesize(path))")
    return f
end

"""
    dataverse_add(doi, path; directory = "", description = "", server, token, token_cmd) -> DataverseFile

Add the file at `path` to the draft of dataset `doi`, under `directory` in the dataset,
with tabular ingest skipped so that it is stored byte for byte; the checksum Dataverse
reports is compared with the local one. Creates a draft version if the dataset has none.
Nothing is published. The size Dataverse reports is compared with the local one as well.

Run against dataverse.harvard.edu on 2026-11-20 (49 files, directory labels of two levels,
no tabular ingest), and exercised by the token-gated live test.
"""
function dataverse_add(doi::AbstractString, path::AbstractString;
                       directory::AbstractString = "", description::AbstractString = "",
                       server::AbstractString = DATAVERSE_HARVARD,
                       token = nothing, token_cmd::Cmd = DATAVERSE_TOKEN_CMD)
    url = "$server/api/datasets/:persistentId/add?persistentId=$(HTTP.escapeuri(doi))"
    return _upload(url, path, _json_data(directory, description), token, token_cmd)
end

"""
    dataverse_replace(f::DataverseFile, path; description = "", server, token, token_cmd) -> DataverseFile

Replace the deposited file `f` with the file at `path`, in the draft. Dataverse does not
carry the directory and description of `f` over to the replacement (API Guide, "Replacing
Files"); `f.directory` is passed as `directoryLabel` in the request, which the Guide
documents for adding a file but not for replacing one, so whether it is applied has to be
checked on the installation. The checksum is compared as in [`dataverse_add`](@ref).
Nothing is published. Not yet run against an installation, as [`dataverse_add`](@ref).
"""
function dataverse_replace(f::DataverseFile, path::AbstractString;
                           description::AbstractString = "",
                           server::AbstractString = DATAVERSE_HARVARD,
                           token = nothing, token_cmd::Cmd = DATAVERSE_TOKEN_CMD)
    url = "$server/api/files/$(f.id)/replace"
    return _upload(url, path, _json_data(f.directory, description; replace = true), token, token_cmd)
end

"""
    dataverse_delete(f::DataverseFile; server, token, token_cmd) -> nothing

Delete the file `f` (by its datafile `id`, as [`dataverse_files`](@ref) lists it) from the draft
of its dataset: `DELETE /api/files/{id}` of the native API (API Guide, "Deleting Files").  An
error unless Dataverse answers OK.  Nothing is published.  The same call removes the file added by
the token-gated live test of [`dataverse_add`](@ref) at its end.
"""
function dataverse_delete(f::DataverseFile; server::AbstractString = DATAVERSE_HARVARD,
                          token = nothing, token_cmd::Cmd = DATAVERSE_TOKEN_CMD)
    _json(_request("DELETE", "$server/api/files/$(f.id)", _headers(true, token, token_cmd)))
    return nothing
end
