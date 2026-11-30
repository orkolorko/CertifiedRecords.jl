using CertifiedRecords
using CertifiedRecords: _json_data
import HTTP
using Test
import JSON

@testset "checksums" begin
    f = tempname()
    write(f, "abc")
    @test file_checksum(f, "MD5") == "900150983cd24fb0d6963f7d28e17f72"
    @test file_checksum(f, "SHA-1") == "a9993e364706816aba3e25717850c26c9cd0d89d"
    @test file_checksum(f, "SHA-256") ==
          "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    @test_throws ArgumentError file_checksum(f, "CRC32")
end

@testset "token: keyword, then DATAVERSE_API_TOKEN, then the command" begin
    key(t, c) = CertifiedRecords._dataverse_key(t, c)
    withenv("DATAVERSE_API_TOKEN" => nothing) do
        @test key("abc-123", `false`) == "abc-123"
        @test key(nothing, `echo "  from-cmd-1 "`) == "from-cmd-1"
        @test_throws ErrorException key(nothing, `false`)
        @test_throws ErrorException key(nothing, `true`)          # prints nothing
        # the error names the command and carries no output of it (the command prints "tokXYZ",
        # a string its own text does not contain)
        err = try key(nothing, `sh -c "printf %s%s tok XYZ; exit 1"`) catch e; e end
        @test err isa ErrorException && !occursin("tokXYZ", err.msg)
    end
    withenv("DATAVERSE_API_TOKEN" => "from-env") do
        @test key(nothing, `false`) == "from-env"
        @test key("abc-123", `false`) == "abc-123"
    end
    withenv("DATAVERSE_API_TOKEN" => "") do
        @test key(nothing, `echo from-cmd-2`) == "from-cmd-2"
    end
    @test isempty(CertifiedRecords._headers(false, nothing, `false`))
    @test CertifiedRecords._headers(true, "k", `false`) == ["X-Dataverse-key" => "k"]
    @test DATAVERSE_TOKEN_CMD == `pass show dataverse/api-token`
end

@testset "listing and request bodies" begin
    # one file of doi:10.7910/DVN/OZQMD4 as the Harvard installation listed it on 2026-11-20
    listed = JSON.parse("""{"label": "heat_sink_fem_simulation_results.mat", "restricted": false,
        "version": 1, "datasetVersionId": 444540,
        "dataFile": {"id": 11253959, "filename": "heat_sink_fem_simulation_results.mat",
          "filesize": 161748064, "md5": "701e7677a7f26927393e8bd69ac123bf",
          "checksum": {"type": "MD5", "value": "701e7677a7f26927393e8bd69ac123bf"},
          "tabularData": false}}""")
    f = DataverseFile(listed)
    @test f.id == 11253959 && f.label == "heat_sink_fem_simulation_results.mat"
    @test f.directory == "" && f.size == 161748064 && !f.tabular
    @test (f.checksum_type, f.checksum) == ("MD5", "701e7677a7f26927393e8bd69ac123bf")

    d = JSON.parse(_json_data("data/example1", "Lanford"))
    @test d["tabIngest"] == "false" && d["restrict"] == "false"
    @test d["directoryLabel"] == "data/example1" && d["description"] == "Lanford"
    @test !haskey(JSON.parse(_json_data("", "")), "directoryLabel")
    r = JSON.parse(_json_data("data", ""; replace = true))
    @test r["forceReplace"] == false && !haskey(r, "restrict")
end

@testset "download: a failed transfer or a wrong checksum leaves dest as it was" begin
    body = "certified\n"
    srv = HTTP.serve!(_ -> HTTP.Response(200, body), "127.0.0.1", 0)
    port = HTTP.port(srv)
    try
        dir = mktempdir()
        dest = joinpath(dir, "rec.tsv")
        write(dest, "previous")
        good = DataverseFile(1, "rec.tsv", "", sizeof(body), "MD5",
                             bytes2hex(CertifiedRecords.MD5.md5(body)), false)
        bad = DataverseFile(1, "rec.tsv", "", sizeof(body), "MD5", "0"^32, false)
        @test_throws ErrorException dataverse_download(bad, dest; server = "http://127.0.0.1:$port")
        @test read(dest, String) == "previous" && readdir(dir) == ["rec.tsv"]
        @test_throws Exception dataverse_download(good, dest; server = "http://127.0.0.1:1")
        @test read(dest, String) == "previous" && readdir(dir) == ["rec.tsv"]
        @test dataverse_download(good, dest; server = "http://127.0.0.1:$port") == dest
        @test read(dest, String) == body && readdir(dir) == ["rec.tsv"]
    finally
        close(srv)
    end
end

@testset "delete: the request, and an error unless the reply is OK" begin
    seen = Ref{Any}(nothing)
    srv = HTTP.serve!("127.0.0.1", 0) do req
        seen[] = (req.method, req.target, HTTP.header(req, "X-Dataverse-key"))
        endswith(req.target, "/7") ? HTTP.Response(200, """{"status":"OK","data":{"message":"deleted"}}""") :
                                      HTTP.Response(200, """{"status":"ERROR","message":"published"}""")
    end
    port = HTTP.port(srv)
    try
        f(id) = DataverseFile(id, "a.tsv", "records", 1, "MD5", "0"^32, false)
        withenv("DATAVERSE_API_TOKEN" => nothing) do
            @test dataverse_delete(f(7); server = "http://127.0.0.1:$port", token_cmd = `echo key-1`) === nothing
            @test seen[] == ("DELETE", "/api/files/7", "key-1")
            @test_throws ErrorException dataverse_delete(f(8); server = "http://127.0.0.1:$port", token_cmd = `echo key-1`)
        end
    finally
        close(srv)
    end
end

@testset "an HTTP error carries neither the request nor the token" begin
    srv = HTTP.serve!(_ -> HTTP.Response(403, """{"status":"ERROR","message":"forbidden here"}"""),
                      "127.0.0.1", 0)
    port = HTTP.port(srv)
    try
        err = try
            dataverse_files("doi:10.0/X"; version = ":draft", server = "http://127.0.0.1:$port",
                            auth = true, token = "tok-should-not-appear")
        catch e
            e
        end
        @test err isa ErrorException
        @test occursin("403", err.msg) && occursin("forbidden here", err.msg)
        @test !occursin("tok-should-not-appear", sprint(showerror, err))
    finally
        close(srv)
    end
end

# Read-only calls to dataverse.harvard.edu on two published datasets; set
# CERTIFIEDRECORDS_LIVE=1 to run them. Nothing is written to the installation.
if get(ENV, "CERTIFIEDRECORDS_LIVE", "0") == "1"
    @testset "live, read-only" begin
        dir = mktempdir()
        fs = dataverse_files("doi:10.7910/DVN/1QJCDJ")
        f = only(filter(x -> x.id == 11592657, fs))
        @test f.label == "SPID_v1.2_network.R" && !f.tabular
        p = dataverse_download(f, joinpath(dir, f.label))
        @test filesize(p) == f.size
        # an ingested tabular file: its checksum is of the file as uploaded
        t = only(filter(x -> x.id == 4880210, dataverse_files("doi:10.7910/DVN/CVYSR7")))
        @test t.tabular
        q = dataverse_download(t, joinpath(dir, "original"))
        @test file_checksum(q, t.checksum_type) == t.checksum
    end
end

# Writes to an installation: set CERTIFIEDRECORDS_LIVE_WRITE=1 and CERTIFIEDRECORDS_SCRATCH_DOI
# to the persistent id of a dataset whose draft may be written to, with the token found as
# DATAVERSE_TOKEN_CMD says (DATAVERSE_API_TOKEN, or the password store). One small file is added to the draft under
# certifiedrecords-test/, downloaded back, compared byte for byte and deleted again; nothing
# is published.
if get(ENV, "CERTIFIEDRECORDS_LIVE_WRITE", "0") == "1"
    @testset "live, add and download on a scratch draft" begin
        doi = ENV["CERTIFIEDRECORDS_SCRATCH_DOI"]
        dir = mktempdir()
        src = joinpath(dir, "certifiedrecords_test_$(time_ns()).tsv")
        write(src, "x\tlo\thi\n0.1\t0x1.9999999999999p-4\t0x1.999999999999ap-4\n")
        f = dataverse_add(doi, src; directory = "certifiedrecords-test")
        try
            @test f.label == basename(src) && f.directory == "certifiedrecords-test"
            @test f.size == filesize(src) && !f.tabular
            listed = only(filter(x -> x.id == f.id, dataverse_files(doi; version = ":draft", auth = true)))
            @test listed.checksum == f.checksum && listed.directory == "certifiedrecords-test"
            back = dataverse_download(listed, joinpath(dir, "back.tsv"); auth = true)
            @test read(back) == read(src)
        finally
            dataverse_delete(f)
        end
        @test !any(x -> x.id == f.id, dataverse_files(doi; version = ":draft", auth = true))
    end
end
