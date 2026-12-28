"""
    check_model_levels(ds, filename)

Check that the raw atmosphere file holds the whole 1 to 137 model-level column,
in that order.

MARS can answer a `1/to/137` request with level 1 alone, which WeatherQuest
`download_model_level_data` warns about. The result is a plausible file that
would initialize the model from a single level near the model top.
"""
function check_model_levels(ds, filename)
    levels = Array(ds["model_level"])
    levels == collect(1:N_MODEL_LEVELS) || error(
        "model_level in $filename holds $(length(levels)) levels running " *
        "$(isempty(levels) ? "nothing" : "$(first(levels)) to $(last(levels))"), " *
        "rather than the full 1 to $(N_MODEL_LEVELS). MARS can truncate a " *
        "`1/to/$(N_MODEL_LEVELS)` request to its first level.",
    )
    return nothing
end

function validate_raw(ds, filename)
    for dim in ("longitude", "latitude", "model_level", "valid_time")
        haskey(ds.dim, dim) || error("Missing dimension $dim in $filename")
    end
    names = [last.(MODEL_LEVEL_PARAMS); "skt"; "sp"; "surface_geopotential"]
    check_no_nan(ds, names, filename)
    check_model_levels(ds, filename)
    return nothing
end

"""
    validate_atmos(ds, filename)

Check the variables, the altitudes, and the lowest and highest slice of the
atmosphere file. `process_atmos` checks every slice as it writes it, and the file
is several GB, so this does not read all of it back.
"""
function validate_atmos(ds, filename)
    names = ["t", "q", "u", "v", "w", "p_3d", CONDENSATE_NAMES..., "p", "skt", "z_sfc"]
    check_present(ds, names, filename)
    issorted(Array(ds["z"]); lt = <=) || error("z in $filename does not increase")
    for name in names, n in (1, ds.dim["z"])
        all(x -> !ismissing(x) && isfinite(x), ds[name][:, :, n]) ||
            error("Variable $name in $filename contains missing or NaN values")
    end
    return nothing
end

function validate_sst(ds, filename)
    check_no_nan(ds, ["SST"], filename)
    sst = Array(ds["SST"])
    (minimum(sst) > -60 && maximum(sst) < 60) ||
        error("SST in $filename is outside the plausible range in Celsius")
    return nothing
end

function validate_sic(ds, filename)
    check_no_nan(ds, ["SEAICE", "ISTL1"], filename)
    sic = Array(ds["SEAICE"])
    (minimum(sic) >= 0 && maximum(sic) <= 100) ||
        error("SEAICE in $filename is outside [0, 100] percent")
    return nothing
end

function validate_land(ds, filename)
    check_no_nan(ds, ["skt", "tsn", "swe", "swvl", "stl"], filename)
    stl = Array(ds["stl"])
    # A single-levels download defines `stl` everywhere, so every point should
    # be a real temperature. 0 is allowed because a source that masks the
    # field, such as ERA5-Land, leaves 0 behind after `zero_fill`.
    all(x -> x == 0 || x > 100, stl) || error(
        "stl in $filename has values that are neither 0 (masked in the " *
        "source) nor a plausible temperature in Kelvin",
    )
    return nothing
end

function validate_bucket(ds, filename)
    check_present(ds, ["tsn", "skt"], filename)
    check_no_nan(ds, ["W", "Ws", "S", "T"], filename)
    T = Array(ds["T"])
    minimum(T) > 100 || error("Bucket T in $filename has implausibly cold values")
    return nothing
end

function validate_albedo(ds, filename)
    check_no_nan(ds, ["sw_alb_clr"], filename)
    albedo = Array(ds["sw_alb_clr"])
    (minimum(albedo) >= 0 && maximum(albedo) <= 1) ||
        error("sw_alb_clr in $filename is outside [0, 1]")
    return nothing
end

"""
    validate_dir(dir, date)

Check that `dir` holds a complete and correct set of ERA5 initial condition
files for `date`. Errors on the first problem found.
"""
function validate_dir(dir, date)
    checks = (
        (raw_filename(date), validate_raw),
        (atmos_filename(date), validate_atmos),
        (sst_filename(date), validate_sst),
        (sic_filename(date), validate_sic),
        (land_filename(date), validate_land),
        (bucket_filename(date), validate_bucket),
        (albedo_filename(date), validate_albedo),
    )
    for (filename, validate) in checks
        path = joinpath(dir, filename)
        isfile(path) || error("Missing ERA5 initial condition file $path")
        NCDatasets.NCDataset(ds -> validate(ds, filename), path)
    end
    return nothing
end
