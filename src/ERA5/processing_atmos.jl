"""
    build_raw(model_path, surface_path, output_path)

Build the raw atmosphere file. It holds the model-level variables, the
single-level `skt` and `sp`, and the single-level geopotential renamed to
`surface_geopotential`. Port of `combine_era5_datasets` in WeatherQuest
`get_initial_conditions.py`, including the geopotential rename.

An `expver` dimension, which CDS adds for a date inside the ERA5T window, is
collapsed onto its last index and dropped, as WeatherQuest
`_resolve_expver_conflict` does.

The levels keep the order CDS delivers them, level 1 at the model top and level
137 at the surface. [`process_atmos`](@ref) turns this file into the one that
ClimaAtmos reads.
"""
function build_raw(model_path, surface_path, output_path)
    NCDatasets.NCDataset(output_path, "c") do ncout
        NCDatasets.NCDataset(model_path) do ncm
            for name in ("longitude", "latitude", "model_level", "valid_time")
                haskey(ncm.dim, name) || error(
                    "Expected dimension $name in the CDS model-level file, " *
                    "found $(collect(keys(ncm.dim))). The CDS output format " *
                    "may have changed.",
                )
            end
            for (name, len) in ncm.dim
                name in EXPVER_DIM_NAMES && continue
                NCDatasets.defDim(ncout, name, len)
            end
            for (name, var) in ncm
                name in EXPVER_DIM_NAMES && continue
                data, dims = drop_expver(Array(var), NCDatasets.dimnames(var))
                attrib = clean_attributes(var)
                if eltype(data) <: Union{Missing, AbstractFloat}
                    # A plain Float32 array, so NCDatasets adds no _FillValue
                    data = Float32.(coalesce.(data, NaN))
                end
                NCDatasets.defVar(
                    ncout,
                    name,
                    data,
                    dims;
                    attrib = attrib,
                    COMPRESSION...,
                )
            end
        end
        NCDatasets.NCDataset(surface_path) do ncs
            for (src_name, dst_name) in
                (("skt", "skt"), ("sp", "sp"), ("z", "surface_geopotential"))
                haskey(ncs, src_name) ||
                    error("Variable $src_name not found in the CDS surface file")
                var = ncs[src_name]
                data, dims = drop_expver(Array(var), NCDatasets.dimnames(var))
                all(d -> haskey(ncout.dim, d), dims) || error(
                    "The CDS surface file grid does not match the " *
                    "model-level file grid (dims $(dims))",
                )
                data = Float32.(coalesce.(data, NaN))
                attrib = clean_attributes(var)
                attrib["varname"] = dst_name
                NCDatasets.defVar(
                    ncout,
                    dst_name,
                    data,
                    dims;
                    attrib = attrib,
                    COMPRESSION...,
                )
            end
        end
    end
    return output_path
end

"""
Condensate variables of the atmosphere file [kg/kg].
"""
const CONDENSATE_NAMES = ("clwc", "ciwc", "crwc", "cswc")

"""
Pressures [Pa] between which the vertical velocity tapers to 0. The hydrostatic
ERA5 pressure velocity stops being useful near the model top.
"""
const W_TAPER_PRESSURES = (1_000, 10_000)

"""
    read_columns(ds, name, lon_order, lat_order)

Read the model-level field `name` as `(lon, lat, level)` with the surface first.

ERA5 puts level 1 at the model top. Every field goes through here so that they
all get the same orientation. In WeatherQuest `to_z_levels_3d_model` each caller
flips the levels itself, and `w` was missed, which put it upside down.
"""
function read_columns(ds, name, lon_order, lat_order)
    haskey(ds, name) || error("Variable $name not found in $(NCDatasets.path(ds))")
    data, dims = drop_expver(Array(ds[name]), NCDatasets.dimnames(ds[name]))
    kept = map(
        names -> IC.find_dim(dims, names, first(names)),
        (IC.LON_DIM_NAMES, IC.LAT_DIM_NAMES, ("model_level",)),
    )
    for (d, dim) in enumerate(dims)
        d in kept || size(data, d) == 1 ||
            error("$name holds $(size(data, d)) entries along $dim, expected 1")
    end
    others = Tuple(setdiff(1:ndims(data), kept))
    columns = dropdims(
        permutedims(data, (kept..., others...));
        dims = Tuple(4:(3 + length(others))),
    )
    ordered = columns[lon_order, lat_order, end:-1:1]
    return Float32.(coalesce.(ordered, NaN32))
end

"""
    interpolate_level!(slice, bracket, z, heights, field)

Interpolate the `(lon, lat, level)` `field` linearly in height to the altitude
`z` and store it in the `(lon, lat)` `slice`. Outside the column the value of
the nearest level is used.

`bracket` holds the level below `z` in each column. It only moves up, so start it
at 1 and call this with increasing `z`.
"""
function interpolate_level!(slice, bracket, z, heights, field)
    top = size(field, 3) - 1
    Threads.@threads for j in axes(slice, 2)
        for i in axes(slice, 1)
            k = bracket[i, j]
            while k < top && heights[i, j, k + 1] < z
                k += 1
            end
            bracket[i, j] = k
            z_low, z_high = heights[i, j, k], heights[i, j, k + 1]
            weight = clamp((z - z_low) / (z_high - z_low), 0.0f0, 1.0f0)
            slice[i, j] = (1 - weight) * field[i, j, k] + weight * field[i, j, k + 1]
        end
    end
    return slice
end

"""
    process_atmos(source_path, output_path; z = stretched_altitudes(), vertical_velocity = true)

Write the atmosphere state that ClimaAtmos starts from. `source_path` is a raw
file from [`build_raw`](@ref), or from WeatherQuest. Port of
`to_z_levels_3d_model` in WeatherQuest `interpolate.jl`, with the options
`--atmos-native-hz --atmos-z-stretch`.

The output is on the ERA5 longitudes and latitudes, latitude increasing, and on
the altitudes `z` [m]. ClimaAtmos interpolates it to its own grid. It holds these
variables on `(lon, lat, z)`:

  - `u`, `v`, `t`, `q`, and the condensates `clwc`, `ciwc`, `crwc`, and `cswc`,
    interpolated linearly in height. A condensate missing from the source is left
    out, with a warning.
  - `p_3d`, the pressure, interpolated in `log(p)`
  - `w`, the vertical velocity in m/s, from the ERA5 pressure velocity as
    `-omega / (rho * g)`, tapered to 0 between 100 and 10 hPa. It is 0 with
    `vertical_velocity = false`, or if the source has none, with a warning.
  - `p`, `skt`, and `z_sfc`, the surface pressure, skin temperature, and surface
    altitude. ClimaAtmos reads only 3D fields, so these repeat at every altitude.

Below the lowest model level, which matters where the model terrain is lower than
the ERA5 terrain, temperature continues at 6.5 K/km and pressure hydrostatically.
Every other variable keeps its lowest value.

The file appears at `output_path` only once it is complete.
"""
function process_atmos(
    source_path,
    output_path;
    z = stretched_altitudes(),
    vertical_velocity = true,
)
    z = Float32.(z)
    issorted(z; lt = <=) || error("The altitudes z have to increase")
    mktempdir(dirname(abspath(output_path))) do tmpdir
        partial_path = joinpath(tmpdir, basename(output_path))
        NCDatasets.NCDataset(source_path) do ncin
            NCDatasets.NCDataset(partial_path, "c") do ncout
                write_atmos!(ncout, ncin, z, vertical_velocity)
            end
        end
        mv(partial_path, output_path; force = true)
    end
    return output_path
end

function write_atmos!(ncout, ncin, z, vertical_velocity)
    haskey(ncin, "model_level") || error(
        "$(NCDatasets.path(ncin)) is not on ERA5 model levels. Pressure-level " *
        "downloads are not supported.",
    )
    check_model_levels(ncin, NCDatasets.path(ncin))
    lon, lat = read_lonlat(ncin)
    lon_order, lat_order = sortperm(lon), sortperm(lat)
    columns(name) = read_columns(ncin, name, lon_order, lat_order)
    surface(name) =
        Float32.(coalesce.(read_surface_field(ncin, name), NaN)[lon_order, lat_order])

    define_lonlat_time!(ncout, lon[lon_order], lat[lat_order], nothing)
    NCDatasets.defDim(ncout, "z", length(z))
    z_attrib = Dict("standard_name" => "altitude", "units" => "m", "axis" => "Z")
    NCDatasets.defVar(ncout, "z", z, ("z",); attrib = z_attrib)

    slice = Matrix{Float32}(undef, length(lon), length(lat))
    bracket = ones(Int, size(slice))
    # Write one variable an altitude at a time, so that no output field has to
    # fit in memory. `fill_slice!(n)` puts altitude `n` into `slice`.
    function write_field!(fill_slice!, name, units, long_name)
        var = NCDatasets.defVar(
            ncout,
            name,
            Float32,
            ("lon", "lat", "z");
            attrib = Dict("units" => units, "long_name" => long_name),
            chunksizes = (size(slice)..., 1),
            COMPRESSION...,
        )
        fill!(bracket, 1)
        for n in eachindex(z)
            fill_slice!(n)
            all(isfinite, slice) || error("$name is not finite at z = $(z[n]) m")
            var[:, :, n] = slice
        end
        return nothing
    end

    t, q = columns("t"), columns("q")
    sp, phi_sfc = surface("sp"), surface("surface_geopotential")
    heights, log_p = model_level_columns(t, q, sp, phi_sfc)
    to_altitude!(n, field) = interpolate_level!(slice, bracket, z[n], heights, field)

    # Distance below the lowest model level
    z_lowest = heights[:, :, 1]
    depth(n) = max.(z_lowest .- z[n], 0.0f0)
    lapse = Float32(LAPSE_RATE)
    write_field!("t", "K", "Temperature") do n
        to_altitude!(n, t)
        slice .+= lapse .* depth(n)
    end
    tv_lowest = virtual_temperature.(t[:, :, 1], q[:, :, 1])
    previous = fill(Inf32, size(slice))
    write_field!("p_3d", "Pa", "Pressure") do n
        to_altitude!(n, log_p)
        d = depth(n)
        slice .= exp.(slice .+ GRAVITY .* d ./ (R_DRY .* (tv_lowest .+ lapse .* d ./ 2)))
        # Flat extrapolation above the top model level repeats a value
        all(slice .<= previous) || error("Pressure increases with height at z = $(z[n]) m")
        previous .= slice
    end

    if vertical_velocity && haskey(ncin, "w")
        w = columns("w")
        p_low, p_high = W_TAPER_PRESSURES
        Threads.@threads for i in eachindex(w)
            p = exp(log_p[i])
            rho = p / (R_DRY * virtual_temperature(t[i], q[i]))
            w[i] = -w[i] / (rho * GRAVITY) * clamp((p - p_low) / (p_high - p_low), 0, 1)
        end
        write_field!(n -> to_altitude!(n, w), "w", "m s-1", "Vertical velocity")
    else
        vertical_velocity &&
            @warn "No vertical velocity in $(NCDatasets.path(ncin)), writing w = 0"
        write_field!(_ -> fill!(slice, 0), "w", "m s-1", "Vertical velocity")
    end

    write_field!(n -> to_altitude!(n, q), "q", "kg kg-1", "Specific humidity")
    for (name, units, long_name) in (
        ("u", "m s-1", "Eastward wind"),
        ("v", "m s-1", "Northward wind"),
        ("clwc", "kg kg-1", "Specific cloud liquid water content"),
        ("ciwc", "kg kg-1", "Specific cloud ice water content"),
        ("crwc", "kg kg-1", "Specific rain water content"),
        ("cswc", "kg kg-1", "Specific snow water content"),
    )
        if name in CONDENSATE_NAMES && !haskey(ncin, name)
            @warn "No $name in $(NCDatasets.path(ncin)), leaving it out"
            continue
        end
        field = columns(name)
        write_field!(n -> to_altitude!(n, field), name, units, long_name)
    end

    for (name, field, units, long_name) in (
        ("p", sp, "Pa", "Surface pressure"),
        ("skt", surface("skt"), "K", "Skin temperature"),
        ("z_sfc", phi_sfc ./ Float32(GRAVITY), "m", "Surface altitude"),
    )
        write_field!(_ -> copyto!(slice, field), name, units, long_name)
    end

    # How the file was made, so that it can be told apart from other builds
    ncout.attrib["title"] = "ERA5 initial conditions for ClimaAtmos"
    ncout.attrib["source"] = "ERA5 model levels, $(basename(NCDatasets.path(ncin)))"
    ncout.attrib["created_by"] = "ClimaInitialConditions $(pkgversion(IC))"
    ncout.attrib["vertical_velocity"] =
        vertical_velocity && haskey(ncin, "w") ? "from ERA5 omega" : "zero"
    return nothing
end
