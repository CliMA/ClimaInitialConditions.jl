import Test: @test, @testset, @test_throws
import Dates
import FileWatching.Pidfile
import NCDatasets
import ClimaInitialConditions as IC
import ClimaInitialConditions.ERA5

const TEST_DATE = Dates.DateTime(2024, 3, 15)
const NLON = 8
const NLAT = 5
# The full ERA5 model-level column, because `check_model_levels` demands it
const NLEVELS = 137

# Longitudes as CDS delivers them for area [90, -180, -90, 180]
const TEST_LON = collect(range(-180.0, 135.0, length = NLON))
# Latitudes decreasing, as in ERA5 files
const TEST_LAT = collect(range(90.0, -90.0, length = NLAT))
# Model levels as CDS delivers them: 1 at the model top, 137 at the surface
const TEST_MODEL_LEVELS = collect(1:NLEVELS)

# The land mask for the fixtures: the first three longitudes are land
is_land(i, j) = i <= 3
is_ocean(i, j) = !is_land(i, j)

# CDS adds an `expver` dimension for a date inside the ERA5T window. Index 1 is
# final ERA5, which has no data there, and the last index is ERA5T.
const NEXPVER = 2

"""
Define the longitude, latitude, and valid_time coordinates that every CDS
download carries.
"""
function define_fake_coords!(ds)
    NCDatasets.defDim(ds, "longitude", NLON)
    NCDatasets.defDim(ds, "latitude", NLAT)
    NCDatasets.defDim(ds, "valid_time", 1)
    NCDatasets.defVar(ds, "longitude", TEST_LON, ("longitude",))
    NCDatasets.defVar(ds, "latitude", TEST_LAT, ("latitude",))
    NCDatasets.defVar(ds, "valid_time", [TEST_DATE], ("valid_time",))
    return nothing
end

"""
    fake_var_writer(ds, dims, expver)

Define the `expver` dimension on `ds` when `expver`, and return the function
that writes one field of the fixture on `dims`. With `expver` the field goes
into the last slice of that dimension and the rest is missing, which is how CDS
delivers a date inside the ERA5T window.
"""
function fake_var_writer(ds, dims, expver)
    if expver
        NCDatasets.defDim(ds, "expver", NEXPVER)
        NCDatasets.defVar(ds, "expver", collect(1:NEXPVER), ("expver",))
        dims = (dims..., "expver")
    end
    return function (name, field)
        if expver
            padded = Array{Union{Missing, Float64}}(missing, size(field)..., NEXPVER)
            selectdim(padded, ndims(padded), NEXPVER) .= field
            field = padded
        end
        return NCDatasets.defVar(ds, name, field, dims; fillvalue = -9.0e33)
    end
end

"""
Write a fake CDS model-levels download. With `expver = true` it carries the
extra `expver` dimension that CDS adds inside the ERA5T window. `levels`
overrides the model-level coordinate, to stand in for a truncated MARS
response.
"""
function write_fake_model_file(path; expver = false, levels = TEST_MODEL_LEVELS)
    NCDatasets.NCDataset(path, "c") do ds
        define_fake_coords!(ds)
        NCDatasets.defDim(ds, "model_level", length(levels))
        NCDatasets.defVar(ds, "model_level", levels, ("model_level",))
        dims = ("longitude", "latitude", "model_level", "valid_time")
        write_var! = fake_var_writer(ds, dims, expver)

        for (name, value) in (
            ("t", 280.0),
            ("q", 0.005),
            ("u", 10.0),
            ("v", -5.0),
            ("clwc", 1.0e-5),
            ("ciwc", 1.0e-6),
            ("crwc", 1.0e-7),
            ("cswc", 1.0e-8),
            ("w", 0.1),
        )
            write_var!(name, fill(value, NLON, NLAT, length(levels), 1))
        end
    end
    return path
end

"""
Write a fake CDS single-levels download. The ocean fields `sst`, `siconc`,
and `istl1` are missing over land. The soil fields are masked over ocean so
that `zero_fill` is exercised, which ERA5 single levels does not do.
With `expver = true` it carries the extra `expver` dimension.
"""
function write_fake_surface_file(path; expver = false)
    NCDatasets.NCDataset(path, "c") do ds
        define_fake_coords!(ds)
        write_var! = fake_var_writer(ds, ("longitude", "latitude", "valid_time"), expver)

        for (name, value) in (("skt", 285.0), ("sp", 1.0e5), ("z", 100.0), ("fal", 0.2))
            write_var!(name, fill(value, NLON, NLAT, 1))
        end
        ocean_only = (("sst", 290.0), ("siconc", 0.5), ("istl1", 271.0))
        land_only = (
            ("swvl1", 0.3),
            ("swvl2", 0.32),
            ("swvl3", 0.34),
            ("swvl4", 0.36),
            ("stl1", 272.0),
            ("stl2", 281.0),
            ("stl3", 282.0),
            ("stl4", 283.0),
            ("sd", 0.1),
            ("src", 0.001),
            ("tsn", 265.0),
        )
        for (masked, fields) in ((is_land, ocean_only), (is_ocean, land_only))
            for (name, value) in fields
                write_var!(
                    name,
                    [masked(i, j) ? missing : value for i in 1:NLON, j in 1:NLAT, _ in 1:1],
                )
            end
        end
    end
    return path
end

"""
A fake `CDSAPI.retrieve` that writes fixture files instead of using the
network. Records the requests it receives.
"""
function make_fake_retrieve(recorded)
    return function (dataset, request, path; wait = 1.0)
        push!(recorded, (dataset, request))
        if haskey(request, "levelist")
            write_fake_model_file(path)
        else
            write_fake_surface_file(path)
        end
        return path
    end
end

@testset "filenames and cache bookkeeping" begin
    @test ERA5.raw_filename(TEST_DATE) == "era5_raw_20240315_0000.nc"
    @test ERA5.sst_filename(TEST_DATE) == "sst_processed_20240315_0000.nc"
    @test ERA5.sic_filename(TEST_DATE) == "sic_processed_20240315_0000.nc"
    @test ERA5.land_filename(TEST_DATE) == "era5_land_processed_20240315_0000.nc"
    @test ERA5.bucket_filename(TEST_DATE) == "era5_bucket_processed_20240315_0000.nc"
    @test ERA5.albedo_filename(TEST_DATE) == "albedo_processed_20240315_0000.nc"
    @test ERA5.atmos_filename(TEST_DATE) ==
          "era5_init_processed_internal_20240315_0000.nc"
    @test length(ERA5.output_filenames(TEST_DATE)) == 7

    # Times other than 00Z get their own names, so one cache can hold several
    # hours of the same day
    six_z = Dates.DateTime(2024, 3, 15, 6)
    @test ERA5.raw_filename(six_z) == "era5_raw_20240315_0600.nc"
    @test ERA5.sst_filename(six_z) == "sst_processed_20240315_0600.nc"
    @test ERA5.lock_filename(six_z) != ERA5.lock_filename(TEST_DATE)
    @test isdisjoint(ERA5.output_filenames(six_z), ERA5.output_filenames(TEST_DATE))

    # The download directory of one hour is not a prefix match for another
    @test ERA5.tmpdir_prefix(six_z) != ERA5.tmpdir_prefix(TEST_DATE)
    @test !startswith(ERA5.tmpdir_prefix(six_z), ERA5.tmpdir_prefix(TEST_DATE))
end

@testset "cleanup spares the download directory of a live fetch" begin
    # A CDS request can queue for longer than a day, and nothing writes into
    # its download directory while it waits, so the directory keeps the
    # modification time it was created with. Age alone would mark it abandoned.
    mktempdir() do dir
        queued = Dates.DateTime(2024, 3, 16)
        abandoned = Dates.DateTime(2024, 3, 17)
        own = mkdir(joinpath(dir, ERA5.tmpdir_prefix(TEST_DATE) * "own"))
        live = mkdir(joinpath(dir, ERA5.tmpdir_prefix(queued) * "live"))
        orphan = mkdir(joinpath(dir, ERA5.tmpdir_prefix(abandoned) * "orphan"))
        unrelated = mkdir(joinpath(dir, "not_a_download"))

        # Stand in for a fetch of `queued` that is waiting on the CDS queue
        lock = joinpath(dir, ERA5.lock_filename(queued))
        Pidfile.mkpidlock(lock; stale_age = 600.0) do
            ERA5.cleanup_tmpdirs(dir, TEST_DATE)
        end

        # Ours goes: we hold this date's lock, so nothing else can be using it
        @test !isdir(own)
        # The queued fetch holds its own lock, so its directory is off limits
        @test isdir(live)
        # No fetch holds this one, so it is a leftover and gets collected
        @test !isdir(orphan)
        @test isdir(unrelated)
        # The locks taken to test the other dates are released again
        @test !any(endswith(".lock"), readdir(dir))
    end
end

@testset "tmpdir_date reads the date back out" begin
    @test ERA5.tmpdir_date(ERA5.tmpdir_prefix(TEST_DATE) * "abc") == TEST_DATE
    six_z = Dates.DateTime(2024, 3, 15, 6)
    @test ERA5.tmpdir_date(ERA5.tmpdir_prefix(six_z) * "abc") == six_z
    @test isnothing(ERA5.tmpdir_date("tmp_era5_nonsense"))
    @test isnothing(ERA5.tmpdir_date("not_a_download"))
end

@testset "start times off the hour are rejected" begin
    mktempdir() do dir
        # ERA5 is archived hourly
        @test_throws Exception ERA5.fetch_initial_conditions(
            Dates.DateTime(2024, 3, 15, 6, 30);
            dir,
            retrieve_fn = make_fake_retrieve([]),
        )
        @test isempty(readdir(dir))
    end
end

@testset "field helpers" begin
    field = Union{Missing, Float64}[1.0 missing; missing 4.0]
    filled = IC.nearest_neighbor_fill(field)
    @test !any(isnan, filled)
    @test filled[1, 1] == 1.0
    @test filled[2, 2] == 4.0

    @test IC.zero_fill(field) == [1.0 0.0; 0.0 4.0]

    lon360, perm = IC.roll_longitudes([-180.0, -90.0, 0.0, 90.0])
    @test lon360 == [0.0, 90.0, 180.0, 270.0]
    @test perm == [3, 4, 1, 2]

    points = IC.monthly_time_points(Dates.DateTime(2024, 3, 15))
    @test length(points) == 4
    @test points[2] == Dates.value(
        Dates.Second(Dates.DateTime(2024, 3, 15) - Dates.DateTime(1970, 1, 1)),
    )
    @test issorted(points)
end

@testset "requests" begin
    # A MARS request, so `param`/`levelist` rather than `variable`
    request = ERA5.model_levels_request(TEST_DATE)
    @test request["date"] == "20240315"
    @test request["time"] == "00"
    @test request["levtype"] == "ml"
    @test request["levelist"] == "1/to/137"
    @test request["data_format"] == "netcdf"
    # t, u, v, q, w, clwc, ciwc, crwc, cswc
    @test request["param"] == "130/131/132/133/135/246/247/75/76"

    surface = ERA5.single_levels_request(TEST_DATE)
    @test "sea_surface_temperature" in surface["variable"]
    @test "sea_ice_cover" in surface["variable"]
    @test "volumetric_soil_water_layer_1" in surface["variable"]
    @test "forecast_albedo" in surface["variable"]
    @test allunique(surface["variable"])
    # Every requested variable has a consumer, so nothing unused is downloaded
    @test !("2m_temperature" in surface["variable"])
    @test !("ice_temperature_layer_2" in surface["variable"])
end

@testset "zip downloads are reported" begin
    mktempdir() do dir
        path = joinpath(dir, "archive.nc")
        write(path, "PK\x03\x04rest of a zip archive")
        @test_throws Exception ERA5.assert_netcdf_download(path)
        # A real NetCDF file passes through
        nc_path = joinpath(dir, "real.nc")
        NCDatasets.NCDataset(nc_path, "c") do ds
            NCDatasets.defDim(ds, "x", 1)
        end
        @test ERA5.assert_netcdf_download(nc_path) == nc_path
    end
end

@testset "a cache from an older request is refetched" begin
    mktempdir() do dir
        recorded = []
        ERA5.fetch_initial_conditions(
            TEST_DATE;
            dir,
            retrieve_fn = make_fake_retrieve(recorded),
        )
        @test length(recorded) == 2
        @test ERA5.files_complete(dir, TEST_DATE)

        version_path = joinpath(dir, ERA5.version_filename(TEST_DATE))
        @test parse(Int, strip(read(version_path, String))) == ERA5.REQUEST_VERSION

        # A cache built by an older request is incomplete, so it downloads again
        write(version_path, string(ERA5.REQUEST_VERSION - 1))
        @test !ERA5.files_complete(dir, TEST_DATE)
        ERA5.fetch_initial_conditions(
            TEST_DATE;
            dir,
            retrieve_fn = make_fake_retrieve(recorded),
        )
        @test length(recorded) == 4
        @test ERA5.files_complete(dir, TEST_DATE)

        # So is one with no stamp at all, as every cache had before the stamp
        rm(version_path)
        @test !ERA5.files_complete(dir, TEST_DATE)
    end
end

@testset "end-to-end fetch with fake retrieval" begin
    mktempdir() do dir
        recorded = []
        fetched_dir = ERA5.fetch_initial_conditions(
            TEST_DATE;
            dir,
            retrieve_fn = make_fake_retrieve(recorded),
        )
        @test fetched_dir == dir
        @test length(recorded) == 2
        @test ERA5.files_complete(dir, TEST_DATE)
        for name in ERA5.output_filenames(TEST_DATE)
            @test isfile(joinpath(dir, name))
        end
        # No temporary directories are left behind
        @test !any(startswith(ERA5.tmpdir_prefix(TEST_DATE)), readdir(dir))

        # Validation passes on the complete cache
        ERA5.validate_dir(dir, TEST_DATE)

        # A second fetch hits the cache and makes no new requests
        ERA5.fetch_initial_conditions(
            TEST_DATE;
            dir,
            retrieve_fn = make_fake_retrieve(recorded),
        )
        @test length(recorded) == 2

        # force = true downloads again
        ERA5.fetch_initial_conditions(
            TEST_DATE;
            dir,
            force = true,
            retrieve_fn = make_fake_retrieve(recorded),
        )
        @test length(recorded) == 4

        # Raw file: dimensions and merged surface variables
        NCDatasets.NCDataset(joinpath(dir, ERA5.raw_filename(TEST_DATE))) do ds
            for dim in ("longitude", "latitude", "model_level", "valid_time")
                @test haskey(ds.dim, dim)
            end
            for name in
                ("u", "v", "w", "t", "q", "crwc", "skt", "sp", "surface_geopotential")
                @test haskey(ds, name)
            end
            @test size(Array(ds["t"])) == (NLON, NLAT, NLEVELS, 1)
            @test all(Array(ds["surface_geopotential"]) .== 100.0f0)
            # The levels keep the order CDS delivers, 1 at the top
            @test Array(ds["model_level"]) == TEST_MODEL_LEVELS
        end

        # Atmosphere: on the default altitudes, with every variable
        NCDatasets.NCDataset(joinpath(dir, ERA5.atmos_filename(TEST_DATE))) do ds
            @test Array(ds["z"]) == ERA5.stretched_altitudes()
            @test size(ds["t"]) == (NLON, NLAT, 181)
            @test all(isapprox.(Array(ds["clwc"]), 1.0f-5))
            @test all(isapprox.(Array(ds["cswc"]), 1.0f-8))
        end

        # SST: Celsius, land filled, rolled longitudes, 4 time points
        NCDatasets.NCDataset(joinpath(dir, ERA5.sst_filename(TEST_DATE))) do ds
            sst = Array(ds["SST"])
            @test size(sst) == (NLON, NLAT, 4)
            @test all(sst .≈ 290.0 - 273.15)
            lon = Array(ds["lon"])
            @test issorted(lon)
            @test all(lon .>= 0)
            @test length(Array(ds["time"])) == 4
        end

        # SIC: percent, with missing values as 0 over land
        NCDatasets.NCDataset(joinpath(dir, ERA5.sic_filename(TEST_DATE))) do ds
            sic = Array(ds["SEAICE"])
            @test maximum(sic) ≈ 50.0
            @test minimum(sic) == 0.0
            @test haskey(ds, "ISTL1")
        end

        # Land: sorted latitude, sorted negative z, zero_fill over the
        # fixture's masked points
        NCDatasets.NCDataset(joinpath(dir, ERA5.land_filename(TEST_DATE))) do ds
            @test issorted(Array(ds["lat"]))
            z = Array(ds["z"])
            @test issorted(z)
            @test all(z .< 0)
            swvl = Array(ds["swvl"])
            stl = Array(ds["stl"])
            @test size(swvl) == (NLON, NLAT, 4)
            # This fixture masks the soil fields over ocean, unlike ERA5
            # single levels, so zero_fill leaves exactly 0 there
            @test all(swvl[4:end, :, :] .== 0)
            @test all(stl[4:end, :, :] .== 0)
            # Layer 1 is the last z index after the reversal
            @test all(stl[1:3, :, 4] .≈ 272.0)
            @test all(Array(ds["swe"])[1:3, :] .≈ 0.1)
            @test all(Array(ds["tsn"])[1:3, :] .≈ 265.0)
        end

        # Bucket: W column sum with 0.5 m cutoff, filled T
        NCDatasets.NCDataset(joinpath(dir, ERA5.bucket_filename(TEST_DATE))) do ds
            W = Array(ds["W"])
            expected_W = 0.3 * 0.07 + 0.32 * 0.21 + 0.34 * 0.22
            @test all(W[1:3, :] .≈ expected_W)
            @test all(W[4:end, :] .== 0)
            T = Array(ds["T"])
            # The nearest-neighbor fill gives ocean points a land value
            @test minimum(T) > 100
            @test all(Array(ds["Ws"])[1:3, :] .≈ 0.001)
            @test all(Array(ds["S"])[1:3, :] .≈ 0.1)
        end

        # Albedo: fal renamed to sw_alb_clr, values in [0, 1]
        NCDatasets.NCDataset(joinpath(dir, ERA5.albedo_filename(TEST_DATE))) do ds
            albedo = Array(ds["sw_alb_clr"])
            @test size(albedo, 3) == 4
            @test all(albedo .≈ 0.2)
        end
    end
end

@testset "validation failure modes" begin
    mktempdir() do dir
        recorded = []
        ERA5.fetch_initial_conditions(
            TEST_DATE;
            dir,
            retrieve_fn = make_fake_retrieve(recorded),
        )

        # A missing file
        missing_dir = joinpath(dir, "incomplete")
        mkpath(missing_dir)
        @test_throws Exception ERA5.validate_dir(missing_dir, TEST_DATE)

        # Corrupt a file so SEAICE goes outside [0, 100]
        sic_path = joinpath(dir, ERA5.sic_filename(TEST_DATE))
        NCDatasets.NCDataset(sic_path, "a") do ds
            ds["SEAICE"][1, 1, 1] = 150.0
        end
        @test_throws Exception ERA5.validate_dir(dir, TEST_DATE)
    end
end

@testset "truncated MARS responses are caught" begin
    mktempdir() do dir
        # MARS can answer `1/to/137` with level 1 alone. The file looks fine
        # otherwise, so only the level coordinate gives it away.
        for levels in ([1], collect(1:(NLEVELS - 1)))
            path = write_fake_model_file(joinpath(dir, "truncated.nc"); levels)
            NCDatasets.NCDataset(path) do ds
                @test_throws Exception ERA5.check_model_levels(ds, path)
            end
            rm(path)
        end
        full = write_fake_model_file(joinpath(dir, "full.nc"))
        NCDatasets.NCDataset(ds -> ERA5.check_model_levels(ds, full), full)
    end
end

@testset "failed fetch leaves no partial cache" begin
    mktempdir() do dir
        throwing_retrieve = (dataset, request, path; wait = 1.0) -> error("network down")
        @test_throws Exception ERA5.fetch_initial_conditions(
            TEST_DATE;
            dir,
            retrieve_fn = throwing_retrieve,
            attempts = 1,
        )
        @test !ERA5.files_complete(dir, TEST_DATE)
        for name in ERA5.output_filenames(TEST_DATE)
            @test !isfile(joinpath(dir, name))
        end
        # The lock is released on failure
        @test !isfile(joinpath(dir, ERA5.lock_filename(TEST_DATE)))
    end
end

@testset "concurrent fetches share one download" begin
    mktempdir() do dir
        recorded = []
        fake_retrieve = make_fake_retrieve(recorded)
        slow_retrieve = function (dataset, request, path; wait = 1.0)
            sleep(0.1)
            return fake_retrieve(dataset, request, path; wait)
        end
        tasks = [
            @async(
                ERA5.fetch_initial_conditions(
                    TEST_DATE;
                    dir,
                    retrieve_fn = slow_retrieve,
                )
            ) for _ in 1:3
        ]
        dirs = fetch.(tasks)
        @test all(==(dir), dirs)
        # Only one task downloads. The others wait on the per-date lock and
        # reuse the finished files.
        @test length(recorded) == 2
        @test ERA5.files_complete(dir, TEST_DATE)
        @test !isfile(joinpath(dir, ERA5.lock_filename(TEST_DATE)))
    end
end

@testset "credentials detection" begin
    withenv("CDSAPI_URL" => "https://example.invalid", "CDSAPI_KEY" => "x") do
        @test ERA5.credentials_available()
    end
end

@testset "processors run standalone" begin
    # This is how WeatherQuest uses the package: call one processor on one
    # already-downloaded file, with no network and no cache involved.
    mktempdir() do dir
        source = joinpath(dir, "era5_single_levels.nc")
        write_fake_surface_file(source)
        model = joinpath(dir, "era5_model_levels.nc")
        write_fake_model_file(model)

        singles = (
            (ERA5.process_sst, "sst.nc", "SST"),
            (ERA5.process_sic, "sic.nc", "SEAICE"),
            (ERA5.process_land, "land.nc", "swvl"),
            (ERA5.process_bucket, "bucket.nc", "W"),
            (ERA5.process_albedo, "albedo.nc", "sw_alb_clr"),
        )
        for (process, name, varname) in singles
            out = joinpath(dir, name)
            # Every processor takes (source, output) and returns the output
            @test process(source, out) == out
            NCDatasets.NCDataset(ds -> (@test haskey(ds, varname)), out)
        end

        raw = joinpath(dir, "raw.nc")
        @test ERA5.build_raw(model, source, raw) == raw
        @test isfile(raw)
    end
end

@testset "output attributes match WeatherQuest" begin
    mktempdir() do dir
        source = joinpath(dir, "era5_single_levels.nc")
        write_fake_surface_file(source)

        sic = ERA5.process_sic(source, joinpath(dir, "sic.nc"))
        NCDatasets.NCDataset(sic) do ds
            # The CF standard name, as WeatherQuest `preprocess_sic` writes it
            @test ds["SEAICE"].attrib["standard_name"] == "sea_ice_area_fraction"
            @test ds["ISTL1"].attrib["standard_name"] == "sea_ice_temperature"
            # ERA5 stores latitude decreasing and this file keeps that order
            @test !issorted(Array(ds["lat"]))
            @test ds["lat"].attrib["stored_direction"] == "decreasing"
        end

        # The integrated-land file is the one that sorts latitude
        land = ERA5.process_land(source, joinpath(dir, "land.nc"))
        NCDatasets.NCDataset(land) do ds
            @test issorted(Array(ds["lat"]))
            @test ds["lat"].attrib["stored_direction"] == "increasing"
        end
    end
end

@testset "ERA5T files select the later experiment version" begin
    # CDS returns an `expver` dimension for a date inside the ERA5T window, and
    # the final-ERA5 slice has no data there. Taking the first slice would give
    # an all-missing field, so every processor must take the last one.
    mktempdir() do dir
        surface = joinpath(dir, "surface_expver.nc")
        model = joinpath(dir, "model_expver.nc")
        write_fake_surface_file(surface; expver = true)
        write_fake_model_file(model; expver = true)
        processed = (process, name) -> process(surface, joinpath(dir, name))

        NCDatasets.NCDataset(processed(ERA5.process_sst, "sst.nc")) do ds
            @test all(Array(ds["SST"]) .≈ 290.0 - 273.15)
        end
        NCDatasets.NCDataset(processed(ERA5.process_sic, "sic.nc")) do ds
            @test maximum(Array(ds["SEAICE"])) ≈ 50.0
            @test all(Array(ds["ISTL1"]) .≈ 271.0)
        end
        NCDatasets.NCDataset(processed(ERA5.process_land, "land.nc")) do ds
            @test all(Array(ds["skt"]) .≈ 285.0)
            @test maximum(Array(ds["stl"])) ≈ 283.0
        end
        NCDatasets.NCDataset(processed(ERA5.process_bucket, "bucket.nc")) do ds
            @test minimum(Array(ds["T"])) > 100
            @test maximum(Array(ds["S"])) ≈ 0.1
        end
        NCDatasets.NCDataset(processed(ERA5.process_albedo, "albedo.nc")) do ds
            @test all(Array(ds["sw_alb_clr"]) .≈ 0.2)
        end

        # `build_raw` drops the dimension rather than carrying it forward,
        # because ClimaAtmos indexes the raw file positionally
        raw = ERA5.build_raw(model, surface, joinpath(dir, "raw.nc"))
        NCDatasets.NCDataset(raw) do ds
            @test !haskey(ds.dim, "expver")
            @test !haskey(ds, "expver")
            @test size(Array(ds["t"])) == (NLON, NLAT, NLEVELS, 1)
            @test all(Array(ds["t"]) .≈ 280.0f0)
            @test all(Array(ds["surface_geopotential"]) .== 100.0f0)
            # Decoded data carries no leftover encoding attributes
            for name in ("t", "q", "skt", "sp", "surface_geopotential")
                @test !haskey(ds[name].attrib, "_FillValue")
            end
        end
        NCDatasets.NCDataset(ds -> ERA5.validate_raw(ds, raw), raw)
    end
end

@testset "date keyword is a fallback, not a requirement" begin
    mktempdir() do dir
        # The fixture has valid_time, so the date is taken from the file and
        # passing one changes nothing
        source = joinpath(dir, "with_time.nc")
        write_fake_surface_file(source)
        a, b = joinpath(dir, "a.nc"), joinpath(dir, "b.nc")
        ERA5.process_sst(source, a)
        ERA5.process_sst(source, b; date = TEST_DATE)
        ta = NCDatasets.NCDataset(ds -> Array(ds["time"]), a)
        tb = NCDatasets.NCDataset(ds -> Array(ds["time"]), b)
        @test ta == tb

        # A file with no time coordinate needs the fallback
        timeless = joinpath(dir, "no_time.nc")
        NCDatasets.NCDataset(timeless, "c") do ds
            NCDatasets.defDim(ds, "longitude", NLON)
            NCDatasets.defDim(ds, "latitude", NLAT)
            NCDatasets.defVar(ds, "longitude", TEST_LON, ("longitude",))
            NCDatasets.defVar(ds, "latitude", TEST_LAT, ("latitude",))
            NCDatasets.defVar(ds, "sst", fill(290.0, NLON, NLAT), ("longitude", "latitude"))
        end
        out = joinpath(dir, "c.nc")
        @test_throws Exception ERA5.process_sst(timeless, out)
        @test ERA5.process_sst(timeless, out; date = TEST_DATE) == out
    end
end

"""
Write a raw atmosphere file whose fields all vary with height, and with a
different terrain height in each longitude. A constant field looks the same
upside down, so it cannot show a level that ends up in the wrong place.
"""
function write_raw_with_structure(path; skip = ())
    # Deterministic and different at every level: `level` is 1 at the top
    profiles = (
        t = level -> 210 + 0.6 * level,
        q = level -> 1.0e-4 * level / NLEVELS,
        u = level -> 60 - 0.4 * level,
        v = level -> 0.1 * level,
        w = level -> 0.01 * level,
        clwc = level -> 1.0e-7 * level,
        ciwc = level -> 2.0e-7 * level,
        crwc = level -> 3.0e-7 * level,
        cswc = level -> 4.0e-7 * level,
    )
    NCDatasets.NCDataset(path, "c") do ds
        define_fake_coords!(ds)
        NCDatasets.defDim(ds, "model_level", NLEVELS)
        NCDatasets.defVar(ds, "model_level", TEST_MODEL_LEVELS, ("model_level",))
        dims = ("longitude", "latitude", "model_level", "valid_time")
        for (name, profile) in pairs(profiles)
            String(name) in skip && continue
            # A latitude trend, to check that latitude is flipped with the data
            data = [
                Float32(profile(level) * (1 + 0.001 * j)) for _ in 1:NLON, j in 1:NLAT,
                level in 1:NLEVELS, _ in 1:1
            ]
            NCDatasets.defVar(ds, String(name), data, dims)
        end
        dims = ("longitude", "latitude", "valid_time")
        height = [500.0 * (i - 1) for i in 1:NLON, _ in 1:NLAT, _ in 1:1]
        NCDatasets.defVar(ds, "surface_geopotential", height .* ERA5.GRAVITY, dims)
        NCDatasets.defVar(ds, "sp", 101325 .* exp.(-height ./ 8000), dims)
        NCDatasets.defVar(ds, "skt", fill(285.0, NLON, NLAT, 1), dims)
    end
    return path
end

@testset "stretched altitudes" begin
    z = ERA5.stretched_altitudes()
    @test length(z) == 181
    @test z[1] == 0
    @test z[2] ≈ 20 atol = 0.01
    @test z[end] == 70_200
    # The spacing grows all the way up
    @test issorted(diff(z))
    # Values from the WeatherQuest build that the defaults come from
    @test z[3] ≈ 40.5982 atol = 0.01
    @test z[91] ≈ 8442.683 atol = 0.02
    @test_throws Exception ERA5.stretched_altitudes(; dz_bottom = 1000.0)
    @test_throws Exception ERA5.stretched_altitudes(; n_elements = 1)
end

@testset "model level heights and pressures" begin
    # A dry isothermal column has the known pressure sp * exp(-z / H)
    t = fill(280.0f0, 1, 1, NLEVELS)
    q = zeros(Float32, 1, 1, NLEVELS)
    height = 1500.0
    phi = fill(height * ERA5.GRAVITY, 1, 1)
    heights, log_p = ERA5.model_level_columns(t, q, fill(85_000.0, 1, 1), phi)
    @test all(diff(vec(heights)) .> 0)
    @test all(diff(vec(log_p)) .< 0)
    # The lowest level is about 10 m above the ground
    @test 5 < heights[1] - height < 15
    H = ERA5.R_DRY * 280 / ERA5.GRAVITY
    expected = log(85_000) .- (vec(heights) .- height) ./ H
    # Not the thick top layers, where the mean pressure is not at the mean height
    @test maximum(abs, vec(log_p)[1:100] .- expected[1:100]) < 1.0e-3
    @test_throws Exception ERA5.model_level_columns(t[:, :, 1:60], q, [1.0;;], phi)
end

@testset "atmosphere file keeps every field the right way up" begin
    mktempdir() do dir
        raw = write_raw_with_structure(joinpath(dir, "raw.nc"))
        # Altitudes at the model levels of one column, so its values come back
        # exactly and any level in the wrong place shows
        read(name) = NCDatasets.NCDataset(raw) do ds
            Float64.(Array(ds[name]))
        end
        (i, j) = (3, 2)
        t, q = (read(name)[:, :, end:-1:1, 1] for name in ("t", "q"))
        sp, phi = (read(name)[:, :, 1] for name in ("sp", "surface_geopotential"))
        heights, log_p = ERA5.model_level_columns(t, q, sp, phi)
        z = heights[i, j, :]

        out = ERA5.process_atmos(raw, joinpath(dir, "atmos.nc"); z)
        NCDatasets.NCDataset(out) do ds
            @test issorted(Array(ds["lat"]))
            # Latitude is flipped, along with the data
            jj = NLAT + 1 - j
            @test Array(ds["lat"])[jj] == TEST_LAT[j]
            for name in ("t", "q", "u", "v", "clwc", "ciwc", "crwc", "cswc")
                source = read(name)[i, j, end:-1:1, 1]
                @test all(isapprox.(ds[name][i, jj, :], source; rtol = 1.0e-5))
            end
            p = exp.(log_p[i, j, :])
            @test all(isapprox.(ds["p_3d"][i, jj, :], p; rtol = 1.0e-5))

            # Downward omega is positive and grows toward the ground here
            omega = read("w")[i, j, end:-1:1, 1]
            rho = p ./ (ERA5.R_DRY .* ERA5.virtual_temperature.(t[i, j, :], q[i, j, :]))
            taper = clamp.((p .- 1000) ./ 9000, 0, 1)
            w = -omega ./ (rho .* ERA5.GRAVITY) .* taper
            @test all(isapprox.(ds["w"][i, jj, :], w; rtol = 1.0e-4, atol = 1.0e-6))
            @test all(ds["w"][:, :, end] .== 0)

            # Surface fields repeat at every altitude
            @test all(ds["skt"][:, :, :] .== 285)
            @test ds["p"][i, jj, 1] == ds["p"][i, jj, end] == Float32(sp[i, j])
            @test ds["z_sfc"][i, jj, 1] ≈ 1000
        end
    end
end

@testset "atmosphere below the lowest model level" begin
    mktempdir() do dir
        raw = write_raw_with_structure(joinpath(dir, "raw.nc"))
        # The terrain is at 0, 500, ..., 3500 m, so these are the surface heights
        surfaces = 0.0:500.0:3500.0
        out = ERA5.process_atmos(raw, joinpath(dir, "atmos.nc"); z = surfaces)
        NCDatasets.NCDataset(out) do ds
            t, p, sp = (Array(ds[name]) for name in ("t", "p_3d", "p"))
            u = Array(ds["u"])
            for i in 1:NLON
                # The pressure at the ground is the surface pressure
                @test p[i, 1, i] ≈ sp[i, 1, 1] atol = 1
                i == 1 && continue
                # Below ground: the lapse rate, hydrostatic pressure, flat wind
                @test t[i, 1, 1] - t[i, 1, i] ≈ 0.0065 * surfaces[i] rtol = 1.0e-3
                @test p[i, 1, 1] > p[i, 1, i]
                @test u[i, 1, 1] == u[i, 1, i]
            end
        end
    end
end

@testset "atmosphere file options and failures" begin
    mktempdir() do dir
        raw = write_raw_with_structure(joinpath(dir, "raw.nc"))
        z = [0.0, 1000.0, 5000.0]
        still = joinpath(dir, "still.nc")
        ERA5.process_atmos(raw, still; z, vertical_velocity = false)
        NCDatasets.NCDataset(still) do ds
            @test all(iszero, Array(ds["w"]))
            @test ds.attrib["vertical_velocity"] == "zero"
        end

        # An old raw file without w and condensate still works
        old = joinpath(dir, "old_raw.nc")
        write_raw_with_structure(old; skip = ("w", "crwc", "cswc"))
        NCDatasets.NCDataset(ERA5.process_atmos(old, joinpath(dir, "old.nc"); z)) do ds
            @test all(iszero, Array(ds["w"]))
            @test !haskey(ds, "crwc")
            @test haskey(ds, "clwc")
        end

        # A failure leaves neither a partial file nor a temporary directory
        broken = write_raw_with_structure(joinpath(dir, "broken.nc"))
        NCDatasets.NCDataset(ds -> (ds["v"][1, 1, 5, 1] = NaN), broken, "a")
        before = readdir(dir)
        @test_throws Exception ERA5.process_atmos(broken, joinpath(dir, "bad.nc"))
        @test_throws Exception ERA5.process_atmos(raw, joinpath(dir, "bad.nc"); z = [1, 0])
        @test readdir(dir) == before
    end
end

@testset "fetch_atmos builds from what is there" begin
    mktempdir() do dir
        recorded = []
        retrieve_fn = make_fake_retrieve(recorded)
        path = joinpath(dir, ERA5.atmos_filename(TEST_DATE))

        # From a raw file alone, without a download
        write_raw_with_structure(joinpath(dir, ERA5.raw_filename(TEST_DATE)))
        @test ERA5.fetch_atmos(TEST_DATE; dir, retrieve_fn) == path
        @test isfile(path)
        @test isempty(recorded)
        @test length(readdir(dir)) == 2

        # A file that is already there is left alone, whoever made it
        write(path, "made elsewhere")
        @test ERA5.fetch_atmos(TEST_DATE; dir, retrieve_fn) == path
        @test read(path, String) == "made elsewhere"

        # Unless it belongs to a cache from an older version of this package
        write(joinpath(dir, ERA5.version_filename(TEST_DATE)), "1")
        ERA5.fetch_atmos(TEST_DATE; dir, retrieve_fn)
        @test length(recorded) == 2
        @test ERA5.files_complete(dir, TEST_DATE)
        ERA5.validate_dir(dir, TEST_DATE)
    end

    # Nothing there at all, so everything is fetched
    mktempdir() do dir
        recorded = []
        ERA5.fetch_atmos(TEST_DATE; dir, retrieve_fn = make_fake_retrieve(recorded))
        @test length(recorded) == 2
        @test ERA5.files_complete(dir, TEST_DATE)
    end
end
