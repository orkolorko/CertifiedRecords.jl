using CertifiedRecords
import HTTP
import JSON
using Test

@testset "dataverse_safe_path and dataverse_safe_name" begin
    # each of these is left unchanged by datalad_dataverse.utils.mangle_path (1.0.3), run on
    # nighthawk on 2026-12-02
    for p in ("README.md", "MANIFEST.sha256", "records/l1_mixing.fb62b20.ibis.tsv",
              "matrices/blocks_hdf5.d8.L_lo.h5")
        @test dataverse_safe_path(p)
    end
    # and these it renamed, to blocks_hdf5.d8-2D-coarse.L_lo.h5, data/mlorenz_rho13-2D-128/x.tsv,
    # images/H-E9-non.pdf, __private/a.txt
    for p in ("matrices/blocks_hdf5.d8-coarse.L_lo.h5", "data/mlorenz_rho13-128/x.tsv",
              "images/Hénon.pdf", "_private/a.txt")
        @test !dataverse_safe_path(p)
    end
    @test !dataverse_safe_path("") && !dataverse_safe_path("a//b") && !dataverse_safe_path("/a")
    @test !dataverse_safe_path(".git/x") && !dataverse_safe_path("a b.txt") && !dataverse_safe_path("a+b")
    @test dataverse_safe_name("mlorenz_rho13-128") == "mlorenz_rho13_128"
    @test dataverse_safe_name("Hénon a=1/2") == "H_non_a_1_2"
    @test dataverse_safe_path(dataverse_safe_name("x-y z"))
    @test_throws ArgumentError dataverse_safe_name("-a")
    @test_throws ArgumentError dataverse_safe_name("")
end

@testset "open_record refuses a new record whose name would be renamed" begin
    dir = mktempdir()
    @test_throws ArgumentError open_record(joinpath(dir, "sweep.a13-128.abc1234.host.tsv"), "# h\n", ["x"])
    @test !isfile(joinpath(dir, "sweep.a13-128.abc1234.host.tsv"))
    @test open_record(joinpath(dir, "sweep.a13-128.abc1234.host.tsv"), "# h\n", ["x"]; dataverse_safe = false)
    # an existing record is continued whatever its name
    @test !open_record(joinpath(dir, "sweep.a13-128.abc1234.host.tsv"), "# h\n", ["x"])
    @test open_record(joinpath(dir, "sweep.a13_128.abc1234.host.tsv"), "# h\n", ["x"])
end

@testset "write_manifest, read_manifest, write_payload" begin
    src = mktempdir()
    a = joinpath(src, "a.tsv"); write(a, "abc")
    b = joinpath(src, "b.pdf"); write(b, "figure\n")
    r = joinpath(src, "readme.md"); write(r, "# read me\n")
    files = [(path = a, directory = "records", description = "a record"),
             (path = b, directory = "", description = "a figure")]
    m = joinpath(src, "m.sha256")
    h = write_manifest(m, files)
    @test h["records/a.tsv"] == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    @test h["b.pdf"] == file_sha256(b)
    @test readlines(m) == ["$(h["b.pdf"])  b.pdf", "$(h["records/a.tsv"])  records/a.tsv"]
    @test read_manifest(m) == h
    write(m, "not a manifest line\n")
    @test_throws ErrorException read_manifest(m)

    payload = joinpath(mktempdir(), "deposit")
    out = write_payload(payload, files; readme = r)
    @test out.sha == h && isempty(out.extra)
    @test payload_files(payload) == ["MANIFEST.sha256", "README.md", "b.pdf", "records/a.tsv"]
    @test read_manifest(joinpath(payload, "MANIFEST.sha256")) == h
    @test read(joinpath(payload, "records", "a.tsv"), String) == "abc"
    @test read(joinpath(payload, "README.md"), String) == "# read me\n"
    if Sys.which("sha256sum") !== nothing
        @test success(Cmd(`sha256sum --quiet -c MANIFEST.sha256`; dir = payload))
    end

    # a locked git-annex file is a symbolic link to a read-only object: it is replaced, and the
    # object is left as it was
    obj = joinpath(mktempdir(), "object"); write(obj, "old"); chmod(obj, 0o444)
    rm(joinpath(payload, "records", "a.tsv")); symlink(obj, joinpath(payload, "records", "a.tsv"))
    mkpath(joinpath(payload, ".git")); write(joinpath(payload, ".git", "x"), "")
    write(joinpath(payload, ".gitattributes"), "")
    write(joinpath(payload, "stale.txt"), "from an earlier payload")
    out = write_payload(payload, files; readme = r)
    @test !islink(joinpath(payload, "records", "a.tsv")) && read(joinpath(payload, "records", "a.tsv"), String) == "abc"
    @test read(obj, String) == "old"
    @test out.extra == ["stale.txt"] && isfile(joinpath(payload, "stale.txt"))

    c = joinpath(src, "c-d.tsv"); write(c, "x")
    @test_throws ErrorException write_payload(mktempdir(), [(path = c, directory = "records")])
    p2 = mktempdir()
    @test write_payload(p2, [(path = c, directory = "records")]; allow_renamed = true).extra == []
    @test_throws ErrorException write_payload(mktempdir(), [(path = a, directory = "x"), (path = a, directory = "x")])
    rm2 = joinpath(src, "README.md"); write(rm2, "")
    @test_throws ErrorException write_payload(mktempdir(), [(path = rm2, directory = "")])
    @test_throws ErrorException write_payload(mktempdir(), files; readme = joinpath(src, "none.md"))

    # an entry with a field `name` is deposited under that name
    p3 = mktempdir()
    out = write_payload(p3, [(path = c, directory = "records", name = "c_d.tsv"),
                             (path = a, directory = "", name = "renamed.tsv")])
    @test payload_files(p3) == ["MANIFEST.sha256", "records/c_d.tsv", "renamed.tsv"]
    @test out.sha["renamed.tsv"] == h["records/a.tsv"]
    @test read(joinpath(p3, "records", "c_d.tsv"), String) == "x"
    @test write_manifest(joinpath(mktempdir(), "m"), [(path = a, directory = "", name = "z.tsv")]) ==
          Dict("z.tsv" => h["records/a.tsv"])
    @test_throws ErrorException write_payload(mktempdir(), [(path = a, directory = "", name = "README.md")])
    @test_throws ErrorException write_payload(mktempdir(), [(path = a, directory = "", name = "c-d.tsv")])
end

@testset "dataverse_check against a listing" begin
    payload = mktempdir()
    mkpath(joinpath(payload, "records"))
    write(joinpath(payload, "README.md"), "r")
    write(joinpath(payload, "records", "a.tsv"), "abc")
    write(joinpath(payload, "records", "b.tsv"), "bbb")
    md5(s) = bytes2hex(CertifiedRecords.MD5.md5(s))
    entry(label, dir, s; size = sizeof(s)) = Dict("label" => label, "directoryLabel" => dir,
        "dataFile" => Dict("id" => 1, "filesize" => size,
                           "checksum" => Dict("type" => "MD5", "value" => md5(s))))
    files = [entry("README.md", "", "r"), entry("a.tsv", "records", "abc"),
             entry("b.tsv", "records", "bbx"), entry("old.tsv", "records", "o")]
    delete!(files[1], "directoryLabel")      # a file at the root is listed without one
    seen = Ref{Any}(nothing)
    srv = HTTP.serve!("127.0.0.1", 0) do req
        seen[] = (req.target, HTTP.header(req, "X-Dataverse-key"))
        HTTP.Response(200, JSON.json(Dict("status" => "OK", "data" => Dict("files" => files))))
    end
    try
        withenv("DATAVERSE_API_TOKEN" => nothing) do
            c = dataverse_check("doi:10.0/X", payload; server = "http://127.0.0.1:$(HTTP.port(srv))",
                                token_cmd = `echo key-2`)
            @test c.missing == [] && c.differ == ["records/b.tsv"] && c.extra == ["records/old.tsv"]
            @test seen[][2] == "key-2" && occursin("/versions/:latest", seen[][1])
            write(joinpath(payload, "new.txt"), "n")
            c = dataverse_check("doi:10.0/X", payload; server = "http://127.0.0.1:$(HTTP.port(srv))",
                                token_cmd = `echo key-2`)
            @test c.missing == ["new.txt"]
        end
    finally
        close(srv)
    end
end

@testset "dataverse_sync against a mock installation" begin
    payload = mktempdir()
    mkpath(joinpath(payload, "records"))
    write(joinpath(payload, "README.md"), "new readme")
    write(joinpath(payload, "records", "a.tsv"), "abc")
    write(joinpath(payload, "b.tsv"), "bbb")
    md5(s) = bytes2hex(CertifiedRecords.MD5.md5(s))
    # the draft: a.tsv as in the payload, README.md with other content, old.tsv not in the payload
    store = Dict{Int,Any}()
    nextid = Ref(1)
    function put!(label, dir, s)
        id = nextid[]; nextid[] += 1
        store[id] = Dict("label" => label, "directoryLabel" => dir,
            "dataFile" => Dict("id" => id, "filesize" => sizeof(s),
                               "checksum" => Dict("type" => "MD5", "value" => md5(s))))
        return store[id]
    end
    put!("a.tsv", "records", "abc"); put!("README.md", "", "old readme"); put!("old.tsv", "", "o")
    log = String[]
    ok(data) = HTTP.Response(200, JSON.json(Dict("status" => "OK", "data" => data)))
    srv = HTTP.serve!("127.0.0.1", 0) do req
        HTTP.header(req, "X-Dataverse-key") == "key-3" || return HTTP.Response(401, "{}")
        if req.method == "GET"
            ok(Dict("files" => collect(values(store))))
        elseif req.method == "DELETE"
            id = parse(Int, last(split(req.target, '/')))
            push!(log, "delete " * store[id]["label"]); delete!(store, id)
            ok(Dict())
        else
            parts = HTTP.parse_multipart_form(req)
            file = only(filter(p -> p.name == "file", parts))
            meta = JSON.parse(String(read(only(filter(p -> p.name == "jsonData", parts)).data)))
            body = String(read(file.data))
            push!(log, "add " * file.filename * " in " * repr(get(meta, "directoryLabel", "")))
            ok(Dict("files" => [put!(file.filename, get(meta, "directoryLabel", ""), body)]))
        end
    end
    kw = (; server = "http://127.0.0.1:$(HTTP.port(srv))", token_cmd = `echo key-3`)
    try
        withenv("DATAVERSE_API_TOKEN" => nothing) do
            r = dataverse_sync("doi:10.0/X", payload; kw...)
            @test r.delete == ["README.md", "old.tsv"] && r.add == ["README.md", "b.tsv"] &&
                  r.check === nothing && isempty(log)
            r = dataverse_sync("doi:10.0/X", payload; dry_run = false, kw...)
            @test r.delete == ["README.md", "old.tsv"] && r.add == ["README.md", "b.tsv"]
            @test r.check == (; missing = String[], differ = String[], extra = String[])
            @test sort(log) == ["add README.md in \"\"", "add b.tsv in \"\"",
                                "delete README.md", "delete old.tsv"]
            r = dataverse_sync("doi:10.0/X", payload; dry_run = false, kw...)
            @test isempty(r.delete) && isempty(r.add) && length(log) == 4
            # a file in a directory goes there
            write(joinpath(payload, "records", "c.tsv"), "ccc")
            r = dataverse_sync("doi:10.0/X", payload; dry_run = false, kw...)
            @test r.add == ["records/c.tsv"] && log[end] == "add c.tsv in \"records\""
        end
    finally
        close(srv)
    end
end
