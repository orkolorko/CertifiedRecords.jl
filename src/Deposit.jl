# A deposit as a directory: the payload. Every file of a deposit is copied to its path in the
# dataset under one directory, with a MANIFEST.sha256 at its root and a README.md beside it, so
# that a tool which sends a directory tree as it stands can deposit it: the payload sits in the
# git-annex repository of the data, is committed there, and `git annex export` sends it to a
# Dataverse special remote of datalad-dataverse (`wdataverse deposit` of wtools does this from the
# machine the data is gathered on). The files of the payload are then compared with the listing
# of the dataset by `dataverse_check`.
#
# datalad-dataverse (1.0.3) renames a path on Dataverse when a component holds a character
# outside a small set or starts with one of `. _ -` or a space (`mangle_path` in
# datalad_dataverse/utils.py: `-` becomes `-2D-`, `é` becomes `-E9-`, a leading `_` becomes
# `__`). The names this package writes and accepts are kept to a smaller set that it leaves alone,
# `dataverse_safe_path`, so that the names in MANIFEST.sha256 are those the dataset shows.
#
# checked: write_manifest -- RigorousUlam2D.jl src/deposit.jl has the same contract and format
# (this one also writes a root entry as `<name>`), but in one experiment package; every package
# that deposits needs it, so it belongs here beside the Dataverse client, and RigorousUlam2D.jl
# should call this one once it re-pins CertifiedRecords (it pins c6630f0, before 2eeee4f).
# checked: file_sha256 -- RigorousUlam2D.jl src/experiments.jl, identical; same reason.

export file_sha256, dataverse_safe_path, dataverse_safe_name, write_manifest, read_manifest,
       write_payload, payload_files, dataverse_check, dataverse_sync

"""
    file_sha256(path) -> String

The SHA-256 of the file at `path`, in lower-case hexadecimal (as `sha256sum` prints it).
"""
file_sha256(path::AbstractString) = bytes2hex(open(SHA.sha256, path))

_dv_char(c::Char) = ('a' <= c <= 'z') || ('A' <= c <= 'Z') || ('0' <= c <= '9') || c == '.' || c == '_'
_dv_lead(c::Char) = ('a' <= c <= 'z') || ('A' <= c <= 'Z') || ('0' <= c <= '9')

"""
    dataverse_safe_path(path) -> Bool

Whether every component of the relative POSIX path `path` is made of ASCII letters, digits, `.`
and `_` and starts with a letter or a digit. Such a path is deposited under the same name by the
special remote of datalad-dataverse: its `mangle_path` (datalad_dataverse/utils.py, version 1.0.3)
escapes only characters outside the letters, digits, `.`, `_` and space of a directory name and
the printable ASCII less `/ : * ? " < > | ; #` of a file name, its escape character `-` wherever it
occurs, and a leading `.`, `_`, `-` or space. The rule here is narrower than what that function
leaves alone (it also allows `+`, `=`, `(` in a file name, for instance), so that one rule serves
directories and files.
"""
function dataverse_safe_path(path::AbstractString)
    parts = split(path, '/')
    for p in parts
        (isempty(p) || !_dv_lead(first(p)) || !all(_dv_char, p)) && return false
    end
    return true
end

"""
    dataverse_safe_name(s) -> String

`s` with every character other than an ASCII letter, a digit, `.` and `_` replaced by `_`, e.g.
`"mlorenz_rho13-128"` to `"mlorenz_rho13_128"`, for building a file name that
[`dataverse_safe_path`](@ref) accepts. An error if the result does not start with a letter or a
digit, since no replacement would keep the name readable.
"""
function dataverse_safe_name(s::AbstractString)
    t = map(c -> _dv_char(c) ? c : '_', s)
    (!isempty(t) && _dv_lead(first(t))) ||
        throw(ArgumentError("$(repr(s)) does not start with an ASCII letter or digit"))
    return t
end

# the path of a deposit entry in the dataset: "<directory>/<name>", or "<name>" at the root;
# <name> is the field `name` of the entry when it has one, the basename of its `path` otherwise
_deposit_name(f) = hasproperty(f, :name) ? String(f.name) : basename(f.path)
_deposit_key(f) = isempty(f.directory) ? _deposit_name(f) : "$(f.directory)/$(_deposit_name(f))"

# a file of the payload is replaced, never written through: in a git-annex repository a locked
# file is a symbolic link to a read-only object
function _write_over(write_to::Function, path::AbstractString)
    (islink(path) || isfile(path)) && rm(path)
    mkpath(dirname(path))
    write_to(path)
end

function _write_sha_lines(path::AbstractString, h::AbstractDict)
    _write_over(path) do p
        open(p, "w") do io
            for k in sort(collect(keys(h)))
                println(io, h[k], "  ", k)
            end
        end
    end
end

"""
    write_manifest(path, files) -> Dict{String,String}

Write to `path` the SHA-256 of every entry of `files`, one line `<sha256>  <directory>/<name>`
each (`<name>` alone for an entry at the root), sorted by that name, in the format
`sha256sum -c` reads from the root of the deposit; returns the hashes by that name. An entry of
`files` is anything with the fields `path` (the local file) and `directory` (its directory in the
dataset, `""` for the root), a `NamedTuple` for instance; `<name>` is the basename of `path`, or
the field `name` when the entry has one, so that a file is deposited under a name other than its
local one. Two entries with the same name are an error.
"""
function write_manifest(path::AbstractString, files)
    h = Dict(_deposit_key(f) => file_sha256(f.path) for f in files)
    length(h) == length(files) || error("two entries of the deposit have the same path in the dataset")
    _write_sha_lines(path, h)
    return h
end

"""
    read_manifest(path) -> Dict{String,String}

The SHA-256 by path of a manifest written by [`write_manifest`](@ref) (or by `sha256sum` in text
mode); an error on a line of another form.
"""
function read_manifest(path::AbstractString)
    h = Dict{String,String}()
    for l in eachline(path)
        m = match(r"^([0-9a-f]{64})  (.+)$", l)
        m === nothing && error("$path: not a line of a SHA-256 manifest: $l")
        h[m[2]] = m[1]
    end
    return h
end

"""
    payload_files(payload) -> Vector{String}

The files under the directory `payload`, by their paths relative to it with `/` as separator,
sorted; what version control keeps beside them (`.git`, `.datalad`, `.gitattributes`) is left
out.
"""
function payload_files(payload::AbstractString)
    out = String[]
    for (r, dirs, ns) in walkdir(payload)
        filter!(d -> !(d in (".git", ".datalad")), dirs)
        for n in ns
            n == ".gitattributes" && continue
            push!(out, replace(relpath(joinpath(r, n), payload), '\\' => '/'))
        end
    end
    return sort!(out)
end

"""
    write_payload(payload, files; readme = nothing, allow_renamed = false) -> (; sha, extra)

Copy every entry of `files` (fields `path`, `directory` and optionally `name`, as for
[`write_manifest`](@ref)) to
`<payload>/<directory>/<name>`, write `MANIFEST.sha256` of those files at the root of `payload`,
and copy the file `readme`, if one is given, to `<payload>/README.md`. A file already there with
the SHA-256 of its source is left alone; every copy is checked against the SHA-256 of its
source, and an error is raised if one differs. The manifest lists neither README.md nor itself.
A file of the payload is replaced rather than written through, so a locked git-annex file there
(a symbolic link to a read-only object) is replaced by a plain file.

Before anything is written, every path in the dataset is checked with
[`dataverse_safe_path`](@ref), and an error lists those that fail; `allow_renamed = true` skips
the check, and then datalad-dataverse may deposit some files under names other than those in the
manifest. Two entries with the same path in the dataset, or an entry README.md or
MANIFEST.sha256 at the root, are an error as well.

Returns the hashes by path and `extra`, the files under `payload` that the deposit does not
hold (from an earlier payload, say); they are listed, not removed.
"""
function write_payload(payload::AbstractString, files; readme = nothing, allow_renamed::Bool = false)
    names = String[_deposit_key(f) for f in files]
    allunique(names) || error("two entries of the deposit have the same path in the dataset")
    clash = intersect(names, ["README.md", "MANIFEST.sha256"])
    isempty(clash) || error("the deposit names $(join(clash, " and ")), which write_payload writes itself")
    if !allow_renamed
        bad = filter(!dataverse_safe_path, names)
        isempty(bad) || error("not dataverse_safe_path, datalad-dataverse may deposit them under " *
                              "other names: $(join(bad, ", "))")
    end
    readme === nothing || isfile(readme) || error("no README at $readme")
    mkpath(payload)
    sha = Dict{String,String}()
    for (k, f) in zip(names, files)
        h = file_sha256(f.path)
        sha[k] = h
        dst = joinpath(payload, k)
        isfile(dst) && file_sha256(dst) == h && continue
        _write_over(p -> cp(f.path, p; follow_symlinks = true), dst)
        file_sha256(dst) == h || error("$dst does not have the SHA-256 of $(f.path)")
    end
    _write_sha_lines(joinpath(payload, "MANIFEST.sha256"), sha)
    readme === nothing ||
        _write_over(p -> cp(readme, p; follow_symlinks = true), joinpath(payload, "README.md"))
    want = Set(vcat(names, ["MANIFEST.sha256"], readme === nothing ? String[] : ["README.md"]))
    return (; sha, extra = filter(!in(want), payload_files(payload)))
end

"""
    dataverse_check(doi, payload; server, token, token_cmd) -> (; missing, differ, extra)

Compare the files under the directory `payload` ([`payload_files`](@ref)) with the latest
version of the dataset `doi` (its draft, if it has one), listed with authentication, the token
found as [`DATAVERSE_TOKEN_CMD`](@ref) says: `missing`, the paths of the payload the dataset does
not list; `differ`, those it lists with another size or checksum (the checksum of the type the
installation reports, computed from the local file); `extra`, the paths it lists that the payload
does not hold. A path in the dataset is `<directoryLabel>/<label>`, so a file deposited under a
renamed path shows under both `missing` and `extra`. All three empty means the dataset holds the
payload and nothing else. Nothing is written to the installation.
"""
function dataverse_check(doi::AbstractString, payload::AbstractString;
                         server::AbstractString = DATAVERSE_HARVARD,
                         token = nothing, token_cmd::Cmd = DATAVERSE_TOKEN_CMD)
    listed = Dict((isempty(f.directory) ? "" : f.directory * "/") * f.label => f
                  for f in dataverse_files(doi; version = ":latest", server, auth = true, token, token_cmd))
    here = payload_files(payload)
    missing_ = filter(k -> !haskey(listed, k), here)
    differ = filter(here) do k
        haskey(listed, k) || return false
        g, p = listed[k], joinpath(payload, k)
        !(g.size == filesize(p) && g.checksum == file_checksum(p, g.checksum_type))
    end
    extra = sort!(filter(!in(Set(here)), collect(keys(listed))))
    return (; missing = missing_, differ, extra)
end

"""
    dataverse_sync(doi, payload; dry_run = true, server, token, token_cmd) -> (; delete, add, check)

Make the draft of the dataset `doi` hold the files under the directory `payload`
([`payload_files`](@ref)) and nothing else, through the native API: every file of the latest
version (the draft, if there is one) whose path is not in the payload, or whose size or checksum
differs from the payload's file at that path, is deleted with [`dataverse_delete`](@ref); then
every file of the payload that the draft does not hold is added with [`dataverse_add`](@ref) at
its directory, which checks the checksum Dataverse reports. `delete` and `add` are the paths
concerned; `check` is [`dataverse_check`](@ref) after the changes, all three of its lists empty
when the draft holds the payload and nothing else.

With `dry_run = true` (the default) nothing is changed: `delete` and `add` say what would be done
and `check` is `nothing`. Nothing is ever published; publishing stays in the web interface.

This is the route without git-annex. `wdataverse deposit` of wtools sends the same payload
through a datalad-dataverse special remote of the annex instead.
"""
function dataverse_sync(doi::AbstractString, payload::AbstractString; dry_run::Bool = true,
                        server::AbstractString = DATAVERSE_HARVARD,
                        token = nothing, token_cmd::Cmd = DATAVERSE_TOKEN_CMD)
    here = payload_files(payload)
    hereset = Set(here)
    key(f) = isempty(f.directory) ? f.label : "$(f.directory)/$(f.label)"
    listed = dataverse_files(doi; version = ":latest", server, auth = true, token, token_cmd)
    same(f) = (k = key(f); p = joinpath(payload, k);
               k in hereset && f.size == filesize(p) && f.checksum == file_checksum(p, f.checksum_type))
    stale = filter(!same, listed)
    kept = Set(key(f) for f in listed if same(f))
    delete = sort!(key.(stale))
    add = filter(!in(kept), here)
    dry_run && return (; delete, add, check = nothing)
    foreach(f -> dataverse_delete(f; server, token, token_cmd), stale)
    for k in add
        dataverse_add(doi, joinpath(payload, k); directory = dirname(k), server, token, token_cmd)
    end
    return (; delete, add, check = dataverse_check(doi, payload; server, token, token_cmd))
end
