# UnZipHTTP

[![Build Status](https://github.com/dmetivie/UnZipHTTP.jl/actions/workflows/CI.yml/badge.svg?branch=master)](https://github.com/dmetivie/UnZipHTTP.jl/actions/workflows/CI.yml?query=branch%3Amaster)
[![Coverage](https://codecov.io/gh/dmetivie/UnZipHTTP.jl/branch/master/graph/badge.svg)](https://codecov.io/gh/dmetivie/UnZipHTTP.jl)

Extract individual files from `.zip` archives over HTTP without downloading the entire archive.

Julia port of [unzip-http](https://github.com/saulpw/unzip-http) by Saul Pwanson.

> **Note:** The HTTP server must return `Accept-Ranges: bytes` and `Content-Length` headers (most do).

## Install

```julia
using Pkg
Pkg.add("UnZipHTTP")
```

## Usage

```julia
using UnZipHTTP

rzf = RemoteZipFile("https://example.com/archive.zip")

# List all entries
for info in infolist(rzf)
    println(info.filename, "\t", info.file_size, " bytes")
end

# Open a binary file as an IO stream
io = open(rzf, "data/file.bin")
bytes = read(io)

# Glob patterns are supported
io = open(rzf, "*.csv")

# Extract a single file to the current directory
extract(rzf, "data/file.csv")

# Extract selected files by name
extract(rzf, ["data/a.csv", "data/b.csv"], "output/")

# Extract files matching a glob pattern (extracts first match)
extract(rzf, "data/*.csv", "output/")

# Extract a Vector{RemoteZipInfo} (e.g. filtered entries)
csv_entries = filter(i -> endswith(i.filename, ".csv"), infolist(rzf))
extract(rzf, csv_entries, "output/")

# Extract all files to a specific directory
extract_all(rzf, "output/")
```

### `RemoteZipInfo` fields

| Field | Type | Description |
|-------|------|-------------|
| `filename` | `String` | Entry name (`'/'`-terminated for directories) |
| `date_time` | `NTuple{6,Int}` | `(year, month, day, hour, minute, second)` |
| `header_offset` | `Int64` | Byte offset of local file header |
| `compress_type` | `Int` | `0` = stored, `8` = deflate |
| `compress_size` | `Int64` | Compressed size (bytes) |
| `file_size` | `Int64` | Uncompressed size (bytes) |

## API reference

| Function | Description |
|----------|-------------|
| `RemoteZipFile(url)` | Open a remote ZIP |
| `infolist(rzf)` | `Vector{RemoteZipInfo}` of all entries |
| `infoiter(rzf)` | Iterable of `RemoteZipInfo` entries |
| `namelist(rzf)` | `Vector{String}` of all filenames |
| `open(rzf, name)` | Return a decompressed `IO` stream (glob patterns supported) |
| `extract(rzf, info, path=".")` | Extract one `RemoteZipInfo` entry to `path` |
| `extract(rzf, name, path=".")` | Extract first entry matching name/glob to `path` |
| `extract(rzf, infos, path=".")` | Extract a `Vector{RemoteZipInfo}` to `path` |
| `extract(rzf, names, path=".")` | Extract entries matching each name/glob to `path` |
| `extract_all(rzf, path=".")` | Extract **all** non-directory entries to `path` |
| `is_dir(info)` | `true` if the entry is a directory |

## Credits

The ZIP-over-HTTP algorithm and original implementation are by
[Saul Pwanson](https://saul.pw), released under the MIT License as
[unzip-http](https://github.com/saulpw/unzip-http) (Python).

This Julia package is a port of that work using LLMs.

## Similar libraries

- [python-remotezip](https://github.com/gtsystem/python-remotezip)
- [PyRemoteZip](https://github.com/fcvarela/pyremotezip)

