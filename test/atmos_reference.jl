# Compare `process_atmos` against an atmosphere file that WeatherQuest built from
# the same raw file.
#
# This guards the choices that the port has to keep: the altitudes, the gravity,
# the interpolation, and the extension below ground. It needs both files, so it
# runs on the cluster rather than in GitHub Actions.
#
#     IC_RAW_DIR=... IC_REFERENCE_DIR=... julia -t 8 --project=. test/atmos_reference.jl
#
# IC_RAW_DIR holds the raw model-level file and IC_REFERENCE_DIR the atmosphere
# file built from it. IC_TEST_DATE selects another date.

import Test: @test, @testset
import Dates
import NCDatasets
import ClimaInitialConditions.ERA5

const RAW_DIR = ENV["IC_RAW_DIR"]
const REFERENCE_DIR = ENV["IC_REFERENCE_DIR"]
const DATE = Dates.DateTime(get(ENV, "IC_TEST_DATE", "2020-01-01"))

# Every 48th latitude is enough to cover ocean, mountains, and both poles, and
# takes seconds rather than minutes
const STRIDE = 48

"""
Largest difference allowed at any point above ground. WeatherQuest computes
heights in Float32, which moves the lowest levels by up to a few decimetres. The
differences come from that, so they are largest in sharp surface inversions.
"""
const TOLERANCES = Dict(
    "t" => 0.3,
    "u" => 0.1,
    "v" => 0.1,
    "q" => 5.0e-5,
    "clwc" => 1.0e-5,
    "ciwc" => 1.0e-5,
    "crwc" => 1.0e-5,
    "cswc" => 1.0e-5,
    "p_3d" => 10.0,
)

"""
Copy every `STRIDE`th latitude of the variables that `process_atmos` reads.
"""
function thin_raw_file(source_path, path)
    NCDatasets.NCDataset(source_path) do source
        NCDatasets.NCDataset(path, "c") do ds
            rows = 1:STRIDE:length(source["latitude"])
            for (name, len) in source.dim
                NCDatasets.defDim(ds, name, name == "latitude" ? length(rows) : len)
            end
            names = [last.(ERA5.MODEL_LEVEL_PARAMS); "sp"; "skt"; "surface_geopotential"]
            for name in ["longitude"; "latitude"; "model_level"; names]
                dims = NCDatasets.dimnames(source[name])
                slices = map(dim -> dim == "latitude" ? rows : Colon(), dims)
                NCDatasets.defVar(ds, name, Array(source[name][slices...]), dims)
            end
        end
    end
    return path
end

@testset "process_atmos against the WeatherQuest build" begin
    mktempdir() do dir
        raw = thin_raw_file(
            joinpath(RAW_DIR, ERA5.raw_filename(DATE)),
            joinpath(dir, "raw.nc"),
        )
        out = ERA5.process_atmos(raw, joinpath(dir, "atmos.nc"))
        NCDatasets.NCDataset(out) do mine
            NCDatasets.NCDataset(joinpath(REFERENCE_DIR, ERA5.atmos_filename(DATE))) do ref
                rows = 1:STRIDE:length(ref["lat"])
                @test Array(mine["lon"]) == Array(ref["lon"])
                @test Array(mine["lat"]) == Array(ref["lat"])[rows]
                z = Array(ref["z"])
                @test maximum(abs, Array(mine["z"]) .- z) < 0.01

                for name in ("p", "skt", "z_sfc")
                    @test mine[name][:, :, 1] == ref[name][:, rows, 1]
                end
                z_sfc = ref["z_sfc"][:, rows, 1]
                # The lowest model level is about 10 m above the ground
                above = [
                    z[k] > z_sfc[i, j] + 15 for i in axes(z_sfc, 1),
                    j in axes(z_sfc, 2), k in eachindex(z)
                ]
                for (name, tolerance) in TOLERANCES
                    difference = abs.(Array(mine[name]) .- ref[name][:, rows, :])
                    @test maximum(difference[above]) < tolerance
                    # Below ground the reference pressure uses dry air
                    name == "p_3d" || @test maximum(difference) < tolerance
                end

                # The reference has `w` upside down, so it is not compared. Check
                # that the strong motion is in the troposphere instead.
                rms(field) = sqrt(sum(abs2, field) / length(field))
                w = Array(mine["w"])
                @test rms(w[:, :, argmin(abs.(z .- 5_000))]) > 0.01
                @test rms(w[:, :, argmin(abs.(z .- 22_000))]) < 0.02
            end
        end
    end
end
