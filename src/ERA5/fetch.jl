"""
    cache_dir()

The directory that holds the cached ERA5 initial conditions, an `era5`
subdirectory of the `ClimaInitialConditions` cache root.
"""
cache_dir() = IC.cache_dir("era5")

"""
    files_complete(dir, date)

Whether the cache at `dir` holds all the output files for `date`, built by the
current request. Files only move into the cache after validation, so their
presence means the set is complete.

A cache written before `REQUEST_VERSION` was last bumped counts as
incomplete, so adding a variable does not leave shared caches serving files
that lack it.
"""
function files_complete(dir, date)
    all(name -> isfile(joinpath(dir, name)), output_filenames(date)) || return false
    return cached_request_version(dir, date) == REQUEST_VERSION
end

"""
    cached_request_version(dir, date)

The request version the cached files for `date` were built by, or `nothing`
when the cache predates the stamp or has none.
"""
function cached_request_version(dir, date)
    path = joinpath(dir, version_filename(date))
    isfile(path) || return nothing
    return tryparse(Int, strip(read(path, String)))
end

function remove_cached_files(dir, date)
    for name in [output_filenames(date); version_filename(date)]
        path = joinpath(dir, name)
        isfile(path) && rm(path)
    end
    return nothing
end

"""
    fetch_initial_conditions(start_date; dir, force, retrieve_fn, wait)

A directory that holds the complete set of ERA5 initial condition files for
`start_date`. Downloads and processes the files from the CDS API if the cache
does not have them.

# Arguments

  - `start_date`: the simulation start time, a `Date` or a `DateTime`. ERA5 is
    archived hourly, so it has to land on the hour. The file names stamp it as
    `YYYYMMDD_HHMM`, so `DateTime(2010, 1, 1)` gives `..._20100101_0000.nc` and
    `DateTime(2010, 1, 1, 6)` gives `..._20100101_0600.nc`.
  - `dir`: the cache directory, [`cache_dir`](@ref) by default.
  - `force`: delete the cached files for this date and fetch them again.
  - `retrieve_fn`: the retrieval function, `CDSAPI.retrieve` by default. Tests
    replace it with a fake.
  - `wait`: the seconds between CDS job status checks.
  - `attempts`: how many times to try each transfer. CDS drops a large
    transfer part way through often enough that one attempt is not enough.

The download goes to a temporary directory inside `dir`, and the files only
move into place after validation. An interrupted fetch leaves no partial
cache. A per-date lock file makes concurrent fetches take turns: processes
that share a cache directory download once, and the others wait, then reuse
the result.

This function knows nothing about MPI. Under MPI, call it on the root process
only, then barrier and check [`files_complete`](@ref) on the others.
"""
function fetch_initial_conditions(
    start_date;
    dir = cache_dir(),
    force = false,
    retrieve_fn = CDSAPI.retrieve,
    wait = 30.0,
    attempts = DOWNLOAD_ATTEMPTS,
)
    date = Dates.DateTime(start_date)
    date == Dates.floor(date, Dates.Hour) || error(
        "ERA5 is archived hourly, so start_date has to land on the hour, got " *
        "$(start_date)",
    )
    mkpath(dir)
    if !force && files_complete(dir, date)
        @info "Using cached ERA5 initial conditions" dir date
        return dir
    end
    # One writer per cache and date: concurrent fetches wait here, then find
    # the finished files and skip the download. The holder refreshes the lock
    # file while alive, and a lock left by a killed process goes stale after
    # `LOCK_STALE_AGE` seconds.
    Pidfile.mkpidlock(joinpath(dir, lock_filename(date)); stale_age = LOCK_STALE_AGE) do
        download_and_cache(date, dir; force, retrieve_fn, wait, attempts)
    end
    return dir
end

"""
    cleanup_tmpdirs(dir, date)

Remove the download directories under `dir` that no fetch is using, left behind
by killed fetches.

The ones for `date` go unconditionally, because the caller holds that date's
lock and so is the only process that could have a live one. The ones for
another date go only if that date's lock is free, which means no fetch is
running for it.

Age is not a safe test in its place. A directory waiting on a CDS queue keeps
the modification time it was created with, since nothing writes into it until
the download lands, so a queue longer than the cutoff would make a live
directory look abandoned.
"""
function cleanup_tmpdirs(dir, date)
    own = tmpdir_prefix(date)
    for name in readdir(dir)
        path = joinpath(dir, name)
        (startswith(name, TMPDIR_PREFIX) && isdir(path)) || continue
        if startswith(name, own)
            rm(path; recursive = true)
            continue
        end
        other = tmpdir_date(name)
        isnothing(other) && continue
        # Returns false without waiting when a fetch for `other` holds the lock
        Pidfile.trymkpidlock(
            joinpath(dir, lock_filename(other));
            stale_age = LOCK_STALE_AGE,
        ) do
            rm(path; recursive = true)
        end
    end
    return nothing
end

"""
    download_and_cache(date, dir; force, retrieve_fn, wait)

Download, process, validate, and move the files for `date` into the cache at
`dir`. Call this only while holding the per-date lock.
"""
function download_and_cache(
    date,
    dir;
    force,
    retrieve_fn,
    wait,
    attempts = DOWNLOAD_ATTEMPTS,
)
    force && remove_cached_files(dir, date)
    if files_complete(dir, date)
        @info "Using cached ERA5 initial conditions" dir date
        return nothing
    end
    # A fake retrieve_fn needs no credentials
    retrieve_fn === CDSAPI.retrieve && assert_credentials()
    cleanup_tmpdirs(dir, date)
    mktempdir(dir; prefix = tmpdir_prefix(date)) do tmpdir
        files = download_source_files(date, tmpdir; retrieve_fn, wait, attempts)
        @info "Preprocessing ERA5 initial conditions" date
        raw_path = joinpath(tmpdir, raw_filename(date))
        build_raw(files.model, files.surface, raw_path)
        process_atmos(raw_path, joinpath(tmpdir, atmos_filename(date)))
        process_sst(files.surface, joinpath(tmpdir, sst_filename(date)); date)
        process_sic(files.surface, joinpath(tmpdir, sic_filename(date)); date)
        process_land(files.surface, joinpath(tmpdir, land_filename(date)))
        process_bucket(files.surface, joinpath(tmpdir, bucket_filename(date)))
        process_albedo(files.surface, joinpath(tmpdir, albedo_filename(date)); date)
        validate_dir(tmpdir, date)
        for name in output_filenames(date)
            mv(joinpath(tmpdir, name), joinpath(dir, name); force = true)
        end
        # Last, so an interrupted move leaves the cache looking incomplete
        write(joinpath(dir, version_filename(date)), string(REQUEST_VERSION))
    end
    @info "ERA5 initial conditions ready" dir date
    return nothing
end

"""
    fetch_atmos(start_date; dir = cache_dir(), kwargs...)

The path of the atmosphere file for `start_date` in `dir`, made if it is not
there. Built from the raw file in `dir` if that exists, without the network.
Otherwise everything is fetched with [`fetch_initial_conditions`](@ref), which
takes the `kwargs`.

A file that is already in `dir` is returned as it is, so `dir` can hold files
that were built some other way. The exception is a cache that this package built
with an earlier request version, which is fetched again.

Under MPI, call this on the root process only.
"""
function fetch_atmos(start_date; dir = cache_dir(), kwargs...)
    date = Dates.DateTime(start_date)
    path = joinpath(dir, atmos_filename(date))
    raw_path = joinpath(dir, raw_filename(date))
    outdated() = !(cached_request_version(dir, date) in (nothing, REQUEST_VERSION))
    if !outdated()
        isfile(path) && return path
        if isfile(raw_path)
            lock = joinpath(dir, lock_filename(date))
            Pidfile.mkpidlock(lock; stale_age = LOCK_STALE_AGE) do
                # Another process may have built it while this one waited
                isfile(path) && return nothing
                cleanup_tmpdirs(dir, date)
                mktempdir(dir; prefix = tmpdir_prefix(date)) do tmpdir
                    process_atmos(raw_path, joinpath(tmpdir, basename(path)))
                    mv(joinpath(tmpdir, basename(path)), path)
                end
            end
            return path
        end
    end
    fetch_initial_conditions(date; dir, kwargs...)
    return path
end
