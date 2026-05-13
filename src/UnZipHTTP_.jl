module UnZipHTTP

using HTTP
using CodecZlib

export RemoteZipFile, RemoteZipInfo, is_dir
export infolist, namelist, infoiter, extract, extract_all

# ─── Low-level helpers ─────────────────────────────────────────────────────────

"""Read a little-endian integer of type T from `data` at 0-based byte `offset`."""
@inline function read_le(data::AbstractVector{UInt8}, offset::Int, ::Type{T}) where {T<:Union{UInt16,UInt32,UInt64}}
    val = zero(T)
    @inbounds for i in 0:sizeof(T)-1
        val |= T(data[offset+1+i]) << (8 * i)
    end
    val
end

"""Search `data` right-to-left for a 4-byte sequence; returns 0-based index or -1."""
function rfind4(data::AbstractVector{UInt8}, b1::UInt8, b2::UInt8, b3::UInt8, b4::UInt8)
    @inbounds for i in length(data)-3:-1:1
        data[i] == b1 && data[i+1] == b2 && data[i+2] == b3 && data[i+3] == b4 && return i - 1
    end
    return -1
end

"""Case-insensitive HTTP header lookup; returns the value as `String` or `nothing`."""
function _get_header(headers, name::AbstractString)
    lc = lowercase(name)
    for (k, v) in headers
        lowercase(String(k)) == lc && return String(v)
    end
    return nothing
end

const _REGEX_SPECIAL = Set(['\\', '.', '^', '$', '+', '{', '}', '[', ']', '|', '(', ')'])

"""Shell-style glob matching (supports `*` and `?`)."""
function fnmatch(pattern::AbstractString, name::AbstractString)
    buf = IOBuffer()
    print(buf, '^')
    for c in pattern
        if c == '*'
            print(buf, ".*")
        elseif c == '?'
            print(buf, '.')
        elseif c in _REGEX_SPECIAL
            print(buf, '\\', c)
        else
            print(buf, c)
        end
    end
    print(buf, '$')
    occursin(Regex(String(take!(buf))), name)
end

# ─── RemoteZipInfo ─────────────────────────────────────────────────────────────

"""
    RemoteZipInfo

Metadata for a single entry in a remote ZIP archive.

Fields:
- `filename`      – entry name; directory entries end with `'/'`
- `date_time`     – `(year, month, day, hour, minute, second)` tuple
- `header_offset` – byte offset of the local file header in the archive
- `compress_type` – `0` = stored, `8` = deflate
- `compress_size` – compressed size in bytes
- `file_size`     – uncompressed size in bytes
"""
mutable struct RemoteZipInfo
    filename::String
    date_time::NTuple{6,Int}
    header_offset::Int64
    compress_type::Int
    compress_size::Int64
    file_size::Int64
end

function RemoteZipInfo(filename::AbstractString, date_time_raw::UInt32,
    header_offset::Integer, compress_type::Integer,
    compress_size::Integer, file_size::Integer)
    sec = Int(date_time_raw & 0x1f) * 2
    mins = Int((date_time_raw >> 5) & 0x3f)
    hour = Int((date_time_raw >> 11) & 0x1f)
    day = Int((date_time_raw >> 16) & 0x1f)
    mon = Int((date_time_raw >> 21) & 0x0f)
    year = Int((date_time_raw >> 25) & 0x7f) + 1980
    RemoteZipInfo(String(filename), (year, mon, day, hour, mins, sec),
        Int64(header_offset), Int(compress_type),
        Int64(compress_size), Int64(file_size))
end

"""Returns `true` if the entry represents a directory (filename ends with `'/'`)."""
is_dir(info::RemoteZipInfo) = endswith(info.filename, '/')

function _parse_extra!(info::RemoteZipInfo, extra::AbstractVector{UInt8})
    i = 0  # 0-based
    while i + 3 < length(extra)
        fieldid = read_le(extra, i, UInt16)
        fieldsz = read_le(extra, i + 2, UInt16)
        i += 4
        if fieldid == 0x0001  # ZIP64 extended information
            j = 0
            if info.file_size == 0xffffffff && j + 8 <= Int(fieldsz)
                info.file_size = Int64(read_le(extra, i + j, UInt64))
                j += 8
            end
            if info.compress_size == 0xffffffff && j + 8 <= Int(fieldsz)
                info.compress_size = Int64(read_le(extra, i + j, UInt64))
                j += 8
            end
            if info.header_offset == 0xffffffff && j + 8 <= Int(fieldsz)
                info.header_offset = Int64(read_le(extra, i + j, UInt64))
                j += 8
            end
        end
        i += Int(fieldsz)
    end
end

# ─── RemoteZipFile ─────────────────────────────────────────────────────────────

"""
    RemoteZipFile(url)

Access a remote ZIP archive at `url` using HTTP range requests.
The archive is never downloaded in full; only the required byte ranges are fetched.

The HTTP server must support `HEAD` requests and return
`Accept-Ranges: bytes` and `Content-Length` response headers.

# Example
```julia
rzf = RemoteZipFile("https://example.com/archive.zip")
for info in infolist(rzf)
    println(info.filename, "  ", info.file_size)
end
io = open(rzf, "data/file.csv")
```
"""
mutable struct RemoteZipFile
    url     ::String
    zip_size::Int64
    _entries::Union{Nothing, Vector{RemoteZipInfo}}

    RemoteZipFile(url::AbstractString) = new(String(url), Int64(0), nothing)
end

function _do_range(rzf::RemoteZipFile, start::Integer, n::Integer)
    HTTP.get(rzf.url, ["Range" => "bytes=$start-$(start + n - 1)"])
end

# ─── Central-directory parsing ─────────────────────────────────────────────────

function _load_entries!(rzf::RemoteZipFile)
    rzf._entries === nothing || return rzf._entries

    # 1. HEAD request → obtain zip_size and check server capabilities
    head = HTTP.head(rzf.url)
    200 <= head.status <= 299 || error("cannot open URL: HTTP status $(head.status)")

    ar = _get_header(head.headers, "Accept-Ranges")
    if ar != "bytes"
        m = match(r"://([^/]+)", rzf.url)
        host = m !== nothing ? m.captures[1] : rzf.url
        # Build a GitHub-specific hint if the URL looks like a GitHub web/raw URL
        github_hint = if occursin("github.com", rzf.url) || occursin("githubusercontent.com", rzf.url)
            raw_hint = _get_header(head.headers, "x-raw-download")
            if occursin("/blob/", rzf.url)
                """
                  This looks like a GitHub web UI URL (/blob/…). Use the raw download URL instead.
                  Hint from server: $(something(raw_hint, replace(rzf.url, r"github\.com/([^/]+)/([^/]+)/blob/" => "raw.githubusercontent.com/\\1/\\2/")))
                  Note: raw.githubusercontent.com also does NOT support range requests.
                  For range-request support, upload the file as a GitHub Release asset and use:
                    https://github.com/<owner>/<repo>/releases/download/<tag>/<file>.zip"""
            else
                """
                  GitHub's raw/codeload servers do not support HTTP range requests.
                  For range-request support, upload the file as a GitHub Release asset and use:
                    https://github.com/<owner>/<repo>/releases/download/<tag>/<file>.zip
                  Release assets are served from objects.githubusercontent.com which supports Accept-Ranges: bytes."""
            end
        else
            ""
        end
        @warn """$host does not support HTTP range requests (Accept-Ranges='$(something(ar, ""))').
          UnZipHTTP requires a server that returns `Accept-Ranges: bytes` and `Content-Length`.
          Attempting to continue, but this will likely fail or download the entire file.$github_hint"""
    end

    cl = _get_header(head.headers, "Content-Length")
    cl === nothing && error("cannot open URL: missing Content-Length header")
    rzf.zip_size = parse(Int64, cl)

    # 2. Fetch last ≤ 65 536 bytes (contains EOCD and usually the full central directory)
    fetch_start = max(rzf.zip_size - 65536, Int64(0))
    fetch_size = rzf.zip_size - fetch_start
    data = _do_range(rzf, fetch_start, fetch_size).body

    # 3. Locate end-of-central-directory record
    cdir_start = Int64(-1)
    cdir_bytes = Int64(0)

    i = rfind4(data, 0x50, 0x4b, 0x06, 0x06)  # ZIP64 EOCD: PK\x06\x06
    if i >= 0
        # fmt_eocd64: I(4) Q(8) H(2) H(2) I(4) I(4) Q(8) Q(8) Q(8) Q(8)
        # cdir_bytes at offset i+40, cdir_start at i+48
        cdir_bytes = Int64(read_le(data, i + 40, UInt64))
        cdir_start = Int64(read_le(data, i + 48, UInt64))
    else
        i = rfind4(data, 0x50, 0x4b, 0x05, 0x06)  # standard EOCD: PK\x05\x06
        if i >= 0
            # fmt_eocd: I(4) H(2) H(2) H(2) H(2) I(4) I(4) H(2)
            # cdir_bytes at offset i+12, cdir_start at i+16
            cdir_bytes = Int64(read_le(data, i + 12, UInt32))
            cdir_start = Int64(read_le(data, i + 16, UInt32))
        end
    end

    (cdir_start >= 0 && cdir_start < rzf.zip_size) ||
        error("cannot find central directory")

    # 4. Map cdir_start (absolute file offset) to an index within `data`
    filehdr_idx = Int(cdir_start - fetch_start)  # 0-based index into data
    if filehdr_idx < 0
        # Central directory starts before our buffer — fetch it separately
        data = _do_range(rzf, cdir_start, rzf.zip_size - cdir_start).body
        filehdr_idx = 0
    end

    cdir_end = filehdr_idx + Int(cdir_bytes)
    entries = RemoteZipInfo[]

    # 5. Parse each central directory entry (fixed part = 46 bytes)
    # fmt_cdirentry: I(4) H(2) H(2) H(2) H(2) I(4) I(4) I(4) I(4)
    #                H(2) H(2) H(2) H(2) H(2) I(4) I(4)
    while filehdr_idx < cdir_end
        off = filehdr_idx
        off += 4  # magic
        off += 2  # ver
        off += 2  # ver_needed
        off += 2  # flags
        method = read_le(data, off, UInt16)
        off += 2
        date_time = read_le(data, off, UInt32)
        off += 4
        off += 4  # crc
        complen = read_le(data, off, UInt32)
        off += 4
        uncomplen = read_le(data, off, UInt32)
        off += 4
        fnlen = read_le(data, off, UInt16)
        off += 2
        extralen = read_le(data, off, UInt16)
        off += 2
        commentlen = read_le(data, off, UInt16)
        off += 2
        off += 2  # disknum_start
        off += 2  # internal_attr
        off += 4  # external_attr
        local_hdr_ofs = read_le(data, off, UInt32)
        off += 4

        filename = String(@view data[off+1:off+Int(fnlen)])
        off += Int(fnlen)
        extra = @view data[off+1:off+Int(extralen)]
        off += Int(extralen)
        off += Int(commentlen)

        info = RemoteZipInfo(filename, date_time, local_hdr_ofs, method, complen, uncomplen)
        _parse_extra!(info, extra)
        push!(entries, info)

        filehdr_idx = off
    end

    rzf._entries = entries
    return entries
end

# ─── Public API ────────────────────────────────────────────────────────────────

"""
    infolist(rzf) -> Vector{RemoteZipInfo}

Return metadata for every entry in the remote ZIP (results are cached).
"""
infolist(rzf::RemoteZipFile) = _load_entries!(rzf)

"""
    infoiter(rzf)

Return an iterable of `RemoteZipInfo` entries (same as `infolist`).
"""
infoiter(rzf::RemoteZipFile) = _load_entries!(rzf)

"""
    namelist(rzf) -> Vector{String}

Return all entry filenames in the remote ZIP.
"""
namelist(rzf::RemoteZipFile) = [info.filename for info in _load_entries!(rzf)]

function _matching_files(rzf::RemoteZipFile, pattern::AbstractString)
    filter(info -> fnmatch(pattern, info.filename), _load_entries!(rzf))
end

# Local file header fixed size:
# magic(4)+ver(2)+flags(2)+method(2)+dos_datetime(4)+crc(4)+complen(4)+uncomplen(4)+fnlen(2)+extralen(2) = 30
const _LOCALHDR_SIZE = 30

"""
    open(rzf::RemoteZipFile, fn) -> IO

Return a decompressed `IO` stream for entry `fn`.

`fn` can be a filename string (glob patterns such as `"*.csv"` are supported)
or a `RemoteZipInfo` object returned by `infolist`.
"""
function Base.open(rzf::RemoteZipFile, fn::Union{AbstractString,RemoteZipInfo})
    info = if fn isa RemoteZipInfo
        fn
    else
        matches = _matching_files(rzf, fn)
        isempty(matches) && error("no files matching $fn")
        first(matches)
    end

    # Read the local file header to obtain the exact data start offset
    # (fnlen / extralen in the local header may differ from the central directory)
    lh = _do_range(rzf, info.header_offset, _LOCALHDR_SIZE).body
    fnlen = read_le(lh, 26, UInt16)   # offset 26
    extralen = read_le(lh, 28, UInt16)   # offset 28

    data_offset = info.header_offset + _LOCALHDR_SIZE + Int(fnlen) + Int(extralen)

    info.compress_size == 0 && return IOBuffer(UInt8[])

    compressed = _do_range(rzf, data_offset, info.compress_size).body

    if info.compress_type == 0        # stored — no compression
        return IOBuffer(compressed)
    elseif info.compress_type == 8    # DEFLATE (raw, no zlib wrapper)
        return DeflateDecompressorStream(IOBuffer(compressed))
    else
        error("unsupported compression method $(info.compress_type)")
    end
end

"""
    extract(rzf, entry,   path=".")  →  extracted file path
    extract(rzf, entries, path=".")  →  path

Extract entries from a remote ZIP to the local directory `path`
(which is created if it does not exist).
To extract **all** entries use [`extract_all`](@ref).

Multiple dispatch selects behaviour based on the second argument:

| Second argument                    | Behaviour                                              |
|------------------------------------|--------------------------------------------------------|
| `RemoteZipInfo`                    | Extract that single entry; return its local path       |
| `AbstractString` (glob supported)  | Extract first matching entry; return its local path    |
| `AbstractVector{RemoteZipInfo}`    | Extract every entry in the vector; return `path`       |
| `AbstractVector{<:AbstractString}` | Extract the first match for each name/glob; return `path` |
"""
# ── single entry by RemoteZipInfo ─────────────────────────────────────────────
function extract(rzf::RemoteZipFile, info::RemoteZipInfo, path::AbstractString=".")
    outpath = joinpath(path, info.filename)
    mkpath(dirname(outpath))
    open(outpath, "w") do dst
        write(dst, read(Base.open(rzf, info)))
    end
    return outpath
end

# ── single entry by name / glob ────────────────────────────────────────────────
function extract(rzf::RemoteZipFile, member::AbstractString, path::AbstractString=".")
    matches = _matching_files(rzf, member)
    isempty(matches) && error("no files matching $member")
    extract(rzf, first(matches), path)
end

# ── multiple entries by RemoteZipInfo ─────────────────────────────────────────
function extract(rzf::RemoteZipFile, infos::AbstractVector{RemoteZipInfo}, path::AbstractString=".")
    for info in infos
        is_dir(info) && continue
        extract(rzf, info, path)
    end
    return path
end

# ── multiple entries by name / glob ───────────────────────────────────────────
function extract(rzf::RemoteZipFile, members::AbstractVector{<:AbstractString}, path::AbstractString=".")
    for m in members
        extract(rzf, m, path)
    end
    return path
end

# ── all entries ────────────────────────────────────────────────────────────────
"""
    extract_all(rzf,          path=".")  →  path

Extract entries from a remote ZIP to the local directory `path`
(which is created if it does not exist).
"""
function extract_all(rzf::RemoteZipFile, path::AbstractString=".")
    for info in _load_entries!(rzf)
        is_dir(info) && continue
        extract(rzf, info, path)
    end
    return path
end

end # module UnZipHTTP

